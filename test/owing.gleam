//// Two contexts for the checks of obligations. The `desk` asks the `office`
//// to open a case. The office owes the answer until the case is approved,
//// cancelled or past its time, whichever turn comes first.

import folio/codec
import folio/context
import folio/internal/moment
import folio/link.{type Link}
import folio/port.{type Memory, type Port, type Postgres}
import folio/workflow.{type Address, type Decision, type Outlet}
import gleam/dict.{type Dict}
import gleam/dynamic/decode as d
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import pog

pub type Command {
  Open(id: String, due: Int)
  Approve(id: String)
  Cancel(id: String)
  Expire(id: String)
}

pub type Office(mode) {
  Office(
    definition: context.Definition(mode),
    cases: Address(Command, String, String),
  )
}

pub type Desk(mode) {
  Desk(
    definition: context.Definition(mode),
    ask: Address(#(String, Int), Nil, Nil),
    told: Address(#(String, String), Nil, Nil),
    questions: Outlet(#(String, Int)),
    /// Work of the desk's own: due 10 ms after it is asked for.
    later: Address(#(String, Bool), Nil, Nil),
  )
}

/// The status of each case, or what the desk was told, by case.
pub type Rows =
  Dict(String, List(String))

pub type CasePort(mode) =
  Port(mode, Command, Option(String), Nil, String)

pub type ToldPort(mode) =
  Port(mode, #(String, String), List(String), Nil, String)

pub type Rule =
  fn(Option(String), Command) -> Decision(String, String, String)

/// A case is settled once, because only an open one is.
pub fn rule(status: Option(String), command: Command) {
  case command, status {
    Open(..), None -> workflow.Owe("open")
    Open(..), Some(_) -> workflow.Refuse("exists")
    _, Some("open") -> settle(command)
    _, _ -> workflow.Refuse("closed")
  }
}

/// Who opens an open case hears of its end too.
pub fn shared(status: Option(String), command: Command) {
  case command, status {
    Open(..), Some("open") -> workflow.Owe("open")
    _, _ -> rule(status, command)
  }
}

/// One case may be approved, and the decision does not look for another. The
/// table refuses a second one, and then nothing is settled.
pub fn limited(status: Option(String), command: Command) {
  case command {
    Approve(_) ->
      rule(status, command)
      |> workflow.Unless(constraint: "one_approval", refusal: "another")
    _ -> rule(status, command)
  }
}

pub const one_approval =
  "CREATE UNIQUE INDEX one_approval ON office.cases (status) WHERE status = 'approved'"

/// `case_memory` with that rule of the table.
pub fn limited_memory() -> CasePort(Memory(Rows)) {
  use rows <- port.constrained(case_memory())
  case list.count(dict.values(rows), fn(s) { s == ["approved"] }) > 1 {
    True -> Error("one_approval")
    False -> Ok(Nil)
  }
}

/// WRONG ON PURPOSE: the first to look at the state is not asked for it.
pub fn blind(status: Option(String), command: Command) {
  case command {
    Open(..) -> rule(status, command)
    _ -> settle(command)
  }
}

fn settle(command: Command) -> Decision(String, String, String) {
  let #(status, owed) = case command {
    Open(..) -> panic as "opening settles nothing"
    Approve(_) -> #("approved", Ok("approved"))
    Cancel(_) -> #("cancelled", Error("cancelled"))
    Expire(_) -> #("expired", Error("expired"))
  }
  workflow.Settle(owed:, answer: status, change: status)
}

fn command() {
  let open =
    codec.variant("open", codec.pair(codec.text, codec.integer), fn(p) {
      Open(p.0, p.1)
    })
  let approve = codec.variant("approve", codec.text, Approve)
  let cancel = codec.variant("cancel", codec.text, Cancel)
  let expire = codec.variant("expire", codec.text, Expire)
  codec.variants(
    [
      codec.case_of(open),
      codec.case_of(approve),
      codec.case_of(cancel),
      codec.case_of(expire),
    ],
    fn(c) {
      case c {
        Open(id, due) -> codec.tag(open, #(id, due))
        Approve(id) -> codec.tag(approve, id)
        Cancel(id) -> codec.tag(cancel, id)
        Expire(id) -> codec.tag(expire, id)
      }
    },
  )
}

/// Whether a message of either context is about the case of this name, for
/// `runtime.erase`.
pub fn about(id: String) -> fn(String, String, Timestamp) -> Result(Bool, Nil) {
  fn(name, body, _) {
    case name {
      "cases" -> codec.decode(command(), body) |> result.map(fn(c) { c.id })
      "ask" | "questions" -> read(codec.integer, body)
      "told" -> read(codec.text, body)
      "later" -> read(codec.boolean, body)
      _ -> Error(Nil)
    }
    |> result.map(fn(found) { found == id })
  }
}

fn read(second: codec.Codec(a), body: String) -> Result(String, Nil) {
  codec.decode(codec.pair(codec.text, second), body)
  |> result.map(fn(pair) { pair.0 })
}

pub fn office(port: CasePort(mode), rule: Rule) -> Office(mode) {
  let ctx = context.new("office") |> context.revision(1)
  let #(ctx, cases) =
    workflow.apart(
      ctx,
      "cases",
      identity: codec.text,
      command: command(),
      key: fn(c) { c.id },
      answer: codec.text,
      refusal: codec.text,
    )
  let #(ctx, expiry) = workflow.deadline(ctx, "expiry", of: cases, to: cases)
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        cases,
        port
          |> port.recorded(state: codec.option(codec.text), facts: codec.unit),
        decide: fn(status, _, command, _) { rule(status, command) },
        evolve: fn(_, status) { Some(status) },
        react: fn(s, _) {
          case s.command {
            Open(id, due) -> [
              workflow.arm(expiry, Expire(id), due: moment.timestamp(due)),
            ]
            _ -> [workflow.disarm(expiry)]
          }
        },
      ),
    )
    |> context.build
  Office(definition:, cases:)
}

pub fn desk(port: ToldPort(mode)) -> Desk(mode) {
  let ctx = context.new("desk") |> context.revision(1)
  let question = codec.pair(codec.text, codec.integer)
  let by_id = fn(ctx, name, command) {
    workflow.apart(
      ctx,
      name,
      identity: codec.text,
      command:,
      key: fn(c: #(String, a)) { c.0 },
      answer: codec.unit,
      refusal: codec.unit,
    )
  }
  let #(ctx, questions) = workflow.outlet(ctx, "questions", question)
  let #(ctx, ask) = by_id(ctx, "ask", question)
  let #(ctx, told) = by_id(ctx, "told", codec.pair(codec.text, codec.text))
  let #(ctx, later) = by_id(ctx, "later", codec.pair(codec.text, codec.boolean))
  let #(ctx, last) = workflow.deadline(ctx, "later", of: later, to: later)
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        later,
        port.none(),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
        evolve: fn(_, _) { Nil },
        react: fn(s, now) {
          case s.command {
            #(id, True) -> [
              workflow.arm(
                last,
                #(id, False),
                due: timestamp.add(now, duration.milliseconds(10)),
              ),
            ]
            _ -> []
          }
        },
      ),
    )
    |> context.workflow(
      workflow.define(
        ask,
        port.none() |> port.recorded(state: codec.unit, facts: codec.unit),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
        evolve: fn(_, _) { Nil },
        react: fn(s, _) { [workflow.publish(questions, s.command)] },
      ),
    )
    |> context.workflow(
      workflow.define(
        told,
        port,
        decide: fn(_, _, c: #(String, String), _) { workflow.Accept(Nil, c.1) },
        evolve: fn(before, told) { list.append(before, [told]) },
        react: fn(_, _) { [] },
      ),
    )
    |> context.build
  Desk(definition:, ask:, told:, questions:, later:)
}

pub fn questions(desk: Desk(m), office: Office(n)) -> Link {
  link.request(
    from: desk.questions,
    to: office.cases,
    command: fn(q: #(String, Int)) { Open(q.0, q.1) },
    reply: desk.told,
    with: fn(q, outcome) {
      #(q.0, case outcome {
        Ok(end) | Error(end) -> end
      })
    },
  )
}

/// The same link in a later release: it asks another case for something else, and
/// words the answer in another way.
pub fn reworded(desk: Desk(m), office: Office(n)) -> Link {
  link.request(
    from: desk.questions,
    to: office.cases,
    command: fn(q: #(String, Int)) { Open(q.0 <> " later", q.1 + 1) },
    reply: desk.told,
    with: fn(q, outcome) {
      #(q.0, case outcome {
        Ok(end) | Error(end) -> "later " <> end
      })
    },
  )
}

