//// The model check of a workflow's timers (`canton_conformance/
//// support/timer_model`) over many seeds on the memory backend: random
//// sequences of waits, the identical wait declared again, keeps, moves
//// that touch their own timers, rests, refusals, firings, facts heard and
//// the clock moving on, among faults (answers lost, rules crashing once
//// in a turn, spent work performed again, restarts), each step checked
//// against the reference model.
//// `CANTON_MODEL_SEEDS` sets how many seeds; 300 by default.

import canton_conformance/rig
import canton_conformance/support/random
import canton_conformance/support/timer_model
import gleam/int
import gleam/list
import gleam/result

pub fn the_timers_armed_are_always_the_deadlines_less_those_fired_test() {
  let seeds =
    getenv("CANTON_MODEL_SEEDS") |> result.try(int.parse) |> result.unwrap(300)
  list.each(random.numbers(1, seeds), fn(seed) {
    timer_model.check(rig.memory(), seed)
  })
}

@external(erlang, "support_ffi", "getenv")
fn getenv(name: String) -> Result(String, Nil)
