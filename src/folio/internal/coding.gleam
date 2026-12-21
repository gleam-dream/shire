//// The codec representation and the encodings the engine shares with it.
//// `folio/codec` exposes `Codec` opaquely: callers build one only from
//// its combinators, `custom` or `map`, and every value the engine writes
//// goes through `verified`.

import gleam/bit_array
import gleam/int
import gleam/list
import gleam/result
import gleam/string

pub opaque type Codec(a) {
  Codec(
    format: String,
    encode: fn(a) -> String,
    decode: fn(String) -> Result(a, Nil),
  )
}

pub fn new(
  format: String,
  encode: fn(a) -> String,
  decode: fn(String) -> Result(a, Nil),
) -> Codec(a) {
  Codec(format, encode, decode)
}

// The scalar codecs are constants, so they are defined where the
// constructor is.

pub const text = Codec("text", encode_text, Ok)

pub const integer = Codec("integer", int.to_string, int.parse)

pub const unit = Codec("unit", encode_unit, decode_unit)

pub const boolean = Codec("boolean", encode_bool, decode_bool)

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

pub fn format(codec: Codec(a)) -> String {
  codec.format
}

/// The codec's own encoding, unchecked. Use `verified` for anything that
/// is written.
pub fn encode(codec: Codec(a), value: a) -> String {
  codec.encode(value)
}

/// The codec's own decoding, which may accept more than one spelling. Use
/// `canonical` for anything read back from storage.
pub fn decode(codec: Codec(a), text: String) -> Result(a, Nil) {
  codec.decode(text)
}

/// The encoding of a value that decodes back to the same value and holds no
/// NUL, the only encoding the engine writes.
pub fn verified(codec: Codec(a), value: a) -> Result(String, Nil) {
  let encoded = codec.encode(value)
  case
    !string.contains(encoded, "\u{0000}") && codec.decode(encoded) == Ok(value)
  {
    True -> Ok(encoded)
    False -> Error(Nil)
  }
}

/// The value of a text that is its canonical encoding: it decodes, and the
/// value encodes back to the same text.
pub fn canonical(codec: Codec(a), text: String) -> Result(a, Nil) {
  use value <- result.try(codec.decode(text))
  case codec.encode(value) == text {
    True -> Ok(value)
    False -> Error(Nil)
  }
}

pub fn pack(a: String, b: String) -> String {
  part(a) <> "." <> part(b)
}

pub fn part(s: String) -> String {
  bit_array.base64_url_encode(bit_array.from_string(s), False)
}

pub fn parse(s: String) -> Result(String, Nil) {
  use bytes <- result.try(bit_array.base64_url_decode(s))
  bit_array.to_string(bytes)
}

pub fn unpack(s: String) -> Result(#(String, String), Nil) {
  use #(a, b) <- result.try(string.split_once(s, "."))
  use a <- result.try(parse(a))
  use b <- result.map(parse(b))
  #(a, b)
}

/// The tag of a value in a closed set of payload-free variants. A value
/// missing from the set gets a tag no decoding accepts, so it cannot
/// round-trip and is refused before it is written. Shared by `codec.enum`
/// and `columns.enum`.
pub fn tag_of(cases: List(#(String, a)), value: a) -> String {
  case list.find(cases, fn(c) { c.1 == value }) {
    Ok(#(tag, _)) -> tag
    Error(Nil) -> "\u{0000}"
  }
}

pub fn of_tag(cases: List(#(String, a)), tag: String) -> Result(a, Nil) {
  list.key_find(cases, tag)
}
