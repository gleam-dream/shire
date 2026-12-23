import gleam/list
import gleam/option.{type Option, None, Some}
import shire/codec.{type Codec}

fn round_trips(c: Codec(a), value: a) -> Nil {
  let assert Ok(text) = codec.encode(c, value)
  let assert Ok(back) = codec.decode(c, text)
  let assert True = back == value
  Nil
}

pub fn list_round_trip_test() -> Nil {
  let texts = codec.list(codec.text)
  list.each(
    [[], [""], ["", ""], ["a"], ["a", "b.c", "", "é"], ["."]],
    round_trips(texts, _),
  )
  let assert "list.text" = codec.format(texts)
  let assert Ok("") = codec.encode(texts, [])
  let assert Ok(".") = codec.encode(texts, [""])
  let assert Ok("YQ.Yg.") = codec.encode(texts, ["a", "b"])
  // Not canonical, or not framed: refused on decode.
  let assert Error(Nil) = codec.decode(texts, "YQ")
  let assert Error(Nil) = codec.decode(texts, "YQ.Yg")
  let assert Error(Nil) = codec.decode(texts, "!.")
  Nil
}

pub fn option_round_trip_test() -> Nil {
  let maybe = codec.option(codec.integer)
  round_trips(maybe, None)
  round_trips(maybe, Some(0))
  round_trips(maybe, Some(-7))
  let assert "option.integer" = codec.format(maybe)
  let assert Ok("none") = codec.encode(maybe, None)
  let assert Ok("some.12") = codec.encode(maybe, Some(12))
  let assert Error(Nil) = codec.decode(maybe, "some.x")
  let assert Error(Nil) = codec.decode(maybe, "")
  // Option of option keeps both levels apart.
  let nested = codec.option(codec.option(codec.text))
  list.each([None, Some(None), Some(Some("")), Some(Some("none"))], fn(v) {
    round_trips(nested, v)
  })
  Nil
}

type Colour {
  Plain
  Rgb(Int, Int, Int)
}

