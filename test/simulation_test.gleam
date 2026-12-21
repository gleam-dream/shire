import folio
import folio/codec
import folio/data
import folio/simulation as sim
import gleam/list
import gleam/option

pub fn seed_replay_test() -> Nil {
  let ctx = folio.rootless("clock")
  let count = data.table(folio.space(ctx), "counts", codec.text, codec.integer)
  let tick =
    folio.apart(
      ctx,
      "tick",
      codec.text,
      fn(_) { "clock" },
      codec.integer,
      codec.integer,
      codec.unit,
    )
  let m =
    folio.machine(
      tick,
      fn(_) { data.get(count, "a") },
      fn(cell) { #(option.unwrap(data.value(cell), 0), Nil) },
      folio.rule(
        fn(n, _, remaining, _) { folio.Accept(n + 1, remaining) },
        fn(n, _) { n + 1 },
        fn(_, left, now) {
          case left > 0 {
            True -> [folio.arm("tick", now + 2, tick, left - 1)]
            False -> []
          }
        },
      ),
      fn(cell, n, _) { [data.put(cell, n)] },
    )
  let assert Ok(program) = folio.build(ctx, [data.define(count)], [m])
  let request = sim.request("clock", tick, 4)
  let start = folio.memory(program)
  let script = [
    sim.Speculate(request),
    sim.DropReply(request),
    sim.Submit(request),
    sim.Advance(2),
    sim.Deliver(0),
  ]
  let assert Ok(first) = sim.run(start, script)
  let assert Ok([#("a", 2)]) = folio.inspect(first.store, data.all(count))
  let assert Ok(second) = sim.run(start, first.schedule)
  let assert True = first.trace == second.trace
  list.each(list.index_map(list.repeat(Nil, 100), fn(_, i) { i }), fn(seed) {
    let assert Ok(trial) = sim.explore(start, [request, request], seed, 64)
    let assert Ok(replayed) = sim.run(folio.memory(program), trial.schedule)
    let assert True = replayed.trace == trial.trace
    let assert Ok([#("a", 5)]) = folio.inspect(replayed.store, data.all(count))
    Nil
  })
}
