//// Test support: codecs several contexts share.

import canton/contract.{type Codec, Codec}

/// A text, as itself.
pub fn text() -> Codec(String) {
  Codec(encode: fn(text) { text }, decode: Ok)
}
