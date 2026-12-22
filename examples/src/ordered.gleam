//// Two things about what follows a turn: messages that keep their order, and a
//// chain of many turns that waits a moment at each. STORAGE.md quotes it.

import folio/codec
import folio/context.{type Definition}
import folio/port.{type Memory}
import folio/runtime
import folio/schedule
import folio/simulation
import folio/workflow.{type Address, Accept}
import gleam/int
import gleam/io
import gleam/list
import gleam/time/duration
import gleam/time/timestamp

/// The pages that are done, and the lines of each statement as the printer got
/// them, newest first.
pub type World {
  World(pages: Int, printed: List(#(String, String)))
}

type Office {
  Office(
    definition: Definition(Memory(World)),
    close: Address(String, Nil, Nil),
    renumber: Address(Int, Nil, Nil),
  )
}

const pages = 250

fn plain(ctx, name, command, key) {
  workflow.apart(
    ctx,
    name,
    identity: codec.text,
    command:,
    key:,
    answer: codec.unit,
    refusal: codec.unit,
  )
}

fn office() -> Office {
  let ctx = context.new("office") |> context.revision(1)
  let #(ctx, close) = plain(ctx, "close", codec.text, fn(id) { id })
  let line = codec.pair(codec.text, codec.text)
  let #(ctx, print) = plain(ctx, "print", line, fn(line) { line.0 })
  let #(ctx, renumber) =
    plain(ctx, "renumber", codec.integer, fn(_) { "the archive" })
  let #(ctx, next) =
    workflow.deadline(ctx, "next_page", of: renumber, to: renumber)
  let closing =
    workflow.define(
      close,
      port.none(),
      decide: fn(_, _, _, _) { Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react: fn(step, _) {
        let id = step.command
        [
          workflow.in_order([
            workflow.send(print, #(id, "opened")),
            workflow.send(print, #(id, "balance")),
            workflow.send(print, #(id, "closed")),
          ]),
        ]
      },
    )
  let printing =
    workflow.define(
      print,
      port.memory(load: fn(_, _) { #(Nil, Nil) }, save: fn(world: World, step) {
        World(..world, printed: [step.change, ..world.printed])
      }),
      decide: fn(_, _, line, _) { Accept(Nil, line) },
      evolve: fn(_, _) { Nil },
      react: fn(_, _) { [] },
    )
  let renumbering =
    workflow.define(
      renumber,
      port.memory(
        load: fn(world: World, _) { #(world.pages, Nil) },
        save: fn(world, step) { World(..world, pages: step.after) },
      ),
      decide: fn(_, _, page, _) { Accept(Nil, page) },
      evolve: fn(_, page) { page },
      react: fn(step, now) {
        case step.command < pages {
          True -> [
            workflow.arm(
              next,
              step.command + 1,
              due: timestamp.add(now, duration.milliseconds(1)),
            ),
          ]
          False -> []
        }
      },
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(closing)
    |> context.workflow(printing)
    |> context.workflow(renumbering)
    |> context.build
  Office(definition:, close:, renumber:)
}

/// Whether each statement was printed from its first line on.
fn in_order(world: World) -> Result(Nil, String) {
  use id <- list.try_each(["may", "june"])
  let lines =
    list.filter_map(list.reverse(world.printed), fn(line) {
      case line.0 == id {
        True -> Ok(line.1)
        False -> Error(Nil)
      }
    })
  case lines == list.take(["opened", "balance", "closed"], list.length(lines)) {
    True -> Ok(Nil)
    False -> Error("the statement of " <> id <> " was out of order")
  }
}

pub fn main() -> Nil {
  let office = office()
  let assert Ok(sim) =
    simulation.new(
      world: World(0, []),
      contexts: [
        simulation.context(
          runtime.memory(office.definition, World(0, [])),
          fn(_, s) { runtime.data(s) },
        ),
      ],
      links: [],
      calls: [
        simulation.call("may", office.close, "may"),
        simulation.call("june", office.close, "june"),
        simulation.call("archive", office.renumber, 1),
      ],
      always: in_order,
      idle: fn(_) { Ok(Nil) },
      settled: fn(_) { Ok(Nil) },
    )
  int.range(from: 0, to: 100, with: Nil, run: fn(_, seed) {
    case simulation.explore(sim, seed, 30) {
      Ok(_) -> Nil
      Error(failure) -> panic as schedule.show(failure)
    }
  })
  let assert Ok(run) =
    simulation.run(sim, [
      schedule.Submit("may"),
      schedule.Submit("archive"),
      schedule.Settle,
    ])
  let assert World(pages: done, printed: [_, _, _]) = run.world
  let assert True = done == pages
  io.println(
    "Statements were printed in order across 100 schedules, and a chain of "
    <> int.to_string(pages)
    <> " turns that waited at each came to its end",
  )
}
