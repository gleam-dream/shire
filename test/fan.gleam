//// One sender and its listeners, for the checks of what one listener does to
//// the others. The contexts have no data of their own.
////
//// `tell` sends its text through every outlet, and `note` only through the
//// first. The last outlet is a request, whose reply goes to `told`. `later`
//// has work of the sender's own, due 10 ms after it.

import gleam/int
import gleam/list
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import pair.{type Helper}
import shire/codec
import shire/context
import shire/link.{type Link}
import shire/port
import shire/workflow.{type Address, type Outlet}

pub type Hub(mode) {
  Hub(
    definition: context.Definition(mode),
    tell: Address(String, Nil, Nil),
    note: Address(String, Nil, Nil),
    later: Address(#(String, Bool), Nil, Nil),
    told: Address(#(String, String), Nil, Nil),
    outlets: List(Outlet(String)),
  )
}

/// A sender with these outlets.
pub fn hub(names: List(String)) -> Hub(mode) {
  let ctx = context.new("hub") |> context.revision(1)
  let #(ctx, outlets) = {
    use ctx, name <- list.map_fold(names, ctx)
    workflow.outlet(ctx, name, codec.text)
  }
  let by_text = fn(ctx, name) {
    by_key(ctx, name, codec.text, fn(text) { text })
  }
  let #(ctx, tell) = by_text(ctx, "tell")
  let #(ctx, note) = by_text(ctx, "note")
  let #(ctx, later) =
    by_key(ctx, "later", codec.pair(codec.text, codec.boolean), fn(c) { c.0 })
  let #(ctx, told) =
    by_key(ctx, "told", codec.pair(codec.text, codec.text), fn(c) { c.0 })
  let #(ctx, last) = workflow.deadline(ctx, "later", of: later, to: later)
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      doing(tell, fn(text, _) { list.map(outlets, workflow.publish(_, text)) }),
    )
    |> context.workflow(
      doing(note, fn(text, _) {
        list.take(outlets, 1) |> list.map(workflow.publish(_, text))
      }),
    )
    |> context.workflow(
      doing(later, fn(command, now) {
        case command {
          #(id, True) -> [
            workflow.arm(
              last,
              #(id, False),
              due: timestamp.add(now, duration.milliseconds(10)),
            ),
          ]
          _ -> []
        }
      }),
    )
    |> context.workflow(doing(told, fn(_, _) { [] }))
    |> context.build
  Hub(definition:, tell:, note:, later:, told:, outlets:)
}

fn by_key(ctx, name, command, key) {
  workflow.apart(
    ctx,
    name,
    identity: codec.text,
    command:,
    key:,
    answer: codec.unit,
    refusal: codec.unit,
  )
}

fn doing(address, react) {
  workflow.define(
    address,
    port.none(),
    decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
    evolve: fn(_, _) { Nil },
    react: fn(s, now) { react(s.command, now) },
  )
}

/// The link of each outlet to its listener.
pub fn links(hub: Hub(m), listeners: List(Helper(n))) -> List(Link) {
  let last = list.length(hub.outlets) - 1
  use #(outlet, listener), n <- list.index_map(list.zip(hub.outlets, listeners))
  let command = fn(text) { text }
  case n == last {
    False -> link.forward(from: outlet, to: listener.answer, command:)
    True ->
      link.request(
        from: outlet,
        to: listener.answer,
        command:,
        reply: hub.told,
        with: fn(text, outcome) { #(text, string.inspect(outcome)) },
      )
  }
}

pub fn numbered(prefix: String, n: Int) -> List(String) {
  use i <- list.map(list.repeat(Nil, n) |> list.index_map(fn(_, i) { i + 1 }))
  prefix <> " " <> string.pad_start(int.to_string(i), 5, "0")
}
