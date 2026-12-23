//// The admission manager runs under the shire application's supervisor:
//// it exists before the first transaction and comes back after a crash.

import check
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/string
import installed
import reminders
import shire/error
import shire/runtime

@external(erlang, "supervision_ffi", "admission")
fn admission() -> Result(process.Pid, Nil)

@external(erlang, "supervision_ffi", "supervised")
fn supervised() -> Bool

@external(erlang, "supervision_ffi", "kill_admission")
fn kill_admission() -> Bool

fn restarted(previous: process.Pid, attempts: Int) -> process.Pid {
  case admission() {
    Ok(pid) if pid != previous -> pid
    _ if attempts > 0 -> {
      process.sleep(10)
      restarted(previous, attempts - 1)
    }
    _ -> panic as "admission manager was not restarted"
  }
}

// A turn may see one transient Busy while the manager restarts.
fn submit(work: fn() -> Result(a, error.Fault), attempts: Int) -> a {
  case work() {
    Ok(value) -> value
    Error(error.Busy) if attempts > 0 -> {
      process.sleep(20)
      submit(work, attempts - 1)
    }
    Error(fault) -> panic as string.inspect(fault)
  }
}

pub fn main() {
  let assert Ok(first) = admission()
  let assert True = supervised()
  let pool = check.connect()
  let assert Ok(app) = reminders.new(reminders.postgres())
  let store = installed.open(app.program, pool) |> runtime.checked
  list.each([1, 2, 3, 4, 5], fn(round) {
    let previous = case admission() {
      Ok(pid) -> pid
      Error(Nil) -> first
    }
    let assert True = kill_admission()
    let _ = restarted(previous, 200)
    let assert True = supervised()
    let id = "after-" <> string.inspect(round)
    let #(_, outcome) =
      submit(fn() { runtime.submit(store, id, app.start, id) }, 50)
    let assert runtime.Accepted(_) = outcome
  })
  io.println(
    "Admission manager started with the application, restarted five times under its supervisor, and turns resumed",
  )
}
