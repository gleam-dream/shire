//// Context invariants on PostgreSQL, run by `postgres_check`: the same
//// scenario as memory with matching audits and replays, duplicates, a race
//// of turns that pass alone but breach together, and the cost of a check.

import folio/error
import folio/port
import folio/runtime
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import mapped/crew.{type Crew}
import mapped/installed
import pog
import timing

@external(erlang, "folio_test_ffi", "micros")
fn micros() -> Int

fn scenario(s: runtime.Store(m), app: Crew(mode)) -> runtime.Store(m) {
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "open-a", app.open, #("a", 1))
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "open-b", app.open, #("b", 1))
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "ann", app.join, #("a", "ann"))
  let assert Ok(#(s, runtime.InvariantViolation("within_capacity"))) =
    runtime.submit(s, "bob", app.join, #("a", "bob"))
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "move", app.move, #("ann", #("a", "b")))
  let assert Ok(#(s, runtime.InvariantViolation("within_capacity"))) =
    runtime.submit(s, "cid", app.join, #("b", "cid"))
  let assert Ok(#(s, runtime.Refused("not on shift"))) =
    runtime.submit(s, "nobody", app.leave, #("a", "nobody"))
  let assert Ok(#(s, runtime.InvariantViolation("within_capacity"))) =
    runtime.submit(s, "shrink", app.open, #("b", 0))
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "note", app.note, #("k", "v"))
  let assert Ok(1) = runtime.inspect(s, app.staff("b"))
  let assert Ok(0) = runtime.inspect(s, app.staff("a"))
  s
}

fn upto(n: Int) -> List(Int) {
  int.range(from: n, to: 0, with: [], run: fn(acc, i) { [i, ..acc] })
}

const audited = ["ann", "bob", "move", "cid", "nobody", "shrink", "note"]

fn redeliver(work: fn() -> Result(a, error.Fault)) -> Result(a, error.Fault) {
  case work() {
    Error(error.Busy) -> {
      process.sleep(1 + int.random(5))
      redeliver(work)
    }
    other -> other
  }
}

/// Every pair waits for one signal, then joins two people to the same
/// shift of capacity one. Each join alone passes; together they breach.
fn race(
  store: runtime.Store(port.Postgres),
  app: Crew(mode),
  tag: String,
  shifts: Int,
) -> #(Int, Int, Int) {
  let names = list.map(upto(shifts), fn(i) { tag <> int.to_string(i) })
  list.each(names, fn(shift) {
    let assert Ok(#(_, runtime.Accepted(Nil))) =
      runtime.submit(store, "open-" <> shift, app.open, #(shift, 1))
  })
  let replies =
    list.flat_map(names, fn(shift) {
      list.map(["ann", "bob"], fn(person) {
        let reply = process.new_subject()
        let ready = process.new_subject()
        process.spawn(fn() {
          let start = process.new_subject()
          process.send(ready, start)
          let assert Ok(Nil) = process.receive(start, 60_000)
          let id = shift <> "-" <> person
          process.send(
            reply,
            redeliver(fn() {
              runtime.submit(store, id, app.join, #(shift, person))
            }),
          )
        })
        let assert Ok(start) = process.receive(ready, 60_000)
        #(start, reply)
      })
    })
  list.each(replies, fn(pair) { process.send(pair.0, Nil) })
  let outcomes =
    list.map(replies, fn(pair) {
      let assert Ok(Ok(#(_, outcome))) = process.receive(pair.1, 120_000)
      outcome
    })
  let accepted = list.count(outcomes, fn(o) { o == runtime.Accepted(Nil) })
  let breached =
    list.count(outcomes, fn(o) {
      o == runtime.InvariantViolation("within_capacity")
    })
  let overfilled =
    list.count(names, fn(shift) {
      let assert Ok(n) = runtime.inspect(store, app.staff(shift))
      n > 1
    })
  #(accepted, breached, overfilled)
}

fn per_turn(
  store: runtime.Store(port.Postgres),
  label: String,
  turns: Int,
  submit: fn(runtime.Store(port.Postgres), String) -> Nil,
) -> Int {
  let start = micros()
  list.each(upto(turns), fn(i) { submit(store, label <> int.to_string(i)) })
  { micros() - start } / turns
}

fn cost(
  guarded: runtime.Store(port.Postgres),
  g: Crew(mode),
  plain: runtime.Store(port.Postgres),
  c: Crew(mode),
) {
  let turns = 300
  let joins = fn(app: Crew(mode)) {
    fn(store, id) {
      let assert Ok(#(_, runtime.Accepted(Nil))) =
        runtime.submit(store, id, app.join, #("wide", id))
      Nil
    }
  }
  let notes = fn(app: Crew(mode)) {
    fn(store, id) {
      let assert Ok(#(_, runtime.Accepted(Nil))) =
        runtime.submit(store, id, app.note, #(id, "v"))
      Nil
    }
  }
  list.each([#(guarded, g), #(plain, c)], fn(pair) {
    let assert Ok(#(_, runtime.Accepted(Nil))) =
      runtime.submit(pair.0, "open-wide", { pair.1 }.open, #("wide", 1_000_000))
  })
  // Warm both paths before timing.
  let _ = per_turn(guarded, "warm-join-", 50, joins(g))
  let _ = per_turn(plain, "warm-join-", 50, joins(c))
  let _ = per_turn(guarded, "warm-note-", 50, notes(g))
  let _ = per_turn(plain, "warm-note-", 50, notes(c))
  let guarded_join = per_turn(guarded, "join-", turns, joins(g))
  let plain_join = per_turn(plain, "join-", turns, joins(c))
  let guarded_note = per_turn(guarded, "note-", turns, notes(g))
  let plain_note = per_turn(plain, "note-", turns, notes(c))
  io.println(
    "postgres: cost per turn (us, "
    <> int.to_string(turns)
    <> " serial turns): guarded join "
    <> int.to_string(guarded_join)
    <> " vs same join without invariant "
    <> int.to_string(plain_join)
    <> "; unguarded note "
    <> int.to_string(guarded_note)
    <> " vs without invariant "
    <> int.to_string(plain_note),
  )
}

pub fn run(pool: process.Name(pog.Message)) -> Nil {
  let assert Ok(app) = crew.new("crew", True)
  let assert Ok(control) = crew.new("crew_control", False)
  let assert Ok(store) = installed.store(app.definition, pool)
  let assert Ok(plain) = installed.store(control.definition, pool)
  let pg = scenario(store, app)
  let assert Ok(twin) = crew.new("crew", True)
  let mem = scenario(runtime.memory(twin.definition, Nil), twin)
  list.each(audited, fn(id) {
    // PostgreSQL stamps its own time; everything else matches memory.
    let assert True =
      timing.untimed(runtime.audit(pg, id))
      == timing.untimed(runtime.audit(mem, id))
      as id
    let assert Ok(runtime.Reproduced) = runtime.replay(pg, id)
  })
  // A duplicate returns the recorded breach after the facts changed.
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(store, "leave-ann", app.leave, #("b", "ann"))
  let assert Ok(#(_, runtime.InvariantViolation("within_capacity"))) =
    runtime.submit(store, "cid", app.join, #("b", "cid"))
  let assert Ok(runtime.Reproduced) = runtime.replay(store, "cid")
  io.println(
    "postgres: invariant pass and breach audits matched memory and replayed; a duplicate returned the recorded breach",
  )
  let shifts = 30
  let #(accepted, breached, overfilled) = race(store, app, "race", shifts)
  io.println(
    "postgres: "
    <> int.to_string(shifts)
    <> " shifts of capacity 1, two concurrent forgetful joins each -> accepted="
    <> int.to_string(accepted)
    <> " invariant_violation="
    <> int.to_string(breached)
    <> " overfilled_shifts="
    <> int.to_string(overfilled),
  )
  let assert True = accepted == shifts && breached == shifts && overfilled == 0
    as string.inspect(#(accepted, breached, overfilled))
  let #(accepted, breached, overfilled) = race(plain, control, "race", shifts)
  io.println(
    "postgres: control without the invariant, same race -> accepted="
    <> int.to_string(accepted)
    <> " invariant_violation="
    <> int.to_string(breached)
    <> " overfilled_shifts="
    <> int.to_string(overfilled),
  )
  // The racing pairs really overlapped: without the rule some shifts overfill.
  let assert True = breached == 0 && overfilled > 0
    as string.inspect(#(accepted, breached, overfilled))
  cost(store, app, plain, control)
}
