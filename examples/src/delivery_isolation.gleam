//// One item must not stop the healthy work around it, on one worker.
////
//// A command whose decoder raises, or whose key function raises, gets a
//// lane of its own and is quarantined by the counted-failure path while the
//// rest of its page and the pages after it are delivered. An outlet
//// receiver answers for itself: asking to retry, rejecting, or failing on
//// its own destination's schema change never drives the source worker.

import adversity_support as s
import check
import delivery_isolation/sql
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/static_supervisor as supervisor
import gleam/result
import gleam/string
import gleam/time/duration
import installed
import pog
import shire/codec
import shire/context
import shire/error
import shire/port.{type Port, type Postgres}
import shire/runtime
import shire/telemetry
import shire/workflow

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

/// The state is how many times the key was bumped.
fn counter() -> Port(Postgres, String, Int, Nil, Int) {
  port.postgres(
    load: fn(db, key) {
      use row <- result.map(port.optional(db, sql.bumps(_, key)))
      case row {
        Some(row) -> #(row.bumps, Nil)
        None -> #(0, Nil)
      }
    },
    save: fn(db, s) {
      port.wrote(db, sql.put_bumps(_, s.command, s.after), rows: 1)
    },
  )
}

/// R4: a decoder and a key function that raise for one stored command.
fn raising_callbacks(pool, admin: pog.Connection) -> Nil {
  let ctx = context.rooted("iso_raise", codec.text) |> context.revision(1)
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
      command: probe,
      key: fn(k) {
        case k {
          "key-raises" -> panic as "key function raised"
          _ -> k
        }
      },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, kick) =
    workflow.at(
      ctx,
      "kick",
      command: codec.text,
      key: fn(k) { k },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        kick,
        port.none(),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
        evolve: fn(_, _) { Nil },
        react: fn(s, _) { [workflow.send(bump, s.command)] },
      ),
    )
    |> context.workflow(
      workflow.define(
        bump,
        counter(),
        decide: fn(n, _, _, _) { workflow.Accept(Nil, n + 1) },
        evolve: fn(_, n) { n },
        react: fn(_, _) { [] },
      ),
    )
    |> context.build
  let db = runtime.checked(installed.open(definition, pool))
  // The two poison items are due first; the healthy ones follow.
  list.each(["poison-a", "poison-b"], fn(k) {
    let assert Ok(#(_, runtime.Accepted(Nil))) = runtime.submit(db, k, kick, k)
  })
  s.sql(
    admin,
    "UPDATE iso_raise.shire_pending SET due=due-1000 WHERE machine='bump'",
  )
  let fine = keys("h")
  list.each(fine, fn(k) {
    let assert Ok(#(_, runtime.Accepted(Nil))) = runtime.submit(db, k, kick, k)
  })
  // Stored commands a release can no longer read: one its decoder raises
  // on, one its key function raises on.
  s.sql(
    admin,
    "UPDATE iso_raise.shire_pending SET command='decoder-raises' WHERE command='poison-a'",
  )
  s.sql(
    admin,
    "UPDATE iso_raise.shire_pending SET command='key-raises' WHERE command='poison-b'",
  )
  let bumped = fn(k) {
    case sql.bumps(admin, k) {
      Ok(pog.Returned(rows: [row], ..)) -> row.bumps
      _ -> 0
    }
  }
  let assert Ok(runner) = runtime.start(db, duration.milliseconds(5))
  let delivered = fn() { list.count(fine, fn(k) { bumped(k) == 1 }) }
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
    list.all(quarantined, fn(q) { q.failures == 3 && q.reason == "raised" }),
    "each poison item was counted three times as a callback failure",
  )
  s.check(list.length(quarantined) == 2, "both poison items paused")
  // Repair the stored commands and resume the same IDs: each is delivered
  // once, under its original work ID.
  s.sql(
    admin,
    "UPDATE iso_raise.shire_pending SET command='poison-a' WHERE command='decoder-raises'",
  )
  s.sql(
    admin,
    "UPDATE iso_raise.shire_pending SET command='poison-b' WHERE command='key-raises'",
  )
  list.each(quarantined, fn(q) {
    let assert Ok(Nil) = runtime.resume(db, q.id)
  })
  let assert Ok(runner) = runtime.start(db, duration.milliseconds(5))
  s.until(
    fn() { bumped("poison-a") == 1 && bumped("poison-b") == 1 },
    10_000,
    "the repaired items were delivered after resume",
  )
  let assert Ok(Nil) = runtime.stop(runner.data)
  list.each(quarantined, fn(q) {
    let assert Ok(Some(_)) = runtime.audit_delivery(db, q.id)
  })
  let assert Ok(runtime.Backlog(pending: 0, ..)) = runtime.backlog(db)
  io.println(
    "Isolation: a raising decoder and a raising key function were quarantined after 3 counted attempts while "
    <> int.to_string(healthy)
    <> " healthy items inside and beyond their page were delivered once, on one worker; repaired and resumed, each was delivered under its original ID",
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

@external(erlang, "delivery_isolation_ffi", "setup")
fn setup() -> Nil

@external(erlang, "delivery_isolation_ffi", "bump")
fn bump(key: String) -> Int

@external(erlang, "delivery_isolation_ffi", "count")
fn count(key: String) -> Int

@external(erlang, "delivery_isolation_ffi", "stop")
fn stop(pid: process.Pid) -> Nil

/// A destination context: each delivered item is one submission, by the
/// outlet's stable ID, so its receipts show what the receiver accepted. It
/// keeps nothing else.
fn destination(pool, name: String) {
  let ctx = context.rooted(name, codec.text)
  let #(ctx, take) =
    workflow.at(
      ctx,
      "take",
      command: codec.text,
      key: fn(k) { k },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        take,
        port.none(),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
        evolve: fn(_, _) { Nil },
        react: fn(_, _) { [] },
      ),
    )
    |> context.build
  #(runtime.checked(installed.open(definition, pool)), take)
}

/// A new source whose outlet carries a failing item, due first, and more
/// than a page of healthy items behind it, all in the outlet's one lane.
fn source(pool, admin: pog.Connection) {
  installed.emptied(pool, "iso_source")
  let ctx = context.rooted("iso_source", codec.text)
  let #(ctx, out) = workflow.outlet(ctx, "out", codec.text)
  let #(ctx, kick) =
    workflow.at(
      ctx,
      "kick",
      command: codec.text,
      key: fn(k) { k },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        kick,
        port.none(),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
        evolve: fn(_, _) { Nil },
        react: fn(s, _) { [workflow.publish(out, s.command)] },
      ),
    )
    |> context.build
  let db = runtime.checked(installed.open(definition, pool))
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(db, "fail", kick, "fail")
  s.sql(
    admin,
    "UPDATE iso_source.shire_pending SET due=due-1000 WHERE machine='out'",
  )
  list.each(keys("h"), fn(k) {
    let assert Ok(#(_, runtime.Accepted(Nil))) = runtime.submit(db, k, kick, k)
  })
  #(db, out)
}

/// Run one worker with an observer for `ms`, and on until `served` holds, then
/// stop it. Returns how many of its calls failed that were no delivery.
fn serve(
  db: runtime.Store(Postgres),
  ms: Int,
  until served: fn() -> Bool,
) -> Int {
  let events = process.new_subject()
  let assert Ok(tree) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(runtime.supervised(
      installed.observed(db, fn(event) {
        case event {
          telemetry.Called(call: telemetry.Upkeep, ending: telemetry.Done, ..) ->
            Nil
          telemetry.Called(call: telemetry.Upkeep, ..)
          | telemetry.PageLost(_) -> process.send(events, Nil)
          _ -> Nil
        }
      }),
      duration.milliseconds(10),
    ))
    |> supervisor.start
  process.sleep(ms)
  wait_for(served, 1500)
  process.unlink(tree.pid)
  stop(tree.pid)
  drain(events, 0)
}

fn wait_for(served: fn() -> Bool, looks: Int) -> Nil {
  case looks == 0 || served() {
    True -> Nil
    False -> {
      process.sleep(20)
      wait_for(served, looks - 1)
    }
  }
}

/// Whether so many items are left, and so many of them paused.
fn left(db: runtime.Store(Postgres), pending: Int, paused: Int) -> Bool {
  case runtime.backlog(db) {
    Ok(runtime.Backlog(pending: n, paused: held, ..)) ->
      n == pending && held == paused
    Error(_) -> False
  }
}

fn drain(events: process.Subject(a), n: Int) -> Int {
  case process.receive(events, 0) {
    Ok(_) -> drain(events, n + 1)
    Error(_) -> n
  }
}

fn healthy_calls(case_: String) -> List(Int) {
  list.map(keys("h"), fn(k) { count(case_ <> ":" <> k) })
}

/// R5: a receiver answers for itself. Asking to be called later, rejecting,
/// or failing because its own destination's schema changed never drives
/// the source poller, and the healthy items behind it keep flowing.
fn receiver_failures(pool, admin: pog.Connection) -> Nil {
  setup()
  // The failing item's receiver keeps asking to be called later.
  let #(db, out) = source(pool, admin)
  let assert Ok(db) =
    runtime.connect(db, out, one_at_a_time_by: fn(_) { "" }, to: fn(_, k, _) {
      let _ = bump("retry:" <> k)
      case k {
        "fail" -> Error(error.RetryLater("not now"))
        _ -> Ok(Nil)
      }
    })
  let unavailable =
    serve(db, 1500, until: fn() { count("retry:fail") >= 3 && left(db, 1, 0) })
  let retried = count("retry:fail")
  s.check(
    list.all(healthy_calls("retry"), fn(n) { n == 1 }),
    "every healthy item behind a receiver asking to retry was delivered once",
  )
  s.check(unavailable == 0, "the source poller stayed available")
  // At a 10 ms poll an item retried without delay is called ~150 times.
  s.check(
    retried >= 3 && retried <= 20,
    "a receiver asking to retry was called again with a growing delay: "
      <> int.to_string(retried)
      <> " calls in 1.5 s and until the third",
  )
  let assert Ok(runtime.Backlog(pending: 1, paused: 0, ..)) =
    runtime.backlog(db)

  // The failing item's receiver rejects it.
  let #(db, out) = source(pool, admin)
  let assert Ok(db) =
    runtime.connect(db, out, one_at_a_time_by: fn(_) { "" }, to: fn(_, k, _) {
      let _ = bump("reject:" <> k)
      case k {
        "fail" -> Error(error.Rejected("no such account"))
        _ -> Ok(Nil)
      }
    })
  let unavailable = serve(db, 1500, until: fn() { left(db, 1, 1) })
  s.check(
    list.all(healthy_calls("reject"), fn(n) { n == 1 }),
    "every healthy item behind a rejecting receiver was delivered once",
  )
  s.check(unavailable == 0, "the source poller stayed available")
  s.check(count("reject:fail") == 3, "a rejection was counted three times")
  let assert Ok([
    runtime.Quarantined(failures: 3, reason: "rejected no such account", ..),
  ]) = runtime.quarantined(db, 10)

  // A real destination schema mismatch: the failing item's destination
  // schema is gone from under its open handle. The receiver maps the
  // destination's fault to its own answer: a destination that cannot serve
  // its handle is an item failure for the operator, not a retry loop.
  let #(dest_ok, take) = destination(pool, "iso_dest_ok")
  let #(dest_gone, take_gone) = destination(pool, "iso_dest_gone")
  s.sql(admin, "ALTER SCHEMA iso_dest_gone RENAME TO iso_dest_moved")
  let ids = process.new_subject()
  let faults = process.new_subject()
  let #(db, out) = source(pool, admin)
  let assert Ok(db) =
    runtime.connect(db, out, one_at_a_time_by: fn(_) { "" }, to: fn(id, k, _) {
      let _ = bump("destination:" <> k)
      let #(target, address) = case k {
        "fail" -> {
          process.send(ids, id)
          #(dest_gone, take_gone)
        }
        _ -> #(dest_ok, take)
      }
      case runtime.submit(target, id, address, k) {
        Ok(_) -> Ok(Nil)
        Error(fault) -> {
          process.send(faults, fault)
          case fault {
            error.Busy | error.Uncertain ->
              Error(error.RetryLater("destination busy"))
            error.SchemaChanged ->
              Error(error.Rejected("destination schema changed"))
            _ -> Error(error.Rejected("destination refused"))
          }
        }
      }
    })
  let unavailable = serve(db, 1500, until: fn() { left(db, 1, 1) })
  s.check(
    list.all(healthy_calls("destination"), fn(n) { n == 1 }),
    "healthy items were delivered beside a destination schema mismatch: "
      <> string.inspect(healthy_calls("destination")),
  )
  s.check(unavailable == 0, "the source poller stayed available")
  s.check(
    list.unique(collect(faults, [])) == [error.SchemaChanged],
    "the destination answered SchemaChanged",
  )
  s.check(count("destination:fail") == 3, "the mismatch was counted 3 times")
  let assert Ok([
    runtime.Quarantined(
      id: work,
      failures: 3,
      reason: "rejected destination schema changed",
      ..,
    ),
  ]) = runtime.quarantined(db, 10)
  // Once the destination is back, resuming the same work ID delivers it
  // under the same stable ID.
  s.sql(admin, "ALTER SCHEMA iso_dest_moved RENAME TO iso_dest_gone")
  let assert Ok(Nil) = runtime.resume(db, work)
  let _ = serve(db, 1000, until: fn() { left(db, 0, 0) })
  let assert Ok(runtime.Backlog(pending: 0, ..)) = runtime.backlog(db)
  let calls = collect(ids, [])
  s.check(list.length(calls) == 4, "three counted calls and one after resume")
  let assert [id] = list.unique(calls)
  s.check(id == "shire:iso_source:" <> work, "one stable ID")
  let assert Ok(Some(_)) = runtime.audit(dest_gone, id)
  io.println(
    "Receivers: a receiver asking to retry was called "
    <> int.to_string(retried)
    <> " times by its third call or 1.5 s, a rejection was quarantined after 3, and a destination schema mismatch was quarantined after 3 and, once the destination returned and the item was resumed, delivered under the same stable ID; the source stayed available and "
    <> int.to_string(healthy)
    <> " healthy items behind each failing item were delivered once",
  )
}

fn collect(subject: process.Subject(a), acc: List(a)) -> List(a) {
  case process.receive(subject, 0) {
    Ok(item) -> collect(subject, [item, ..acc])
    Error(_) -> list.reverse(acc)
  }
}

pub fn main() -> Nil {
  let pool = check.connect()
  let admin = pog.named_connection(pool)
  raising_callbacks(pool, admin)
  receiver_failures(pool, admin)
}
