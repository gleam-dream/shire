//// `shire/conformance` on ports that agree, and on ports with one mistake
//// each, which it must find. Run by `postgres_check`.

import gleam/dict.{type Dict}
import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import installed
import owing
import pog
import shire/codec
import shire/conformance.{type Step, call, deliver, only_postgres, side}
import shire/context
import shire/error
import shire/port.{type Memory, type Port, type Postgres}
import shire/runtime
import shire/workflow.{type Address, Accept, Refuse}

type Pool =
  process.Name(pog.Message)

/// `held` is computed, and `note` is there for an even amount.
type Kept {
  Kept(amount: Int, held: Int, note: Option(Int), marks: List(String))
}

type Rows =
  Dict(String, Kept)

type Change {
  Change(name: String, amount: Int, marks: List(String))
}

type ChangePort(mode) =
  Port(mode, Change, Option(Kept), Int, Kept)

const highest = 9_223_372_036_854_775_807

const tables = [
  "CREATE TABLE conform.kept (name text PRIMARY KEY, amount bigint NOT NULL, held bigint NOT NULL, note bigint)",
  "CREATE TABLE conform.marks (name text, at bigint, mark text, PRIMARY KEY (name, at))",
  "CREATE TABLE conform.most (amount bigint NOT NULL)",
  "INSERT INTO conform.most VALUES (100)",
]

