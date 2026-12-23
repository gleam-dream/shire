//// A page is one unit of work for the delivery worker, and its timing is
//// the database's.
////
//// - The page barrier holds when one lane fails fast: the worker neither
////   polls again nor stops while another lane is still in its receiver.
//// - Retry availability counts from the failure, not from the poll that
////   fetched the item, so a slow receiver is not called again at once.
//// - `late` is measured to the delivering turn, not the poll.
//// - An observer that never returns cannot hold the page, and its
////   abandoned call can do nothing more.

import adversity_support as s
import check
import folio/codec
import folio/context
import folio/error
import folio/port
import folio/runtime
import folio/telemetry
import folio/workflow
import gleam/dict
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option
import gleam/otp/static_supervisor as supervisor
import gleam/result
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import installed
import pog

@external(erlang, "delivery_isolation_ffi", "setup")
fn setup() -> Nil

@external(erlang, "delivery_isolation_ffi", "bump")
fn bump(key: String) -> Int

@external(erlang, "delivery_isolation_ffi", "count")
fn count(key: String) -> Int

@external(erlang, "delivery_isolation_ffi", "stop")
fn stop_tree(pid: process.Pid) -> Nil

@external(erlang, "delivery_isolation_ffi", "kill_caller")
fn kill_caller() -> Nil

type Source {
  Source(
    db: runtime.Store(port.Postgres),
    kick: workflow.Address(#(String, String), Nil, Nil),
    outlets: dict.Dict(String, workflow.Outlet(String)),
  )
}

/// A new context whose `kick(#(outlet, key))` publishes `key` to that
/// outlet. Each outlet's items share one lane. Every scenario starts with
/// one, once the workers of the last are stopped.
fn source(pool, names: List(String)) -> Source {
  installed.emptied(pool, "pages")
  let ctx = context.rooted("pages", codec.text)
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
      command: codec.pair(codec.text, codec.text),
      key: fn(c) { c.0 <> "/" <> c.1 },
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
        react: fn(s, _) {
          let c: #(String, String) = s.command
          let assert Ok(outlet) = dict.get(outlets, c.0)
          [workflow.publish(outlet, c.1)]
        },
      ),
    )
    |> context.build
  Source(runtime.checked(installed.open(definition, pool)), kick, outlets)
}

