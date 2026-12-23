//// A node of the two linked contexts: it serves the clerk, and its link goes
//// to the office's own database. As `office` it only has a store of the
//// office, on the other side of the network.
////
////     work            deliver the clerk's questions and fetch its replies
////     work unnumbered WRONG ON PURPOSE, for the control: a receiver by hand,
////                     which gives the office a new ID at each call
////     ask <id> <ms>   ask once: `answer <id> <ms> <answer>`
////     close <id> <ms> close a case, which settles what was owed
////     hold <office | told | none>   stop where a turn there has saved

import folio/error
import folio/runtime
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/result
import gleam/string
import gleam/time/duration
import hosts/console.{held}
import hosts/database.{env}
import hosts/linked

pub fn main() -> Nil {
  let lines = console.lines()
  let name = env("HOSTS_DATABASE")
  let office = linked.office(held("office", _))
  let clerk = linked.clerk(held("told", _))
  let there = database.pool(database.Second, name, 8)
  let assert Ok(cases) = runtime.open(office.definition, there)
  let here = case env("HOSTS_RELEASE") {
    "office" -> Error(Nil)
    _ -> {
      let pool = database.pool(database.First, name, 8)
      let assert Ok(store) = runtime.open(clerk.definition, pool)
      Ok(store)
    }
  }
  io.println("ready")
  serve(lines, clerk, office, here, cases)
}

fn serve(
  lines,
  clerk: linked.Clerk,
  office: linked.Office,
  here,
  cases,
) -> Nil {
  case string.split(process.receive_forever(lines), " "), here {
    ["work"], Ok(store) -> {
      let assert Ok(store) =
        runtime.link(store, linked.questions(clerk, office), to: cases)
      let assert Ok(_) = runtime.start(store, duration.milliseconds(20))
      io.println("working")
    }
    ["work", "unnumbered"], Ok(store) -> {
      let assert Ok(store) =
        runtime.connect(
          store,
          clerk.questions,
          one_at_a_time_by: fn(_) { "" },
          to: fn(id, question, _) {
            let id = id <> "-" <> int.to_string(int.random(1_000_000_000))
            runtime.submit(cases, id, office.cases, linked.Open(question))
            |> result.replace(Nil)
            |> result.replace_error(error.RetryLater("office"))
          },
        )
      let assert Ok(_) = runtime.start(store, duration.milliseconds(20))
      io.println("working")
    }
    ["ask", id, ms], Ok(store) ->
      answer(id, ms, fn(ms) {
        runtime.submit(
          runtime.within(store, duration.milliseconds(ms)),
          id,
          clerk.ask,
          id,
        )
        |> result.map(fn(r) { string.inspect(r.1) })
      })
    ["close", id, ms], _ ->
      answer(id, ms, fn(ms) {
        runtime.submit(
          runtime.within(cases, duration.milliseconds(ms)),
          "close-" <> id,
          office.cases,
          linked.Close(id),
        )
        |> result.map(fn(r) { string.inspect(r.1) })
      })
    ["hold", place], _ -> console.hold(place)
    other, _ -> panic as { "unknown: " <> string.join(other, " ") }
  }
  serve(lines, clerk, office, here, cases)
}

fn answer(id, ms, submit: fn(Int) -> Result(String, error.Fault)) -> Nil {
  let assert Ok(ms) = int.parse(ms)
  use <- console.answer(id)
  case submit(ms) {
    Ok(answer) -> answer
    Error(fault) -> string.inspect(fault)
  }
}
