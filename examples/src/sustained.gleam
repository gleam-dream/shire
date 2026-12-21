//// Sustained mixed load in fixed windows: a hot key, many keys, a
//// sequential control caller, and deadlines delivered by the supervised
//// poller, all at once. Between windows every load process has exited, so
//// the reported VM memory and process count are what the library keeps.
//// Run on a disposable cluster: `scripts/bench sustained`.
//// FOLIO_WINDOWS sets the number of windows (default 6), each 10 seconds.

import bank
import check
import folio
import folio/data
import folio/error
import folio/runtime
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/result
import gleam/string
import reminders

@external(erlang, "check_ffi", "micros")
fn micros() -> Int

@external(erlang, "sustained_ffi", "memory_kb")
fn memory_kb() -> Int

@external(erlang, "sustained_ffi", "processes")
fn processes() -> Int

@external(erlang, "sustained_ffi", "windows")
fn windows() -> Int

@external(erlang, "sustained_ffi", "collect")
fn collect() -> Nil

const window_ms = 10_000

const hot_writers = 8

const spread_writers = 24

const reminder_writers = 4

type Sample {
  Sample(latencies: List(Int), busy: Int, gave_up: Int)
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

fn run_until(stop: Int, step: fn(Int) -> Result(a, error.Fault)) -> Sample {
  loop(stop, step, 0, Sample([], 0, 0))
}

fn loop(
  stop: Int,
  step: fn(Int) -> Result(a, error.Fault),
  i: Int,
  acc: Sample,
) -> Sample {
  case micros() >= stop {
    True -> acc
    False -> {
      let before = micros()
      let #(ok, busy) = attempt(fn() { step(i) }, 0)
      let latency = micros() - before
      let acc = case ok {
        True -> Sample([latency, ..acc.latencies], acc.busy + busy, acc.gave_up)
        False -> Sample(acc.latencies, acc.busy + busy, acc.gave_up + 1)
      }
      loop(stop, step, i + 1, acc)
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
  list.fold(replies, Sample([], 0, 0), fn(acc, reply) {
    let assert Ok(s) = process.receive(reply, window_ms + 60_000)
    Sample(
      list.append(s.latencies, acc.latencies),
      acc.busy + s.busy,
      acc.gave_up + s.gave_up,
    )
  })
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

fn drained(store: runtime.Store(folio.Postgres), attempts: Int) -> Int {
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
  let assert Ok(money) = folio.postgres(app.program, pool)
  let #(definition, start, _) = reminders.app("sustained_deadlines")
  let assert Ok(Nil) = runtime.migrate(definition, pool)
  let assert Ok(deadlines) = runtime.open(definition, pool)
  let assert Ok(runner) = runtime.start(deadlines, 20)
  let credit = fn(id: String, key: String) {
    folio.submit(money, id, 0, app.credit, #(key, 1))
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
    list.fold(list.repeat(Nil, count), #(0, 0, 0, []), fn(acc, _) {
      let #(window, hot_total, control_total, spread_totals) = acc
      let tag = int.to_string(window) <> ":"
      let stop = micros() + window_ms * 1000
      let hot =
        spawn_all(
          list.index_map(list.repeat(Nil, hot_writers), fn(_, w) {
            fn() {
              run_until(stop, fn(i) {
                credit(
                  "h" <> tag <> int.to_string(w) <> ":" <> int.to_string(i),
                  "hot",
                )
              })
            }
          }),
        )
      let spread =
        spawn_all(
          list.index_map(list.repeat(Nil, spread_writers), fn(_, w) {
            fn() {
              run_until(stop, fn(i) {
                credit(
                  "s" <> tag <> int.to_string(w) <> ":" <> int.to_string(i),
                  "k" <> int.to_string(w),
                )
              })
            }
          }),
        )
      let timers =
        spawn_all(
          list.index_map(list.repeat(Nil, reminder_writers), fn(_, w) {
            fn() {
              run_until(stop, fn(i) {
                let id =
                  "r" <> tag <> int.to_string(w) <> ":" <> int.to_string(i)
                let assert Ok(now) = runtime.now(deadlines)
                runtime.submit(deadlines, id, now, start, id)
              })
            }
          }),
        )
      let control =
        spawn_all([
          fn() {
            run_until(stop, fn(i) {
              credit("c" <> tag <> int.to_string(i), "control")
            })
          },
        ])
      let hot = gather(hot)
      let spread_samples =
        list.map(spread, fn(reply) {
          let assert Ok(s) = process.receive(reply, window_ms + 60_000)
          s
        })
      let spread = gather([])
      let spread =
        list.fold(spread_samples, spread, fn(acc, s) {
          Sample(
            list.append(s.latencies, acc.latencies),
            acc.busy + s.busy,
            acc.gave_up + s.gave_up,
          )
        })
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
          "turns_per_s=" <> int.to_string(ops * 1000 / window_ms),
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
      )
    })
  let #(_, hot_total, control_total, spread_totals) = totals
  // Every acknowledged credit is in the balance, and nothing else is.
  let assert Ok(rows) = folio.inspect(money, data.all(app.balances))
  let balance = fn(key) { list.key_find(rows, key) |> result.unwrap(0) }
  let assert True = balance("hot") == hot_total
  let assert True = balance("control") == control_total
  let assert True =
    list.index_map(spread_totals, fn(n, w) {
      balance("k" <> int.to_string(w)) == n
    })
    |> list.all(fn(ok) { ok })
  let left = drained(deadlines, 600)
  let assert Ok(Nil) = runtime.stop(runner)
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
  io.println(
    "Sustained load: every acknowledged turn is in the balances and every deadline was delivered",
  )
}
