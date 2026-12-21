//// Sustained mixed load in fixed windows: a hot key, many keys, a
//// sequential control caller, and deadlines delivered by the supervised
//// poller, all at once. Between windows every load process has exited, so
//// the reported VM memory and process count are what the library keeps.
//// Run on a disposable cluster: `scripts/bench sustained`.
//// FOLIO_WINDOWS sets the number of windows (default 6) and FOLIO_WINDOW_MS
//// their length (default 10 seconds). Submissions abandoned after twelve
//// Busy answers are reported per caller; FOLIO_REQUIRE_SETTLED=1 requires
//// none. `scripts/check` runs one short window that way for its delivery
//// evidence. Reconciliation runs after the windows, outside their timing.

import check
import folio/data
import folio/error
import folio/port
import folio/runtime
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/set
import gleam/string
import installed
import mapped_bank as bank
import pog
import reminders

@external(erlang, "check_ffi", "micros")
fn micros() -> Int

@external(erlang, "sustained_ffi", "memory_kb")
fn memory_kb() -> Int

@external(erlang, "sustained_ffi", "processes")
fn processes() -> Int

@external(erlang, "sustained_ffi", "windows")
fn windows() -> Int

@external(erlang, "sustained_ffi", "window_ms")
fn window_ms() -> Int

@external(erlang, "sustained_ffi", "require_settled")
fn require_settled() -> Bool

@external(erlang, "sustained_ffi", "collect")
fn collect() -> Nil

const hot_writers = 8

const spread_writers = 24

const reminder_writers = 4

/// One caller's window: the latency of every acknowledged submission, the
/// Busy redeliveries, the submissions given up, and the IDs acknowledged.
type Sample {
  Sample(latencies: List(Int), busy: Int, gave_up: Int, done: List(String))
}

// Redeliver the same ID on Busy, as a caller would. Give up after twelve.
fn attempt(work: fn() -> Result(a, error.Fault), busy: Int) -> #(Bool, Int) {
  case work() {
    Ok(_) -> #(True, busy)
    Error(error.Busy) if busy < 12 -> {
      process.sleep(busy + 1)
      attempt(work, busy + 1)
    }
    Error(error.Busy) -> #(False, busy)
    Error(fault) -> panic as string.inspect(#("unexpected fault", fault))
  }
}

// Submit under the IDs `name` gives each step, until `stop`.
fn run_until(
  stop: Int,
  name: fn(Int) -> String,
  step: fn(String) -> Result(a, error.Fault),
) -> Sample {
  loop(stop, name, step, 0, Sample([], 0, 0, []))
}

fn loop(
  stop: Int,
  name: fn(Int) -> String,
  step: fn(String) -> Result(a, error.Fault),
  i: Int,
  acc: Sample,
) -> Sample {
  case micros() >= stop {
    True -> acc
    False -> {
      let id = name(i)
      let before = micros()
      let #(ok, busy) = attempt(fn() { step(id) }, 0)
      let latency = micros() - before
      let acc = case ok {
        True ->
          Sample([latency, ..acc.latencies], acc.busy + busy, acc.gave_up, [
            id,
            ..acc.done
          ])
        False -> Sample(..acc, busy: acc.busy + busy, gave_up: acc.gave_up + 1)
      }
      loop(stop, name, step, i + 1, acc)
    }
  }
}

fn spawn_all(jobs: List(fn() -> Sample)) -> List(process.Subject(Sample)) {
  list.map(jobs, fn(job) {
    let reply = process.new_subject()
    process.spawn(fn() { process.send(reply, job()) })
    reply
  })
}

fn gather(replies: List(process.Subject(Sample))) -> Sample {
  list.fold(replies, Sample([], 0, 0, []), fn(acc, reply) {
    let assert Ok(s) = process.receive(reply, window_ms() + 60_000)
    merge(acc, s)
  })
}

fn merge(acc: Sample, s: Sample) -> Sample {
  Sample(
    list.append(s.latencies, acc.latencies),
    acc.busy + s.busy,
    acc.gave_up + s.gave_up,
    list.append(s.done, acc.done),
  )
}

fn percentile(sorted: List(Int), pct: Int) -> Int {
  let n = list.length(sorted)
  case n {
    0 -> 0
    _ ->
      list.drop(sorted, int.min(n - 1, n * pct / 100))
      |> list.first
      |> result.unwrap(0)
  }
}