type Shape {
  Dot
  Circle(radius: Int)
  Label(text: String, at: #(Int, Int))
  Group(members: List(Option(Colour)), name: Option(String))
  /// Never listed in the codec below.
  Ghost
}

fn colour() -> Codec(Colour) {
  let plain = codec.constant("plain", Plain)
  let rgb =
    codec.variant(
      "rgb",
      codec.pair(codec.integer, codec.pair(codec.integer, codec.integer)),
      fn(p) { Rgb(p.0, p.1.0, p.1.1) },
    )
  codec.variants([codec.case_of(plain), codec.case_of(rgb)], fn(c) {
    case c {
      Plain -> codec.tag(plain, Nil)
      Rgb(r, g, b) -> codec.tag(rgb, #(r, #(g, b)))
    }
  })
}

fn shape() -> Codec(Shape) {
  let dot = codec.constant("dot", Dot)
  let circle = codec.variant("circle", codec.integer, Circle)
  let label =
    codec.variant(
      "label",
      codec.pair(codec.text, codec.pair(codec.integer, codec.integer)),
      fn(p) { Label(p.0, p.1) },
    )
  let ghost = codec.constant("ghost", Ghost)
  let group =
    codec.variant(
      "group",
      codec.pair(codec.list(codec.option(colour())), codec.option(codec.text)),
      fn(p) { Group(p.0, p.1) },
    )
  codec.variants(
    [
      codec.case_of(dot),
      codec.case_of(circle),
      codec.case_of(label),
      codec.case_of(group),
    ],
    fn(s) {
      case s {
        Dot -> codec.tag(dot, Nil)
        Circle(r) -> codec.tag(circle, r)
        Label(text, at) -> codec.tag(label, #(text, at))
        Group(members, name) -> codec.tag(group, #(members, name))
        // Tagged with a variant the codec does not list.
        Ghost -> codec.tag(ghost, Nil)
      }
    },
  )
}

pub fn variants_round_trip_test() -> Nil {
  let c = shape()
  list.each(
    [
      Dot,
      Circle(3),
      Label("", #(0, -1)),
      Label("a.b", #(1, 2)),
      Group([], None),
      Group([None, Some(Plain), Some(Rgb(1, 2, 3))], Some("")),
    ],
    round_trips(c, _),
  )
  let assert Ok("dot") = codec.encode(c, Dot)
  let assert Ok("circle.3") = codec.encode(c, Circle(3))
  // A payload-free variant has one spelling only.
  let assert Ok(Dot) = codec.decode(c, "dot")
  let assert Error(Nil) = codec.decode(c, "dot.")
  let assert Error(Nil) = codec.decode(c, "square.1")
  let assert Error(Nil) = codec.decode(c, "circle.x")
  Nil
}

/// The `.` after the tag and a combining character are one grapheme.
pub fn a_payload_may_begin_with_a_combining_character_test() -> Nil {
  let label = codec.variant("label", codec.text, fn(s) { s })
  let c = codec.variants([codec.case_of(label)], codec.tag(label, _))
  use text <- list.each([
    "\u{301}abc", "\u{fe0f}hello", "\u{200d}hello", "\u{93f}x", "\u{1f3fd}",
  ])
  round_trips(codec.text, text)
  let assert Ok(written) = codec.encode(c, text)
  assert written == "label." <> text
  round_trips(c, text)
  round_trips(codec.option(codec.text), Some(text))
  round_trips(codec.list(c), [text, text])
  round_trips(codec.pair(c, codec.text), #(text, text))
}

pub fn variants_refuse_unlisted_value_test() -> Nil {
  let c = shape()
  let assert Error(Nil) = codec.encode(c, Ghost)
  // Also when the unlisted value is nested in a list or an option.
  let assert Error(Nil) = codec.encode(codec.list(c), [Dot, Ghost])
  let assert Error(Nil) = codec.encode(codec.option(c), Some(Ghost))
  Nil
}

pub fn variants_refuse_duplicate_and_dotted_tags_test() -> Nil {
  let first = codec.variant("n", codec.integer, Circle)
  let second = codec.variant("n", codec.text, fn(s) { Label(s, #(0, 0)) })
  let dotted = codec.constant("a.b", Dot)
  let c =
    codec.variants(
      [codec.case_of(first), codec.case_of(second), codec.case_of(dotted)],
      fn(s) {
        case s {
          Circle(r) -> codec.tag(first, r)
          Label(t, _) -> codec.tag(second, t)
          _ -> codec.tag(dotted, Nil)
        }
      },
    )
  round_trips(c, Circle(1))
  // The second case can never be told apart from the first.
  let assert Error(Nil) = codec.encode(c, Label("x", #(0, 0)))
  // A tag that contains the separator cannot be read back.
  let assert Error(Nil) = codec.encode(c, Dot)
  Nil
}

pub fn unlisted_enum_inside_collections_test() -> Nil {
  let c = codec.enum([#("a", 1), #("b", 2)])
  round_trips(codec.list(c), [1, 2, 1])
  let assert Error(Nil) = codec.encode(codec.list(c), [1, 3])
  let assert Error(Nil) = codec.encode(codec.option(c), Some(3))
  Nil
}

/// Formats are durable contracts: these exact strings are recorded in
/// table shapes and address contracts, and must not change by accident.
pub fn format_stability_test() -> Nil {
  let assert "list.pair.aW50ZWdlcg.dGV4dA" =
    codec.format(codec.list(codec.pair(codec.integer, codec.text)))
  let assert "option.list.text" =
    codec.format(codec.option(codec.list(codec.text)))
  let assert "list.option.boolean" =
    codec.format(codec.list(codec.option(codec.boolean)))
  let c =
    codec.variants(
      [
        codec.case_of(codec.constant("dot", Dot)),
        codec.case_of(codec.variant("circle", codec.integer, Circle)),
        codec.case_of(
          codec.variant(
            "group",
            codec.pair(codec.list(codec.text), codec.option(codec.text)),
            fn(_) { Dot },
          ),
        ),
      ],
      fn(_) { codec.tag(codec.constant("dot", Dot), Nil) },
    )
  let assert "variants.[[\"dot\",\"unit\"],[\"circle\",\"integer\"],[\"group\",\"pair.bGlzdC50ZXh0.b3B0aW9uLnRleHQ\"]]" =
    codec.format(c)
  // Renaming a tag, changing a payload or reordering cases changes it.
  let renamed =
    codec.variants([codec.case_of(codec.constant("point", Dot))], fn(_) {
      codec.tag(codec.constant("point", Dot), Nil)
    })
  let assert True = codec.format(renamed) != codec.format(c)
  let assert "variants.[[\"point\",\"unit\"]]" = codec.format(renamed)
  Nil
}

type Money {
  Money(cents: Int)
}

pub fn map_keeps_the_base_encoding_under_its_own_format_test() -> Nil {
  let money =
    codec.map(
      codec.integer,
      format: "money.cents",
      into: fn(m: Money) { m.cents },
      from: fn(n) {
        case n >= 0 {
          True -> Ok(Money(n))
          False -> Error(Nil)
        }
      },
    )
  let assert "money.cents" = codec.format(money)
  let assert Ok("125") = codec.encode(money, Money(125))
  let assert Ok(Money(7)) = codec.decode(money, "7")
  // A base value `from` refuses is neither read nor written.
  let assert Error(Nil) = codec.decode(money, "-1")
  let assert Error(Nil) = codec.encode(money, Money(-1))
  // A non-canonical spelling of the base is refused.
  let assert Error(Nil) = codec.decode(money, "+7")
  Nil
}

pub fn custom_writes_only_what_round_trips_test() -> Nil {
  let shout =
    codec.custom(
      format: "shout",
      encode: fn(s: String) { s <> "!" },
      decode: fn(s) {
        case s {
          "" -> Error(Nil)
          _ -> Ok(s)
        }
      },
    )
  let assert "shout" = codec.format(shout)
  // "a!" decodes to "a!", not "a": the codec is lossy, so nothing is written.
  let assert Error(Nil) = codec.encode(shout, "a")
  Nil
}

type Status {
  Open
  Paid
  Void
}

pub fn enum_codec_test() -> Nil {
  let status = codec.enum([#("open", Open), #("paid", Paid)])
  let assert Ok("paid") = codec.encode(status, Paid)
  let assert Ok(Open) = codec.decode(status, "open")
  let assert Error(Nil) = codec.decode(status, "void")
  // A variant left out of the list cannot be written.
  let assert Error(Nil) = codec.encode(status, Void)
  // Tags are part of the durable format.
  let renamed = codec.enum([#("open", Open), #("settled", Paid)])
  let assert True = codec.format(status) != codec.format(renamed)
  Nil
}

/// PostgreSQL stores no NUL in a text. One inside a part is written in
/// base64, so only the codecs of the parts can see it.
pub fn a_nul_is_refused_at_any_depth_test() -> Nil {
  let nul = "a\u{0000}b"
  let pairs = codec.pair(codec.text, codec.integer)
  let tagged =
    codec.variant("t", codec.pair(codec.integer, codec.text), fn(p) { p })
  let variants =
    codec.variants([codec.case_of(tagged)], fn(v) { codec.tag(tagged, v) })
  let named = codec.variant(nul, codec.integer, fn(n) { n })
  let badly =
    codec.variants([codec.case_of(named)], fn(v) { codec.tag(named, v) })
  assert codec.encode(badly, 1) == Error(Nil)
  let own =
    codec.custom(format: "own", encode: fn(s) { s }, decode: fn(s) { Ok(s) })
  let mapped =
    codec.map(
      pairs,
      format: "mapped",
      into: fn(s) { #(s, 1) },
      from: fn(p: #(String, Int)) { Ok(p.0) },
    )
  assert codec.encode(codec.text, nul) == Error(Nil)
  assert codec.encode(own, nul) == Error(Nil)
  assert codec.encode(pairs, #(nul, 1)) == Error(Nil)
  assert codec.encode(codec.pair(codec.integer, own), #(1, nul)) == Error(Nil)
  assert codec.encode(codec.list(codec.text), ["a", nul]) == Error(Nil)
  assert codec.encode(codec.option(pairs), Some(#(nul, 1))) == Error(Nil)
  assert codec.encode(variants, #(1, nul)) == Error(Nil)
  assert codec.encode(mapped, nul) == Error(Nil)
  assert codec.encode(codec.initial("f", pairs), #(nul, 1)) == Error(Nil)
  let both = codec.upgrade("f", pairs, codec.list(pairs))
  assert codec.encode(both, codec.Previous(#(nul, 1))) == Error(Nil)
  assert codec.encode(both, codec.Current([#(nul, 1)])) == Error(Nil)
  assert codec.encode(codec.list(codec.list(pairs)), [[], [#(nul, 1)]])
    == Error(Nil)
}

/// `open` compares format names, so an upgraded codec has one of its own, and
/// another next form is another format.
pub fn upgraded_format_test() {
  let first = codec.initial("f", codec.text)
  let upgraded = codec.upgrade("f", codec.text, codec.integer)
  assert codec.format(upgraded) != codec.format(first)
  assert codec.format(upgraded)
    != codec.format(codec.upgrade("f", codec.text, codec.unit))
  // The text of the first form stays as it was.
  let assert Ok(old) = codec.encode(first, "x")
  assert codec.encode(upgraded, codec.Previous("x")) == Ok(old)
  assert codec.decode(upgraded, old) == Ok(codec.Previous("x"))
}

/// The words that a term has in another process. A copy keeps no sharing.
@external(erlang, "erts_debug", "flat_size")
fn copied(term: a) -> Int

/// That size after so many steps around a codec.
fn around(steps: Int, step: fn(Codec(String)) -> Codec(String)) -> Int {
  let c = {
    use c, _ <- list.fold(list.repeat(Nil, steps), codec.text)
    step(c)
  }
  copied(c)
}

fn back(
  codec: Codec(a),
  into: fn(String) -> a,
  from: fn(a) -> Result(String, Nil),
) -> Codec(String) {
  codec.map(codec, format: "back", into:, from:)
}

/// A worker gives its store, and so every codec in it, to each process that it
/// starts. A codec that kept a part twice would double with each step.
pub fn a_codec_holds_its_parts_once_test() {
  let first = fn(pair: #(String, String)) { Ok(pair.0) }
  let steps = [
    fn(c) { back(codec.pair(c, codec.text), fn(s) { #(s, s) }, first) },
    fn(c) { back(codec.pair(codec.text, c), fn(s) { #(s, s) }, first) },
    fn(c) { back(codec.list(c), fn(s) { [s] }, list.first) },
    fn(c) { back(codec.option(c), Some, option.to_result(_, Nil)) },
    codec.initial("f", _),
    fn(c) {
      use _ <- back(codec.upgrade("f", c, codec.text), codec.Previous)
      Error(Nil)
    },
    fn(c) {
      use _ <- back(codec.upgrade("f", codec.text, c), codec.Current)
      Error(Nil)
    },
  ]
  list.each(steps, fn(step) {
    assert around(10, step) < 3 * around(5, step)
  })
}

/// The caller's encoder and the list of its cases both name the variants, so a
/// custom type inside another one is there twice, and no more than that.
pub fn a_variant_is_held_twice_test() {
  let step = fn(c) {
    let it = codec.variant("it", c, fn(s) { s })
    codec.variants([codec.case_of(it)], codec.tag(it, _))
  }
  assert around(8, step) < 12 * around(5, step)
}
