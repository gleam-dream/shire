//// How a value is written as text. A format name is a durable part of a
//// table or endpoint contract.
////
//// A `Codec` is built from the combinators here. `custom` is the explicit
//// escape hatch for an encoding they cannot express; its format is the
//// caller's promise, and every value is still checked to round-trip before
//// it is written.

import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import shire/internal/coding.{type Written, Ways, Written}

pub type Codec(a) =
  coding.Codec(a)

pub const text = coding.text

pub const integer = coding.integer

pub const unit = coding.unit

pub const boolean = coding.boolean

/// A time to the nanosecond, written as `2026-12-22T18:30:00.25Z`. It takes the
/// years 0 to 9999.
pub const timestamp = coding.timestamp

/// A codec the combinators cannot express. `format` names the encoding
/// durably: change it whenever `encode` or `decode` changes what is
/// written. A value is written only if `decode` turns its encoding back
/// into the same value, so a lossy codec refuses the write instead of
/// corrupting it.
pub fn custom(
  format format: String,
  encode encode: fn(a) -> String,
  decode decode: fn(String) -> Result(a, Nil),
) -> Codec(a) {
  coding.new(format, encode, decode)
}

/// A codec for `b` written as `a` is: `into` turns a value into the base
/// codec's value and `from` turns it back, failing for a base value that
/// is not a `b`. The encoding is the base's, under its own durable
/// `format` name.
pub fn map(
  codec: Codec(a),
  format format: String,
  into into: fn(b) -> a,
  from from: fn(a) -> Result(b, Nil),
) -> Codec(b) {
  coding.compound(format, fn() {
    Ways(fn(b) { coding.encode(codec, into(b)) }, fn(s) {
      result.try(coding.decode(codec, s), from)
    })
  })
}

/// The codec's durable format name.
pub fn format(codec: Codec(a)) -> String {
  coding.format(codec)
}

/// A value's encoding, if it decodes back to the same value and holds no NUL:
/// the text the engine would write.
pub fn encode(codec: Codec(a), value: a) -> Result(String, Nil) {
  coding.verified(codec, value)
}

/// The value of a canonical encoding: one that decodes and that the value
/// encodes back to, as the engine reads a recorded answer or row.
pub fn decode(codec: Codec(a), text: String) -> Result(a, Nil) {
  coding.canonical(codec, text)
}

/// A reversible product. Neither component can inject the separator.
pub fn pair(a: Codec(a), b: Codec(b)) -> Codec(#(a, b)) {
  coding.compound(
    "pair." <> coding.pack(coding.format(a), coding.format(b)),
    fn() {
      Ways(
        fn(value: #(a, b)) {
          coding.join(coding.encode(a, value.0), coding.encode(b, value.1))
        },
        fn(s) {
          use #(x, y) <- result.try(coding.unpack(s))
          use x <- result.try(coding.decode(a, x))
          use y <- result.map(coding.decode(b, y))
          #(x, y)
        },
      )
    },
  )
}

/// No decoding accepts it and nothing may write it, so a value a codec does
/// not list is refused.
const unlisted = "\u{0000}"

