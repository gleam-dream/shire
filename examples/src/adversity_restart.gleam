//// PostgreSQL is stopped with `pg_ctl -m immediate` and restarted while
//// credits, ring transfers and deadline deliveries run concurrently.
////
//// scripts/check runs this module in the background. It writes
//// `$SHIRE_SOCKET/restart.ready` once the load is acknowledged and waits
//// for `$SHIRE_SOCKET/restart.done`, written after the restart. Afterwards:
//// - every acknowledged turn is durable with the acknowledged answer;
//// - every unacknowledged turn committed once or not at all: redelivery
////   with the same ID returns the recorded outcome or applies it now;
//// - credits are serial per key, transfers conserve the ring total, and the
////   poller resumes and delivers every deadline exactly once.

import adversity_support as s
import bank
import bank/sql as bank_sql
import check
import gleam/dict
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import gleam/time/duration
import installed
import pog
import reminders
import shire/error.{type Fault}
import shire/port
import shire/runtime
import shire/workflow

@external(erlang, "adversity_ffi", "write_marker")
fn write_marker(path: String) -> Nil

@external(erlang, "adversity_ffi", "marker_exists")
fn marker_exists(path: String) -> Bool

@external(erlang, "adversity_ffi", "dead")
fn dead(pool: process.Name(pog.Message)) -> Int

const ring = 8

type Kind {
  Credit(key: String)
  Transfer(from: String, to: String)
  Timer(key: String)
}

type Record {
  Record(kind: Kind, id: String, result: Result(String, Fault))
}

type Apps {
  Apps(
    bank: bank.Bank(port.Postgres),
    money: runtime.Store(port.Postgres),
    start: workflow.Address(String, Nil, String),
    timers: runtime.Store(port.Postgres),
  )
}

fn describe(outcome: runtime.Outcome(a, r), show: fn(a) -> String) -> String {
  case outcome {
    runtime.Accepted(a) -> "ok:" <> show(a)
    runtime.Refused(r) -> "no:" <> string.inspect(r)
    runtime.Owed -> "owe"
  }
}

