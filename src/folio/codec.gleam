//// A format name is a durable part of a table or endpoint contract.

import gleam/bit_array
import gleam/int
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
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

/// A sequence of one codec's values, in order. The format is
/// `list.<item format>`. Each element's encoding is written in base64url
/// without padding and followed by `.`, so `[]` is the empty string, `[""]`
/// is `.` and `["a", "b"]` with `text` is `YQ.Yg.`. An element its codec
/// cannot round-trip makes the whole list fail to round-trip.
pub fn list(item: Codec(a)) -> Codec(List(a)) {
  Codec(
    "list." <> item.format,
    fn(values) {
      string.concat(list.map(values, fn(v) { part(item.encode(v)) <> "." }))
    },
    fn(s) {
      let parts = string.split(s, ".")
      case list.reverse(parts) {
        ["", ..elements] ->
          list.try_map(list.reverse(elements), fn(element) {
            use text <- result.try(parse(element))
            item.decode(text)
          })
        _ -> Error(Nil)
      }
    },
  )
}

/// An optional value. The format is `option.<item format>`. `None` is
/// written `none` and `Some(x)` is written `some.` followed by the item's
/// own encoding of `x`.
pub fn option(item: Codec(a)) -> Codec(Option(a)) {
  Codec(
    "option." <> item.format,
    fn(value) {
      case value {
        None -> "none"
        Some(x) -> "some." <> item.encode(x)
      }
    },
    fn(s) {
      case s {
        "none" -> Ok(None)
        "some." <> body -> result.map(item.decode(body), Some)
        _ -> Error(Nil)
      }
    },
  )
}

/// One case of a custom type: a stable tag, the codec of its payload, and
/// how to build the value from the payload. Declare each case once, list it
/// with `case_of` and tag it in the encoder with `tag`.
pub opaque type Variant(a, p) {
  Variant(tag: String, payload: Codec(p), build: fn(p) -> a)
}

pub fn variant(
  tag: String,
  payload: Codec(p),
  build: fn(p) -> a,
) -> Variant(a, p) {
  Variant(tag, payload, build)
}

/// A case without a payload.
pub fn constant(tag: String, value: a) -> Variant(a, Nil) {
  Variant(tag, unit, fn(_) { value })
}

/// A value as its encoder tagged it: the case's tag and the payload's
/// encoding.
pub opaque type Tagged(a) {
  Tagged(tag: String, body: String)
}

pub fn tag(variant: Variant(a, p), payload: p) -> Tagged(a) {
  Tagged(variant.tag, variant.payload.encode(payload))
}

/// A case as the decoder sees it, whatever its payload type.
pub opaque type Case(a) {
  Case(tag: String, format: String, decode: fn(String) -> Result(a, Nil))
}

pub fn case_of(variant: Variant(a, p)) -> Case(a) {
  Case(variant.tag, variant.payload.format, fn(body) {
    result.map(variant.payload.decode(body), variant.build)
  })
}

/// A custom type whose cases carry payloads. The encoder is one exhaustive
/// `case` that tags each value with its declared variant, so the compiler
/// checks that every constructor is encoded; the decoder is derived from
/// the listed cases, so no case is written twice.
///
/// The format is `variants.` followed by a JSON array of `[tag, payload
/// format]` pairs in the listed order, so renaming, reordering, adding or
/// removing a case, or changing a payload, changes the contract. A value is
/// written as its tag, then `.` and the payload's encoding unless that is
/// empty: `dot`, `circle.3`.
///
/// What the types cannot check is refused by the round-trip check before
/// anything is written: a value tagged with a variant that is not listed,
/// a tag that repeats an earlier one, and a tag containing `.`.
pub fn variants(cases: List(Case(a)), encode: fn(a) -> Tagged(a)) -> Codec(a) {
  let described =
    json.array(cases, fn(c) {
      json.preprocessed_array([json.string(c.tag), json.string(c.format)])
    })
  Codec(
    "variants." <> json.to_string(described),
    fn(value) {
      let Tagged(tag, body) = encode(value)
      case list.any(cases, fn(c) { c.tag == tag }) {
        False -> "\u{0000}"
        True if body == "" -> tag
        True -> tag <> "." <> body
      }
    },
    fn(s) {
      // An empty payload is written without the separator, so `tag.` is
      // not a second spelling of `tag`.
      use #(tag, body) <- result.try(case string.split_once(s, ".") {
        Ok(#(_, "")) -> Error(Nil)
        Ok(split) -> Ok(split)
        Error(Nil) -> Ok(#(s, ""))
      })
      use c <- result.try(list.find(cases, fn(c) { c.tag == tag }))
      c.decode(body)
    },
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
