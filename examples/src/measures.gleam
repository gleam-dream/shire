//// Shire's events in an application's metrics. Shire has no library for
//// them, so `execute` stands for the one you use: for example Erlang's
//// `telemetry:execute/3`, which takes a name, measurements and labels.
//// Run on a disposable cluster: `scripts/bench measures`.

import adversity_support as s
import check
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import gleam/time/duration
import installed
import reminders
import shire/runtime
import shire/telemetry.{type Event}

type Execute =
  fn(String, List(#(String, Int)), List(#(String, String))) -> Nil

fn handle(event: Event, execute: Execute) -> Nil {
  case event {
    telemetry.Called(context:, call:, ending:, attempts:, spent:, ..) -> {
      let #(kind, workflow) = case call {
        telemetry.Submit(workflow) -> #("submit", workflow)
        telemetry.Deliver(workflow, ..) -> #("deliver", workflow)
        telemetry.Read -> #("read", "")
        telemetry.Upkeep -> #("upkeep", "")
      }
      execute(
        "shire.call",
        [
          #("attempts", attempts),
          #("queued_us", spent.instance + spent.place + spent.connection),
          #("running_us", spent.running),
          #("commit_us", spent.commit),
        ],
        [
          #("context", context),
          #("call", kind),
          #("workflow", workflow),
          #("ending", string.inspect(ending)),
        ],
      )
    }
    // The work ID is for a log. As a label it would be a series for each item.
    telemetry.Quarantined(context:, workflow:, work:, fault:) -> {
      io.println_error("shire paused " <> work <> ": " <> fault)
      execute("shire.quarantined", [#("count", 1)], [
        #("context", context),
        #("workflow", workflow),
        #("fault", fault),
      ])
    }
    telemetry.Unheard(context:, event:, ..) ->
      execute("shire.unheard", [#("count", 1)], [
        #("context", context),
        #("event", event),
      ])
    telemetry.WorkerStarted(context) ->
      execute("shire.worker_started", [#("count", 1)], [#("context", context)])
    telemetry.PageLost(context) ->
      execute("shire.page_lost", [#("count", 1)], [#("context", context)])
    telemetry.Dropped(events) ->
      execute("shire.dropped", [#("count", events)], [])
  }
}

pub fn main() -> Nil {
  let pool = check.connect()
  let assert Ok(app) = reminders.new(reminders.postgres())
  let series = process.new_subject()
  let store =
    installed.open(app.program, pool)
    |> installed.observed(
      handle(_, fn(name, _, labels) { process.send(series, #(name, labels)) }),
    )
  let assert Ok(worker) = runtime.start(store, duration.milliseconds(10))
  let ids = s.repeat(200, fn(n) { "item" <> int.to_string(n) })
  list.each(ids, fn(id) {
    let assert Ok(_) = runtime.submit(store, id, app.start, id)
  })
  s.until(
    fn() {
      let assert Ok(backlog) = runtime.backlog(store)
      backlog.pending == 0
    },
    20_000,
    "the reminders",
  )
  let assert Ok(Nil) = runtime.stop(worker.data)
  process.sleep(100)
  let sent = received(series, [])
  let different = list.unique(sent)
  let assert True = list.length(sent) >= 400
  let assert True = list.length(different) <= 8 as string.inspect(different)
  let assert True =
    list.contains(
      different,
      #("shire.call", [
        #("context", "reminders"),
        #("call", "deliver"),
        #("workflow", "reminder"),
        #("ending", "Accepted"),
      ]),
    )
  io.println(
    "Measures: "
    <> int.to_string(list.length(sent))
    <> " measurements of 200 items in "
    <> int.to_string(list.length(different))
    <> " series",
  )
}

fn received(from: process.Subject(a), all: List(a)) -> List(a) {
  case process.receive(from, 0) {
    Ok(one) -> received(from, [one, ..all])
    Error(Nil) -> all
  }
}
