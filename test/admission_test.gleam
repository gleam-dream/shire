//// Who gets the places of a context while more wait than it has.
////
//// Nothing here depends on how fast the machine is: each turn ends when the
//// test says so, and the test counts places, not time.

import gleam/erlang/process.{type Subject}
import gleam/list

type Who {
  Caller
  Worker
}

/// An attempt's end, as `folio/internal/sql` gives it to admission.
type Attempt {
  Done(Result(Nil, Fault))
  Contended(Nil)
}

type Fault {
  Busy
}

@external(erlang, "folio_admission", "with_slot")
fn with_slot(
  scope: String,
  who: Who,
  again: Bool,
  until: Int,
  work: fn() -> Attempt,
) -> Attempt

@external(erlang, "folio_ffi", "clock")
fn clock() -> Int

/// `scripts/planted` runs one of these tests by its name.
pub fn main() -> Nil {
  one("admission_test")
}

@external(erlang, "folio_test_ffi", "one")
fn one(module: String) -> Nil

/// How many turns of a context have a place, and how many wait for one.
@external(erlang, "folio_test_ffi", "places")
fn places(scope: String) -> #(Int, Int)

/// A turn that has a place, and how to end it.
type Holder =
  #(String, Subject(Attempt))

type Lane {
  Lane(name: String, held: Subject(Holder), ended: Subject(#(String, Attempt)))
}

fn lane(name: String) -> Lane {
  Lane(name, process.new_subject(), process.new_subject())
}

/// Ask for a place, in a process of its own.
fn ask(lane: Lane, name: String, who: Who, again: Bool) -> Nil {
  process.spawn(fn() {
    let ended =
      with_slot(lane.name, who, again, clock() + 600_000, fn() {
        let verdict = process.new_subject()
        process.send(lane.held, #(name, verdict))
        process.receive_forever(verdict)
      })
    process.send(lane.ended, #(name, ended))
  })
  Nil
}

/// Ask, and go on once admission has this turn.
fn queue(lane: Lane, name: String, who: Who, again: Bool) -> Nil {
  let #(running, waiting) = places(lane.name)
  ask(lane, name, who, again)
  until(fn() {
    let #(now, wait) = places(lane.name)
    now + wait > running + waiting
  })
}

fn until(holds: fn() -> Bool) -> Nil {
  looking(holds, 2000)
}

fn looking(holds: fn() -> Bool, times: Int) -> Nil {
  let assert True = times > 0 as "it did not come to that"
  case holds() {
    True -> Nil
    False -> {
      process.sleep(1)
      looking(holds, times - 1)
    }
  }
}

fn callers(lane: Lane, many: Int) -> List(Holder) {
  list.repeat("caller", many)
  |> list.each(ask(lane, _, Caller, False))
  until(fn() {
    let #(running, waiting) = places(lane.name)
    running + waiting == many
  })
  holders(lane, [])
}

fn holder(lane: Lane) -> Holder {
  let assert Ok(holder) = process.receive(lane.held, 60_000)
  holder
}

/// These turns and every other one that has a place now, the oldest first.
fn holders(lane: Lane, known: List(Holder)) -> List(Holder) {
  case places(lane.name).0 > list.length(known) {
    True -> holders(lane, list.append(known, [holder(lane)]))
    False -> known
  }
}

/// End a turn, and go on once admission knows it.
fn finish(lane: Lane, turn: Holder, verdict: Attempt) -> Nil {
  let #(running, waiting) = places(lane.name)
  process.send(turn.1, verdict)
  let assert Ok(_) = process.receive(lane.ended, 60_000)
  until(fn() {
    let #(now, wait) = places(lane.name)
    now + wait < running + waiting
  })
}

/// End this many turns, the oldest first, and lose each `one_in`th to a
/// conflict. Gives how many then run at once.
fn width(lane: Lane, running: List(Holder), turns: Int, one_in: Int) -> Int {
  let assert [oldest, ..rest] = running
  case turns {
    0 -> list.length(running)
    _ -> {
      finish(lane, oldest, case turns % one_in {
        0 -> Contended(Nil)
        _ -> Done(Ok(Nil))
      })
      width(lane, holders(lane, rest), turns - 1, one_in)
    }
  }
}

pub fn a_quarter_lost_keeps_the_context_wide_test() {
  let lane = lane("a quarter")
  let running = callers(lane, 250)
  let assert True = width(lane, running, 160, 4) >= 8
}

pub fn half_lost_narrows_the_context_test() {
  let lane = lane("half")
  let running = callers(lane, 250)
  let assert 1 = width(lane, running, 200, 2)
}

pub fn a_flood_of_callers_leaves_the_worker_its_places_test() {
  let lane = lane("worker")
  let running = callers(lane, 256)
  // The queue is full, and one more caller is told at once.
  ask(lane, "too many", Caller, False)
  let assert Ok(#("too many", Done(Error(Busy)))) =
    process.receive(lane.ended, 60_000)
  // The worker is taken all the same, and has every second place.
  queue(lane, "worker", Worker, False)
  queue(lane, "worker", Worker, False)
  let next = {
    use turn <- list.map(list.take(running, 4))
    finish(lane, turn, Done(Ok(Nil)))
    holder(lane).0
  }
  let assert 2 = list.count(next, fn(name) { name == "worker" })
}

pub fn a_full_queue_does_not_refuse_an_attempt_that_was_admitted_test() {
  let lane = lane("again")
  let assert [first, second, ..] = callers(lane, 256)
  finish(lane, first, Contended(Nil))
  // Somebody new takes the place in the queue.
  queue(lane, "new", Caller, False)
  queue(lane, "again", Caller, True)
  let _ = holder(lane)
  finish(lane, second, Done(Ok(Nil)))
  let assert "again" = holder(lane).0
}
