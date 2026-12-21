//// Declarative, non-null PostgreSQL fields. Pair combines fields and map
//// translates between their product and the application's own type.

import folio/internal/fields

pub type Fields(value) =
  fields.Fields(value)

pub fn text(name: String) -> Fields(String) {
  fields.text(name)
}

pub fn integer(name: String) -> Fields(Int) {
  fields.integer(name)
}

pub fn boolean(name: String) -> Fields(Bool) {
  fields.boolean(name)
}

/// A text column holding one of a closed set of payload-free variants,
/// each written once with its stable tag. A value missing from the list
/// cannot round-trip, so the write is refused before it commits.
pub fn enum(name: String, cases: List(#(String, a))) -> Fields(a) {
  fields.enum(name, cases)
}

pub fn pair(left: Fields(a), right: Fields(b)) -> Fields(#(a, b)) {
  fields.pair(left, right)
}

/// Map native records or variants to fields. A malformed projection
/// fails the load. Writes must round-trip before they can commit.
pub fn map(
  fields: Fields(a),
  build: fn(a) -> Result(b, Nil),
  split: fn(b) -> a,
) -> Fields(b) {
  fields.map(fields, build, split)
}
