//// The codec representation and the encodings the engine shares with it.
//// `shire/codec` exposes `Codec` opaquely: callers build one only from
//// its combinators, `custom` or `map`, and every value the engine writes
//// goes through `verified`.

import gleam/bit_array
import gleam/int
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}

/// `ways` is one function that gives both, so a codec made of others holds each
/// of them once. Two functions would hold it twice. A copy for another process
/// keeps no sharing, so it would double with each codec around another one.
pub opaque type Codec(a) {
  Codec(format: String, ways: fn() -> Ways(a))
}

/// To text and back.
pub type Ways(a) {
  Ways(encode: fn(a) -> Written, decode: fn(String) -> Result(a, Nil))
}

/// A value's text, and whether PostgreSQL could store every text in it. A
/// part is written in base64, which hides a NUL from who reads the whole, so
/// the codec that wrote the part says so.
pub type Written {
  Written(text: String, storable: Bool)
}

pub fn written(text: String) -> Written {
  Written(text, !string.contains(text, "\u{0000}"))
}

pub fn new(
  format: String,
  encode: fn(a) -> String,
  decode: fn(String) -> Result(a, Nil),
) -> Codec(a) {
  Codec(format, fn() { Ways(fn(value) { written(encode(value)) }, decode) })
}

/// A codec made of others, which `ways` holds.
pub fn compound(format: String, ways: fn() -> Ways(a)) -> Codec(a) {
  Codec(format, ways)
}

// The scalar codecs are constants, so they are defined where the
// constructor is.

pub const text = Codec("text", text_ways)

pub const integer = Codec("integer", integer_ways)

pub const unit = Codec("unit", unit_ways)

pub const boolean = Codec("boolean", boolean_ways)

pub const timestamp = Codec("timestamp", timestamp_ways)

fn text_ways() -> Ways(String) {
  Ways(written, Ok)
}

fn integer_ways() -> Ways(Int) {
  Ways(encode_integer, int.parse)
}

fn unit_ways() -> Ways(Nil) {
  Ways(encode_unit, decode_unit)
}

fn boolean_ways() -> Ways(Bool) {
  Ways(encode_bool, decode_bool)
}

fn timestamp_ways() -> Ways(Timestamp) {
  Ways(encode_timestamp, timestamp.parse_rfc3339)
}

fn encode_timestamp(value: Timestamp) -> Written {
  written(timestamp.to_rfc3339(value, duration.seconds(0)))
}

fn encode_integer(value: Int) -> Written {
  written(int.to_string(value))
}

fn encode_unit(_: Nil) -> Written {
  written("")
}

fn decode_unit(s: String) -> Result(Nil, Nil) {
  case s {
    "" -> Ok(Nil)
    _ -> Error(Nil)
  }
}

fn encode_bool(value: Bool) -> Written {
  case value {
    True -> written("true")
    False -> written("false")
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
pub fn encode(codec: Codec(a), value: a) -> Written {
  codec.ways().encode(value)
}

/// The codec's own decoding, which may accept more than one spelling. Use
/// `canonical` for anything read back from storage.
pub fn decode(codec: Codec(a), text: String) -> Result(a, Nil) {
  codec.ways().decode(text)
}

/// The encoding of a value that decodes back to the same value and holds no
/// NUL at any depth, the only encoding the engine writes.
pub fn verified(codec: Codec(a), value: a) -> Result(String, Nil) {
  let ways = codec.ways()
  let Written(text, storable) = ways.encode(value)
  case storable && ways.decode(text) == Ok(value) {
    True -> Ok(text)
    False -> Error(Nil)
  }
}

/// The value of a text that is its canonical encoding: it decodes, and the
/// value encodes back to the same text.
pub fn canonical(codec: Codec(a), text: String) -> Result(a, Nil) {
  let ways = codec.ways()
  use value <- result.try(ways.decode(text))
  case ways.encode(value).text == text {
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

/// The text before and after the first `.`. `string.split_once` goes by
/// graphemes, and a `.` with a combining character behind it is another one.
pub fn split_once(s: String) -> Result(#(String, String), Nil) {
  case split(s, ".") {
    [before, after] -> Ok(#(before, after))
    _ -> Error(Nil)
  }
}

@external(erlang, "binary", "split")
fn split(s: String, at: String) -> List(String)

pub fn unpack(s: String) -> Result(#(String, String), Nil) {
  use #(a, b) <- result.try(split_once(s))
  use a <- result.try(parse(a))
  use b <- result.map(parse(b))
  #(a, b)
}

/// `pack` of two written values.
pub fn join(a: Written, b: Written) -> Written {
  Written(pack(a.text, b.text), a.storable && b.storable)
}