fn change() -> codec.Codec(Change) {
  codec.pair(codec.text, codec.pair(codec.integer, codec.list(codec.text)))
  |> codec.map(
    "change",
    fn(c: Change) { #(c.name, #(c.amount, c.marks)) },
    fn(p) { Ok(Change(p.0, p.1.0, p.1.1)) },
  )
}

fn kept() -> codec.Codec(Kept) {
  codec.pair(
    codec.pair(codec.integer, codec.integer),
    codec.pair(codec.option(codec.integer), codec.list(codec.text)),
  )
  |> codec.map(
    "kept",
    fn(k: Kept) { #(#(k.amount, k.held), #(k.note, k.marks)) },
    fn(p) { Ok(Kept(p.0.0, p.0.1, p.1.0, p.1.1)) },
  )
}

fn recorded(over: ChangePort(mode)) -> ChangePort(mode) {
  port.recorded(over, state: codec.option(kept()), facts: codec.integer)
}

/// An amount may be the highest one or at most the fact. Each change but one
/// to 0 arms another that sets 0, `wait` later.
fn new(
  over: ChangePort(mode),
  wait: Int,
) -> #(context.Definition(mode), Address(Change, Int, Int)) {
  let #(ctx, address) =
    context.new("conform")
    |> context.revision(1)
    |> workflow.apart(
      "change",
      identity: codec.text,
      command: change(),
      key: fn(c) { c.name },
      answer: codec.integer,
      refusal: codec.integer,
    )
  let #(ctx, end) = workflow.deadline(ctx, "end", of: address, to: address)
  let assert Ok(definition) =
    context.workflow(
      ctx,
      workflow.define(
        address,
        over,
        decide: fn(_, most, c: Change, _) {
          case c.amount <= most || c.amount == highest {
            False -> Refuse(most)
            True -> {
              let note = case int.is_even(c.amount) {
                True -> Some(c.amount)
                False -> None
              }
              Accept(c.amount, Kept(c.amount, c.amount + 1, note, c.marks))
            }
          }
        },
        evolve: fn(_, next) { Some(next) },
        react: fn(s, now) {
          case s.command.amount {
            0 -> []
            _ -> [
              workflow.arm(
                end,
                Change(s.command.name, 0, []),
                due: timestamp.add(now, duration.milliseconds(wait)),
              ),
            ]
          }
        },
      ),
    )
    |> context.build
  #(definition, address)
}

fn memory() -> ChangePort(Memory(Rows)) {
  port.memory(
    load: fn(rows, c: Change) {
      #(dict.get(rows, c.name) |> option.from_result, 100)
    },
    save: fn(rows, s) { dict.insert(rows, s.command.name, s.change) },
  )
}

/// The statements of the PostgreSQL port, so that a control can have one of
/// them wrong.
type Statements {
  Statements(row: String, marks: String, most: String, save: String)
}

const right =
  Statements(
    row: "SELECT amount, held, note FROM conform.kept WHERE name = $1",
    marks: "SELECT mark FROM conform.marks WHERE name = $1 ORDER BY at",
    most: "SELECT amount FROM conform.most",
    save: "INSERT INTO conform.kept (name, amount, held, note) VALUES ($1, $2, $3, $4) ON CONFLICT (name) DO UPDATE SET amount = excluded.amount, held = excluded.held, note = excluded.note",
  )

fn row(s: Statements, name: String) -> pog.Query(#(Int, Int, Option(Int))) {
  pog.query(s.row)
  |> pog.parameter(pog.text(name))
  |> pog.returning({
    use amount <- d.field(0, d.int)
    use held <- d.field(1, d.int)
    use note <- d.field(2, d.optional(d.int))
    d.success(#(amount, held, note))
  })
}

fn marks(s: Statements, name: String) -> pog.Query(String) {
  pog.query(s.marks)
  |> pog.parameter(pog.text(name))
  |> pog.returning(d.at([0], d.string))
}

fn postgres(s: Statements) -> ChangePort(Postgres) {
  port.postgres(
    load: fn(db, c: Change) {
      use row <- result.try(port.optional(db, pog.execute(row(s, c.name), _)))
      use marks <- result.try(port.rows(db, pog.execute(marks(s, c.name), _)))
      use most <- result.map(
        port.one(db, fn(db) {
          pog.query(s.most)
          |> pog.returning(d.at([0], d.int))
          |> pog.execute(db)
        }),
      )
      let kept = option.map(row, fn(r) { Kept(r.0, r.1, r.2, marks) })
      #(kept, most)
    },
    save: fn(db, step) {
      let Kept(amount, held, note, marks) = step.change
      let name = step.command.name
      // The marks first, so that a row that cannot be written leaves a write
      // for the rollback.
      let old = option.map(step.before, fn(kept: Kept) { kept.marks })
      let old = option.unwrap(old, []) |> list.length
      use _ <- result.try(
        port.wrote(db, rows: old, query: fn(db) {
          pog.query("DELETE FROM conform.marks WHERE name = $1")
          |> pog.parameter(pog.text(name))
          |> pog.execute(db)
        }),
      )
      use _ <- result.try(
        port.wrote(db, rows: list.length(marks), query: fn(db) {
          pog.query(
            "INSERT INTO conform.marks SELECT $1, at, mark FROM unnest($2::text[]) WITH ORDINALITY AS m (mark, at)",
          )
          |> pog.parameter(pog.text(name))
          |> pog.parameter(pog.array(pog.text, marks))
          |> pog.execute(db)
        }),
      )
      port.wrote(db, rows: 1, query: fn(db) {
        pog.query(s.save)
        |> pog.parameter(pog.text(name))
        |> pog.parameter(pog.int(amount))
        |> pog.parameter(pog.int(held))
        |> pog.parameter(pog.nullable(pog.int, note))
        |> pog.execute(db)
      })
    },
  )
}

/// What the tables hold, read by statements that are right.
fn rows(pool: Pool) -> Rows {
  let db = pog.named_connection(pool)
  let assert Ok(names) =
    pog.query("SELECT name FROM conform.kept")
    |> pog.returning(d.at([0], d.string))
    |> pog.execute(db)
  dict.from_list({
    use name <- list.map(names.rows)
    let assert Ok(pog.Returned(_, [r])) = pog.execute(row(right, name), db)
    let assert Ok(marks) = pog.execute(marks(right, name), db)
    #(name, Kept(r.0, r.1, r.2, marks.rows))
  })
}

/// Two ports to compare, how long each side's rules wait, and whether
/// both stores load again after each save.
type Pair {
  Pair(
    postgres: ChangePort(Postgres),
    memory: ChangePort(Memory(Rows)),
    wait: #(Int, Int),
    checked: Bool,
  )
}

fn pair(s: Statements) -> Pair {
  Pair(recorded(postgres(s)), recorded(memory()), #(20, 20), False)
}

/// Without evidence, a receipt does not tell what the port loaded.
fn silent(s: Statements) -> Pair {
  Pair(..pair(s), postgres: postgres(s), memory: memory())
}

fn compared(
  pool: Pool,
  pair: Pair,
  steps: fn(Address(Change, Int, Int)) -> List(Step),
) -> Result(List(String), String) {
  installed.execute(
    pool,
    "TRUNCATE conform.kept, conform.marks, conform.shire_journal, conform.shire_instances, conform.shire_pending",
  )
  again(pool, pair, steps)
}

fn again(
  pool: Pool,
  pair: Pair,
  steps: fn(Address(Change, Int, Int)) -> List(Step),
) -> Result(List(String), String) {
  let #(definition, address) = new(pair.postgres, pair.wait.0)
  let #(reference, beside) = new(pair.memory, pair.wait.1)
  let store = installed.open(definition, pool)
  let model = runtime.memory(reference, dict.new())
  let #(store, model) = case pair.checked {
    True -> #(runtime.checked(store), runtime.checked(model))
    False -> #(store, model)
  }
  conformance.run(
    postgres: side(store, fn(_) { rows(pool) }, steps(address)),
    memory: side(model, runtime.data, steps(beside)),
  )
}

const unfit = error.Port("a parameter does not fit int8")

fn commands(change: Address(Change, Int, Int)) -> List(Step) {
  [
    call("one", change, Change("a", 7, ["y", "x"])),
    call("two", change, Change("a", 101, [])),
    call("three", change, Change("a", 8, ["y", "x"])),
    call("three", change, Change("a", 8, ["y", "x"])),
    call("three", change, Change("a", 9, [])),
    // The amount fits its column and the sum computed from it does not.
    call("past", change, Change("a", highest, ["z"]))
      |> only_postgres(fails: unfit),
    call("low", change, Change("b", -highest - 1, [])),
    deliver(within: duration.milliseconds(1000)),
    deliver(within: duration.milliseconds(1000)),
  ]
}

pub fn run(pool: Pool) -> Nil {
  installed.new(pool, "conform", 1, tables)
  let expected =
    Ok([
      "accepted 7",
      "refused 100",
      "accepted 8",
      "accepted 8",
      "failed ReusedId",
      "failed Port(\"a parameter does not fit int8\") on PostgreSQL alone",
      "accepted -9223372036854775808",
      "accepted 0",
      "accepted 0",
    ])
  list.each(
    [pair(right), Pair(..pair(right), checked: True), silent(right)],
    fn(ports) {
      let told = compared(pool, ports, commands)
      let assert True = told == expected as string.inspect(told)
    },
  )
  io.println(
    "postgres: a memory port and its PostgreSQL port gave the same receipts, rows and deadlines, with a number past its column as the one stated difference",
  )
  mistakes(pool)
  io.println(
    "postgres: controls, ports with swapped columns, a forgotten fact, a NULL read as 0, another order and a write without a row: each was reported at its first difference",
  )
  obligations(pool)
  io.println(
    "postgres: what a turn owed, its one settlement and a second one agreed on both stores; control, a settlement changed in one of them was reported",
  )
  statements(pool)
  io.println(
    "postgres: controls, a difference that was not stated or did not occur, another deadline, another start, an ID used before and a delivery with nothing to deliver stopped the comparison",
  )
}

/// The report holds each of these texts.
fn reports(told: Result(List(String), String), texts: List(String)) -> Nil {
  let assert Error(report) = told as string.inspect(told)
  use text <- list.each(texts)
  let assert True = string.contains(report, text)
    as { report <> "\n\n" <> text }
}

fn mistakes(pool: Pool) -> Nil {
  let swapped =
    Statements(
      ..right,
      save: string.replace(
        right.save,
        "(name, amount, held",
        "(name, held, amount",
      ),
    )
  let assert Error(report) = compared(pool, pair(swapped), commands)
  let assert True =
    report == "the stores differ at one: Change(\"a\", 7, [\"y\", \"x\"])
what they hold
  PostgreSQL: dict.from_list([#(\"a\", Kept(8, 7, None, [\"y\", \"x\"]))])
  memory:     dict.from_list([#(\"a\", Kept(7, 8, None, [\"y\", \"x\"]))])"
    as report
  // A checked store ends the turn itself, before anything is stored.
  compared(pool, Pair(..pair(swapped), checked: True), commands)
  |> reports([
    "at one:", "the outcome\n",
    "failed Port(\"the state loaded after the save is not the evolved state\")",
    "memory:     accepted 7",
  ])

  let forgotten = Statements(..right, most: "SELECT 1000::bigint")
  compared(pool, pair(forgotten), commands)
  |> reports([
    "at one:", "the facts it loaded\n  PostgreSQL: 1000\n  memory:     100",
  ])
  // Unrecorded, it shows only where it changes a decision.
  compared(pool, silent(forgotten), commands)
  |> reports([
    "at two:",
    "the outcome\n  PostgreSQL: accepted 101\n  memory:     refused 100",
    "\nthe steps before it\n  one: Change(\"a\", 7, [\"y\", \"x\"]) -> accepted 7",
  ])

  let defaulted =
    Statements(
      ..right,
      row: string.replace(right.row, "note", "coalesce(note, 0)"),
    )
  compared(pool, pair(defaulted), commands)
  |> reports(["at two:", "the state it loaded\n"])
  let defaulted =
    Statements(
      ..right,
      save: string.replace(right.save, "$4", "coalesce($4, 0)"),
    )
  compared(pool, pair(defaulted), commands)
  |> reports(["at one:", "what they hold\n", "Some(0)", "None"])

  let sorted = Statements(..right, marks: right.marks <> " , mark")
  let sorted =
    Statements(
      ..sorted,
      marks: string.replace(sorted.marks, "at , mark", "mark"),
    )
  compared(pool, pair(sorted), commands)
  |> reports(["at two:", "the state it loaded\n", "(x, y, )", "(y, x, )"])
  // A `.` before a combining character parts a text too.
  compared(pool, pair(sorted), fn(change) {
    use id <- list.map(["one", "two"])
    call(id, change, Change("a", 7, ["y", "t.\u{301}"]))
  })
  |> reports(["at two:", "((t, \u{301}), y, )", "(y, (t, \u{301}), )"])

  // PostgreSQL counts the row of the SELECT, so `port.wrote` is content.
  let lost =
    Statements(
      ..right,
      save: "WITH lost AS (UPDATE conform.kept SET amount = $2, held = $3, note = $4 WHERE name = $1) SELECT 1",
    )
  compared(pool, pair(lost), commands)
  |> reports(["at one:", "what they hold\n  PostgreSQL: dict.from_list([])"])
  let counted =
    Statements(
      ..right,
      save: "UPDATE conform.kept SET amount = $2, held = $3, note = $4 WHERE name = $1",
    )
  compared(pool, pair(counted), commands)
  |> reports(["at one:", "failed Port(\"wrote 0 rows, expected 1\")"])
}

fn statements(pool: Pool) -> Nil {
  let past = fn(change) { call("past", change, Change("a", highest, ["z"])) }
  compared(pool, pair(right), fn(change) { [past(change)] })
  |> reports(["at past:", "the outcome\n", "does not fit int8", "accepted"])
  compared(pool, pair(right), fn(change) {
    [call("one", change, Change("a", 1, [])) |> only_postgres(fails: unfit)]
  })
  |> reports(["at one:", "on PostgreSQL alone\n  PostgreSQL: accepted 1"])
  compared(pool, pair(right), fn(change) {
    [past(change) |> only_postgres(fails: error.Constraint("other"))]
  })
  |> reports(["at past:", "Constraint(\"other\") on PostgreSQL alone\n"])

  compared(pool, Pair(..pair(right), wait: #(20, 21)), commands)
  |> reports(["at one:", "the receipt\n"])
  compared(pool, Pair(..silent(right), wait: #(20, 21)), commands)
  |> reports([
    "at one:", "the work that only one has queued\n",
    "PostgreSQL: change Change(\"a\", 0, []) due at ",
    "as deadline (change:a, end)",
  ])

  // The rows of the comparison before are there.
  again(pool, pair(right), commands)
  |> reports(["before the first step\nwhat they hold\n"])
  let one = fn(change) { [call("one", change, Change("a", 101, []))] }
  let assert Ok(["refused 100"]) = compared(pool, pair(right), one)
  process.sleep(2)
  again(pool, pair(right), one)
  |> reports(["at one:", "the time of the turn\n"])

  compared(pool, pair(right), fn(_) {
    [deliver(within: duration.milliseconds(1000))]
  })
  |> reports(["stopped at a delivery: no work is queued"])
  let slow = Pair(..pair(right), wait: #(600_000, 600_000))
  compared(pool, slow, fn(change) {
    [
      call("one", change, Change("a", 1, [])),
      deliver(within: duration.milliseconds(1000)),
    ]
  })
  |> reports(["stopped at a delivery: the next work is due in ", "one: Change("])
  // Nor is a list compared that the application makes otherwise for one side.
  let #(_, address) = new(postgres(right), 20)
  let #(reference, _) = new(memory(), 20)
  let #(definition, _) = new(postgres(right), 20)
  installed.execute(pool, "TRUNCATE conform.kept, conform.marks")
  conformance.run(
    postgres: side(
      installed.open(definition, pool),
      fn(_) { rows(pool) },
      one(address),
    ),
    memory: side(runtime.memory(reference, dict.new()), runtime.data, []),
  )
  |> reports(["before the first step\nthe steps\n"])
}

/// The office of `owing`, with several who ask for one case, and a last turn
/// that settles what is settled.
fn obligations(pool: Pool) -> Nil {
  installed.new(pool, "office", 1, [owing.case_table])
  let status = fn() {
    let assert Ok(cases) =
      pog.query("SELECT id, status FROM office.cases")
      |> pog.returning({
        use id <- d.field(0, d.string)
        use status <- d.field(1, d.string)
        d.success(#(id, [status]))
      })
      |> pog.execute(pog.named_connection(pool))
    dict.from_list(cases.rows)
  }
  let told = fn(prefix, read) {
    let shared = fn(status, command) {
      case command {
        owing.Expire(_) -> owing.blind(status, command)
        _ -> owing.shared(status, command)
      }
    }
    let postgres = owing.office(owing.case_postgres(), shared)
    let memory = owing.office(owing.case_memory(), shared)
    let steps = fn(cases) {
      let call = fn(id, command) { call(prefix <> id, cases, command) }
      [
        call("one", owing.Open(prefix, 0)),
        call("two", owing.Open(prefix, 0)),
        call("yes", owing.Approve(prefix)),
        call("no", owing.Cancel(prefix)),
        call("late", owing.Expire(prefix)),
        call("one", owing.Open(prefix, 0)),
      ]
    }
    conformance.run(
      postgres: side(
        installed.open(postgres.definition, pool),
        fn(_) { read() },
        steps(postgres.cases),
      ),
      memory: side(
        runtime.memory(memory.definition, status()),
        runtime.data,
        steps(memory.cases),
      ),
    )
  }
  let told_right = told("a ", status)
  let assert True =
    told_right
    == Ok([
      "owed",
      "owed",
      "accepted \"approved\"",
      "refused \"closed\"",
      "failed Invalid(\"settlement of cases\")",
      "owed",
    ])
    as string.inspect(told_right)
  let changed = fn() {
    installed.execute(
      pool,
      "UPDATE office.shire_obligations SET detail = 'other' WHERE id = 'input:b two' AND turn IS NOT NULL",
    )
    status()
  }
  told("b ", changed)
  |> reports(["at b yes:", "what became of b two:", "Yes(\"other\")"])
}
