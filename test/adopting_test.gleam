//// The adoption guide's code is real: its worked example runs, and every
//// gleam block of `docs/adopting.md` is word for word in the example or in
//// the Postgres package's tests that run it there.

import adopting_example
import gleam/bit_array
import gleam/dynamic.{type Dynamic}
import gleam/list
import gleam/string
import shire

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(BitArray, Dynamic)

fn read(path: String) -> String {
  let assert Ok(bytes) = read_file(path)
  let assert Ok(text) = bit_array.to_string(bytes)
  text
}

/// The gleam blocks of a Markdown text, in order.
fn blocks(markdown: String) -> List(String) {
  case string.split_once(markdown, "```gleam\n") {
    Error(Nil) -> []
    Ok(#(_, rest)) -> {
      let assert Ok(#(block, rest)) = string.split_once(rest, "```\n")
      [block, ..blocks(rest)]
    }
  }
}

pub fn the_guides_example_runs_test() {
  assert adopting_example.run()
    == #([shire.Applied(Nil), shire.Applied(Nil)], ["ana"])
}

pub fn the_guide_shows_code_as_it_is_test() {
  let sources =
    list.map(
      [
        "test/adopting_example.gleam",
        "postgres/test/postgres/adopting_storage.gleam",
        "postgres/test/postgres/adopting_fallback.gleam",
      ],
      read,
    )
  let shown = blocks(read("docs/adopting.md"))
  assert list.length(shown) == 4
  list.each(shown, fn(block) {
    assert list.any(sources, string.contains(_, block))
  })
}
