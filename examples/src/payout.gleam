//// Two independently committed contexts. Each award stores one immutable
//// credit instruction. A relay may stop after crediting but before marking
//// the award paid. The destination ID comes from the award, never the try.

import folio/codec
import folio/context
import folio/data
import folio/runtime
import folio/storage
import folio/workflow
import gleam/erlang/process
import gleam/option.{None, Some}
import gleam/result
import installed
import mapped_bank as bank
import pog

type Award =
  #(String, Int)

type Awards(mode) {
  Awards(
    program: context.Definition(mode),
    awards: storage.Table(storage.Whole(storage.Keyed), String, Award),
    settled: storage.Table(storage.Whole(storage.Keyed), String, Nil),
    grant: workflow.Address(#(String, Award), Nil, String),
    acknowledge: workflow.Address(String, Nil, String),
  )
}

fn awards(name: String) -> Awards(mode) {
  let ctx = context.new(name)
  let body = codec.pair(codec.text, codec.integer)
  let #(ctx, awards) = storage.table(ctx, "awards", codec.text, body)
  let #(ctx, settled) = storage.table(ctx, "settled", codec.text, codec.unit)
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
      storage.rows(
        load: fn(cmd: #(String, Award)) { data.get(awards, cmd.0) },
        project: fn(cell) { #(data.value(cell), Nil) },
        save: fn(row, _, award) { [data.put(row, award)] },
      ),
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
      storage.rows(
        load: fn(id: String) {
          use award <- data.read(data.reader(awards)(id))
          use row <- data.read(data.get(settled, id))
          data.yield(#(row, award))
        },
        project: fn(pair) { #(data.value(pair.0), pair.1) },
        save: fn(pair, _, _) { [data.put(pair.0, Nil)] },
      ),
      decide: fn(_, award, _, _) {
        case award {
          None -> workflow.Refuse("unknown")
          Some(_) -> workflow.Accept(Nil, Nil)
        }
      },
      evolve: fn(_, _) { Some(Nil) },
      react: fn(_, _, _) { [] },
    )
  let assert Ok(program) =
    ctx |> context.workflow(issue) |> context.workflow(receipt) |> context.build
  Awards(program, awards, settled, grant, ack)
}

fn forward(
  source: runtime.Store(m),
  receiver: runtime.Store(n),
  a: Awards(mode),
  b: bank.Bank(mode),
  id: String,
) -> Result(#(runtime.Store(n), Int), String) {
  use award <- result.try(
    runtime.inspect(source, data.reader(a.awards)(id))
    |> result.replace_error("source unavailable"),
  )
  case award {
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
  a: Awards(mode),
  b: bank.Bank(mode),
  source: runtime.Store(m),
  destination: runtime.Store(n),
) -> Nil {
  let assert Ok(#(s, runtime.Owed)) =
    runtime.submit(source, "grant", a.grant, #("bonus", #("a", 75)))
  let assert Ok(#(d, 75)) = forward(s, destination, a, b, "bonus")
  // Lose the acknowledgement. Unrelated business advances the destination.
  let assert Ok(#(d, runtime.Accepted(85))) =
    runtime.submit(d, "deposit", b.credit, #("a", 10))
  let assert Ok(#(d, 75)) = forward(s, d, a, b, "bonus")
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "ack", a.acknowledge, "bonus")
  let assert Ok([#("a", 85)]) = runtime.inspect(d, data.all(b.balances))
  let assert Ok([#("bonus", Nil)]) = runtime.inspect(s, data.all(a.settled))
  let assert Ok(#(_, runtime.Owed)) =
    runtime.submit(s, "grant", a.grant, #("bonus", #("a", 75)))
  Nil
}

pub fn memory() -> Nil {
  let a = awards("awards")
  let b = bank.bank("payee")
  scenario(a, b, runtime.memory(a.program, Nil), runtime.memory(b.program, Nil))
}

pub fn postgres(pool: process.Name(pog.Message)) -> Nil {
  let a = awards("awards")
  let b = bank.bank("payee")
  let assert Ok(source) = installed.store(a.program, pool)
  let assert Ok(destination) = installed.store(b.program, pool)
  scenario(a, b, source, destination)
}
