import folio/codec
import folio/context
import folio/port
import folio/runtime
import folio/simulation as sim
import folio/workflow
import gleam/list

pub fn seed_replay_test() -> Nil {
  let ctx = context.new("clock")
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
        port.memory(load: fn(n, _) { #(n, Nil) }, save: fn(_, s) { s.after }),
        decide: fn(n, _, _, _) { workflow.Accept(n + 1, Nil) },
        evolve: fn(n, _) { n + 1 },
        react: fn(s, now) {
          case s.command > 0 {
            True -> [
              workflow.arm(tick, s.command - 1, slot: "tick", due: now + 2),
            ]
            False -> []
          }
        },
      ),
    )
    |> context.build
  let request = sim.request("clock", tick, 4)
  let start = runtime.memory(program, 0)
  let script = [
    sim.Speculate(request),
    sim.DropReply(request),
    sim.Submit(request),
    sim.Advance(2),
    sim.Deliver(0),
  ]
  let assert Ok(first) = sim.run(start, script)
  assert runtime.data(first.store) == 2
  let assert Ok(second) = sim.run(start, first.schedule)
  let assert True = first.trace == second.trace
  list.each(list.index_map(list.repeat(Nil, 100), fn(_, i) { i }), fn(seed) {
    let assert Ok(trial) = sim.explore(start, [request, request], seed, 64)
    let assert Ok(replayed) =
      sim.run(runtime.memory(program, 0), trial.schedule)
    let assert True = replayed.trace == trial.trace
    assert runtime.data(replayed.store) == 5
  })
}
