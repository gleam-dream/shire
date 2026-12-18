//// Test support: codecs several state machines share.

import gleam/result
import shire/contract.{type Codec, Codec, DecodeError}

/// A text, as itself.
pub fn text() -> Codec(String) {
  Codec(encode: fn(text) { text }, decode: Ok)
}

/// Any value as a text, and back: a codec for states, signals and
/// commands in the scenarios, and for a storage that writes text.
pub fn term() -> Codec(a) {
  Codec(encode: encode_term, decode: fn(text) {
    decode_term(text) |> result.replace_error(DecodeError("not a term"))
  })
}

@external(erlang, "shire_conformance_ffi", "encode_term")
fn encode_term(value: a) -> String

@external(erlang, "shire_conformance_ffi", "decode_term")
fn decode_term(text: String) -> Result(a, Nil)
