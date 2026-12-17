//// The usage examples in the README are `test/readme_account.gleam`,
//// `test/readme_example.gleam` and `test/readme_compose.gleam`, word for
//// word, and they run.

import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/string
import readme_account
import readme_compose
import readme_example
import shire

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Dynamic)

fn read(path: String) -> String {
  let assert Ok(bytes) = read_file(path)
  let assert Ok(text) = bit_array.to_string(bytes)
  text
}

pub fn the_readme_example_runs_test() {
  assert readme_example.run() == 30
}

pub fn the_readme_shows_the_example_as_it_is_test() {
  let example = read("test/readme_example.gleam")
  assert string.contains(read("README.md"), "```gleam\n" <> example <> "```\n")
}

pub fn the_readme_account_runs_test() {
  assert readme_account.run() == #(shire.Refused(readme_account.Short(30)), 30)
}

pub fn the_readme_shows_the_account_as_it_is_test() {
  let example = read("test/readme_account.gleam")
  assert string.contains(read("README.md"), "```gleam\n" <> example <> "```\n")
}

pub fn the_readme_composition_runs_test() {
  assert readme_compose.run() == [shire.Owed, shire.Owed, shire.Applied(2)]
}

pub fn the_readme_shows_the_composition_as_it_is_test() {
  let example = read("test/readme_compose.gleam")
  assert string.contains(read("README.md"), "```gleam\n" <> example <> "```\n")
}
