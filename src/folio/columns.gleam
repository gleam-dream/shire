//// Declarative, non-null PostgreSQL fields. Pair combines fields and map
//// translates between their product and the application's own type.

import folio/codec
import folio/internal/protocol as p
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/result

pub opaque type Fields(value) {
  Fields(
    columns: List(p.Column),
    split: fn(value) -> List(String),
    read: fn(List(String)) -> Result(#(value, List(String)), Nil),
  )
}

fn scalar(
  name: String,
  kind: p.Kind,
  encode: fn(a) -> String,
  parse: fn(String) -> Result(a, Nil),
) -> Fields(a) {
  Fields([p.Column(name, kind)], fn(a) { [encode(a)] }, fn(values) {
    case values {
      [first, ..rest] -> result.map(parse(first), fn(v) { #(v, rest) })
      [] -> Error(Nil)
    }
  })
}

pub fn text(name: String) -> Fields(String) {
  scalar(name, p.Text, fn(x) { x }, Ok)
}

pub fn integer(name: String) -> Fields(Int) {
  scalar(name, p.Bigint, int.to_string, fn(s) {
    case int.parse(s) {
      Ok(i)
        if i >= -9_223_372_036_854_775_808 && i <= 9_223_372_036_854_775_807
      -> Ok(i)
      _ -> Error(Nil)
    }
  })
}

pub fn boolean(name: String) -> Fields(Bool) {
  scalar(
    name,
    p.Boolean,
    fn(b) {
      case b {
        True -> "true"
        False -> "false"
      }
    },
    fn(s) {
      case s {
        "true" -> Ok(True)
        "false" -> Ok(False)
        _ -> Error(Nil)
      }
    },
  )
}

/// A text column holding one of a closed set of payload-free variants,
/// each written once with its stable tag. A value missing from the list
/// cannot round-trip, so the write is refused before it commits.
pub fn enum(name: String, cases: List(#(String, a))) -> Fields(a) {
  scalar(
    name,
    p.Text,
    fn(value) {
      case list.find(cases, fn(c) { c.1 == value }) {
        Ok(#(tag, _)) -> tag
        Error(Nil) -> "\u{0000}"
      }
    },
    fn(tag) { list.key_find(cases, tag) },
  )
}

pub fn pair(left: Fields(a), right: Fields(b)) -> Fields(#(a, b)) {
  Fields(
    list.append(left.columns, right.columns),
    fn(v: #(a, b)) { list.append(left.split(v.0), right.split(v.1)) },
    fn(values) {
      use #(a, rest) <- result.try(left.read(values))
      use #(b, rest) <- result.map(right.read(rest))
      #(#(a, b), rest)
    },
  )
}

/// Map native records or variants to fields. A malformed projection
/// fails the load. Writes must round-trip before they can commit.
pub fn map(
  fields: Fields(a),
  build: fn(a) -> Result(b, Nil),
  split: fn(b) -> a,
) -> Fields(b) {
  Fields(fields.columns, fn(v) { fields.split(split(v)) }, fn(values) {
    use #(parts, rest) <- result.try(fields.read(values))
    use value <- result.map(build(parts))
    #(value, rest)
  })
}

@internal
pub fn describe(fields: Fields(a)) -> List(p.Column) {
  fields.columns
}

@internal
pub fn unpack(s: String) -> Result(List(String), Nil) {
  json.parse(s, decode.list(decode.string)) |> result.replace_error(Nil)
}

@internal
pub fn pack(values: List(String)) -> String {
  json.array(values, json.string) |> json.to_string
}

// This tuple encoding is for the journal and serial reference interpreter.
// PostgreSQL stores each field in its own typed column.
@internal
pub fn codec(fields: Fields(a), layout: p.Layout) -> codec.Codec(a) {
  codec.Codec(
    "columns-v1." <> p.signature(layout),
    fn(v) { pack(fields.split(v)) },
    fn(s) {
      use parts <- result.try(unpack(s))
      case list.all(parts, p.valid), fields.read(parts) {
        True, Ok(#(v, [])) -> Ok(v)
        _, _ -> Error(Nil)
      }
    },
  )
}
