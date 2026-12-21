//// Rootless context. Credits and transfers have independent identities.
//// The source balance is read before deciding, both legs commit together.

import folio
import folio/codec
import folio/data
import gleam/option.{None, Some}

pub type Bank {
  Bank(
    program: folio.Program,
    credit: folio.Endpoint(#(String, Int), Int, String),
    move: folio.Endpoint(#(String, #(String, Int)), Int, String),
    assign: folio.Endpoint(#(String, String), Nil, String),
    balances: data.Table(String, Int),
    aliases: data.Table(String, String),
  )
}

pub fn bank(name: String) -> Bank {
  let ctx = folio.rootless(name)
  let space = folio.space(ctx)
  let money = data.table(space, "balances", codec.text, codec.integer)
  let aliases = data.references(space, "aliases", codec.text, money)
  let amount = codec.pair(codec.text, codec.integer)
  let credit =
    folio.apart(
      ctx,
      "credit",
      codec.text,
      fn(cmd: #(String, Int)) { cmd.0 },
      amount,
      codec.integer,
      codec.text,
    )
  let move =
    folio.apart(
      ctx,
      "move",
      codec.text,
      fn(cmd: #(String, #(String, Int))) { cmd.0 },
      codec.pair(codec.text, amount),
      codec.integer,
      codec.text,
    )
  let assign =
    folio.apart(
      ctx,
      "assign",
      codec.text,
      fn(cmd: #(String, String)) { cmd.1 },
      codec.pair(codec.text, codec.text),
      codec.unit,
      codec.text,
    )
  let deposit =
    folio.machine(
      credit,
      fn(c) { data.get(money, c.0) },
      fn(row) { #(option.unwrap(data.value(row), 0), Nil) },
      folio.rule(
        fn(n, _, cmd: #(String, Int), _) {
          case cmd.1 > 0 {
            True -> folio.Accept(n + cmd.1, cmd.1)
            False -> folio.Refuse("nonpositive")
          }
        },
        fn(s, d) { s + d },
        fn(_, _, _) { [] },
      ),
      fn(row, n, _) { [data.put(row, n)] },
    )
  let transfer =
    folio.machine(
      move,
      fn(c) {
        use from <- data.read(data.get(money, c.0))
        use to <- data.read(data.get(money, c.1.0))
        data.yield(#(from, to))
      },
      fn(rows) {
        #(
          #(
            option.unwrap(data.value(rows.0), 0),
            option.unwrap(data.value(rows.1), 0),
          ),
          Nil,
        )
      },
      folio.rule(
        decide,
        fn(state: #(Int, Int), n) { #(state.0 - n, state.1 + n) },
        fn(_, _, _) { [] },
      ),
      fn(rows, after, _) {
        [data.put(rows.0, after.0), data.put(rows.1, after.1)]
      },
    )
  let alias =
    folio.machine(
      assign,
      fn(cmd) { data.get(aliases, cmd.0) },
      fn(cell) { #(data.value(cell), Nil) },
      folio.rule(
        fn(previous, _, cmd: #(String, String), _) {
          case previous {
            None -> folio.Accept(Nil, cmd.1)
            Some(_) -> folio.Refuse("taken")
          }
        },
        fn(_, owner) { Some(owner) },
        fn(_, _, _) { [] },
      ),
      fn(cell, _, owner) { [data.put(cell, owner)] },
    )
  let assert Ok(program) =
    folio.build(ctx, [data.define(money), data.define(aliases)], [
      deposit,
      transfer,
      alias,
    ])
  Bank(program, credit, move, assign, money, aliases)
}

fn decide(
  state: #(Int, Int),
  _: Nil,
  command: #(String, #(String, Int)),
  _time: Int,
) -> folio.Decision(Int, Int, String) {
  let #(from, #(to, n)) = command
  case from == to, n > 0, n <= state.0 {
    True, _, _ -> folio.Refuse("same account")
    _, False, _ -> folio.Refuse("nonpositive")
    _, _, False -> folio.Refuse("insufficient funds")
    _, _, _ -> folio.Accept(state.0 - n, n)
  }
}

pub fn scenario(start: folio.Store(m), app: Bank) -> folio.Store(m) {
  let alias = #("merchant", "a")
  let assert Ok(#(s, folio.ReferenceViolation("aliases"))) =
    folio.submit(start, "early", 0, app.assign, alias)
  let assert Ok([]) = folio.inspect(s, data.all(app.aliases))
  let assert Ok(#(s, folio.Accepted(100))) =
    folio.submit(s, "credit", 1, app.credit, #("a", 100))
  let assert Ok(#(s, folio.ReferenceViolation("aliases"))) =
    folio.submit(s, "early", 2, app.assign, alias)
  let assert Ok(#(s, folio.Accepted(Nil))) =
    folio.submit(s, "new", 3, app.assign, alias)
  let assert Ok(#(s, folio.Refused("taken"))) =
    folio.submit(s, "other", 4, app.assign, #("merchant", "b"))
  let assert Ok(#(s, folio.Accepted(20))) =
    folio.submit(s, "debit", 5, app.move, #("a", #("b", 80)))
  let assert Ok(#(s, folio.Refused("insufficient funds"))) =
    folio.submit(s, "again", 6, app.move, #("a", #("b", 80)))
  let assert Ok(#(s, folio.Refused("same account"))) =
    folio.submit(s, "self", 7, app.move, #("b", #("b", 1)))
  let assert Ok([#("a", 20), #("b", 80)]) =
    folio.inspect(s, data.all(app.balances))
  let assert Ok(folio.ConstraintDecision("aliases")) = folio.replay(s, "early")
  let assert Ok(folio.Reproduced) = folio.replay(s, "debit")
  s
}
