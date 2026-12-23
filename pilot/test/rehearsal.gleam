//// Some work of the case desk, for a rehearsal of a release: `scripts/rehearsal`
//// runs it with the last release's code and with the new one's, on one
//// database. It is a test, so no shipment carries it.
////
////   gleam run -m rehearsal <word>
////
//// The word goes into every ID, so each run has work of its own. It prints
//// `served`, or `refused` if the database is at another release than this
//// code, and fails on everything else.

import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/result
import gleam/string
import pilot/casedesk.{type Desk}
import pilot/config
import pog
import shire/error
import shire/port.{type Postgres}
import shire/runtime

@external(erlang, "pilot_ffi", "args")
fn args() -> List(String)

@external(erlang, "pilot_ffi", "halt")
fn halt(code: Int) -> Nil

pub fn main() -> Nil {
  let assert [word] = args()
  let assert Ok(settings) = config.load()
  let pool = process.new_name("rehearsal")
  let assert Ok(_) = pog.start(config.pool(settings, pool))
  let assert Ok(desk) = casedesk.app(casedesk.postgres())
  case serve(desk, pool, word) {
    Ok(Nil) -> io.println("served")
    Error(error.SchemaChanged) -> io.println("refused")
    Error(fault) -> {
      io.println("failed " <> string.inspect(fault))
      halt(1)
    }
  }
}

/// Every command once, one request twice, and a deadline that has passed. It
/// also delivers what an earlier run left.
fn serve(
  desk: Desk(Postgres),
  pool: process.Name(pog.Message),
  word: String,
) -> Result(Nil, error.Fault) {
  use store <- result.try(runtime.open(desk.definition, pool))
  let store = runtime.checked(store)
  let accepted = fn(step, command) {
    use #(_, outcome) <- result.map(runtime.submit(
      store,
      word <> "-" <> step,
      desk.manage,
      command,
    ))
    let assert runtime.Accepted(_) = outcome
    Nil
  }
  use _ <- result.try(accepted("open", casedesk.OpenCase(word, 60_000)))
  use _ <- result.try(accepted("open", casedesk.OpenCase(word, 60_000)))
  use _ <- result.try(accepted("extend", casedesk.Extend(word, 1000)))
  use _ <- result.try(accepted("resolve", casedesk.Resolve(word)))
  use _ <- result.try(accepted("late", casedesk.OpenCase(word <> "-late", 1)))
  process.sleep(20)
  use due <- result.try(runtime.ready(store, 10))
  let assert [_, ..] = due
  list.try_each(due, runtime.deliver(store, _))
}
