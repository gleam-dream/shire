//// Everyone may join. Nobody may leave the last shift uncovered. The
//// two people have disjoint rows, so checking row versions alone fails: a
//// departure counts who is on duty, inside its own turn.

import folio/codec
import folio/context
import folio/port.{
  type Db, type Failure, type Memory, type Port, type Postgres, type Reading,
}
import folio/runtime
import folio/simulation as sim
import folio/workflow.{type Address, Accept, Refuse}
import gleam/dict.{type Dict}
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import roster/sql

/// A person, and whether they go on duty or off.
pub type Change =
  #(String, Bool)

/// The state is whether the person is on duty; the fact is how many are.
/// Only a departure reads it.
pub type ChangePort(mode) =
  Port(mode, Change, Bool, Int, Bool)

pub type Roster(mode) {
  Roster(
    program: context.Definition(mode),
    change: Address(Change, Nil, String),
  )
}

pub fn new(port: ChangePort(mode)) -> Result(Roster(mode), context.Problem) {
  let ctx = context.new("roster") |> context.revision(1)
  let #(ctx, change) =
    workflow.apart(
      ctx,
      "change",
      identity: codec.text,
      key: fn(c: Change) { c.0 },
      command: codec.pair(codec.text, codec.boolean),
      answer: codec.unit,
      refusal: codec.text,
    )
  let changing =
    workflow.define(
      change,
      port,
      decide: fn(on, people, c: Change, _) {
        case c.1, on {
          True, _ -> Accept(Nil, True)
          False, False -> Refuse("already away")
          False, True if people <= 1 -> Refuse("last person")
          False, True -> Accept(Nil, False)
        }
      },
      evolve: fn(_, on) { on },
      react: fn(_, _) { [] },
    )
  use program <- result.map(ctx |> context.workflow(changing) |> context.build)
  Roster(program, change)
}

fn on_duty(members: Dict(String, Bool)) -> Int {
  dict.values(members) |> list.count(fn(on) { on })
}

pub fn memory() -> ChangePort(Memory(Dict(String, Bool))) {
  port.memory(
    load: fn(members, c: Change) {
      let people = case c.1 {
        False -> on_duty(members)
        True -> 0
      }
      #(dict.get(members, c.0) |> result.unwrap(False), people)
    },
    save: fn(members, s) { dict.insert(members, s.command.0, s.after) },
  )
}

pub fn postgres() -> ChangePort(Postgres) {
  counting(people)
}

/// How many are on duty.
pub fn people(db: Db(access)) -> Result(Int, Failure) {
  use row <- result.map(port.one(db, sql.on_duty))
  row.people
}

/// The port with another way to count who is on duty.
pub fn counting(
  people: fn(Db(Reading)) -> Result(Int, Failure),
) -> ChangePort(Postgres) {
  port.postgres(
    load: fn(db, c: Change) {
      use row <- result.try(port.optional(db, sql.member(_, c.0)))
      let on = case row {
        Some(row) -> row.on_duty
        None -> False
      }
      use people <- result.map(case c.1 {
        False -> people(db)
        True -> Ok(0)
      })
      #(on, people)
    },
    save: fn(db, s) {
      port.wrote(db, sql.put_member(_, s.command.0, s.after), rows: 1)
    },
  )
}

pub fn prepare(
  s: runtime.Store(mode),
  app: Roster(mode),
) -> runtime.Store(mode) {
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "first", app.change, #("a", True))
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "second", app.change, #("b", True))
  s
}

pub fn sweep() -> Nil {
  qualify(1000)
}

pub fn qualify(count: Int) -> Nil {
  let assert Ok(app) = new(memory())
  let requests = [
    sim.request("away-a", app.change, #("a", False)),
    sim.request("away-b", app.change, #("b", False)),
    sim.request("away-b", app.change, #("b", False)),
    sim.request("return", app.change, #("b", True)),
    sim.request("late", app.change, #("c", True)),
    sim.request("stay", app.change, #("c", False)),
  ]
  let fresh = fn() {
    runtime.memory(app.program, dict.new()) |> runtime.checked |> prepare(app)
  }
  let start = fresh()
  list.each(list.index_map(list.repeat(Nil, count), fn(_, i) { i }), fn(seed) {
    let assert Ok(run) = sim.explore(start, requests, seed, 100)
    let assert Ok(replay) = sim.run(fresh(), run.schedule)
    let members = runtime.data(run.store)
    let assert True = on_duty(members) >= 1 as int.to_string(seed)
    let assert True = run.trace == replay.trace as int.to_string(seed)
    let assert True = runtime.data(replay.store) == members
    let assert Ok(record) = runtime.audit(run.store, "away-b")
    let assert True = record != None
    Nil
  })
  io.println(
    int.to_string(count)
    <> " roster schedules preserved coverage and replayed on fresh stores",
  )
}
