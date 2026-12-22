//// What an order costs a worker: three messages of a turn with and without one,
//// and a poll beside many that wait for another. `scripts/qualify` runs it, and
//// it holds nothing to a number: the machine decides those.

import chains_check.{type World, go, working}
import event_cost.{pct}
import folio/runtime
import gleam/int
import gleam/io
import gleam/list
import installed
import owing_check.{until}
import pog

@external(erlang, "folio_test_ffi", "micros")
fn micros() -> Int

pub fn main() -> Nil {
  let admin = installed.connect("postgres", pog.pool_size(_, 2))
  installed.execute(admin, "CREATE DATABASE order_cost")
  let w = chains_check.world("order_cost")
  list.each(["loose", "line", "loose", "line"], drained(w, _))
  list.each([0, 10_000, 100_000], beside(w, _))
}

/// The three messages of 500 turns, by one worker.
fn drained(w: World, how: String) -> Nil {
  let start = int.to_string(micros())
  list.each(chains_check.numbers(500), fn(i) {
    go(w, how <> start <> "-" <> i, how)
  })
  let from = micros()
  use <- working(w.here, 5)
  until("an empty queue", 3000, fn() {
    installed.number(w.pool, "SELECT count(*) FROM near.folio_pending") == 0
  })
  io.println(
    "cost: "
    <> how
    <> ", 1500 messages of 500 turns: "
    <> int.to_string(1_500_000_000 / { micros() - from })
    <> " a second",
  )
}

fn beside(w: World, rows: Int) -> Nil {
  installed.execute(w.pool, "DELETE FROM near.folio_pending")
  installed.execute(
    w.pool,
    "INSERT INTO near.folio_pending (id, due, machine, command, paused, line, place)
       SELECT 'work:' || i || '.' || place, i, 'step', '', place = 0, 'work:' || i || '.0', place
       FROM generate_series(1, "
      <> int.to_string(rows)
      <> ") i, generate_series(0, 1) place",
  )
  installed.execute(w.pool, "VACUUM ANALYZE near.folio_pending")
  let times = {
    use _ <- list.map(list.repeat(Nil, 40))
    let from = micros()
    let assert Ok([]) = runtime.ready(w.here, 16)
    micros() - from
  }
  io.println(
    "cost: a poll beside "
    <> int.to_string(rows)
    <> " messages that wait for a paused one: median "
    <> pct(times, 50)
    <> " us",
  )
}
