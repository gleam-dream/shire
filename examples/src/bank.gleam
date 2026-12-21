//// Rootless context. Credits and transfers have independent identities.
//// The source balance is read before deciding, both legs commit together.

import folio/codec
import folio/context
import folio/data
import folio/runtime
import folio/storage
import folio/workflow
import gleam/option.{None, Some}

pub type Bank(mode) {
  Bank(
    program: context.Definition(mode),
    credit: workflow.Address(#(String, Int), Int, String),
    move: workflow.Address(#(String, #(String, Int)), Int, String),
    assign: workflow.Address(#(String, String), Nil, String),
    balances: storage.Table(storage.Whole(storage.Keyed), String, Int),
    aliases: storage.Table(storage.Whole(storage.Keyed), String, String),
  )
}

pub fn bank(name: String) -> Bank(mode) {
  let ctx = context.new(name)
  let #(ctx, money) = storage.table(ctx, "balances", codec.text, codec.integer)
  let #(ctx, aliases) = storage.references(ctx, "aliases", codec.text, money)
  let amount = codec.pair(codec.text, codec.integer)
  let #(ctx, credit) =
    workflow.apart(
      ctx,
      "credit",
      identity: codec.text,
      key: fn(cmd: #(String, Int)) { cmd.0 },
      command: amount,
      answer: codec.integer,
      refusal: codec.text,
    )
  let #(ctx, move) =
    workflow.apart(
      ctx,
      "move",
      identity: codec.text,
      key: fn(cmd: #(String, #(String, Int))) { cmd.0 },
      command: codec.pair(codec.text, amount),
      answer: codec.integer,
      refusal: codec.text,
    )
  let #(ctx, assign) =
    workflow.apart(
      ctx,
      "assign",
      identity: codec.text,
      key: fn(cmd: #(String, String)) { cmd.1 },
      command: codec.pair(codec.text, codec.text),
      answer: codec.unit,
      refusal: codec.text,
    )
  let deposit =
    workflow.define(
      credit,
      storage.rows(
        load: fn(c: #(String, Int)) { data.get(money, c.0) },
        project: fn(row) { #(option.unwrap(data.value(row), 0), Nil) },
        save: fn(row, n, _) { [data.put(row, n)] },
      ),
      decide: fn(n, _, cmd: #(String, Int), _) {
        case cmd.1 > 0 {
          True -> workflow.Accept(n + cmd.1, cmd.1)
          False -> workflow.Refuse("nonpositive")
        }
      },
      evolve: fn(s, d) { s + d },
      react: fn(_, _, _) { [] },
    )
  let transfer =
    workflow.define(
      move,
      storage.rows(
        load: fn(c: #(String, #(String, Int))) {
          use from <- data.read(data.get(money, c.0))
          use to <- data.read(data.get(money, c.1.0))
          data.yield(#(from, to))
        },
        project: fn(rows) {
          #(
            #(
              option.unwrap(data.value(rows.0), 0),
              option.unwrap(data.value(rows.1), 0),
            ),
            Nil,
          )
        },
        save: fn(rows, after, _) {
          [data.put(rows.0, after.0), data.put(rows.1, after.1)]
        },
      ),
      decide: decide,
      evolve: fn(state: #(Int, Int), n) { #(state.0 - n, state.1 + n) },
      react: fn(_, _, _) { [] },
    )
  let alias =
    workflow.define(
      assign,
      storage.rows(
        load: fn(cmd: #(String, String)) { data.get(aliases, cmd.0) },
        project: fn(cell) { #(data.value(cell), Nil) },
        save: fn(cell, _, owner) { [data.put(cell, owner)] },
      ),
      decide: fn(previous, _, cmd: #(String, String), _) {
        case previous {
          None -> workflow.Accept(Nil, cmd.1)
          Some(_) -> workflow.Refuse("taken")
        }
      },
      evolve: fn(_, owner) { Some(owner) },
      react: fn(_, _, _) { [] },
    )
  let assert Ok(program) =
    ctx
    |> context.workflow(deposit)
    |> context.workflow(transfer)
    |> context.workflow(alias)
    |> context.build
  Bank(program, credit, move, assign, money, aliases)
}

fn decide(
  state: #(Int, Int),
  _: Nil,
  command: #(String, #(String, Int)),
  _time: Int,
) -> workflow.Decision(Int, Int, String) {
  let #(from, #(to, n)) = command
  case from == to, n > 0, n <= state.0 {
    True, _, _ -> workflow.Refuse("same account")
    _, False, _ -> workflow.Refuse("nonpositive")
    _, _, False -> workflow.Refuse("insufficient funds")
    _, _, _ -> workflow.Accept(state.0 - n, n)
  }
}

pub fn scenario(start: runtime.Store(m), app: Bank(m)) -> runtime.Store(m) {
  let alias = #("merchant", "a")
  let assert Ok(#(s, runtime.ReferenceViolation("aliases"))) =
    runtime.submit(start, "early", app.assign, alias)
  let assert Ok([]) = runtime.inspect(s, data.all(app.aliases))
  let assert Ok(#(s, runtime.Accepted(100))) =
    runtime.submit(s, "credit", app.credit, #("a", 100))
  let assert Ok(#(s, runtime.ReferenceViolation("aliases"))) =
    runtime.submit(s, "early", app.assign, alias)
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "new", app.assign, alias)
  let assert Ok(#(s, runtime.Refused("taken"))) =
    runtime.submit(s, "other", app.assign, #("merchant", "b"))
  let assert Ok(#(s, runtime.Accepted(20))) =
    runtime.submit(s, "debit", app.move, #("a", #("b", 80)))
  let assert Ok(#(s, runtime.Refused("insufficient funds"))) =
    runtime.submit(s, "again", app.move, #("a", #("b", 80)))
  let assert Ok(#(s, runtime.Refused("same account"))) =
    runtime.submit(s, "self", app.move, #("b", #("b", 1)))
  let assert Ok([#("a", 20), #("b", 80)]) =
    runtime.inspect(s, data.all(app.balances))
  let assert Ok(runtime.ReferenceViolated("aliases")) =
    runtime.replay(s, "early")
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "debit")
  s
}
