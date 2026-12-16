//// The rules alone, with no backend: decisions compare with `==`.

import canton.{Accept, Reaction, Refuse}
import conformance/support/holds.{
  Confirm, Confirmed, Ended, Expire, Held, Lapse, LimitSet, NoSuchHold,
  OverLimit, Place, Placed, SetLimit, State, Used,
}
import gleam/dict
import gleam/time/duration
import gleam/time/timestamp

fn t0() {
  timestamp.from_unix_seconds(1_000_000)
}

fn later(minutes: Int) {
  timestamp.add(t0(), duration.minutes(minutes))
}

pub fn a_hold_over_the_limit_is_refused_test() {
  assert holds.decide(State(100, dict.new()), t0(), Place("a", "h1", 150))
    == Refuse(OverLimit(100))
}

pub fn a_hold_within_the_limit_is_placed_and_armed_test() {
  assert holds.decide(State(100, dict.new()), t0(), Place("a", "h1", 60))
    == Accept([Placed("h1", 60)], [
      canton.arm(at: later(30), signal: Lapse("h1")),
    ])
}

pub fn equal_effects_built_apart_are_equal_test() {
  assert canton.arm(at: later(30), signal: Lapse("h1"))
    == canton.arm(
      at: timestamp.add(t0(), duration.seconds(1800)),
      signal: Lapse("h1"),
    )
  assert canton.arm(at: later(30), signal: Lapse("h1"))
    != canton.arm(at: later(31), signal: Lapse("h1"))
  assert canton.arm(at: later(30), signal: Lapse("h1"))
    != canton.arm(at: later(30), signal: Lapse("h2"))
  assert canton.announce(holds.hold_ended(), "h1")
    == canton.announce(holds.hold_ended(), "h1")
  assert canton.announce(holds.hold_ended(), "h1")
    != canton.announce(holds.hold_ended(), "h2")
  assert canton.tell(holds.inbox(), SetLimit("a", 1))
    != canton.ask(holds.inbox(), SetLimit("a", 1))
  assert canton.disarm(Lapse("h1")) == canton.disarm(Lapse("h1"))
  assert canton.disarm(Lapse("h1")) != canton.disarm(Lapse("h2"))
}

pub fn holds_take_from_what_is_available_test() {
  let state = State(100, dict.from_list([#("h1", Held(30)), #("h2", Used(20))]))
  assert holds.available(state) == 50
  assert holds.decide(state, t0(), Place("a", "h3", 51))
    == Refuse(OverLimit(50))
}

pub fn a_confirmed_hold_is_used_and_its_expiry_disarmed_test() {
  let state = State(100, dict.from_list([#("h1", Held(30))]))
  assert holds.decide(state, t0(), Confirm("a", "h1"))
    == Accept([Confirmed("h1")], [canton.disarm(Lapse("h1"))])
  assert holds.evolve(state, Confirmed("h1"))
    == State(100, dict.from_list([#("h1", Used(30))]))
  assert holds.decide(state, t0(), Confirm("a", "h9")) == Refuse(NoSuchHold)
}

pub fn an_expiry_ends_a_held_hold_and_announces_it_test() {
  let state = State(100, dict.from_list([#("h1", Held(30))]))
  assert holds.decide(state, t0(), Expire("a", "h1"))
    == Accept([Ended("h1")], [canton.announce(holds.hold_ended(), "h1")])
  assert holds.react(state, t0(), Lapse("h1"))
    == Reaction([Ended("h1")], [canton.announce(holds.hold_ended(), "h1")])
  assert holds.evolve(state, Ended("h1")) == State(100, dict.new())
}

pub fn an_expiry_that_fires_late_changes_nothing_test() {
  let used = State(100, dict.from_list([#("h1", Used(30))]))
  assert holds.decide(used, t0(), Expire("a", "h1")) == Accept([], [])
  assert holds.react(used, t0(), Lapse("h1")) == Reaction([], [])
  assert holds.react(State(100, dict.new()), t0(), Lapse("h1"))
    == Reaction([], [])
}

pub fn a_limit_is_set_test() {
  assert holds.decide(holds.initial(), t0(), SetLimit("a", 70))
    == Accept([LimitSet(70)], [])
  assert holds.evolve(holds.initial(), LimitSet(70)) == State(70, dict.new())
}
