//// Test support: the origin every test system's direct commands are sent
//// with: who sent a command, and why.

import canton/contract.{type Codec, Codec, DecodeError}
import gleam/string

pub type Origin {
  Origin(by: String, because: String)
}

/// An origin as `by|because`, and back.
pub fn codec() -> Codec(Origin) {
  Codec(
    encode: fn(origin: Origin) { origin.by <> "|" <> origin.because },
    decode: fn(text) {
      case string.split_once(text, "|") {
        Ok(#(by, because)) -> Ok(Origin(by:, because:))
        Error(Nil) -> Error(DecodeError("not an origin: " <> text))
      }
    },
  )
}

/// The origin of a command a test sends.
pub fn a_test() -> Origin {
  Origin(by: "a test", because: "the test sends it")
}
