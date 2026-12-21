//// Two independently committed contexts. Each award stores one immutable
//// credit instruction. A relay may stop after crediting but before marking
//// the award paid. The destination ID comes from the award, never the try.

import bank
import folio/codec
import folio/context
import folio/port.{type Memory, type Port, type Postgres}
import folio/runtime
import folio/workflow
import gleam/dict.{type Dict}
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import installed
import payout/sql
import pog

/// The account to credit and the amount.
type Award =
  #(String, Int)

type Ports(mode) {
  Ports(
    grant: Port(mode, #(String, Award), Option(Award), Nil, Award),
    /// The state is whether the award is settled; the fact is whether it
    /// was granted.
    acknowledge: Port(mode, String, Bool, Bool, Nil),
  )
}

type Awards(mode) {
  Awards(
    program: context.Definition(mode),
    grant: workflow.Address(#(String, Award), Nil, String),
    acknowledge: workflow.Address(String, Nil, String),
  )
}

fn awards(ports: Ports(mode)) -> Awards(mode) {
  let ctx = context.new("awards") |> context.revision(1)
  let body = codec.pair(codec.text, codec.integer)
  let #(ctx, grant) =
    workflow.apart(
      ctx,
      "grant",
      identity: codec.text,
      key: fn(c: #(String, Award)) { c.0 },
      command: codec.pair(codec.text, body),
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, ack) =
    workflow.apart(
      ctx,
      "receipt",
      identity: codec.text,
      key: fn(s) { s },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.text,
    )
  let issue =
    workflow.define(
      grant,
      ports.grant,
      decide: fn(existing, _, cmd: #(String, Award), _) {
        case existing, cmd.1.1 > 0 {
          None, True -> workflow.Owe(cmd.1)
          _, False -> workflow.Refuse("invalid amount")
          _, _ -> workflow.Refuse("already granted")
        }
      },
      evolve: fn(_, change) { Some(change) },
      react: fn(_, _, _) { [] },
    )
  let receipt =
    workflow.define(
      ack,
      ports.acknowledge,
      decide: fn(_, granted, _, _) {
        case granted {
          False -> workflow.Refuse("unknown")
          True -> workflow.Accept(Nil, Nil)
        }
      },
      evolve: fn(_, _) { True },
      react: fn(_, _, _) { [] },
    )
  let assert Ok(program) =
    ctx |> context.workflow(issue) |> context.workflow(receipt) |> context.build
  Awards(program, grant, ack)
}

type Ledger {
  Ledger(awards: Dict(String, Award), settled: Set(String))
}

fn in_memory() -> Ports(Memory(Ledger)) {
  Ports(
    grant: port.memory(
      load: fn(db: Ledger, c: #(String, Award)) {
        #(dict.get(db.awards, c.0) |> option.from_result, Nil)
      },
      save: fn(db, s) {
        Ledger(..db, awards: dict.insert(db.awards, s.command.0, s.change))
      },
    ),
    acknowledge: port.memory(
      load: fn(db: Ledger, id) {
        #(set.contains(db.settled, id), dict.has_key(db.awards, id))
      },
      save: fn(db, s) {
        Ledger(..db, settled: set.insert(db.settled, s.command))
      },
    ),
  )
}

fn on_postgres() -> Ports(Postgres) {
  Ports(
    grant: port.postgres(
      load: fn(db, c: #(String, Award)) {
        use row <- result.map(port.optional(sql.award(db, c.0)))
        #(option.map(row, instruction), Nil)
      },
      save: fn(db, s) {
        let #(account, amount) = s.change
        use amount <- result.try(port.bigint(amount))
        port.wrote(sql.grant_award(db, s.command.0, account, amount), rows: 1)
      },
    ),
    acknowledge: port.postgres(
      load: fn(db, id) {
        use row <- result.map(port.one(sql.settlement(db, id)))
        #(row.settled, row.awarded)
      },
      save: fn(db, s) {
        case s.before {
          True -> Ok(Nil)
          False -> port.wrote(sql.settle(db, s.command), rows: 1)
        }
      },
    ),
  )
}

fn instruction(row: sql.AwardRow) -> Award {
  #(row.account, row.amount)
}

/// How a relay outside any turn, and the checks, read each store.
type Reads(m, n) {
  Reads(
    award: fn(runtime.Store(m), String) -> Option(Award),
    settled: fn(runtime.Store(m)) -> List(String),
    books: fn(runtime.Store(n)) -> bank.Books,
  )
}

fn forward(
  source: runtime.Store(m),
  receiver: runtime.Store(n),
  b: bank.Bank(n),
  reads: Reads(m, n),
  id: String,
) -> Result(#(runtime.Store(n), Int), String) {
  case reads.award(source, id) {
    None -> Error("unknown award")
    Some(instruction) -> {
      use #(next, result) <- result.try(
        runtime.submit(receiver, "awards/" <> id, b.credit, instruction)
        |> result.replace_error("retry later"),
      )
      case result {
        runtime.Accepted(balance) -> Ok(#(next, balance))
        runtime.Refused(reason) -> Error(reason)
        _ -> Error("no acknowledgement")
      }
    }
  }
}

fn scenario(
  a: Awards(m),
  b: bank.Bank(n),
  source: runtime.Store(m),
  destination: runtime.Store(n),
  reads: Reads(m, n),
) -> Nil {
  let source = runtime.checked(source)
  let destination = runtime.checked(destination)
  let assert Ok(#(s, runtime.Owed)) =
    runtime.submit(source, "grant", a.grant, #("bonus", #("a", 75)))
  let assert Ok(#(d, 75)) = forward(s, destination, b, reads, "bonus")
  // Lose the acknowledgement. Unrelated business advances the destination.
  let assert Ok(#(d, runtime.Accepted(85))) =
    runtime.submit(d, "deposit", b.credit, #("a", 10))
  let assert Ok(#(d, 75)) = forward(s, d, b, reads, "bonus")
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "ack", a.acknowledge, "bonus")
  let assert [#("a", 85)] = dict.to_list(reads.books(d).balances)
  let assert ["bonus"] = reads.settled(s)
  let assert Ok(#(_, runtime.Owed)) =
    runtime.submit(s, "grant", a.grant, #("bonus", #("a", 75)))
  Nil
}

pub fn memory() -> Nil {
  let a = awards(in_memory())
  let assert Ok(b) = bank.new(bank.memory())
  let none = Ledger(awards: dict.new(), settled: set.new())
  scenario(
    a,
    b,
    runtime.memory(a.program, none),
    runtime.memory(b.program, bank.no_books()),
    Reads(
      award: fn(s, id) {
        let Ledger(awards:, ..) = runtime.data(s)
        dict.get(awards, id) |> option.from_result
      },
      settled: fn(s) {
        let Ledger(settled:, ..) = runtime.data(s)
        set.to_list(settled)
      },
      books: runtime.data,
    ),
  )
}

/// It runs in a database whose bank is empty.
pub fn postgres(pool: process.Name(pog.Message)) -> Nil {
  let a = awards(on_postgres())
  let assert Ok(b) = bank.new(bank.postgres())
  let db = pog.named_connection(pool)
  scenario(
    a,
    b,
    installed.open(a.program, pool),
    installed.open(b.program, pool),
    Reads(
      award: fn(_, id) {
        let assert Ok(found) = sql.award(db, id)
        list.first(found.rows) |> option.from_result |> option.map(instruction)
      },
      settled: fn(_) {
        let assert Ok(found) = sql.settlements(db)
        list.map(found.rows, fn(row) { row.award })
      },
      books: fn(_) { bank.stored(pool) },
    ),
  )
}