/// A link that asks the same of the office for two requests that differ.
pub fn vague(desk: Desk(m), office: Office(n)) -> Link {
  link.request(
    from: desk.questions,
    to: office.cases,
    command: fn(q: #(String, Int)) { Open(q.0, 4_000_000_000_000) },
    reply: desk.told,
    with: fn(q, outcome) {
      #(q.0, case outcome {
        Ok(end) | Error(end) -> end
      })
    },
  )
}

pub fn case_memory() -> CasePort(Memory(Rows)) {
  port.memory(
    load: fn(rows, c: Command) {
      let status = dict.get(rows, c.id) |> result.try(list.first)
      #(option.from_result(status), Nil)
    },
    save: fn(rows, s) { dict.insert(rows, s.command.id, [s.change]) },
  )
}

pub fn told_memory() -> ToldPort(Memory(Rows)) {
  port.memory(
    load: fn(rows, c: #(String, String)) {
      #(dict.get(rows, c.0) |> result.unwrap([]), Nil)
    },
    save: fn(rows, s) { dict.insert(rows, s.command.0, s.after) },
  )
}

pub const case_table =
  "CREATE TABLE office.cases (id text PRIMARY KEY, status text NOT NULL)"

pub const told_table =
  "CREATE TABLE desk.told (n bigint GENERATED ALWAYS AS IDENTITY, id text NOT NULL, told text NOT NULL)"

