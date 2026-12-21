import folio
import folio/codec
import folio/data
import folio/error
import gleam/erlang/process
import gleam/option.{Some}
import gleeunit

pub fn main() -> Nil {
  gleeunit.main()
}

pub fn decision_test() -> Nil {
  let rule =
    folio.rule(
      decide: fn(n, _, amount, _) {
        case n >= amount {
          True -> folio.Accept(n - amount, amount)
          False -> folio.Refuse("insufficient")
        }
      },
      evolve: fn(n, amount) { n - amount },
      react: fn(_, _, _) { [] },
    )
  let assert folio.Applied(folio.Accepted(1), 1, 2, []) =
    folio.evaluate(rule, 3, Nil, 2, 0)
  let assert folio.Denied("insufficient") = folio.evaluate(rule, 1, Nil, 2, 0)
  Nil
}

pub fn duplicate_declaration_test() -> Nil {
  let ctx = folio.rootless("warehouse")
  let sizes = data.table(folio.space(ctx), "stock", codec.text, codec.integer)
  let assert Error(folio.Duplicate("stock")) =
    folio.build(ctx, [data.define(sizes), data.define(sizes)], [])
  Nil
}

pub fn transactional_memory_test() -> Nil {
  let ctx = folio.rooted("stockroom", codec.text)
  let table = data.table(folio.space(ctx), "stock", codec.text, codec.integer)
  let add =
    folio.at(ctx, "add", fn(k) { k }, codec.text, codec.integer, codec.unit)
  let member =
    folio.member(
      add,
      load: fn(key) {
        use row <- data.read(data.get(table, key))
        data.yield(#(option.unwrap(data.value(row), 0), row))
      },
      rule: folio.rule(
        fn(s, _, _, _) { folio.Accept(s + 1, 1) },
        fn(s, d) { s + d },
        fn(_, _, _) { [] },
      ),
      persist: fn(row, n, _) { [data.put(row, n)] },
    )
  let assert Ok(program) = folio.build(ctx, [data.define(table)], [member])
  let initial = folio.memory(program)
  let assert Ok(#(store, folio.Accepted(1))) =
    folio.submit(initial, "a", add, "shoe")
  let assert Ok(#(store, folio.Accepted(1))) =
    folio.submit(store, "a", add, "shoe")
  let assert Error(error.ReusedId) = folio.submit(store, "a", add, "sock")
  let assert Ok(#(store, folio.Accepted(2))) =
    folio.submit(store, "b", add, "shoe")
  let assert Ok([#("shoe", 2)]) = folio.inspect(store, data.all(table))
  let assert Ok([]) = folio.inspect(initial, data.all(table))
  Nil
}

pub fn journal_test() -> Nil {
  let ctx = folio.rootless("audit")
  let ep =
    folio.apart(
      ctx,
      "timer",
      codec.integer,
      fn(i) { i },
      codec.integer,
      codec.integer,
      codec.unit,
    )
  let m =
    folio.member(
      ep,
      fn(_) { data.yield(#(0, Nil)) },
      folio.rule(
        fn(_, _, i, now) { folio.Accept(i + now, i) },
        fn(_, i) { i },
        fn(n, _, t) { [folio.arm("due", t + 1, ep, n + 1)] },
      ),
      fn(_, _, _) { [] },
    )
  let assert Ok(program) = folio.build(ctx, [], [m])
  let assert Ok(s) = folio.set_time(folio.memory(program), 3)
  let assert Ok(#(s, folio.Accepted(8))) = folio.submit(s, "job", ep, 5)
  let assert Ok(folio.Reproduced) = folio.replay(s, "job")
  let assert Ok([]) = folio.ready(s, 1)
  let assert Ok(s) = folio.set_time(s, 4)
  let assert Ok([ticket]) = folio.ready(s, 1)
  let assert Ok(#(s, folio.Delivered("timer", folio.Accepted("10")))) =
    folio.deliver(s, ticket)
  // A redelivery returns the receipt; deciding again would answer 11.
  let assert Ok(s) = folio.set_time(s, 5)
  let assert Ok(#(s, folio.Delivered("timer", folio.Accepted("10")))) =
    folio.deliver(s, ticket)
  let assert Ok([_]) = folio.ready(s, 5)
  Nil
}

pub fn snapshot_cannot_authorize_test() -> Nil {
  let ctx = folio.rootless("accounts")
  let table = data.table(folio.space(ctx), "total", codec.text, codec.integer)
  let ep =
    folio.apart(
      ctx,
      "increment",
      codec.text,
      fn(k) { k },
      codec.text,
      codec.unit,
      codec.unit,
    )
  let build = fn(load) {
    let m =
      folio.machine(
        ep,
        load,
        fn(cell) { #(option.unwrap(data.value(cell), 0), Nil) },
        folio.rule(
          fn(_, _, _, _) { folio.Accept(Nil, 1) },
          fn(n, d) { n + d },
          fn(_, _, _) { [] },
        ),
        fn(cell, value, _) { [data.put(cell, value)] },
      )
    let assert Ok(program) = folio.build(ctx, [data.define(table)], [m])
    folio.memory(program)
  }
  let original = build(fn(k) { data.get(table, k) })
  let assert Ok(cell) = folio.inspect(original, data.get(table, "a"))
  let later = build(fn(_) { data.yield(cell) })
  let assert Error(error.StaleWrite("total")) =
    folio.submit(later, "a", ep, "a")
  Nil
}

pub fn cross_context_and_slot_test() -> Nil {
  let ctx = folio.rootless("labels")
  let other = folio.rootless("labels")
  let target =
    folio.apart(
      other,
      "post",
      codec.text,
      fn(s) { s },
      codec.text,
      codec.unit,
      codec.unit,
    )
  let local =
    folio.apart(
      ctx,
      "post",
      codec.text,
      fn(s) { s },
      codec.text,
      codec.unit,
      codec.unit,
    )
  let member =
    folio.member(
      local,
      fn(_) { data.yield(#(Nil, Nil)) },
      folio.rule(
        fn(_, _, s, _) { folio.Accept(Nil, s) },
        fn(_, _) { Nil },
        fn(_, s, _) {
          case s {
            "foreign" -> [folio.send(target, "message")]
            "conflict" -> [
              folio.disarm("alarm"),
              folio.arm("alarm", 5, local, "later"),
            ]
            _ -> [folio.send(local, "another")]
          }
        },
      ),
      fn(_, _, _) { [] },
    )
  let assert Error(folio.WrongSpace("post")) = folio.build(other, [], [member])
  let assert Ok(p) = folio.build(ctx, [], [member])
  let store = folio.memory(p)
  let assert Error(error.Mismatch("post")) =
    folio.submit(store, "id", target, "x")
  let assert Error(error.Mismatch("post")) =
    folio.submit(store, "id", local, "foreign")
  let assert Error(error.DuplicateSlot("alarm")) =
    folio.submit(store, "id", local, "conflict")
  let assert Ok(#(s, _)) = folio.submit(store, "id", local, "ok")
  let assert Ok([w]) = folio.ready(s, 1)
  let assert Error(error.Mismatch("labels")) = folio.deliver(folio.memory(p), w)
  let assert Ok(batch) = folio.pump(s, 1, option.None)
  let assert [folio.Handled(_, _)] = batch.results
  let assert Ok(folio.Reproduced) = folio.replay_delivery(batch.store, w)
  let assert Ok([_]) = folio.ready(batch.store, 5)
  Nil
}

pub fn absent_pool_test() -> Nil {
  let ctx = folio.rootless("unstarted")
  let inbox =
    folio.apart(
      ctx,
      "inbox",
      codec.text,
      fn(s) { s },
      codec.text,
      codec.unit,
      codec.unit,
    )
  let m =
    folio.member(
      inbox,
      fn(_) { data.yield(#(Nil, Nil)) },
      folio.rule(
        fn(_, _, _, _) { folio.Accept(Nil, Nil) },
        fn(_, _) { Nil },
        fn(_, _, _) { [] },
      ),
      fn(_, _, _) { [] },
    )
  let assert Ok(program) = folio.build(ctx, [], [m])
  let assert Error(error.Busy) =
    folio.postgres(program, process.new_name("absent_pool"))
  Nil
}

pub fn ambiguity_and_codec_test() -> Nil {
  let ctx = folio.rootless("safe")
  let t = data.table(folio.space(ctx), "value", codec.text, codec.integer)
  let ep =
    folio.apart(
      ctx,
      "update",
      codec.text,
      fn(key) { key },
      codec.text,
      codec.unit,
      codec.unit,
    )
  let machine =
    folio.machine(
      ep,
      fn(k) { data.get(t, k) },
      fn(_) { #(Nil, Nil) },
      folio.rule(
        fn(_, _, _, _) { folio.Accept(Nil, Nil) },
        fn(_, _) { Nil },
        fn(_, _, _) { [] },
      ),
      fn(cell, _, _) { [data.put(cell, 1), data.remove(cell)] },
    )
  let assert Ok(program) = folio.build(ctx, [data.define(t)], [machine])
  let start = folio.memory(program)
  let assert Error(error.DuplicateWrite("value")) =
    folio.submit(start, "msg", ep, "x")
  let assert Error(error.Invalid(_)) =
    folio.submit(start, "msg", ep, "a\u{0000}b")
  let assert Ok(option.None) = folio.audit(start, "msg")
  let assert Error(folio.InvalidName(_)) =
    folio.build(folio.rootless("x;drop"), [], [])
  let elsewhere =
    data.table(
      folio.space(folio.rootless("safe")),
      "value",
      codec.text,
      codec.integer,
    )
  let assert Error(error.Mismatch("value")) =
    folio.inspect(start, data.get(elsewhere, "x"))
  let lossy = codec.Codec("lossy", fn(_: Int) { "1" }, fn(_) { Ok(1) })
  let bad =
    folio.apart(
      ctx,
      "bad",
      codec.integer,
      fn(n) { n },
      lossy,
      codec.unit,
      codec.unit,
    )
  let binding =
    folio.member(
      bad,
      fn(_) { data.yield(#(Nil, Nil)) },
      folio.rule(
        fn(_, _, _, _) { folio.Accept(Nil, Nil) },
        fn(_, _) { Nil },
        fn(_, _, _) { [] },
      ),
      fn(_, _, _) { [] },
    )
  let assert Ok(program) = folio.build(ctx, [], [binding])
  let assert Error(error.Invalid("lossy")) =
    folio.submit(folio.memory(program), "bad", bad, 2)
  Nil
}

fn stamped_program() -> #(folio.Program, folio.Endpoint(Int, Int, Nil)) {
  let ctx = folio.rootless("stamps")
  let ep =
    folio.apart(
      ctx,
      "stamp",
      codec.text,
      fn(_) { "one" },
      codec.integer,
      codec.integer,
      codec.unit,
    )
  let m =
    folio.member(
      ep,
      fn(_) { data.yield(#(Nil, Nil)) },
      folio.rule(
        fn(_, _, delay, now) { folio.Accept(now, delay) },
        fn(_, _) { Nil },
        fn(_, delay, now) {
          case delay > 0 {
            True -> [folio.arm("later", now + delay, ep, 0)]
            False -> []
          }
        },
      ),
      fn(_, _, _) { [] },
    )
  let assert Ok(program) = folio.build(ctx, [], [m])
  #(program, ep)
}

pub fn memory_clock_moves_only_forward_test() -> Nil {
  let #(program, _) = stamped_program()
  let store = folio.memory(program)
  let assert Ok(0) = folio.now(store)
  let assert Ok(store) = folio.set_time(store, 50)
  let assert Ok(store) = folio.set_time(store, 50)
  let assert Ok(50) = folio.now(store)
  let assert Error(error.Invalid("time")) = folio.set_time(store, 49)
  let assert Error(error.Invalid("time")) = folio.set_time(store, -1)
  let assert Error(error.Invalid("time")) =
    folio.set_time(folio.memory(program), -1)
  let assert Ok(_) =
    folio.set_time(folio.memory(program), 9_223_372_036_854_775_807)
  let assert Error(error.Invalid("time")) =
    folio.set_time(folio.memory(program), 9_223_372_036_854_775_808)
  // A refused time leaves the clock where it was.
  let assert Ok(50) = folio.now(store)
  Nil
}

pub fn turns_see_the_set_clock_test() -> Nil {
  let #(program, ep) = stamped_program()
  let assert Ok(store) = folio.set_time(folio.memory(program), 1000)
  let assert Ok(#(store, folio.Accepted(1000))) =
    folio.submit(store, "first", ep, 5)
  let assert Ok(Some(entry)) = folio.audit(store, "first")
  let assert 1000 = entry.time
  let assert Ok([]) = folio.ready(store, 10)
  let assert Ok(store) = folio.set_time(store, 1004)
  let assert Ok([]) = folio.ready(store, 10)
  let assert Ok(store) = folio.set_time(store, 1005)
  let assert Ok([ticket]) = folio.ready(store, 10)
  let assert 1005 = folio.due_at(ticket)
  let assert Ok(store) = folio.set_time(store, 1007)
  let assert Ok(#(store, folio.Delivered("stamp", folio.Accepted("1007")))) =
    folio.deliver(store, ticket)
  let assert Ok(Some(audit)) =
    folio.audit_delivery(store, folio.work_id(ticket))
  let assert 1007 = audit.time
  Nil
}

pub fn early_delivery_is_too_early_test() -> Nil {
  let #(program, ep) = stamped_program()
  let assert Ok(#(store, _)) =
    folio.submit(folio.memory(program), "first", ep, 5)
  let assert Ok(later) = folio.set_time(store, 5)
  let assert Ok([ticket]) = folio.ready(later, 10)
  // The same ticket, delivered from the store whose clock is still 0.
  let assert Error(error.TooEarly) = folio.deliver(store, ticket)
  let assert Ok(at_four) = folio.set_time(store, 4)
  let assert Error(error.TooEarly) = folio.deliver(at_four, ticket)
  let assert Ok(#(_, folio.Delivered(_, folio.Accepted("5")))) =
    folio.deliver(later, ticket)
  Nil
}
