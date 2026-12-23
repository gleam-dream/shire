//// Messages that keep their order, sent and delivered by programs that are
//// killed: at a point on the way, and again and again. `scripts/check` runs it.

import chains_check.{type World, all_notes, disordered, go, noted, opened}
import folio/error.{TooEarly}
import folio/internal/engine
import folio/runtime
import gate.{begin, kill, killed, running}
import gleam/bool
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{Some}
import gleam/time/duration
import installed
import owing_check.{until}
import pog

@external(erlang, "folio_test_ffi", "env")
fn env(name: String) -> String

@external(erlang, "folio_test_ffi", "alone")
fn alone(scenario: fn() -> Nil) -> Nil

@external(erlang, "folio_test_ffi", "scenario")
fn scenario() -> String

pub fn main() -> Nil {
  let admin = installed.connect("postgres", pog.pool_size(_, 2))
  let only = scenario()
  use #(name, run) <- list.each([
    #("receiver", receiver),
    #("between", between),
    #("storm", storm),
  ])
  use <- alone
  case only == "" || only == name {
    True -> {
      let database = "crash_" <> name
      installed.execute(admin, "CREATE DATABASE " <> database)
      run(chains_check.world(database), database)
    }
    False -> Nil
  }
}

fn receiver(w: World, database: String) -> Nil {
  point(w, database, "out", ["a 1"], 3)
  io.println(
    "postgres: killed after the other context took the first and before its receipt, and all came in order",
  )
}

fn between(w: World, database: String) -> Nil {
  point(w, database, "step", ["a 1"], 2)
  io.println(
    "postgres: killed in the turn of the second, and all came in order",
  )
}

/// A program is ended while it writes the receipt in this queue. By then these
/// steps are noted, and so many items wait.
fn point(
  w: World,
  database: String,
  queue: String,
  steps: List(String),
  waiting: Int,
) -> Nil {
  go(w, "a", "across")
  killed(
    w.pool,
    "chains_crash",
    database,
    [#("near.folio_journal", queue)],
    fn() {
      // As long as the turn before is open, no other process takes what follows.
      let assert True = noted(w) == steps
      let assert Ok(all) = engine.upcoming(w.here, 10)
      let assert True = list.length(all) == waiting
      let later =
        list.filter(all, fn(ticket) {
          let assert Some(line) = engine.work(ticket).line
          line.place > 3 - waiting
        })
      let assert True = list.length(later) == waiting - 1
      list.each(later, fn(ticket) {
        let assert Error(TooEarly) = runtime.deliver(w.here, ticket)
      })
    },
  )
  let assert True = noted(w) == steps
  use <- chains_check.working(w.here, 5)
  until("the steps", 1000, fn() { noted(w) == ["a 1", "a 2", "a 3"] })
}

/// Two programs work at the queue. One is ended whenever some more steps are
/// done, and another begins.
fn storm(w: World, database: String) -> Nil {
  let turns = 200
  list.each(chains_check.numbers(turns), fn(id) { go(w, id, "across") })
  let done = fn() {
    installed.number(w.pool, "SELECT count(*) FROM " <> all_notes)
  }
  let start = fn() { begin("chains_crash", database) }
  let kills = killing(start, done, [start(), start()], 40, 0, rounds)
  use <- chains_check.working(w.here, 5)
  until("an empty queue", 3000, fn() {
    installed.number(w.pool, "SELECT count(*) FROM near.folio_pending") == 0
  })
  let assert True = done() == 3 * turns
  let assert 0 = installed.number(w.pool, disordered)
  let assert True = kills > 5
  io.println(
    "postgres: two programs were killed "
    <> int.to_string(kills)
    <> " times, and the steps of "
    <> int.to_string(turns)
    <> " turns came once and in order",
  )
}

/// So many looks, 20 ms and more apart, without 40 steps are a fault.
const rounds = 15_000

fn killing(
  start,
  done: fn() -> Int,
  children,
  next: Int,
  kills: Int,
  left: Int,
) -> Int {
  case children {
    [oldest, ..others] if next <= 560 -> {
      case done() >= next {
        True -> {
          kill(oldest)
          let children = list.append(others, [start()])
          killing(start, done, children, next + 40, kills + 1, rounds)
        }
        False -> {
          let assert True = left > 0 as "waited for more steps"
          process.sleep(20)
          // On a busy machine one can end before it has opened its store.
          let children = {
            use child <- list.map(children)
            use <- bool.guard(running(child), child)
            start()
          }
          killing(start, done, children, next, kills, left - 1)
        }
      }
    }
    _ -> {
      list.filter(children, running) |> list.each(kill)
      kills
    }
  }
}

/// The program that is killed.
pub fn child() -> Nil {
  let pool =
    installed.connect(env("FOLIO_DATABASE"), fn(config) {
      config
      |> pog.pool_size(4)
      |> pog.connection_parameter("application_name", "child")
    })
  let w = opened(pool)
  let assert Ok(_) = runtime.start(w.here, duration.milliseconds(5))
  process.sleep_forever()
}
