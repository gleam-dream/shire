//// The helpers of the builder: `plain` lifts a rule with no time and no
//// effects, and `keeps_nothing` is the `evolve` of a state machine with no
//// state.

import gleam/time/timestamp
import shire.{Accept, Refuse}

fn withdraw(balance: Int, amount: Int) -> Result(List(Int), String) {
  case amount > balance {
    True -> Error("short")
    False -> Ok([-amount])
  }
}

pub fn plain_accepts_with_no_effects_test() {
  let decide = shire.plain(withdraw)
  assert decide(10, timestamp.from_unix_seconds(0), 4) == Accept([-4], [])
}

pub fn plain_refuses_what_the_rule_refuses_test() {
  let decide = shire.plain(withdraw)
  assert decide(10, timestamp.from_unix_seconds(7), 11) == Refuse("short")
}

pub fn keeps_nothing_keeps_nothing_test() {
  assert shire.keeps_nothing(Nil, "any change") == Nil
}
