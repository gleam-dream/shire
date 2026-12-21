//// A format name is a durable part of a table or endpoint contract.

import gleam/bit_array
import gleam/int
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
