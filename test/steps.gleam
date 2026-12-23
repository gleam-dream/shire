//// Two contexts for the checks of what follows a turn: messages that keep
//// their order, chains of messages, and deliveries that are refused.
////
//// `go` sends the three steps of its ID, as its second word says. Each `step`
//// here and each `take` there notes its text, refuses one that ends in `no`,
//// and raises on one that ends in `bad`. `spin` sends to itself, `tick` waits
//// a little and then does. `ping` and `pong` send to each other over two links,
//// `ask` asks again whenever `answer` has answered, which it owes if the text
//// begins with `late`, and `ring` announces what `hear` sends back. `answer` and
//// `hear` refuse `denied`, and `ask` refuses what `with` makes of that and of
//// `late unwanted`.

import folio/codec
import folio/context
import folio/event.{type Event}
import folio/link.{type Link}
import folio/port.{type Memory, type Port, type Postgres}
import folio/workflow.{type Address, type Outlet}
import gleam/dynamic/decode as d
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import pog

pub type Near(mode) {
  Near(
    definition: context.Definition(mode),
    go: Address(#(String, String), Nil, Nil),
    step: Address(String, Nil, String),
    /// How often it sends to itself, or for ever below zero.
    spin: Address(#(String, Int), Nil, Nil),
    /// The same by a deadline, so many milliseconds from its turn.
    tick: Address(#(String, #(Int, Int)), Nil, Nil),
    ping: Address(String, Nil, Nil),
    ask: Address(String, Nil, Nil),
    ring: Address(#(String, Int), Nil, Nil),
    out: Outlet(String),
    pings: Outlet(String),
    asks: Outlet(String),
    rang: Event(#(String, Int)),
  )
}

pub type Far(mode) {
  Far(
    definition: context.Definition(mode),
    take: Address(String, Nil, String),
    pong: Address(String, Nil, Nil),
    /// And whether to settle what it owes.
    answer: Address(#(String, Bool), Nil, Nil),
    hear: Address(#(String, Int), Nil, Nil),
    pongs: Outlet(String),
    rings: Outlet(#(String, Int)),
  )
}

/// Whether the text was noted.
pub type Notes(mode) =
  Port(mode, String, Bool, Nil, String)

fn plain(ctx, name, command, key) {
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
  choosing(address, fn(_) { workflow.Accept(Nil, Nil) }, react)
}

fn choosing(address, decide, react) {
  workflow.define(
    address,
    port.none() |> port.recorded(state: codec.unit, facts: codec.unit),
    decide: fn(_, _, command, _) { decide(command) },
    evolve: fn(_, _) { Nil },
    react: fn(s, now) { react(s.command, now) },
  )
}

fn unless(denied: Bool) {
  case denied {
    True -> workflow.Refuse(Nil)
    False -> workflow.Accept(Nil, Nil)
  }
}

fn noting(ctx, name, notes: Notes(mode)) {
  let #(ctx, address) =
    workflow.apart(
      ctx,
      name,
      identity: codec.text,
      command: codec.text,
      key: fn(text) { text },
      answer: codec.unit,
      refusal: codec.text,
    )
  let member =
    workflow.define(
      address,
      port.recorded(notes, state: codec.boolean, facts: codec.unit),
      decide: fn(_, _, text, _) {
        case string.ends_with(text, "no"), string.ends_with(text, "bad") {
          True, _ -> workflow.Refuse("a name")
          _, True -> panic as "bad"
          _, _ -> workflow.Accept(Nil, text)
        }
      },
      evolve: fn(_, _) { True },
      react: fn(_, _) { [] },
    )
  #(context.workflow(ctx, member), address)
}

pub fn near(notes: Notes(mode)) -> Near(mode) {
  let ctx = context.new("near") |> context.revision(1)
  let #(ctx, out) = workflow.outlet(ctx, "out", codec.text)
  let #(ctx, pings) = workflow.outlet(ctx, "pings", codec.text)
  let #(ctx, step) = noting(ctx, "step", notes)
  let #(ctx, go) =
    plain(ctx, "go", codec.pair(codec.text, codec.text), fn(c) { c.0 })
  let #(ctx, spin) =
    plain(ctx, "spin", codec.pair(codec.text, codec.integer), fn(c) { c.0 })
  let #(ctx, tick) =
    plain(
      ctx,
      "tick",
      codec.pair(codec.text, codec.pair(codec.integer, codec.integer)),
      fn(c) { c.0 },
    )
  let #(ctx, again) = workflow.deadline(ctx, "again", of: tick, to: tick)
  let #(ctx, ping) = plain(ctx, "ping", codec.text, fn(text) { text })
  let #(ctx, asks) = workflow.outlet(ctx, "asks", codec.text)
  let #(ctx, ask) = plain(ctx, "ask", codec.text, fn(text) { text })
  let #(ctx, rang) =
    event.declare(ctx, "rang", command: ringing(), key: fn(c) {
      c.0 <> " " <> int.to_string(c.1)
    })
  let #(ctx, ring) = plain(ctx, "ring", ringing(), fn(c) { c.0 })
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      doing(go, fn(command, _) {
        let #(id, how) = command
        case how {
          "loose" -> [
            workflow.send(step, id <> " 1"),
            workflow.send(step, id <> " 2"),
            workflow.send(step, id <> " 3"),
          ]
          "line" -> [
            workflow.in_order([
              workflow.send(step, id <> " 1"),
              workflow.send(step, id <> " 2"),
              workflow.send(step, id <> " 3"),
            ]),
          ]
          "across" -> [
            workflow.in_order([
              workflow.publish(out, id <> " 1"),
              workflow.send(step, id <> " 2"),
              workflow.publish(out, id <> " 3"),
            ]),
          ]
          // Each waits for one in the other queue.
          "to and fro" -> {
            let all = {
              use all, i <- int.range(from: 20, to: 0, with: [])
              let text = id <> " " <> int.to_string(i)
              [workflow.publish(out, text), workflow.send(step, text), ..all]
            }
            [workflow.in_order(all)]
          }
          // Nobody takes the first of these, `there` or here.
          "stuck there" -> [
            workflow.in_order([
              workflow.publish(out, id <> " bad"),
              workflow.send(step, id <> " 2"),
              workflow.publish(out, id <> " 3"),
            ]),
            workflow.send(step, id <> " beside"),
          ]
          "refused" -> [
            workflow.send(step, id <> " no"),
            workflow.publish(out, id <> " no"),
            workflow.publish(out, id <> " yes"),
          ]
          _ -> [
            workflow.in_order([
              workflow.send(step, id <> " bad"),
              workflow.publish(out, id <> " 2"),
              workflow.send(step, id <> " 3"),
            ]),
            workflow.publish(out, id <> " beside"),
          ]
        }
      }),
    )
    |> context.workflow(
      doing(spin, fn(command, _) {
        case command {
          #(_, 0) -> []
          #(id, left) -> [workflow.send(spin, #(id, left - 1))]
        }
      }),
    )
    |> context.workflow(
      doing(tick, fn(command, now) {
        case command {
          #(_, #(0, _)) -> []
          #(id, #(left, ms)) -> [
            workflow.arm(
              again,
              #(id, #(left - 1, ms)),
              due: timestamp.add(now, duration.milliseconds(ms)),
            ),
          ]
        }
      }),
    )
    |> context.workflow(
      doing(ping, fn(text, _) { [workflow.publish(pings, text)] }),
    )
    |> context.workflow(
      choosing(ask, fn(text) { unless(text == "unwanted") }, fn(text, _) {
        [workflow.publish(asks, text)]
      }),
    )
    |> context.workflow(
      doing(ring, fn(command, _) { [event.announce(rang, command)] }),
    )
    |> context.build
  Near(
    definition:,
    go:,
    step:,
    spin:,
    tick:,
    ping:,
    ask:,
    ring:,
    out:,
    pings:,
    asks:,
    rang:,
  )
}

fn ringing() {
  codec.pair(codec.text, codec.integer)
}

pub fn far(notes: Notes(mode)) -> Far(mode) {
  let ctx = context.new("far") |> context.revision(1)
  let #(ctx, pongs) = workflow.outlet(ctx, "pongs", codec.text)
  let #(ctx, take) = noting(ctx, "take", notes)
  let #(ctx, pong) = plain(ctx, "pong", codec.text, fn(text) { text })
  let #(ctx, answer) =
    plain(ctx, "answer", codec.pair(codec.text, codec.boolean), fn(c) { c.0 })
  let #(ctx, rings) = workflow.outlet(ctx, "rings", ringing())
  let #(ctx, hear) = plain(ctx, "hear", ringing(), fn(c) { c.0 })
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      doing(pong, fn(text, _) { [workflow.publish(pongs, text)] }),
    )
    |> context.workflow(
      choosing(
        hear,
        fn(command: #(String, Int)) { unless(command.0 == "denied") },
        fn(command: #(String, Int), _) {
          [workflow.publish(rings, #(command.0, command.1 + 1))]
        },
      ),
    )
    |> context.workflow(
      choosing(
        answer,
        fn(command) {
          case command {
            #(_, True) ->
              workflow.Settle(owed: Ok(Nil), answer: Nil, change: Nil)
            #("late" <> _, False) -> workflow.Owe(Nil)
            #("denied", False) -> workflow.Refuse(Nil)
            _ -> workflow.Accept(Nil, Nil)
          }
        },
        fn(command, _) {
          case command {
            #("late" <> _ as text, False) -> [
              workflow.send(answer, #(text, True)),
            ]
            _ -> []
          }
        },
      ),
    )
    |> context.build
  Far(definition:, take:, pong:, answer:, hear:, pongs:, rings:)
}

/// Those of `near`, and those of `far`.
pub fn links(near: Near(m), far: Far(n)) -> #(List(Link), List(Link)) {
  let command = fn(text) { text }
  #(
    [
      link.forward(from: near.out, to: far.take, command:),
      link.forward(from: near.pings, to: far.pong, command:),
      link.request(
        from: near.asks,
        to: far.answer,
        command: fn(text) { #(text, False) },
        reply: near.ask,
        with: fn(text, _) {
          case text {
            "denied" | "late unwanted" -> "unwanted"
            _ -> text
          }
        },
      ),
      event.subscribe(near.rang, "far", to: far.hear, command: fn(c) { c }),
    ],
    [
      link.forward(from: far.pongs, to: near.ping, command:),
      link.forward(from: far.rings, to: near.ring, command: fn(c) { c }),
    ],
  )
}

// --- the notes -------------------------------------------------------------

/// Newest first.
pub fn in_memory() -> Notes(Memory(List(String))) {
  port.memory(
    load: fn(notes, text) { #(list.contains(notes, text), Nil) },
    save: fn(notes, step: port.Step(String, Bool, String)) {
      [step.change, ..notes]
    },
  )
}

/// One for all contexts of a database, so that their notes have one order.
pub const numbers = "CREATE SEQUENCE public.numbers"

pub fn table(context: String) -> String {
  "CREATE TABLE "
  <> context
  <> ".notes (n bigint DEFAULT nextval('public.numbers'), text text COLLATE \"C\" PRIMARY KEY)"
}

pub fn on_postgres() -> Notes(Postgres) {
  port.postgres(
    load: fn(db, text) {
      port.one(db, fn(conn) {
        pog.query("SELECT EXISTS (SELECT FROM notes WHERE text = $1::text)")
        |> pog.parameter(pog.text(text))
        |> pog.returning(d.at([0], d.bool))
        |> pog.execute(conn)
      })
      |> result.map(fn(noted) { #(noted, Nil) })
    },
    save: fn(db, step: port.Step(String, Bool, String)) {
      port.wrote(db, rows: 1, query: fn(conn) {
        pog.query("INSERT INTO notes (text) VALUES ($1)")
        |> pog.parameter(pog.text(step.change))
        |> pog.execute(conn)
      })
    },
  )
}
