//// Everyone may join. Nobody may leave the last shift uncovered. The
//// two people have disjoint rows, so checking row versions alone fails: a
//// departure counts who is on duty, inside its own turn.

import folio/codec
import folio/context
import folio/port.{
  type Db, type Failure, type Memory, type Port, type Postgres, type Reading,
}
import folio/runtime
import folio/schedule.{Submit}
import folio/simulation.{type Simulation}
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
  memory_counting(on_duty)
}

/// The port with another way to count who is on duty.
fn memory_counting(
  people: fn(Dict(String, Bool)) -> Int,
) -> ChangePort(Memory(Dict(String, Bool))) {
  port.memory(
    load: fn(members, c: Change) {
      let people = case c.1 {
        False -> people(members)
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

/// Two people on duty, and calls that send them home and back.
fn simulated(
  port: ChangePort(Memory(Dict(String, Bool))),
) -> Simulation(Dict(String, Bool)) {
  let assert Ok(app) = new(port)
  let start =
    runtime.memory(app.program, dict.new()) |> runtime.checked |> prepare(app)
  let call = fn(id, change) { simulation.call(id, app.change, change) }
  let assert Ok(sim) =
    simulation.new(
      world: dict.new(),
      contexts: [simulation.context(start, fn(_, s) { runtime.data(s) })],
      links: [],
      calls: [
        call("away-a", #("a", False)),
        call("away-b", #("b", False)),
        call("return", #("b", True)),
        call("late", #("c", True)),
        call("stay", #("c", False)),
      ],
      always: fn(members) {
        case on_duty(members) {
          0 -> Error("nobody is on duty")
          _ -> Ok(Nil)
        }
      },
      idle: fn(_) { Ok(Nil) },
      settled: fn(_) { Ok(Nil) },
    )
  sim
}

pub fn qualify(count: Int) -> Nil {
  let #(sim, fresh) = #(simulated(memory()), simulated(memory()))
  let seeds = list.index_map(list.repeat(Nil, count), fn(_, i) { i })
  list.each(seeds, fn(seed) {
    case simulation.explore(sim, seed, 100) {
      Error(failure) -> panic as schedule.show(failure)
      Ok(run) -> {
        let assert True = simulation.run(fresh, run.schedule) == Ok(run)
        let assert True = list.contains(run.schedule, Submit("away-b"))
      }
    }
  })
  // The control: a departure that does not count who is left.
  let careless = simulated(memory_counting(fn(_) { 2 }))
  let assert Ok(schedule.Failure(schedule.Broken("nobody is on duty"), ..)) =
    list.find_map(list.take(seeds, 100), fn(seed) {
      case simulation.explore(careless, seed, 100) {
        Error(failure) -> Ok(failure)
        Ok(_) -> Error(Nil)
      }
    })
  io.println(
    int.to_string(count)
    <> " roster schedules preserved coverage and replayed on fresh stores; a departure that did not count left nobody on duty",
  )
}
