//// Test support: a seeded generator, a linear congruential one: enough to
//// vary sequences and to replay one from its seed.

import gleam/list

pub type Random {
  Random(seed: Int)
}

/// A number from 0 to `below` - 1, and the generator after it.
pub fn next(random: Random, below: Int) -> #(Int, Random) {
  let seed = { random.seed * 1_103_515_245 + 12_345 } % 2_147_483_648
  #({ seed / 65_536 } % below, Random(seed))
}

/// One element of a non-empty list.
pub fn pick(random: Random, from: List(a)) -> #(a, Random) {
  let #(index, random) = next(random, list.length(from))
  let assert Ok(one) = list.drop(from, index) |> list.first
  #(one, random)
}

/// The numbers from `from` to `to`, both included, in order.
pub fn numbers(from: Int, to: Int) -> List(Int) {
  case from > to {
    True -> []
    False -> [from, ..numbers(from + 1, to)]
  }
}
