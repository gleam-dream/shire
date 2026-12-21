//// A page is one unit of work for the delivery worker, and its timing is
//// the database's.
////
//// - The page barrier holds when one lane fails fast: the worker neither
////   polls again nor stops while another lane is still in its receiver.
//// - Retry availability counts from the failure, not from the poll that
////   fetched the item, so a slow receiver is not called again at once.
//// - `Processed.late_ms` is measured to the delivering turn, not the poll.
//// - An observer that never returns cannot hold the page, and its
////   abandoned call can do nothing more.

import adversity_support as s
import check
import folio/codec
import folio/context
import folio/error
import folio/runtime
import folio/storage
import folio/workflow
import gleam/dict
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/otp/static_supervisor as supervisor
import pog

@external(erlang, "delivery_isolation_ffi", "setup")
fn setup() -> Nil

@external(erlang, "delivery_isolation_ffi", "bump")
fn bump(key: String) -> Int

@external(erlang, "delivery_isolation_ffi", "count")
fn count(key: String) -> Int

@external(erlang, "delivery_isolation_ffi", "stop")
fn stop_tree(pid: process.Pid) -> Nil

type Source {
  Source(
    db: runtime.Store(runtime.Postgres),
    kick: workflow.Address(#(String, String), Nil, Nil),
    outlets: dict.Dict(String, workflow.Outlet(String)),
  )
}

/// A context whose `kick(#(outlet, key))` publishes `key` to that outlet.
/// Each outlet's items share one lane.
fn source(pool, schema: String, names: List(String)) -> Source {
  let ctx = context.rooted(schema, codec.text)
  let #(ctx, outlets) =
    list.fold(names, #(ctx, dict.new()), fn(acc, name) {
      let #(ctx, outlets) = acc
      let #(ctx, outlet) = workflow.outlet(ctx, name, codec.text)
      #(ctx, dict.insert(outlets, name, outlet))
    })
  let #(ctx, kick) =
    workflow.at(
      ctx,
      "kick",
      key: fn(c: #(String, String)) { c.0 <> "/" <> c.1 },
      command: codec.pair(codec.text, codec.text),
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, kicked) = storage.table(ctx, "kicked", codec.text, codec.boolean)
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        kick,
        storage.value(
          kicked,
          fn(c: #(String, String)) { c.0 <> "/" <> c.1 },
          False,
        ),
        decide: fn(_, _, c, _) { workflow.Accept(Nil, c) },
        evolve: fn(_, _) { True },
        react: fn(_, c: #(String, String), _) {
          let assert Ok(outlet) = dict.get(outlets, c.0)
          [workflow.publish(outlet, c.1)]
        },
      ),
    )
    |> context.build
  let assert Ok(Nil) = runtime.migrate(definition, pool)
  let assert Ok(db) = runtime.open(definition, pool)
  Source(db, kick, outlets)
}

