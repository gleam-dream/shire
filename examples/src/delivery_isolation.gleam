//// One item must not stop the healthy work around it, on one worker.
////
//// A command whose decoder raises, or whose key function raises, gets a
//// lane of its own and is quarantined by the counted-failure path while the
//// rest of its page and the pages after it are delivered.

import adversity_support as s
import check
import folio/codec
import folio/context
import folio/data
import folio/runtime
import folio/storage
import folio/workflow
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{Some}
import pog

// More than one page of 16, so healthy work sits inside and beyond the
// page that holds the poison.
const healthy = 24

fn keys(prefix: String) -> List(String) {
  s.range(1, healthy)
  |> list.map(fn(i) { prefix <> string_pad(i) })
}

fn string_pad(i: Int) -> String {
  case i < 10 {
    True -> "0" <> int.to_string(i)
    False -> int.to_string(i)
  }
}

/// R4: a decoder and a key function that raise for one stored command.
fn raising_callbacks(pool, admin: pog.Connection) -> Nil {
  let schema = "iso_raise"
  let ctx = context.rooted(schema, codec.text)
  let #(ctx, counts) = storage.table(ctx, "counts", codec.text, codec.integer)
  let probe =
    codec.custom(format: "probe", encode: fn(s) { s }, decode: fn(s) {
      case s {
        "decoder-raises" -> panic as "decoder raised"
        _ -> Ok(s)
      }
    })
  let #(ctx, bump) =
    workflow.at(
      ctx,
      "bump",
      key: fn(k) {
        case k {
          "key-raises" -> panic as "key function raised"
          _ -> k
        }
      },
      command: probe,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, kick) =
    workflow.at(
      ctx,
      "kick",
      key: fn(k) { k },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, kicked) = storage.table(ctx, "kicked", codec.text, codec.boolean)
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        kick,
        storage.value(kicked, fn(k) { k }, False),
        decide: fn(_, _, k, _) { workflow.Accept(Nil, k) },
        evolve: fn(_, _) { True },
        react: fn(_, k, _) { [workflow.send(bump, k)] },
      ),
    )
    |> context.workflow(
      workflow.define(
        bump,
        storage.value(counts, fn(k) { k }, 0),
        decide: fn(n, _, _, _) { workflow.Accept(Nil, n + 1) },
        evolve: fn(_, n) { n },
        react: fn(_, _, _) { [] },
      ),
    )
    |> context.build
  let assert Ok(Nil) = runtime.migrate(definition, pool)
  let assert Ok(db) = runtime.open(definition, pool)
  // The two poison items are due first; the healthy ones follow.
  list.each(["poison-a", "poison-b"], fn(k) {
    let assert Ok(#(_, runtime.Accepted(Nil))) = runtime.submit(db, k, kick, k)
  })
  s.sql(
    admin,
    "UPDATE iso_raise.folio_pending SET due=due-1000 WHERE machine='bump'",
  )
  let fine = keys("h")
  list.each(fine, fn(k) {
    let assert Ok(#(_, runtime.Accepted(Nil))) = runtime.submit(db, k, kick, k)
  })
  // Stored commands a release can no longer read: one its decoder raises
  // on, one its key function raises on.
  s.sql(
    admin,
    "UPDATE iso_raise.folio_pending SET command='decoder-raises' WHERE command='poison-a'",
  )
  s.sql(
    admin,
    "UPDATE iso_raise.folio_pending SET command='key-raises' WHERE command='poison-b'",
  )
  let read = data.reader(counts)
  let assert Ok(runner) = runtime.start(db, 5)
  let delivered = fn() {
    list.count(fine, fn(k) { runtime.inspect(db, read(k)) == Ok(Some(1)) })
  }
  let _ = within(fn() { delivered() == healthy }, 10_000)
  s.check(
    delivered() == healthy,
    "healthy work beside a raising decoder and key function was delivered: "
      <> int.to_string(delivered())
      <> " of "
      <> int.to_string(healthy),
  )
  s.until(
    fn() {
      case runtime.backlog(db) {
        Ok(runtime.Backlog(pending: 2, paused: 2, ..)) -> True
        _ -> False
      }
    },
    10_000,
    "both poison items were quarantined",
  )
  let assert Ok(Nil) = runtime.stop(runner.data)
  let assert Ok(quarantined) = runtime.quarantined(db, 10)
  s.check(
    list.all(quarantined, fn(q) { q.failures == 3 && q.reason == "callback" }),
    "each poison item was counted three times as a callback failure",
  )
  io.println(
    "Isolation: a raising decoder and a raising key function were quarantined after 3 counted attempts while "
    <> int.to_string(healthy)
    <> " healthy items inside and beyond their page were delivered once, on one worker",
  )
}

/// Wait up to `ms` for `probe`, and say whether it held.
fn within(probe: fn() -> Bool, ms: Int) -> Bool {
  let deadline = s.millis() + ms
  wait(probe, deadline)
}

fn wait(probe: fn() -> Bool, deadline: Int) -> Bool {
  case probe(), s.millis() > deadline {
    True, _ -> True
    False, True -> False
    False, False -> {
      process.sleep(10)
      wait(probe, deadline)
    }
  }
}

pub fn main() -> Nil {
  let pool = check.connect()
  let admin = pog.named_connection(pool)
  raising_callbacks(pool, admin)
}
