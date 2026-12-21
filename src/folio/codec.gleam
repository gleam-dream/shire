//// A format name is a durable part of a table or endpoint contract.

import gleam/bit_array
import gleam/int
import gleam/json
import gleam/list
import gleam/result
import gleam/string

pub type Codec(a) {
  Codec(
    format: String,
    encode: fn(a) -> String,
    decode: fn(String) -> Result(a, Nil),
  )
}

pub const text = Codec("text", encode_text, Ok)

pub const integer = Codec("integer", int.to_string, int.parse)

pub const unit = Codec("unit", encode_unit, decode_unit)

fn encode_text(s: String) -> String {
  s
}

fn encode_unit(_: Nil) -> String {
  ""
}

fn decode_unit(s: String) -> Result(Nil, Nil) {
  case s {
    "" -> Ok(Nil)
    _ -> Error(Nil)
  }
}

/// A reversible product. Neither component can inject the separator.
pub fn pair(a: Codec(a), b: Codec(b)) -> Codec(#(a, b)) {
  Codec(
    "pair." <> pack(a.format, b.format),
    fn(value: #(a, b)) { pack(a.encode(value.0), b.encode(value.1)) },
    fn(s) {
      use #(x, y) <- result.try(unpack(s))
      use x <- result.try(a.decode(x))
      use y <- result.map(b.decode(y))
      #(x, y)
    },
  )
}

@internal
pub fn pack(a: String, b: String) -> String {
  part(a) <> "." <> part(b)
}

fn part(s: String) -> String {
  bit_array.base64_url_encode(bit_array.from_string(s), False)
}

fn parse(s: String) -> Result(String, Nil) {
  use bytes <- result.try(bit_array.base64_url_decode(s))
  bit_array.to_string(bytes)
}

@internal
pub fn unpack(s: String) -> Result(#(String, String), Nil) {
  use #(a, b) <- result.try(string.split_once(s, "."))
  use a <- result.try(parse(a))
  use b <- result.map(parse(b))
  #(a, b)
}

@internal
pub fn verified(c: Codec(a), value: a) -> Result(String, Nil) {
  let encoded = c.encode(value)
  case !string.contains(encoded, "\u{0000}") && c.decode(encoded) == Ok(value) {
    True -> Ok(encoded)
    False -> Error(Nil)
  }
}

pub const boolean = Codec("boolean", encode_bool, decode_bool)

fn encode_bool(value: Bool) -> String {
  case value {
    True -> "true"
    False -> "false"
  }
}

fn decode_bool(s: String) -> Result(Bool, Nil) {
  case s {
    "true" -> Ok(True)
    "false" -> Ok(False)
    _ -> Error(Nil)
  }
}

/// A closed set of payload-free variants, each written once with its
/// stable tag. The tags are part of the format, so renaming or adding one is
/// a contract change. A value missing from the list cannot round-trip, so it
/// is refused before it is written rather than stored ambiguously.
pub fn enum(cases: List(#(String, a))) -> Codec(a) {
  let tags = list.map(cases, fn(c) { c.0 })
  Codec(
    "enum." <> json.to_string(json.array(tags, json.string)),
    fn(value) {
      case list.find(cases, fn(c) { c.1 == value }) {
        Ok(#(tag, _)) -> tag
        Error(Nil) -> "\u{0000}"
      }
    },
    fn(tag) { list.key_find(cases, tag) },
  )
}

/// Versioned commands retain their original wire revision. Resubmitting an
/// old ID must preserve its variant, even after a deployment.
pub type Revision(a, b) {
  Previous(a)
  Current(b)
}

/// Establish a stable family before writing the first version. Roll out
/// upgrade readers to all nodes before enabling Current producers.
pub fn initial(family: String, old: Codec(a)) -> Codec(a) {
  Codec(
    "revision." <> pack(family, old.format),
    fn(a) { "1." <> old.encode(a) },
    fn(s) {
      case s {
        "1." <> body -> old.decode(body)
        _ -> Error(Nil)
      }
    },
  )
}

/// Keep the old canonical bytes for queued commands and receipts. A new
/// variant carries its codec format so a mismatched decoder fails closed.
pub fn upgrade(
  family: String,
  old: Codec(a),
  next: Codec(b),
) -> Codec(Revision(a, b)) {
  let first = initial(family, old)
  Codec(
    first.format,
    fn(v) {
      case v {
        Previous(a) -> first.encode(a)
        Current(b) -> "2." <> pack(next.format, next.encode(b))
      }
    },
    fn(s) {
      case s {
        "2." <> packed -> {
          use #(format, body) <- result.try(unpack(packed))
          case format == next.format {
            True -> result.map(next.decode(body), Current)
            False -> Error(Nil)
          }
        }
        _ -> result.map(first.decode(s), Previous)
      }
    },
  )
}
