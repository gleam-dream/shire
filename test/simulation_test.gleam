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
  let #(ctx, count) = storage.table(ctx, "counts", codec.text, codec.integer)
  let #(ctx, tick) =
    workflow.apart(
      ctx,
      "tick",
      identity: codec.text,
      key: fn(_) { "clock" },
      command: codec.integer,
      answer: codec.integer,
      refusal: codec.unit,
    )
  let assert Ok(program) =
    ctx
    |> context.workflow(
      workflow.define(
        tick,
        storage.value(count, fn(_) { "a" }, 0),
        decide: fn(n, _, remaining, _) { workflow.Accept(n + 1, remaining) },
        evolve: fn(n, _) { n + 1 },
        react: fn(_, left, now) {
          case left > 0 {
            True -> [workflow.arm(tick, left - 1, slot: "tick", due: now + 2)]
            False -> []
          }
        },
      ),
    )
    |> context.build
  let request = sim.request("clock", tick, 4)
  let start = runtime.memory(program, Nil)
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
    let assert Ok(replayed) =
      sim.run(runtime.memory(program, Nil), trial.schedule)
    let assert True = replayed.trace == trial.trace
    let assert Ok([#("a", 5)]) =
      runtime.inspect(replayed.store, data.all(count))
    Nil
  })
}
