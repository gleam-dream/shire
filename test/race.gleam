//// Turns at the same time, for the PostgreSQL checks.

import folio/error.{type Fault}
import gleam/erlang/process
import gleam/int
import gleam/list

/// Run every task in a process of its own, all from one signal, and return
/// what each gave, in order.
pub fn together(tasks: List(fn() -> a)) -> List(a) {
  let running =
    list.map(tasks, fn(task) {
      let reply = process.new_subject()
      let ready = process.new_subject()
      process.spawn(fn() {
        let start = process.new_subject()
        process.send(ready, start)
        let assert Ok(Nil) = process.receive(start, 60_000)
        process.send(reply, task())
      })
      let assert Ok(start) = process.receive(ready, 60_000)
      #(start, reply)
    })
  list.each(running, fn(pair) { process.send(pair.0, Nil) })
  use pair <- list.map(running)
  let assert Ok(given) = process.receive(pair.1, 120_000)
  given
}

/// Send the message again for as long as the store is busy.
pub fn settled(submit: fn() -> Result(a, Fault)) -> Result(a, Fault) {
  case submit() {
    Error(error.Busy) -> {
      process.sleep(1 + int.random(5))
      settled(submit)
    }
    other -> other
  }
}

/// The numbers from 1 to `n`.
pub fn upto(n: Int) -> List(Int) {
  int.range(from: n, to: 0, with: [], run: fn(acc, i) { [i, ..acc] })
}