fn summary(label: String, s: Sample) -> String {
  let sorted = list.sort(s.latencies, int.compare)
  label
  <> "="
  <> int.to_string(list.length(sorted))
  <> " p50/p95/p99_us="
  <> int.to_string(percentile(sorted, 50))
  <> "/"
  <> int.to_string(percentile(sorted, 95))
  <> "/"
  <> int.to_string(percentile(sorted, 99))
  <> " busy="
  <> int.to_string(s.busy)
  <> " gave_up="
  <> int.to_string(s.gave_up)
}

fn scalar(pool: pog.Connection, statement: String) -> Int {
  let assert Ok(pog.Returned(rows: [n], ..)) =
    pog.query(statement)
    |> pog.returning(decode.at([0], decode.int))
    |> pog.execute(pool)
  n
}

fn drained(store: runtime.Store(port.Postgres), attempts: Int) -> Int {
  let assert Ok(runtime.Backlog(pending: pending, ..)) = runtime.backlog(store)
  case pending {
    0 -> 0
    _ if attempts > 0 -> {
      process.sleep(100)
      drained(store, attempts - 1)
    }
    _ -> pending
  }
}

pub fn main() {
  let pool = check.connect()
  let app = bank.bank("sustained")
  let assert Ok(money) = installed.store(app.program, pool)
  let #(definition, start, reminded) = reminders.app("sustained_deadlines")
  let assert Ok(Nil) = runtime.migrate(definition, pool)
  let assert Ok(deadlines) = runtime.open(definition, pool)
  let assert Ok(runner) = runtime.start(deadlines, 20)
  let credit = fn(id: String, key: String) {
    runtime.submit(money, id, app.credit, #(key, 1))
  }
  let count = windows()
  collect()
  let baseline_kb = memory_kb()
  let baseline_processes = processes()
  io.println(
    "baseline memory_kb="
    <> int.to_string(baseline_kb)
    <> " processes="
    <> int.to_string(baseline_processes),
  )
  let totals =
    list.fold(list.repeat(Nil, count), #(0, 0, 0, [], [], [], []), fn(acc, _) {
      let #(
        window,
        hot_total,
        control_total,
        spread_totals,
        seeds,
        per_window,
        abandoned,
      ) = acc
      let tag = int.to_string(window) <> ":"
      let stop = micros() + window_ms() * 1000
      let hot =
        spawn_all(
          list.index_map(list.repeat(Nil, hot_writers), fn(_, w) {
            fn() {
              run_until(
                stop,
                fn(i) {
                  "h" <> tag <> int.to_string(w) <> ":" <> int.to_string(i)
                },
                credit(_, "hot"),
              )
            }
          }),
        )
      let spread =
        spawn_all(
          list.index_map(list.repeat(Nil, spread_writers), fn(_, w) {
            fn() {
              run_until(
                stop,
                fn(i) {
                  "s" <> tag <> int.to_string(w) <> ":" <> int.to_string(i)
                },
                credit(_, "k" <> int.to_string(w)),
              )
            }
          }),
        )
      let timers =
        spawn_all(
          list.index_map(list.repeat(Nil, reminder_writers), fn(_, w) {
            fn() {
              run_until(
                stop,
                fn(i) {
                  "r" <> tag <> int.to_string(w) <> ":" <> int.to_string(i)
                },
                fn(id) {
                  use #(_, outcome) <- result.map(runtime.submit(
                    deadlines,
                    id,
                    start,
                    id,
                  ))
                  // Every seed is a new key, so each must be scheduled.
                  let assert runtime.Accepted(Nil) = outcome
                  Nil
                },
              )
            }
          }),
        )
      let control =
        spawn_all([
          fn() {
            run_until(stop, fn(i) { "c" <> tag <> int.to_string(i) }, credit(
              _,
              "control",
            ))
          },
        ])
      let hot = gather(hot)
      let spread_samples =
        list.map(spread, fn(reply) {
          let assert Ok(s) = process.receive(reply, window_ms() + 60_000)
          s
        })
      let spread = list.fold(spread_samples, Sample([], 0, 0, []), merge)
      let timers = gather(timers)
      let control = gather(control)
      let assert Ok(runtime.Backlog(
        pending: pending,
        due: due,
        paused: paused,
        ..,
      )) = runtime.backlog(deadlines)
      collect()
      let ops =
        list.length(hot.latencies)
        + list.length(spread.latencies)
        + list.length(timers.latencies)
        + list.length(control.latencies)
      io.println(string.join(
        [
          "window=" <> int.to_string(window + 1),
          "turns_per_s=" <> int.to_string(ops * 1000 / window_ms()),
          summary("hot", hot),
          summary("spread", spread),
          summary("deadline_submits", timers),
          summary("control", control),
          "backlog_pending=" <> int.to_string(pending),
          "due=" <> int.to_string(due),
          "paused=" <> int.to_string(paused),
          "memory_kb=" <> int.to_string(memory_kb()),
          "processes=" <> int.to_string(processes()),
        ],
        " ",
      ))
      let per_key = list.map(spread_samples, fn(s) { list.length(s.latencies) })
      let spread_totals = case spread_totals {
        [] -> per_key
        _ -> list.map2(spread_totals, per_key, fn(a, b) { a + b })
      }
      #(
        window + 1,
        hot_total + list.length(hot.latencies),
        control_total + list.length(control.latencies),
        spread_totals,
        list.append(timers.done, seeds),
        [list.length(timers.done), ..per_window],
        [
          #("hot", hot.gave_up),
          #("spread", spread.gave_up),
          #("deadline", timers.gave_up),
          #("control", control.gave_up),
          ..abandoned
        ],
      )
    })
  let #(
    _,
    hot_total,
    control_total,
    spread_totals,
    seeds,
    per_window,
    abandoned,
  ) = totals
  let abandoned_by = fn(caller) {
    list.fold(abandoned, 0, fn(n, pair) {
      case pair.0 == caller {
        True -> n + pair.1
        False -> n
      }
    })
  }
  let abandoned_counts =
    list.map(["hot", "spread", "deadline", "control"], fn(caller) {
      #(caller, abandoned_by(caller))
    })
  io.println(
    "abandoned "
    <> string.join(
      list.map(abandoned_counts, fn(pair) {
        pair.0 <> "=" <> int.to_string(pair.1)
      }),
      " ",
    )
    <> " deadline_acknowledged_per_window="
    <> string.join(list.map(list.reverse(per_window), int.to_string), ","),
  )
  case require_settled() {
    True -> {
      let assert True = list.all(abandoned_counts, fn(pair) { pair.1 == 0 })
        as "a submission was abandoned after twelve Busy answers"
      Nil
    }
    False -> Nil
  }
  // Every acknowledged credit is in the balance, and nothing else is.
  let assert Ok(rows) = runtime.inspect(money, data.all(app.balances))
  let balance = fn(key) { list.key_find(rows, key) |> result.unwrap(0) }
  let assert True = balance("hot") == hot_total
  let assert True = balance("control") == control_total
  let assert True =
    list.index_map(spread_totals, fn(n, w) {
      balance("k" <> int.to_string(w)) == n
    })
    |> list.all(fn(ok) { ok })
  let left = drained(deadlines, 600)
  let assert Ok(Nil) = runtime.stop(runner.data)
  collect()
  io.println(
    "end memory_kb="
    <> int.to_string(memory_kb())
    <> " processes="
    <> int.to_string(processes())
    <> " deadlines_left="
    <> int.to_string(left),
  )
  let assert 0 = left
  // An empty queue is not proof of delivery: work never armed leaves it
  // empty too. Every acknowledged seed armed exactly one reminder, whose
  // own delivery receipt incremented that seed's key once.
  let assert Ok([]) = runtime.quarantined(deadlines, 10)
  let receipts =
    list.map(seeds, fn(id) {
      let assert Ok(Some(seeded)) = runtime.audit(deadlines, id)
      let assert runtime.Recorded("start", runtime.Accepted(_)) =
        seeded.recorded
      let assert [_, after] =
        string.split(seeded.trace, "\"effects\":[{\"id\":\"")
        as { id <> " armed no reminder" }
      let assert [work, ..] = string.split(after, "\"")
      let assert Ok(Some(delivered)) = runtime.audit_delivery(deadlines, work)
        as { id <> " reminder has no delivery receipt" }
      let assert runtime.Recorded("reminder", runtime.Accepted("1")) =
        delivered.recorded
      let assert Ok(Some(1)) = runtime.inspect(deadlines, reminded(id))
      work
    })
  let distinct = set.size(set.from_list(receipts))
  let assert True = distinct == list.length(seeds) && distinct > 0
  // Nothing beyond the acknowledged seeds: no extra counted key and no
  // extra reminder turn, from an abandoned submission or a duplicate.
  let admin = pog.named_connection(pool)
  let assert True =
    scalar(admin, "SELECT count(*) FROM sustained_deadlines.counts") == distinct
  let assert True =
    scalar(
      admin,
      "SELECT count(*) FROM sustained_deadlines.folio_journal WHERE machine='reminder'",
    )
    == distinct
  io.println(
    "deadline_seeds="
    <> int.to_string(list.length(seeds))
    <> " distinct_reminder_receipts="
    <> int.to_string(distinct)
    <> " extra_keys=0 quarantined=0",
  )
  io.println(
    "Sustained load: every acknowledged turn is in the balances and every scheduled reminder was delivered once and counted once",
  )
}
