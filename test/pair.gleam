//// Two contexts for the checks of links, without data of their own: what a
//// turn does follows from its command, so one definition serves both stores.
////
//// `asker` publishes a question, and `helper` answers it by its first word:
//// `yes` is accepted, `no` refused, `owe` owed, and `raise` raises. The
//// question `unwanted` gets a reply that the asker refuses. The link itself
//// raises on `unmappable`, and in the reply on `unspeakable`.

import folio/codec
import folio/context
import folio/link.{type Link}
import folio/port
import folio/workflow.{type Address, type Outlet}
import gleam/string

pub type Asker(mode) {
  Asker(
    definition: context.Definition(mode),
    ask: Address(String, Nil, Nil),
    tell: Address(String, Nil, Nil),
    told: Address(#(String, String), Nil, String),
    questions: Outlet(String),
    news: Outlet(String),
  )
}

pub type Helper(mode) {
  Helper(
    definition: context.Definition(mode),
    answer: Address(String, Int, String),
  )
}

fn by_text(ctx, name) {
  workflow.apart(
    ctx,
    name,
    identity: codec.text,
    key: fn(text) { text },
    command: codec.text,
    answer: codec.unit,
    refusal: codec.unit,
  )
}

fn publishing(address, outlet) {
  workflow.define(
    address,
    port.none(),
    decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
    evolve: fn(_, _) { Nil },
    react: fn(s, _) { [workflow.publish(outlet, s.command)] },
  )
}

pub fn asker() -> Asker(mode) {
  asker_in("asker")
}

/// The same in a context of this name.
pub fn asker_in(name: String) -> Asker(mode) {
  let ctx = context.new(name) |> context.revision(1)
  let #(ctx, questions) = workflow.outlet(ctx, "questions", codec.text)
  let #(ctx, news) = workflow.outlet(ctx, "news", codec.text)
  let #(ctx, ask) = by_text(ctx, "ask")
  let #(ctx, tell) = by_text(ctx, "tell")
  let #(ctx, told) =
    workflow.apart(
      ctx,
      "told",
      identity: codec.text,
      key: fn(reply: #(String, String)) { reply.0 },
      command: codec.pair(codec.text, codec.text),
      answer: codec.unit,
      refusal: codec.text,
    )
  let telling =
    workflow.define(
      told,
      port.none(),
      decide: fn(_, _, reply: #(String, String), _) {
        case reply.0 {
          "yes unwanted" -> workflow.Refuse("unwanted")
          _ -> workflow.Accept(Nil, Nil)
        }
      },
      evolve: fn(_, _) { Nil },
      react: fn(_, _) { [] },
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(publishing(ask, questions))
    |> context.workflow(publishing(tell, news))
    |> context.workflow(telling)
    |> context.build
  Asker(definition:, ask:, tell:, told:, questions:, news:)
}

pub fn helper() -> Helper(mode) {
  helper_in("helper")
}

pub fn helper_in(name: String) -> Helper(mode) {
  helper_at(name, 1)
}

/// The same at this release.
pub fn helper_at(name: String, revision: Int) -> Helper(mode) {
  let ctx = context.new(name) |> context.revision(revision)
  let #(ctx, answer) =
    workflow.apart(
      ctx,
      "answer",
      identity: codec.text,
      key: fn(text) { text },
      command: codec.text,
      answer: codec.integer,
      refusal: codec.text,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        answer,
        port.none(),
        decide: fn(_, _, question, _) {
          case question {
            "no" <> _ -> workflow.Refuse("no")
            "owe" <> _ -> workflow.Owe(Nil)
            "raise" <> _ -> panic as "the helper raises"
            _ -> workflow.Accept(string.length(question), Nil)
          }
        },
        evolve: fn(_, _) { Nil },
        react: fn(_, _) { [] },
      ),
    )
    |> context.build
  Helper(definition:, answer:)
}

/// A question goes to the helper, and what came of it back to `told`.
pub fn questions(asker: Asker(m), helper: Helper(n)) -> Link {
  link.request(
    from: asker.questions,
    to: helper.answer,
    command: mapped,
    reply: asker.told,
    with: fn(question, outcome) {
      let assert True = question != "yes unspeakable"
      #(question, string.inspect(outcome))
    },
  )
}

/// News goes to the helper too, and nothing comes back.
pub fn news(asker: Asker(m), helper: Helper(n)) -> Link {
  link.forward(from: asker.news, to: helper.answer, command: mapped)
}

fn mapped(text: String) -> String {
  let assert True = text != "yes unmappable"
  text
}
