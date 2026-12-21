//// Two independently committed contexts. Each award stores one immutable
//// credit instruction. A relay may stop after crediting but before marking
//// the award paid. The destination ID comes from the award, never the try.

import bank
import folio
import folio/codec
import folio/data
import gleam/erlang/process
import gleam/option.{None, Some}
import gleam/result
import pog

type Award =
  #(String, Int)

type Awards {
  Awards(
    program: folio.Program,
    awards: data.Table(String, Award),
    settled: data.Table(String, Nil),
    grant: folio.Endpoint(#(String, Award), Nil, String),
    acknowledge: folio.Endpoint(String, Nil, String),
  )
}

fn awards(name: String) -> Awards {
  let ctx = folio.rootless(name)
  let space = folio.space(ctx)
  let body = codec.pair(codec.text, codec.integer)
  let awards = data.table(space, "awards", codec.text, body)
  let settled = data.table(space, "settled", codec.text, codec.unit)
  let grant =
    folio.apart(
      ctx,
      "grant",
      codec.text,
      fn(c: #(String, Award)) { c.0 },
      codec.pair(codec.text, body),
      codec.unit,
      codec.text,
    )
  let ack =
    folio.apart(
      ctx,
      "receipt",
      codec.text,
      fn(s) { s },
      codec.text,
      codec.unit,
      codec.text,
    )
  let issue =
    folio.machine(
      grant,
      fn(cmd) { data.get(awards, cmd.0) },
      fn(cell) { #(data.value(cell), Nil) },
      folio.rule(
        fn(existing, _, cmd: #(String, Award), _) {
          case existing, cmd.1.1 > 0 {
            None, True -> folio.Owe(cmd.1)
            _, False -> folio.Refuse("invalid amount")
            _, _ -> folio.Refuse("already granted")
          }
        },
        fn(_, change) { Some(change) },
        fn(_, _, _) { [] },
      ),
      fn(row, _, award) { [data.put(row, award)] },
    )
  let receipt =
    folio.machine(
      ack,
      fn(id) {
        use award <- data.read(data.reader(awards)(id))
        use row <- data.read(data.get(settled, id))
        data.yield(#(row, award))
      },
      fn(pair) { #(data.value(pair.0), pair.1) },
      folio.rule(
        fn(_, award, _, _) {
          case award {
            None -> folio.Refuse("unknown")
            Some(_) -> folio.Accept(Nil, Nil)
          }
        },
        fn(_, _) { Some(Nil) },
        fn(_, _, _) { [] },
      ),
      fn(pair, _, _) { [data.put(pair.0, Nil)] },
    )
  let assert Ok(program) =
    folio.build(ctx, [data.define(awards), data.define(settled)], [
      issue,
      receipt,
    ])
  Awards(program, awards, settled, grant, ack)
}

fn forward(
  source: folio.Store(m),
  receiver: folio.Store(n),
  a: Awards,
  b: bank.Bank,
  id: String,
) -> Result(#(folio.Store(n), Int), String) {
  use award <- result.try(
    folio.inspect(source, data.reader(a.awards)(id))
    |> result.replace_error("source unavailable"),
  )
  case award {
    None -> Error("unknown award")
    Some(instruction) -> {
      use #(next, result) <- result.try(
        folio.submit(receiver, "awards/" <> id, 1, b.credit, instruction)
        |> result.replace_error("retry later"),
      )
      case result {
        folio.Accepted(balance) -> Ok(#(next, balance))
        folio.Refused(reason) -> Error(reason)
        _ -> Error("no acknowledgement")
      }
    }
  }
}

fn scenario(
  a: Awards,
  b: bank.Bank,
  source: folio.Store(m),
  destination: folio.Store(n),
) -> Nil {
  let assert Ok(#(s, folio.Owed)) =
    folio.submit(source, "grant", 0, a.grant, #("bonus", #("a", 75)))
  let assert Ok(#(d, 75)) = forward(s, destination, a, b, "bonus")
  // Lose the acknowledgement. Unrelated business advances the destination.
  let assert Ok(#(d, folio.Accepted(85))) =
    folio.submit(d, "deposit", 2, b.credit, #("a", 10))
  let assert Ok(#(d, 75)) = forward(s, d, a, b, "bonus")
  let assert Ok(#(s, folio.Accepted(Nil))) =
    folio.submit(s, "ack", 3, a.acknowledge, "bonus")
  let assert Ok([#("a", 85)]) = folio.inspect(d, data.all(b.balances))
  let assert Ok([#("bonus", Nil)]) = folio.inspect(s, data.all(a.settled))
  let assert Ok(#(_, folio.Owed)) =
    folio.submit(s, "grant", 4, a.grant, #("bonus", #("a", 75)))
  Nil
}

pub fn memory() -> Nil {
  let a = awards("awards")
  let b = bank.bank("bank")
  scenario(a, b, folio.memory(a.program), folio.memory(b.program))
}

pub fn postgres(pool: process.Name(pog.Message)) -> Nil {
  let a = awards("awards")
  let b = bank.bank("bank")
  let assert Ok(source) = folio.postgres(a.program, pool)
  let assert Ok(destination) = folio.postgres(b.program, pool)
  scenario(a, b, source, destination)
}
