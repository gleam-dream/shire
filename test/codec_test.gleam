import folio/codec.{type Codec}
import gleam/list
import gleam/option.{type Option, None, Some}

fn round_trips(c: Codec(a), value: a) -> Nil {
  let assert Ok(text) = codec.verified(c, value)
  let assert Ok(back) = c.decode(text)
  let assert True = back == value
  Nil
}

pub fn list_round_trip_test() -> Nil {
  let texts = codec.list(codec.text)
  list.each(
    [[], [""], ["", ""], ["a"], ["a", "b.c", "", "é\u{0000}"], ["."]],
    round_trips(texts, _),
  )
  let assert "list.text" = texts.format
  let assert "" = texts.encode([])
  let assert "." = texts.encode([""])
  let assert "YQ.Yg." = texts.encode(["a", "b"])
  // Not canonical, or not framed: refused on decode.
  let assert Error(Nil) = texts.decode("YQ")
  let assert Error(Nil) = texts.decode("YQ.Yg")
  let assert Error(Nil) = texts.decode("!.")
  Nil
}

pub fn option_round_trip_test() -> Nil {
  let maybe = codec.option(codec.integer)
  round_trips(maybe, None)
  round_trips(maybe, Some(0))
  round_trips(maybe, Some(-7))
  let assert "option.integer" = maybe.format
  let assert "none" = maybe.encode(None)
  let assert "some.12" = maybe.encode(Some(12))
  let assert Error(Nil) = maybe.decode("some.x")
  let assert Error(Nil) = maybe.decode("")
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
  let assert "dot" = c.encode(Dot)
  let assert "circle.3" = c.encode(Circle(3))
  // A payload-free variant has one spelling only.
  let assert Ok(Dot) = c.decode("dot")
  let assert Error(Nil) = c.decode("dot.")
  let assert Error(Nil) = c.decode("square.1")
  let assert Error(Nil) = c.decode("circle.x")
  Nil
}

pub fn variants_refuse_unlisted_value_test() -> Nil {
  let c = shape()
  let assert Error(Nil) = codec.verified(c, Ghost)
  // Also when the unlisted value is nested in a list or an option.
  let assert Error(Nil) = codec.verified(codec.list(c), [Dot, Ghost])
  let assert Error(Nil) = codec.verified(codec.option(c), Some(Ghost))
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
  let assert Error(Nil) = codec.verified(c, Label("x", #(0, 0)))
  // A tag that contains the separator cannot be read back.
  let assert Error(Nil) = codec.verified(c, Dot)
  Nil
}

pub fn unlisted_enum_inside_collections_test() -> Nil {
  let c = codec.enum([#("a", 1), #("b", 2)])
  round_trips(codec.list(c), [1, 2, 1])
  let assert Error(Nil) = codec.verified(codec.list(c), [1, 3])
  let assert Error(Nil) = codec.verified(codec.option(c), Some(3))
  Nil
}

/// Formats are durable contracts: these exact strings are recorded in
/// table shapes and address contracts, and must not change by accident.
pub fn format_stability_test() -> Nil {
  let assert "list.pair.aW50ZWdlcg.dGV4dA" =
    codec.list(codec.pair(codec.integer, codec.text)).format
  let assert "option.list.text" = codec.option(codec.list(codec.text)).format
  let assert "list.option.boolean" =
    codec.list(codec.option(codec.boolean)).format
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
    c.format
  // Renaming a tag, changing a payload or reordering cases changes it.
  let renamed =
    codec.variants([codec.case_of(codec.constant("point", Dot))], fn(_) {
      codec.tag(codec.constant("point", Dot), Nil)
    })
  let assert True = renamed.format != c.format
  let assert "variants.[[\"point\",\"unit\"]]" = renamed.format
  Nil
}
