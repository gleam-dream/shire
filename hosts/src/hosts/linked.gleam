//// Two contexts on two databases, joined by a link. The `clerk` asks the
//// `office` to open a case, and is told what came of it. The answer is given
//// at once, or owed until the case is closed if its name begins with `owed`.
////
//// The office counts how often a case was opened, and the clerk writes a line
//// for each time it is told. So a step that is done twice is seen.

import folio/codec
import folio/context
import folio/link.{type Link}
import folio/port.{type Postgres}
import folio/workflow.{type Address, type Outlet}
import gleam/dynamic/decode
import gleam/option
import gleam/result
import pog

pub type Clerk {
  Clerk(
    definition: context.Definition(Postgres),
    ask: Address(String, Nil, Nil),
    told: Address(#(String, String), Nil, Nil),
    questions: Outlet(String),
  )
}

pub type Case {
  Open(id: String)
  Close(id: String)
}

pub type Office {
  Office(
    definition: context.Definition(Postgres),
    cases: Address(Case, String, String),
  )
}

/// `saved` runs in a turn that is told an answer, before its COMMIT.
pub fn clerk(saved: fn(String) -> Nil) -> Clerk {
  let ctx = context.new("clerk") |> context.revision(1)
  let #(ctx, questions) = workflow.outlet(ctx, "questions", codec.text)
  let #(ctx, ask) =
    workflow.apart(
      ctx,
      "ask",
      identity: codec.text,
      key: fn(id) { id },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, told) =
    workflow.apart(
      ctx,
      "told",
      identity: codec.text,
      key: fn(c: #(String, String)) { c.0 },
      command: codec.pair(codec.text, codec.text),
      answer: codec.unit,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        ask,
        port.none(),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
        evolve: fn(_, _) { Nil },
        react: fn(s, _) { [workflow.publish(questions, s.command)] },
      ),
    )
    |> context.workflow(
      workflow.define(
        told,
        port.postgres(load: fn(_, _) { Ok(#(Nil, Nil)) }, save: fn(db, s) {
          use _ <- result.map(port.wrote(db, tell(_, s.command), rows: 1))
          saved(s.command.0)
        }),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
        evolve: fn(_, _) { Nil },
        react: fn(_, _) { [] },
      ),
    )
    |> context.build
  Clerk(definition:, ask:, told:, questions:)
}

/// `saved` runs in a turn of the office before its COMMIT.
pub fn office(saved: fn(String) -> Nil) -> Office {
  let ctx = context.new("office") |> context.revision(1)
  let open = codec.variant("open", codec.text, Open)
  let close = codec.variant("close", codec.text, Close)
  let command =
    codec.variants([codec.case_of(open), codec.case_of(close)], fn(c) {
      case c {
        Open(id) -> codec.tag(open, id)
        Close(id) -> codec.tag(close, id)
      }
    })
  let #(ctx, cases) =
    workflow.apart(
      ctx,
      "cases",
      identity: codec.text,
      key: fn(c: Case) { c.id },
      command:,
      answer: codec.text,
      refusal: codec.text,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        cases,
        port.postgres(
          load: fn(db, c: Case) {
            use row <- result.map(port.optional(db, status(_, c.id)))
            #(option.unwrap(row, "none"), Nil)
          },
          save: fn(db, s) {
            use _ <- result.map(port.wrote(
              db,
              put_status(_, s.command, s.change),
              rows: 1,
            ))
            saved(s.command.id)
          },
        ),
        decide: fn(status, _, c, _) {
          case c, status {
            Open("owed" <> _), _ -> workflow.Owe("open")
            Open(_), _ -> workflow.Accept("done", "done")
            Close(_), "open" ->
              workflow.Settle(
                owed: Ok("closed"),
                answer: "closed",
                change: "closed",
              )
            Close(_), _ -> workflow.Refuse("not open")
          }
        },
        evolve: fn(_, status) { status },
        react: fn(_, _) { [] },
      ),
    )
    |> context.build
  Office(definition:, cases:)
}

pub fn questions(clerk: Clerk, office: Office) -> Link {
  link.request(
    from: clerk.questions,
    to: office.cases,
    command: Open,
    reply: clerk.told,
    with: fn(id, outcome) {
      #(id, case outcome {
        Ok(answer) | Error(answer) -> answer
      })
    },
  )
}

pub const clerk_tables = [
  "CREATE TABLE clerk.told (n bigint GENERATED ALWAYS AS IDENTITY, id text NOT NULL, told text NOT NULL)",
]

pub const office_tables = [
  "CREATE TABLE office.cases (id text PRIMARY KEY, status text NOT NULL, opened bigint NOT NULL)",
]

/// From now on COMMIT takes two seconds after a case was opened.
pub const slow_commit = [
  "CREATE FUNCTION office.slow() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN PERFORM pg_sleep(2); RETURN NULL; END $$",
  "CREATE CONSTRAINT TRIGGER slow AFTER INSERT OR UPDATE ON office.cases
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION office.slow()",
]

fn tell(db: pog.Connection, told: #(String, String)) {
  pog.query("INSERT INTO clerk.told (id, told) VALUES ($1, $2)")
  |> pog.parameter(pog.text(told.0))
  |> pog.parameter(pog.text(told.1))
  |> pog.execute(db)
}

fn status(db: pog.Connection, id: String) {
  pog.query("SELECT status FROM office.cases WHERE id = $1")
  |> pog.parameter(pog.text(id))
  |> pog.returning(decode.at([0], decode.string))
  |> pog.execute(db)
}

fn put_status(db: pog.Connection, command: Case, status: String) {
  let opened = case command {
    Open(_) -> 1
    Close(_) -> 0
  }
  pog.query(
    "INSERT INTO office.cases VALUES ($1, $2, $3) ON CONFLICT (id)
      DO UPDATE SET status = excluded.status, opened = cases.opened + $3",
  )
  |> pog.parameter(pog.text(command.id))
  |> pog.parameter(pog.text(status))
  |> pog.parameter(pog.int(opened))
  |> pog.execute(db)
}