pub fn case_postgres() -> CasePort(Postgres) {
  case_postgres_with(fn(_) { Nil })
}

/// `loaded` runs in every attempt, after the status is read.
pub fn case_postgres_with(loaded: fn(Command) -> Nil) -> CasePort(Postgres) {
  port.postgres(
    load: fn(db, c: Command) {
      use status <- result.map(
        port.optional(db, texts(
          _,
          "SELECT status FROM office.cases WHERE id = $1",
          c.id,
        )),
      )
      loaded(c)
      #(status, Nil)
    },
    save: fn(db, s) {
      use db <- port.wrote(db, rows: 1)
      pog.query(
        "INSERT INTO office.cases VALUES ($1, $2) ON CONFLICT (id) DO UPDATE SET status = excluded.status",
      )
      |> pog.parameter(pog.text(s.command.id))
      |> pog.parameter(pog.text(s.change))
      |> pog.execute(db)
    },
  )
}

pub fn told_postgres() -> ToldPort(Postgres) {
  port.postgres(
    load: fn(db, c: #(String, String)) {
      use told <- result.map(
        port.rows(db, texts(
          _,
          "SELECT told FROM desk.told WHERE id = $1 ORDER BY n",
          c.0,
        )),
      )
      #(told, Nil)
    },
    save: fn(db, s) {
      use db <- port.wrote(db, rows: 1)
      pog.query("INSERT INTO desk.told (id, told) VALUES ($1, $2)")
      |> pog.parameter(pog.text(s.command.0))
      |> pog.parameter(pog.text(s.change))
      |> pog.execute(db)
    },
  )
}

fn texts(db, sql, id) {
  pog.query(sql)
  |> pog.parameter(pog.text(id))
  |> pog.returning(d.at([0], d.string))
  |> pog.execute(db)
}
