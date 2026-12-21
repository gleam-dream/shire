//// Sequential single-turn latency on one connection-free path: the fixed
//// cost Folio adds to every transaction (prelude, checks, receipts).
//// Run against a disposable cluster: `scripts/bench`.

import check
import folio/runtime
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import reminders

@external(erlang, "check_ffi", "micros")
fn micros() -> Int

fn upto(n: Int) -> List(Int) {
  list.index_map(list.repeat(Nil, n), fn(_, i) { i + 1 })
}

fn percentile(sorted: List(Int), pct: Int) -> Int {
  let n = list.length(sorted)
  let index = int.min(n - 1, n * pct / 100)
  case list.drop(sorted, index) {
    [value, ..] -> value
    [] -> 0
  }
}

fn measure(label: String, count: Int, run: fn(Int) -> Nil) -> Nil {
  // Warm the pool, the plan cache and the admission scope first.
  list.each(upto(200), fn(i) { run(-i) })
  let started = micros()
  let samples =
    list.map(upto(count), fn(i) {
      let t = micros()
      run(i)
      micros() - t
    })
  let elapsed = micros() - started
  let sorted = list.sort(samples, int.compare)
  io.println(string.join(
    [
      label,
      "n=" <> int.to_string(count),
      "p50_us=" <> int.to_string(percentile(sorted, 50)),
      "p95_us=" <> int.to_string(percentile(sorted, 95)),
      "p99_us=" <> int.to_string(percentile(sorted, 99)),
      "mean_us=" <> int.to_string(elapsed / count),
      "per_s=" <> int.to_string(count * 1_000_000 / int.max(elapsed, 1)),
    ],
    " ",
  ))
}

pub fn main() {
  let admin = check.connect()
  let name = "overhead"
  let #(definition, start, read) = reminders.app(name)
  let assert Ok(Nil) = runtime.migrate(definition, admin)
  let assert Ok(store) = runtime.open(definition, admin)
  let rounds = 5
  list.each(upto(rounds), fn(round) {
    let prefix = int.to_string(round) <> ":"
    measure("submit round=" <> int.to_string(round), 2000, fn(i) {
      let key = prefix <> int.to_string(i)
      let assert Ok(_) = runtime.submit(store, key, 0, start, key)
      Nil
    })
    measure("inspect round=" <> int.to_string(round), 2000, fn(i) {
      let assert Ok(_) =
        runtime.inspect(store, read(prefix <> int.to_string(i)))
      Nil
    })
  })
  process.sleep(0)
}