/// A closed set of payload-free variants, each written once with its
/// stable tag. The tags are part of the format, so renaming or adding one is
/// a contract change. A value missing from the list cannot round-trip, so it
/// is refused before it is written rather than stored ambiguously.
pub fn enum(cases: List(#(String, a))) -> Codec(a) {
  let tags = list.map(cases, fn(c) { c.0 })
  coding.new(
    "enum." <> json.to_string(json.array(tags, json.string)),
    fn(value) {
      case list.find(cases, fn(c) { c.1 == value }) {
        Ok(#(tag, _)) -> tag
        Error(Nil) -> unlisted
      }
    },
    list.key_find(cases, _),
  )
}

/// A sequence of one codec's values, in order. The format is
/// `list.<item format>`. Each element's encoding is written in base64url
/// without padding and followed by `.`, so `[]` is the empty string, `[""]`
/// is `.` and `["a", "b"]` with `text` is `YQ.Yg.`. An element its codec
/// cannot round-trip makes the whole list fail to round-trip.
pub fn list(item: Codec(a)) -> Codec(List(a)) {
  coding.compound("list." <> coding.format(item), fn() {
    Ways(
      fn(values) {
        let items = list.map(values, coding.encode(item, _))
        Written(
          string.concat(list.map(items, fn(w) { coding.part(w.text) <> "." })),
          list.all(items, fn(w) { w.storable }),
        )
      },
      fn(s) {
        let parts = string.split(s, ".")
        case list.reverse(parts) {
          ["", ..elements] ->
            list.try_map(list.reverse(elements), fn(element) {
              use text <- result.try(coding.parse(element))
              coding.decode(item, text)
            })
          _ -> Error(Nil)
        }
      },
    )
  })
}

/// An optional value. The format is `option.<item format>`. `None` is
/// written `none` and `Some(x)` is written `some.` followed by the item's
/// own encoding of `x`.
pub fn option(item: Codec(a)) -> Codec(Option(a)) {
  coding.compound("option." <> coding.format(item), fn() {
    Ways(
      fn(value) {
        case value {
          None -> coding.written("none")
          Some(x) -> prefixed("some.", coding.encode(item, x))
        }
      },
      fn(s) {
        case s {
          "none" -> Ok(None)
          "some." <> body -> result.map(coding.decode(item, body), Some)
          _ -> Error(Nil)
        }
      },
    )
  })
}

fn prefixed(prefix: String, body: Written) -> Written {
  Written(prefix <> body.text, coding.written(prefix).storable && body.storable)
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
  Tagged(tag: String, body: Written)
}

pub fn tag(variant: Variant(a, p), payload: p) -> Tagged(a) {
  Tagged(variant.tag, coding.encode(variant.payload, payload))
}

/// A case as the decoder sees it, whatever its payload type.
pub opaque type Case(a) {
  Case(tag: String, format: String, decode: fn(String) -> Result(a, Nil))
}

pub fn case_of(variant: Variant(a, p)) -> Case(a) {
  Case(variant.tag, coding.format(variant.payload), fn(body) {
    result.map(coding.decode(variant.payload, body), variant.build)
  })
}

/// A custom type whose cases carry payloads. The encoder is one exhaustive
/// `case` that tags each value with its declared variant, so the compiler
/// checks that every constructor is encoded; the decoder is derived from
/// the listed cases, so no case is written twice.
///
/// The format is `variants.` followed by a JSON array of `[tag, payload
/// format]` pairs in the listed order, so renaming, reordering, adding or
/// removing a case, or changing a payload, changes the contract and takes a new
/// `context.revision`. A new case is the first choice for a command that
/// changes: the text of the others stays as it was, so what is recorded or
/// pending is read as before. A value is written as its tag, then `.` and the
/// payload's encoding unless that is empty: `dot`, `circle.3`.
///
/// What the types cannot check is refused by the round-trip check before
/// anything is written: a value tagged with a variant that is not listed,
/// a tag that repeats an earlier one, and a tag containing `.`.
pub fn variants(cases: List(Case(a)), encode: fn(a) -> Tagged(a)) -> Codec(a) {
  let described =
    json.array(cases, fn(c) {
      json.preprocessed_array([json.string(c.tag), json.string(c.format)])
    })
  coding.compound("variants." <> json.to_string(described), fn() {
    Ways(
      fn(value) {
        let Tagged(tag, body) = encode(value)
        case list.any(cases, fn(c) { c.tag == tag }) {
          False -> coding.written(unlisted)
          True if body.text == "" -> coding.written(tag)
          True -> prefixed(tag <> ".", body)
        }
      },
      fn(s) {
        // An empty payload is written without the separator, so `tag.` is
        // not a second spelling of `tag`.
        use #(tag, body) <- result.try(case coding.split_once(s) {
          Ok(#(_, "")) -> Error(Nil)
          Ok(split) -> Ok(split)
          Error(Nil) -> Ok(#(s, ""))
        })
        use c <- result.try(list.find(cases, fn(c) { c.tag == tag }))
        c.decode(body)
      },
    )
  })
}

/// A command, answer or refusal in the form it was written in. To send an old
/// ID again, send its command as `Previous`, or the answer is `ReusedId`.
pub type Revision(a, b) {
  Previous(a)
  Current(b)
}

/// The first form of a command, answer or refusal that may change later. Wrap
/// its codec in the first release: `upgrade` reads what this wrote. The family
/// stays as it is from then on. A codec of `variants` or `enum` in it may get
/// more cases, each time under a new `context.revision`; any other change of the
/// codec leaves old text unread, and is for `upgrade`.
pub fn initial(family: String, old: Codec(a)) -> Codec(a) {
  coding.compound("revision." <> coding.pack(family, coding.format(old)), fn() {
    Ways(fn(a) { prefixed("1.", coding.encode(old, a)) }, fn(s) {
      case s {
        "1." <> body -> coding.decode(old, body)
        _ -> Error(Nil)
      }
    })
  })
}

/// The next form beside the first, for a text that a new case in `variants`
/// cannot change. What `initial` wrote reads as `Previous`, and is written back
/// byte for byte; the new form is `Current`. Older code does not read it, so this is another format and takes a new
/// `context.revision`: under the old number `open` answers `SchemaChanged`.
pub fn upgrade(
  family: String,
  old: Codec(a),
  next: Codec(b),
) -> Codec(Revision(a, b)) {
  let first = initial(family, old)
  coding.compound(coding.pack(coding.format(first), coding.format(next)), fn() {
    Ways(
      fn(v) {
        case v {
          Previous(a) -> coding.encode(first, a)
          Current(b) ->
            prefixed(
              "2.",
              coding.join(
                coding.written(coding.format(next)),
                coding.encode(next, b),
              ),
            )
        }
      },
      fn(s) {
        case s {
          "2." <> packed -> {
            use #(format, body) <- result.try(coding.unpack(packed))
            case format == coding.format(next) {
              True -> result.map(coding.decode(next, body), Current)
              False -> Error(Nil)
            }
          }
          _ -> result.map(coding.decode(first, s), Previous)
        }
      },
    )
  })
}