fn publish(source: Source, outlet: String, key: String) -> Nil {
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(source.db, outlet <> "/" <> key, source.kick, #(outlet, key))
  Nil
}

fn connect(
  db: runtime.Store(runtime.Postgres),
  source: Source,
  outlet: String,
  receiver: fn(String, String, Int) -> Result(Nil, error.Declined),
) -> runtime.Store(runtime.Postgres) {
  let assert Ok(out) = dict.get(source.outlets, outlet)
  let assert Ok(db) = runtime.connect(db, out, receiver)
  db
}

fn pending(admin: pog.Connection, schema: String) -> Int {
  s.scalar(admin, "SELECT count(*) FROM " <> schema <> ".folio_pending")
}

fn receipts(admin: pog.Connection, schema: String, machine: String) -> Int {
  s.scalar(
    admin,
    "SELECT count(*) FROM "
      <> schema
      <> ".folio_journal WHERE machine='"
      <> machine
      <> "'",
  )
}

/// Two lanes on one page: `fast` is due first and fails fast with
/// `SchemaChanged`, because its receiver moves the schema away just before
/// its turn; `slow` is still in its receiver behind a gate. Returns the
/// running worker, the slow lane's gate and the slow receiver's entries.
fn split_page(pool, admin: pog.Connection, schema: String) {
  let source = source(pool, schema, ["fast", "slow"])
  publish(source, "fast", "a")
  s.sql(
    admin,
    "UPDATE "
      <> schema
      <> ".folio_pending SET due=due-1000 WHERE machine='fast'",
  )
  publish(source, "slow", "b")
  let slow_entered = process.new_subject()
  let fast_entered = process.new_subject()
  let db =
    connect(source.db, source, "slow", fn(_, _, _) {
      let _ = bump(schema <> ":slow")
      let gate = process.new_subject()
      process.send(slow_entered, gate)
      case process.receive(gate, 20_000) {
        Ok(Nil) -> Ok(Nil)
        Error(_) -> Error(error.RetryLater("gate closed"))
      }
    })
  let db =
    connect(db, source, "fast", fn(_, _, _) {
      case bump(schema <> ":fast") {
        1 -> {
          let go = process.new_subject()
          process.send(fast_entered, go)
          let assert Ok(Nil) = process.receive(go, 20_000)
          s.sql(
            admin,
            "ALTER SCHEMA " <> schema <> " RENAME TO " <> schema <> "_moved",
          )
          Ok(Nil)
        }
        _ -> Ok(Nil)
      }
    })
  let assert Ok(runner) = runtime.start(db, 10)
  let assert Ok(gate) = process.receive(slow_entered, 10_000)
  let assert Ok(go) = process.receive(fast_entered, 10_000)
  process.send(go, Nil)
  // Let the fast lane's turn fail on the moved schema, then put it back.
  process.sleep(100)
  s.sql(admin, "ALTER SCHEMA " <> schema <> "_moved RENAME TO " <> schema)
  #(runner, gate, slow_entered)
}

/// R6: after a fast lane error the worker waits for every lane before it
/// polls again.
fn barrier_on_repoll(pool, admin: pog.Connection) -> Nil {
  let schema = "pages_repoll"
  let #(runner, gate, slow_entered) = split_page(pool, admin, schema)
  // While the slow lane is in its receiver no new page starts, so the
  // still-pending slow item is not handed to its receiver a second time.
  case process.receive(slow_entered, 1000) {
    Ok(_) -> panic as "a new page started while a lane was still in its receiver"
    Error(Nil) -> Nil
  }
  process.send(gate, Nil)
  s.until(
    fn() { pending(admin, schema) == 0 },
    10_000,
    "both items were delivered once the slow lane returned",
  )
  let assert Ok(Nil) = runtime.stop(runner.data)
  s.check(count(schema <> ":slow") == 1, "the slow receiver was called once")
  s.check(count(schema <> ":fast") == 2, "the fast item was retried once")
  s.check(receipts(admin, schema, "slow") == 1, "one slow receipt")
}

/// R6: stop drains every lane, including one beside a lane that failed.
fn barrier_on_stop(pool, admin: pog.Connection) -> Nil {
  let schema = "pages_stop"
  let #(runner, gate, _) = split_page(pool, admin, schema)
  let stopped = process.new_subject()
  process.spawn(fn() { process.send(stopped, runtime.stop(runner.data)) })
  case process.receive(stopped, 500) {
    Ok(_) -> panic as "stop returned while a lane was still in its receiver"
    Error(Nil) -> Nil
  }
  process.send(gate, Nil)
  let assert Ok(Ok(Nil)) = process.receive(stopped, 15_000)
  s.check(receipts(admin, schema, "slow") == 1, "the drained lane committed")
  s.check(pending(admin, schema) == 1, "the failed item stayed pending")
  s.check(count(schema <> ":slow") == 1, "the slow receiver was called once")
  io.println(
    "Pages: a worker whose lane failed fast waited for the lane still in its receiver before polling again and before stopping",
  )
}

/// R6: a failed attempt waits its backoff from when it failed, and R11:
/// `late_ms` is measured to the delivering turn.
fn timing(pool, admin: pog.Connection) -> Nil {
  let schema = "pages_timing"
  let source = source(pool, schema, ["late", "lane"])
  publish(source, "late", "x")
  publish(source, "lane", "first")
  publish(source, "lane", "second")
  let calls = process.new_subject()
  let db =
    connect(source.db, source, "late", fn(_, _, _) {
      let n = bump("timing:late")
      let entered = s.millis()
      process.sleep(600)
      process.send(calls, #(n, entered, s.millis()))
      case n {
        1 -> Error(error.Rejected("slow failure"))
        2 -> Error(error.RetryLater("slow and busy"))
        _ -> Ok(Nil)
      }
    })
  let db =
    connect(db, source, "lane", fn(_, key, _) {
      case key {
        "first" -> process.sleep(500)
        _ -> Nil
      }
      Ok(Nil)
    })
  let events = process.new_subject()
  let assert Ok(tree) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(
      runtime.supervised(db, 10, fn(event) {
        case event {
          runtime.Processed(workflow: "lane", late_ms: late, ..) ->
            process.send(events, late)
          _ -> Nil
        }
      }),
    )
    |> supervisor.start
  s.until(
    fn() { pending(admin, schema) == 0 },
    15_000,
    "the slow failing receiver was delivered on its third call",
  )
  process.unlink(tree.pid)
  stop_tree(tree.pid)
  let assert Ok(#(1, _, first_done)) = process.receive(calls, 0)
  let assert Ok(#(2, second_in, second_done)) = process.receive(calls, 0)
  let assert Ok(#(3, third_in, _)) = process.receive(calls, 0)
  // Backoff after a counted failure is 100 ms; after a postponement it is a
  // quarter of the lateness, at least 100 ms. Both count from the failure.
  let counted_gap = second_in - first_done
  let postponed_gap = third_in - second_done
  s.check(
    counted_gap >= 80,
    "a counted failure waited its backoff after a slow call: "
      <> int.to_string(counted_gap)
      <> " ms",
  )
  s.check(
    postponed_gap >= 80,
    "a postponed item waited its backoff after a slow call: "
      <> int.to_string(postponed_gap)
      <> " ms",
  )
  let assert Ok(first_late) = process.receive(events, 0)
  let assert Ok(second_late) = process.receive(events, 0)
  s.check(
    first_late >= 450 && second_late >= 450,
    "late_ms counted a 500 ms receiver call in the lane: "
      <> int.to_string(first_late)
      <> " then "
      <> int.to_string(second_late),
  )
  io.println(
    "Pages: after a 600 ms receiver the next call waited "
    <> int.to_string(counted_gap)
    <> " ms (counted) and "
    <> int.to_string(postponed_gap)
    <> " ms (postponed); late_ms behind a 500 ms receiver was "
    <> int.to_string(second_late),
  )
}

/// R6: an observer that never returns is abandoned, and the abandoned call
/// cannot act afterwards.
fn hung_observer(pool, admin: pog.Connection) -> Nil {
  let schema = "pages_observer"
  let source = source(pool, schema, ["out"])
  let keys = s.range(1, 20) |> list.map(int.to_string)
  // One outlet lane over two pages.
  list.each(keys, fn(k) { publish(source, "out", k) })
  let db = connect(source.db, source, "out", fn(_, _, _) { Ok(Nil) })
  let hung = process.new_subject()
  let late = process.new_subject()
  let seen = process.new_subject()
  let observe = fn(event) {
    case event {
      runtime.Processed(..) ->
        case bump("observer:processed") {
          1 -> {
            let wake = process.new_subject()
            process.send(hung, #(process.self(), wake))
            // Never returns unless woken; if woken, it tries to act.
            process.receive_forever(wake)
            process.send(late, Nil)
          }
          _ -> process.send(seen, Nil)
        }
      _ -> Nil
    }
  }
  let began = s.millis()
  let assert Ok(tree) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(runtime.supervised(db, 10, observe))
    |> supervisor.start
  s.until(
    fn() { pending(admin, schema) == 0 },
    10_000,
    "work beyond a page held by a non-returning observer was delivered",
  )
  let drained_ms = s.millis() - began
  let assert Ok(#(caller, wake)) = process.receive(hung, 0)
  s.until(
    fn() { !process.is_alive(caller) },
    5000,
    "the abandoned observer call was ended",
  )
  process.send(wake, Nil)
  case process.receive(late, 300) {
    Ok(_) -> panic as "an abandoned observer call acted after it was abandoned"
    Error(Nil) -> Nil
  }
  process.unlink(tree.pid)
  stop_tree(tree.pid)
  s.check(receipts(admin, schema, "out") == 20, "one receipt per item")
  io.println(
    "Pages: with one observer call that never returns, one worker drained 20 items over two pages in "
    <> int.to_string(drained_ms)
    <> " ms and the abandoned call was ended",
  )
}

pub fn main() -> Nil {
  setup()
  let pool = check.connect()
  let admin = pog.named_connection(pool)
  barrier_on_repoll(pool, admin)
  barrier_on_stop(pool, admin)
  timing(pool, admin)
  hung_observer(pool, admin)
}
