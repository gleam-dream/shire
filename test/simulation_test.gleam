import folio/codec
import folio/context
import folio/data
import folio/runtime
import folio/simulation as sim
import folio/storage
import folio/workflow
import gleam/list

pub fn seed_replay_test() -> Nil {
  let ctx = context.new("clock")
  let count = storage.table(ctx, "counts", codec.text, codec.integer)
  let tick =
    workflow.apart(
      ctx,
      "tick",
      codec.text,
      fn(_) { "clock" },
      codec.integer,
      codec.integer,
      codec.unit,
    )
  let assert Ok(program) =
    ctx
    |> context.storage([storage.define(count)])
    |> context.workflow(
      workflow.define(
        tick,
        storage.value(count, fn(_) { "a" }, 0),
        decide: fn(n, _, remaining, _) { workflow.Accept(n + 1, remaining) },
        evolve: fn(n, _) { n + 1 },
        react: fn(_, left, now) {
          case left > 0 {
            True -> [workflow.arm("tick", now + 2, tick, left - 1)]
            False -> []
          }
        },
      ),
    )
    |> context.build
  let request = sim.request("clock", tick, 4)
  let start = runtime.memory(program)
  let script = [
    sim.Speculate(request),
    sim.DropReply(request),
    sim.Submit(request),
    sim.Advance(2),
    sim.Deliver(0),
  ]
  let assert Ok(first) = sim.run(start, script)
  let assert Ok([#("a", 2)]) = runtime.inspect(first.store, data.all(count))
  let assert Ok(second) = sim.run(start, first.schedule)
  let assert True = first.trace == second.trace
  list.each(list.index_map(list.repeat(Nil, 100), fn(_, i) { i }), fn(seed) {
    let assert Ok(trial) = sim.explore(start, [request, request], seed, 64)
    let assert Ok(replayed) = sim.run(runtime.memory(program), trial.schedule)
    let assert True = replayed.trace == trial.trace
    let assert Ok([#("a", 5)]) =
      runtime.inspect(replayed.store, data.all(count))
    Nil
  })
}