fn publish(source: Source, outlet: String, key: String) -> Nil {
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(source.db, outlet <> "/" <> key, source.kick, #(outlet, key))
  Nil
}

fn connect(
  db: runtime.Store(port.Postgres),
  source: Source,
  outlet: String,
  receiver: fn(String, String, Timestamp) -> Result(Nil, error.Declined),
) -> runtime.Store(port.Postgres) {
  let assert Ok(out) = dict.get(source.outlets, outlet)
  let assert Ok(db) =
    runtime.connect(db, out, one_at_a_time_by: fn(_) { "" }, to: receiver)
  db
}

fn pending(admin: pog.Connection) -> Int {
  s.scalar(admin, "SELECT count(*) FROM pages.folio_pending")
}

fn receipts(admin: pog.Connection, machine: String) -> Int {
  s.scalar(
    admin,
    "SELECT count(*) FROM pages.folio_journal WHERE machine='" <> machine <> "'",
  )
}

/// Two lanes on one page: `fast` is due first and fails fast with
/// `SchemaChanged`, because its receiver moves the schema away just before
/// its turn; `slow` is still in its receiver behind a gate. Returns the
/// running worker, the slow lane's gate and the slow receiver's entries.
fn split_page(pool, admin: pog.Connection, scenario: String) {
  let source = source(pool, ["fast", "slow"])
  publish(source, "fast", "a")
  s.sql(
    admin,
    "UPDATE pages.folio_pending SET due=due-1000 WHERE machine='fast'",
  )
  publish(source, "slow", "b")
  let slow_entered = process.new_subject()
  let fast_entered = process.new_subject()
  let db =
    connect(source.db, source, "slow", fn(_, _, _) {
      let _ = bump(scenario <> ":slow")
      let gate = process.new_subject()
      process.send(slow_entered, gate)
      case process.receive(gate, 20_000) {
        Ok(Nil) -> Ok(Nil)
        Error(_) -> Error(error.RetryLater("gate closed"))
      }
    })
  let db =
    connect(db, source, "fast", fn(_, _, _) {
      case bump(scenario <> ":fast") {
        1 -> {
          let go = process.new_subject()
          process.send(fast_entered, go)
          let assert Ok(Nil) = process.receive(go, 20_000)
          s.sql(admin, "ALTER SCHEMA pages RENAME TO pages_moved")
          Ok(Nil)
        }
        _ -> Ok(Nil)
      }
    })
  let assert Ok(runner) = runtime.start(db, duration.milliseconds(10))
  let assert Ok(gate) = process.receive(slow_entered, 10_000)
  let assert Ok(go) = process.receive(fast_entered, 10_000)
  process.send(go, Nil)
  // Let the fast lane's turn fail on the moved schema, then put it back.
  process.sleep(100)
  s.sql(admin, "ALTER SCHEMA pages_moved RENAME TO pages")
  #(runner, gate, slow_entered)
}

/// R6: after a fast lane error the worker waits for every lane before it
/// polls again.
fn barrier_on_repoll(pool, admin: pog.Connection) -> Nil {
  let scenario = "repoll"
  let #(runner, gate, slow_entered) = split_page(pool, admin, scenario)
  // While the slow lane is in its receiver no new page starts, so the
  // still-pending slow item is not handed to its receiver a second time.
  case process.receive(slow_entered, 1000) {
    Ok(_) -> panic as "a new page started while a lane was still in its receiver"
    Error(Nil) -> Nil
  }
  process.send(gate, Nil)
  s.until(
    fn() { pending(admin) == 0 },
    10_000,
    "both items were delivered once the slow lane returned",
  )
  let assert Ok(Nil) = runtime.stop(runner.data)
  s.check(count(scenario <> ":slow") == 1, "the slow receiver was called once")
  s.check(count(scenario <> ":fast") == 2, "the fast item was retried once")
  s.check(receipts(admin, "slow") == 1, "one slow receipt")
}

/// R6: stop drains every lane, including one beside a lane that failed.
fn barrier_on_stop(pool, admin: pog.Connection) -> Nil {
  let scenario = "stop"
  let #(runner, gate, _) = split_page(pool, admin, scenario)
  let stopped = process.new_subject()
  process.spawn(fn() { process.send(stopped, runtime.stop(runner.data)) })
  case process.receive(stopped, 500) {
    Ok(_) -> panic as "stop returned while a lane was still in its receiver"
    Error(Nil) -> Nil
  }
  process.send(gate, Nil)
  let assert Ok(Ok(Nil)) = process.receive(stopped, 15_000)
  s.check(receipts(admin, "slow") == 1, "the drained lane committed")
  s.check(pending(admin) == 1, "the failed item stayed pending")
  s.check(count(scenario <> ":slow") == 1, "the slow receiver was called once")
  io.println(
    "Pages: a worker whose lane failed fast waited for the lane still in its receiver before polling again and before stopping",
  )
}

/// R6: a failed attempt waits its backoff from when it failed, and R11:
/// `late` is measured to the delivering turn.
fn timing(pool, admin: pog.Connection) -> Nil {
  let source = source(pool, ["late", "lane"])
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
    |> supervisor.add(runtime.supervised(
      installed.observed(db, fn(event) {
        case event {
          telemetry.Called(
            call: telemetry.Deliver("lane", _, option.Some(late)),
            ending: telemetry.Accepted,
            ..,
          ) -> process.send(events, duration.to_milliseconds(late))
          _ -> Nil
        }
      }),
      duration.milliseconds(10),
    ))
    |> supervisor.start
  s.until(
    fn() { pending(admin) == 0 },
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
    "late counted a 500 ms receiver call in the lane: "
      <> int.to_string(first_late)
      <> " then "
      <> int.to_string(second_late),
  )
  io.println(
    "Pages: after a 600 ms receiver the next call waited "
    <> int.to_string(counted_gap)
    <> " ms (counted) and "
    <> int.to_string(postponed_gap)
    <> " ms (postponed); late behind a 500 ms receiver was "
    <> int.to_string(second_late),
  )
}

/// R6: an observer that never returns holds no delivery. Its events queue
/// up to a bound; the rest are dropped and counted, and it is told how many
/// once it runs again.
fn hung_observer(pool, admin: pog.Connection) -> Nil {
  let total = 1200
  let source = source(pool, ["out"])
  list.each(s.range(1, total), fn(i) {
    publish(source, "out", int.to_string(i))
  })
  let db = connect(source.db, source, "out", fn(_, _, _) { Ok(Nil) })
  let hung = process.new_subject()
  let dropped = process.new_subject()
  let observe = fn(event) {
    case event {
      telemetry.Called(call: telemetry.Deliver(..), ..) ->
        case bump("observer:processed") {
          // Hangs until the test wakes it.
          1 -> {
            let wake = process.new_subject()
            process.send(hung, wake)
            process.receive_forever(wake)
          }
          _ -> Nil
        }
      telemetry.Dropped(n) -> process.send(dropped, n)
      _ -> Nil
    }
  }
  let began = s.millis()
  let assert Ok(tree) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(runtime.supervised(
      installed.observed(db, observe),
      duration.milliseconds(10),
    ))
    |> supervisor.start
  s.until(
    fn() { pending(admin) == 0 },
    20_000,
    "one worker delivered every item while its observer hung",
  )
  let drained_ms = s.millis() - began
  s.check(count("observer:processed") == 1, "the observer was still hung")
  let assert Ok(wake) = process.receive(hung, 0)
  process.send(wake, Nil)
  let assert Ok(lost) = process.receive(dropped, 5000)
  process.unlink(tree.pid)
  stop_tree(tree.pid)
  // The other events are of the worker's polls; `observed` accounts for every
  // event of a known number of calls.
  s.check(lost >= total - 1001, "events beyond the bound were dropped")
  s.check(
    count("observer:processed") <= 1001,
    "no more than the bound waited for it",
  )
  s.check(receipts(admin, "out") == total, "one receipt per item")
  io.println(
    "Pages: with its observer hung, one worker delivered "
    <> int.to_string(total)
    <> " items in "
    <> int.to_string(drained_ms)
    <> " ms; once woken the observer saw "
    <> int.to_string(count("observer:processed"))
    <> " events and Dropped("
    <> int.to_string(lost)
    <> ")",
  )
}

/// R6: an observer whose process is killed is restarted by its supervisor. What it was handling
/// and what waited for it are lost; later events are observed again, and
/// delivery never stops.
fn killed_observer(pool, admin: pog.Connection) -> Nil {
  let source = source(pool, ["out"])
  let db = connect(source.db, source, "out", fn(_, _, _) { Ok(Nil) })
  let seen = process.new_subject()
  let name = process.new_name("killed_observer")
  let observe = fn(event) {
    case event {
      telemetry.Called(call: telemetry.Deliver(work: id, ..), ..) ->
        case bump("observer:killed") {
          1 -> {
            process.send(seen, id)
            process.kill(process.self())
          }
          _ -> process.send(seen, id)
        }
      _ -> Nil
    }
  }
  let assert Ok(tree) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(telemetry.observer(name, observe))
    |> supervisor.add(runtime.supervised(
      runtime.observed(db, by: name),
      duration.milliseconds(10),
    ))
    |> supervisor.start
  publish(source, "out", "first")
  let assert Ok(_) = process.receive(seen, 10_000)
  process.sleep(50)
  publish(source, "out", "second")
  s.until(
    fn() { receipts(admin, "out") == 2 },
    10_000,
    "both items were delivered around the killed observer",
  )
  let again = process.receive(seen, 5000)
  process.unlink(tree.pid)
  stop_tree(tree.pid)
  s.check(result.is_ok(again), "a restarted observer sees later events")
  io.println(
    "Pages: an observer killed on its first event was restarted; delivery went on and the next event was observed",
  )
}

/// R6: a receiver call that outlives its deadline is ended, and the event
/// says that the receiver gave no answer, not that COMMIT did not: its late
/// success acknowledges nothing, and the item is offered again under the same
/// ID.
fn receiver_deadline(pool, admin: pog.Connection) -> Nil {
  let source = source(pool, ["out"])
  publish(source, "out", "x")
  let ids = process.new_subject()
  let late = process.new_subject()
  let db =
    connect(source.db, source, "out", fn(id, _, _) {
      process.send(ids, id)
      case bump("deadline:calls") {
        1 -> {
          process.sleep(6000)
          process.send(late, Nil)
          Ok(Nil)
        }
        _ -> Ok(Nil)
      }
    })
  let faults = process.new_subject()
  let assert Ok(tree) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(runtime.supervised(
      installed.observed(db, fn(event) {
        case event {
          telemetry.Called(call: telemetry.Deliver(..), ending:, ..) ->
            process.send(faults, ending)
          _ -> Nil
        }
      }),
      duration.milliseconds(10),
    ))
    |> supervisor.start
  s.until(
    fn() { pending(admin) == 0 },
    15_000,
    "the item was delivered after its first call timed out",
  )
  process.unlink(tree.pid)
  stop_tree(tree.pid)
  let assert Ok(telemetry.Failed("unanswered")) = process.receive(faults, 0)
  case process.receive(late, 1500) {
    Ok(_) -> panic as "the expired receiver call went on after its deadline"
    Error(Nil) -> Nil
  }
  let calls = collect(ids)
  s.check(list.length(calls) == 2, "called twice")
  s.check(list.length(list.unique(calls)) == 1, "under one stable ID")
  s.check(receipts(admin, "out") == 1, "one receipt")
  io.println(
    "Pages: a receiver call past its 5 s deadline was ended and told as unanswered, and the item delivered on the next call under the same ID",
  )
}

/// R6: a stopping worker starts no further item; it finishes the call in
/// flight and leaves the rest pending.
fn bounded_stop(pool, admin: pog.Connection) -> Nil {
  let source = source(pool, ["out"])
  list.each(["a", "b", "c"], fn(k) { publish(source, "out", k) })
  let entered = process.new_subject()
  let db =
    connect(source.db, source, "out", fn(_, k, _) {
      process.send(entered, k)
      process.sleep(1500)
      Ok(Nil)
    })
  let assert Ok(runner) = runtime.start(db, duration.milliseconds(10))
  let assert Ok("a") = process.receive(entered, 10_000)
  let began = s.millis()
  let assert Ok(Nil) = runtime.stop(runner.data)
  let stop_ms = s.millis() - began
  s.check(
    stop_ms < 2500,
    "stop waited for the call in flight only: " <> int.to_string(stop_ms),
  )
  s.check(receipts(admin, "out") == 1, "the call in flight committed")
  s.check(pending(admin) == 2, "the rest stayed pending")
  io.println(
    "Pages: stop returned in "
    <> int.to_string(stop_ms)
    <> " ms after the call in flight, leaving the lane's other two items pending",
  )
}

/// R6: two workers that fetched the same ticket count its failure once.
fn twin_failure(pool, admin: pog.Connection) -> Nil {
  let source = source(pool, ["out"])
  publish(source, "out", "x")
  let db =
    connect(source.db, source, "out", fn(_, _, _) {
      // The first two calls wait for each other; later ones for the test.
      case bump("twin:calls") {
        n if n <= 2 -> {
          wait(fn() { count("twin:calls") >= 2 }, 3000)
          case count("twin:calls") >= 2 {
            True -> {
              let _ = bump("twin:overlap")
              Nil
            }
            False -> Nil
          }
        }
        _ -> wait(fn() { count("twin:open") == 1 }, 3000)
      }
      let _ = bump("twin:returned")
      Error(error.Rejected("refused"))
    })
  let assert Ok(first) = runtime.start(db, duration.milliseconds(10))
  let assert Ok(second) = runtime.start(db, duration.milliseconds(10))
  s.until(fn() { count("twin:returned") >= 2 }, 10_000, "both workers called")
  // A third call, if any, is held by the test, so the count is settled.
  process.sleep(300)
  let failures = s.scalar(admin, "SELECT failures FROM pages.folio_pending")
  let _ = bump("twin:open")
  s.until(
    fn() {
      s.scalar(admin, "SELECT count(*) FROM pages.folio_pending WHERE paused")
      == 1
    },
    10_000,
    "the item was quarantined",
  )
  let assert Ok(Nil) = runtime.stop(first.data)
  let assert Ok(Nil) = runtime.stop(second.data)
  s.check(count("twin:overlap") == 2, "both workers held the ticket at once")
  s.check(
    failures == 1,
    "two workers' failures of one fetch counted once: "
      <> int.to_string(failures),
  )
  let assert Ok([runtime.Quarantined(failures: 3, ..)]) =
    runtime.quarantined(source.db, 10)
  io.println(
    "Pages: two workers that failed the same ticket together counted it once; it was quarantined after 3 counted failures and "
    <> int.to_string(count("twin:calls"))
    <> " calls",
  )
}

/// R6: work replaced while its receiver is blocked is not acknowledged by
/// that receiver's late answer. The replacement is a fixture: the pending
/// row is renamed to a new work ID, as a renewal does.
fn renewed_while_blocked(pool, admin: pog.Connection) -> Nil {
  let source = source(pool, ["out"])
  publish(source, "out", "x")
  let assert [old] = s.texts(admin, "SELECT id FROM pages.folio_pending")
  let entered = process.new_subject()
  let ids = process.new_subject()
  let db =
    connect(source.db, source, "out", fn(id, _, _) {
      process.send(ids, id)
      case bump("renewal:calls") {
        1 -> {
          let gate = process.new_subject()
          process.send(entered, gate)
          let assert Ok(Nil) = process.receive(gate, 4000)
          Ok(Nil)
        }
        _ -> Ok(Nil)
      }
    })
  let assert Ok(runner) = runtime.start(db, duration.milliseconds(10))
  let assert Ok(gate) = process.receive(entered, 10_000)
  s.sql(
    admin,
    "UPDATE pages.folio_pending SET id='work:renewed' WHERE id='" <> old <> "'",
  )
  process.send(gate, Nil)
  s.until(fn() { pending(admin) == 0 }, 10_000, "the replacement was delivered")
  let assert Ok(Nil) = runtime.stop(runner.data)
  let assert Ok(option.None) = runtime.audit_delivery(source.db, old)
  let assert Ok(option.Some(_)) =
    runtime.audit_delivery(source.db, "work:renewed")
  let assert [first, second] = collect(ids)
  s.check(first == "folio:pages:" <> old, "first call, old ID")
  s.check(second == "folio:pages:work:renewed", "replacement, its ID")
  io.println(
    "Pages: a receiver's answer for replaced work acknowledged nothing; the replacement was offered under its own ID and recorded once",
  )
}

/// R6: a lane that dies before answering ends its page without stopping
/// the worker; its item stays pending and is delivered later.
fn dead_lane(pool, admin: pog.Connection) -> Nil {
  let source = source(pool, ["out"])
  publish(source, "out", "x")
  let ids = process.new_subject()
  let db =
    connect(source.db, source, "out", fn(id, _, _) {
      process.send(ids, id)
      case bump("dead:calls") {
        1 -> kill_caller()
        _ -> Nil
      }
      Ok(Nil)
    })
  let faults = process.new_subject()
  let assert Ok(tree) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(runtime.supervised(
      installed.observed(db, fn(event) {
        case event {
          telemetry.PageLost(context) -> process.send(faults, context)
          _ -> Nil
        }
      }),
      duration.milliseconds(10),
    ))
    |> supervisor.start
  s.until(
    fn() { pending(admin) == 0 },
    10_000,
    "the item of a dead lane was delivered later",
  )
  let assert Ok("pages") = process.receive(faults, 0)
  s.check(process.is_alive(tree.pid), "the worker's supervisor kept running")
  process.unlink(tree.pid)
  stop_tree(tree.pid)
  let calls = collect(ids)
  s.check(
    list.length(calls) == 2 && list.length(list.unique(calls)) == 1,
    "called again under the same ID",
  )
  s.check(receipts(admin, "out") == 1, "one receipt")
  io.println(
    "Pages: a lane killed before answering ended its page; the worker reported it and delivered the item on the next page under the same ID",
  )
}

fn wait(probe: fn() -> Bool, ms: Int) -> Nil {
  let deadline = s.millis() + ms
  wait_until(probe, deadline)
}

fn wait_until(probe: fn() -> Bool, deadline: Int) -> Nil {
  case probe() || s.millis() > deadline {
    True -> Nil
    False -> {
      process.sleep(5)
      wait_until(probe, deadline)
    }
  }
}

fn collect(subject: process.Subject(a)) -> List(a) {
  case process.receive(subject, 0) {
    Ok(item) -> [item, ..collect(subject)]
    Error(_) -> []
  }
}

pub fn main() -> Nil {
  setup()
  let pool = check.connect()
  let admin = pog.named_connection(pool)
  barrier_on_repoll(pool, admin)
  barrier_on_stop(pool, admin)
  timing(pool, admin)
  hung_observer(pool, admin)
  killed_observer(pool, admin)
  receiver_deadline(pool, admin)
  bounded_stop(pool, admin)
  twin_failure(pool, admin)
  renewed_while_blocked(pool, admin)
  dead_lane(pool, admin)
}
