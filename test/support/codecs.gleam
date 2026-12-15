//// Test support: codecs several contexts share.

import canton/contract.{type Codec, Codec}

/// Nothing to say: what a context that is never asked answers with.
pub fn nothing() -> Codec(Nil) {
  Codec(encode: fn(_) { "" }, decode: fn(_) { Ok(Nil) })
}

/// A text, as itself.
pub fn text() -> Codec(String) {
  Codec(encode: fn(text) { text }, decode: Ok)
}

/// Answer nothing, whatever was accepted.
pub fn no_answer(_command: command, _changes: List(change)) -> Nil {
  Nil
}
