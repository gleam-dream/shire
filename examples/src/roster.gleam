//// Everyone may join. Nobody may leave the last shift uncovered. The
//// two people have disjoint rows, so checking row versions alone fails.

import folio/codec
import folio/context
import folio/data
import folio/runtime
import folio/simulation as sim
import folio/storage
import folio/workflow
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None}

pub type Roster(mode) {
  Roster(
    program: context.Definition(mode),
    members: storage.Table(storage.Whole(storage.Keyed), String, Int),
    change: workflow.Address(#(String, Int), Nil, String),
  )
}

pub fn roster(name: String) -> Roster(mode) {
  let ctx = context.new(name)
  let #(ctx, members) = storage.table(ctx, "roster", codec.text, codec.integer)
  let #(ctx, ep) =
    workflow.apart(
      ctx,
      "change",
      identity: codec.text,
      key: fn(c: #(String, Int)) { c.0 },
      command: codec.pair(codec.text, codec.integer),
      answer: codec.unit,
      refusal: codec.text,
    )
  let changing =
    workflow.define(
      ep,
      storage.rows(
        load: fn(c: #(String, Int)) {
          use cell <- data.read(data.get(members, c.0))
          case c.1 {
            0 -> {
              use all <- data.read(data.all(members))
              data.yield(#(cell, int.sum(list.map(all, fn(row) { row.1 }))))
            }
            _ -> data.yield(#(cell, 0))
          }
        },
        project: fn(pair) { #(option.unwrap(data.value(pair.0), 0), pair.1) },
        save: fn(pair, status, _) { [data.put(pair.0, status)] },
      ),
      decide: decide,
      evolve: fn(_, status) { status },
      react: fn(_, _, _) { [] },
    )
  let assert Ok(program) = ctx |> context.workflow(changing) |> context.build
  Roster(program, members, ep)
}

fn decide(
  on: Int,
  total: Int,
  cmd: #(String, Int),
  _: Int,
) -> workflow.Decision(Nil, Int, String) {
  case cmd.1 {
    1 -> workflow.Accept(Nil, 1)
    0 if on == 0 -> workflow.Refuse("already away")
    0 if total <= 1 -> workflow.Refuse("last person")
    0 -> workflow.Accept(Nil, 0)
    _ -> workflow.Refuse("unknown status")
  }
}

pub fn prepare(
  s: runtime.Store(mode),
  app: Roster(mode),
) -> runtime.Store(mode) {
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "first", app.change, #("a", 1))
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "second", app.change, #("b", 1))
  s
}

pub fn sweep() -> Nil {
  qualify(1000)
}

pub fn qualify(count: Int) -> Nil {
  let app = roster("night")
  let requests = [
    sim.request("away-a", app.change, #("a", 0)),
    sim.request("away-b", app.change, #("b", 0)),
    sim.request("away-b", app.change, #("b", 0)),
    sim.request("return", app.change, #("b", 1)),
    sim.request("late", app.change, #("c", 1)),
    sim.request("stay", app.change, #("c", 0)),
  ]
  let start = prepare(runtime.memory(app.program, Nil), app)
  list.each(list.index_map(list.repeat(Nil, count), fn(_, i) { i }), fn(seed) {
    let assert Ok(run) = sim.explore(start, requests, seed, 100)
    let assert Ok(replay) =
      sim.run(prepare(runtime.memory(app.program, Nil), app), run.schedule)
    let assert Ok(rows) = runtime.inspect(run.store, data.all(app.members))
    let assert True = int.sum(list.map(rows, fn(row) { row.1 })) >= 1
      as int.to_string(seed)
    let assert True = run.trace == replay.trace as int.to_string(seed)
    let assert True =
      runtime.inspect(replay.store, data.all(app.members)) == Ok(rows)
    let assert Ok(record) = runtime.audit(run.store, "away-b")
    let assert True = record != None
    Nil
  })
  io.println(
    int.to_string(count)
    <> " roster schedules preserved coverage and replayed on fresh stores",
  )
}
