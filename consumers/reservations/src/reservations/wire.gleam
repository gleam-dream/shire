//// Codec helpers this consumer had to write: Folio's codec module offers
//// text, integer, boolean, unit, pair and enum, but nothing for a list or
//// for a variant that carries a payload.

import folio/codec.{type Codec}
import gleam/dynamic/decode
import gleam/int
import gleam/json
import gleam/list
import gleam/result

/// A value written as a flat JSON array of strings. Each type supplies
/// both directions by hand; the compiler checks neither against the other.
pub fn fields(
  format: String,
  to: fn(a) -> List(String),
  from: fn(List(String)) -> Result(a, Nil),
) -> Codec(a) {
  codec.Codec(
    format,
    fn(value) { json.to_string(json.array(to(value), json.string)) },
    fn(text) {
      json.parse(text, decode.list(decode.string))
      |> result.replace_error(Nil)
      |> result.try(from)
    },
  )
}

/// A list of values of one codec. The element format is part of the name.
pub fn list(element: Codec(a)) -> Codec(List(a)) {
  codec.Codec(
    "list." <> element.format,
    fn(values) {
      json.to_string(json.array(list.map(values, element.encode), json.string))
    },
    fn(text) {
      json.parse(text, decode.list(decode.string))
      |> result.replace_error(Nil)
      |> result.try(list.try_map(_, element.decode))
    },
  )
}

pub fn int(text: String) -> Result(Int, Nil) {
  int.parse(text)
}