fn call(apps: Apps, kind: Kind, id: String) -> Result(String, Fault) {
  case kind {
    Credit(key) ->
      runtime.submit(apps.money, id, apps.bank.credit, #(key, 1))
      |> result_map(fn(o) { describe(o, int.to_string) })
    Transfer(from, to) ->
      runtime.submit(apps.money, id, apps.bank.move, #(from, #(to, 1)))
      |> result_map(fn(o) { describe(o, int.to_string) })
    Timer(key) ->
      runtime.submit(apps.timers, id, apps.start, key)
      |> result_map(fn(o) { describe(o, fn(_) { "" }) })
  }
}

fn result_map(
  r: Result(#(a, runtime.Outcome(b, c)), Fault),
  f: fn(runtime.Outcome(b, c)) -> String,
) -> Result(String, Fault) {
  case r {
    Ok(#(_, o)) -> Ok(f(o))
    Error(e) -> Error(e)
  }
}

fn kind_of(worker: Int, i: Int) -> Kind {
  case worker {
    w if w < 8 -> Credit("hot")
    w if w < 16 || w >= 26 -> Credit("own" <> int.to_string(w))
    w if w < 24 -> {
      let r = w - 16
      Transfer("r" <> int.to_string(r), "r" <> int.to_string({ r + 1 } % ring))
    }
    w -> Timer("t" <> int.to_string(w) <> "-" <> int.to_string(i))
  }
}

type Control {
  Stop(reply: process.Subject(List(Record)))
}

fn work(
  apps: Apps,
  worker: Int,
  i: Int,
  control: process.Subject(Control),
  progress: process.Subject(Bool),
  done: List(Record),
) -> Nil {
  case process.receive(control, 0) {
    Ok(Stop(reply)) -> process.send(reply, done)
    Error(_) -> {
      let kind = kind_of(worker, i)
      let id = "w" <> int.to_string(worker) <> "-" <> int.to_string(i)
      let result = call(apps, kind, id)
      process.send(progress, is_ok(result))
      // Faults back off. Deadlines are paced so one poller can drain them.
      case result, kind {
        Error(_), _ -> process.sleep(100)
        Ok(_), Timer(_) -> process.sleep(100)
        Ok(_), _ -> Nil
      }
      work(apps, worker, i + 1, control, progress, [
        Record(kind, id, result),
        ..done
      ])
    }
  }
}

fn lanes(items: List(a), n: Int) -> List(List(a)) {
  let indexed = list.index_map(items, fn(item, i) { #(i % n, item) })
  s.repeat(n, fn(lane) {
    list.filter_map(indexed, fn(pair) {
      case pair.0 == lane {
        True -> Ok(pair.1)
        False -> Error(Nil)
      }
    })
  })
}

fn is_ok(r: Result(a, b)) -> Bool {
  case r {
    Ok(_) -> True
    Error(_) -> False
  }
}

// Count acknowledgements until `target`, then stop counting.
fn count_acks(progress: process.Subject(Bool), target: Int, seen: Int) -> Nil {
  case seen >= target {
    True -> Nil
    False ->
      case process.receive(progress, 60_000) {
        Ok(True) -> count_acks(progress, target, seen + 1)
        Ok(False) -> count_acks(progress, target, seen)
        Error(_) -> panic as "load stopped acknowledging"
      }
  }
}

fn drain(progress: process.Subject(Bool)) -> Nil {
  case process.receive(progress, 0) {
    Ok(_) -> drain(progress)
    Error(_) -> Nil
  }
}

fn journal(admin: pog.Connection, schema: String) -> dict.Dict(String, String) {
  s.pairs_eventually(
    admin,
    "SELECT substr(id,7), CASE result WHEN 'ok' THEN 'ok:'||detail WHEN 'owe' THEN 'owe' ELSE result||':'||detail END FROM "
      <> schema
      <> ".shire_journal WHERE id LIKE 'input:%'",
    15_000,
  )
  |> dict.from_list
}

pub fn main() -> Nil {
  let socket = s.env("SHIRE_SOCKET")
  s.check(socket != "", "SHIRE_SOCKET is set")
  let ready = socket <> "/restart.ready"
  let restarted = socket <> "/restart.done"
  let pool = check.connect()
  let admin = pog.named_connection(pool)
  let assert Ok(ledger) = bank.new(bank.postgres())
  let money = installed.open(ledger.program, pool)
  let assert Ok(reviews) = reminders.new(reminders.postgres())
  let timers = installed.open(reviews.program, pool) |> runtime.checked
  let apps = Apps(ledger, money, reviews.start, timers)
  // Hold every money turn inside COMMIT for a moment, outside the Shire
  // schema, so the crash lands on transactions whose COMMIT is in flight.
  s.sql(admin, "CREATE SCHEMA adv_restart_hooks")
  s.sql(
    admin,
    "CREATE FUNCTION adv_restart_hooks.slow() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN PERFORM pg_sleep(0.05); RETURN NEW; END $$",
  )
  s.sql(
    admin,
    "CREATE CONSTRAINT TRIGGER slow AFTER INSERT ON bank.shire_journal DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION adv_restart_hooks.slow()",
  )
  list.each(s.range(0, ring - 1), fn(r) {
    let key = "r" <> int.to_string(r)
    let assert Ok(_) =
      runtime.submit(money, "seed-" <> key, ledger.credit, #(key, 1000))
    Nil
  })
  let assert Ok(runner) = runtime.start(timers, duration.milliseconds(10))
  let progress = process.new_subject()
  let controls =
    s.repeat(32, fn(w) {
      let handoff = process.new_subject()
      process.spawn(fn() {
        let control = process.new_subject()
        process.send(handoff, control)
        work(apps, w, 0, control, progress, [])
      })
      let assert Ok(control) = process.receive(handoff, 1000)
      control
    })
  let began = s.millis()
  count_acks(progress, 150, 0)
  write_marker(ready)
  let crashed = s.millis()
  s.until(fn() { marker_exists(restarted) }, 60_000, "restart marker")
  // Work resumes on the same pool after the restart.
  drain(progress)
  let back = s.millis()
  count_acks(progress, 100, 0)
  let resumed = s.millis()
  let replies =
    list.map(controls, fn(control) {
      let reply = process.new_subject()
      process.send(control, Stop(reply))
      reply
    })
  let records =
    list.flat_map(replies, fn(reply) {
      let assert Ok(records) = process.receive(reply, 60_000)
      records
    })
  // The driver leaves the connections that the server closed in its pool. A
  // busy pool never tests them, so the calls must have thrown them away.
  s.check(dead(pool) == 0, "no dead connection is left in the pool")
  // The slow commit only serves to catch COMMITs in flight at the crash.
  s.sql_eventually(
    admin,
    "DROP TRIGGER IF EXISTS slow ON bank.shire_journal",
    15_000,
  )
  let before = journal(admin, "bank")
  let timer_before = journal(admin, "reminders")
  let recorded = fn(r: Record) {
    case r.kind {
      Timer(_) -> dict.get(timer_before, r.id)
      _ -> dict.get(before, r.id)
    }
  }
  // Acknowledged turns are durable with the acknowledged answer. Faults
  // are only those an outage explains. Count what each meant in the journal.
  let #(acked, uncertain, committed_faults, lost) =
    list.fold(records, #(0, 0, 0, 0), fn(acc, r) {
      case r.result, recorded(r) {
        Ok(answer), Ok(stored) -> {
          s.check(answer == stored, "acknowledged " <> r.id <> " differs")
          #(acc.0 + 1, acc.1, acc.2, acc.3)
        }
        Ok(_), Error(_) -> panic as { "acknowledged " <> r.id <> " is lost" }
        Error(fault), stored -> {
          s.check(
            s.expected(fault, s.Outage),
            r.id <> " failed with " <> string.inspect(fault),
          )
          let u = case fault {
            error.Uncertain -> 1
            _ -> 0
          }
          case stored {
            Ok(_) -> #(acc.0, acc.1 + u, acc.2 + 1, acc.3)
            Error(_) -> #(acc.0, acc.1 + u, acc.2, acc.3 + 1)
          }
        }
      }
    })
  let faults =
    list.filter_map(records, fn(r) {
      case r.result {
        Error(f) -> Ok(string.inspect(f))
        Ok(_) -> Error(Nil)
      }
    })
    |> list.unique
  // Redeliver everything. A committed turn must return its recorded
  // outcome; an uncommitted one applies now, once.
  let checked = s.millis()
  // Redeliver from 32 lanes, like a bounded set of clients would.
  let settled =
    s.concurrent(
      list.map(lanes(records, 32), fn(lane) {
        fn() {
          list.map(lane, fn(r) {
            let assert Ok(answer) =
              s.settle_for(fn() { call(apps, r.kind, r.id) }, 30_000, s.Outage)
            case recorded(r) {
              Ok(stored) ->
                s.check(answer == stored, "redelivered " <> r.id <> " differs")
              Error(_) -> Nil
            }
            #(r, answer)
          })
        }
      }),
      180_000,
    )
    |> list.flatten
  let redelivered = s.millis()
  // Credits: per key the answers are exactly the serial balances.
  let balances =
    s.rows_eventually(fn() { bank_sql.accounts(admin) }, 15_000)
    |> list.map(fn(row) { #(row.id, row.balance) })
  list.each(balances, fn(row) {
    case string.starts_with(row.0, "r") {
      True -> Nil
      False -> {
        let answers =
          list.filter_map(settled, fn(pair) {
            case pair.0.kind, pair.1 {
              Credit(k), "ok:" <> n if k == row.0 -> int.parse(n)
              _, _ -> Error(Nil)
            }
          })
        s.check(
          list.sort(answers, int.compare) == s.range(1, row.1),
          "credits to " <> row.0 <> " applied exactly once",
        )
      }
    }
  })
  // Transfers: the ring total is conserved and each account moved by
  // exactly its accepted transfers.
  let moved =
    list.filter(settled, fn(pair) {
      case pair.0.kind, pair.1 {
        Transfer(..), "ok:" <> _ -> True
        _, _ -> False
      }
    })
  list.each(s.range(0, ring - 1), fn(r) {
    let key = "r" <> int.to_string(r)
    let out =
      list.count(moved, fn(p) {
        case p.0.kind {
          Transfer(from, _) -> from == key
          _ -> False
        }
      })
    let in =
      list.count(moved, fn(p) {
        case p.0.kind {
          Transfer(_, to) -> to == key
          _ -> False
        }
      })
    s.check(
      list.key_find(balances, key) == Ok(1000 - out + in),
      "ring account " <> key <> " moved exactly by its transfers",
    )
  })
  s.check(
    int.sum(
      list.filter_map(balances, fn(row) {
        case string.starts_with(row.0, "r") {
          True -> Ok(row.1)
          False -> Error(Nil)
        }
      }),
    )
      == 1000 * ring,
    "ring total conserved",
  )
  s.check(
    s.scalar_eventually(
      admin,
      "SELECT count(*) FROM bank.shire_journal",
      15_000,
    )
      == ring
      + list.count(records, fn(r) {
      case r.kind {
        Timer(_) -> False
        _ -> True
      }
    }),
    "one receipt per money request",
  )
  // Deadlines: the poller resumed and delivered each exactly once.
  let timers_sent =
    list.filter_map(records, fn(r) {
      case r.kind {
        Timer(key) -> Ok(key)
        _ -> Error(Nil)
      }
    })
  s.until(
    fn() {
      case runtime.backlog(timers) {
        Ok(runtime.Backlog(pending: 0, ..)) -> True
        _ -> False
      }
    },
    40_000,
    "the poller did not drain the deadlines after the restart",
  )
  let drained = s.millis()
  list.each(timers_sent, fn(key) {
    let seen =
      s.pairs_eventually(
        admin,
        "SELECT item, count::text FROM reminders.counts WHERE item = '"
          <> key
          <> "'",
        15_000,
      )
    s.check(
      seen == [#(key, "1")],
      "deadline for "
        <> key
        <> " delivered exactly once: "
        <> string.inspect(seen),
    )
  })
  s.check(
    s.scalar_eventually(
      admin,
      "SELECT count(*) FROM reminders.shire_journal WHERE machine='reminder'",
      15_000,
    )
      == list.length(timers_sent),
    "one delivery receipt per deadline",
  )
  let assert Ok(_) = runtime.stop(runner.data)
  io.println(
    "phases ms: load "
    <> int.to_string(crashed - began)
    <> ", restart "
    <> int.to_string(back - crashed)
    <> ", resume "
    <> int.to_string(resumed - back)
    <> ", journal check "
    <> int.to_string(checked - resumed)
    <> ", redelivery "
    <> int.to_string(redelivered - checked)
    <> ", drain "
    <> int.to_string(drained - redelivered)
    <> ", final "
    <> int.to_string(s.millis() - drained),
  )
  io.println(
    "Immediate PostgreSQL restart under load: "
    <> int.to_string(list.length(records))
    <> " requests, "
    <> int.to_string(acked)
    <> " acknowledged and durable, "
    <> int.to_string(committed_faults + lost)
    <> " faulted ("
    <> int.to_string(uncertain)
    <> " Uncertain, "
    <> int.to_string(committed_faults)
    <> " had committed, "
    <> int.to_string(lost)
    <> " had not; kinds "
    <> string.join(faults, ",")
    <> "); redelivery settled each once, the ring total held and "
    <> int.to_string(list.length(timers_sent))
    <> " deadlines fired exactly once",
  )
  s.report("Adversity restart")
}
