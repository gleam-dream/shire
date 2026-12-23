//// What an operator is told, step by step: `gleam run -m overview_postgres`.

import billing/bill.{Dispute}
import contracts
import contracts/ids.{Household, OfferId, TariffId}
import contracts/month.{Month}
import contracts/offer.{Accept, Save, Terms, Used}
import contracts/postgres as sales
import contracts/switch.{
  Approve, GridAccepted, GridAnswered, GridUndone, PaymentOverdue, Reviewed,
  Withdraw,
}
import gleam/erlang/process.{type Subject}
import gleam/io
import gleam/list
import gleam/option.{Some}
import gleam/string
import gleam/time/duration
import metering
import metering/meter.{Exchanged}
import metering/postgres as meters
import metering/reading.{Confirm, Known, Record}
import shire/runtime
import shire/telemetry
import supplier/overview.{
  type Act, type Line, AskAgain, Context, Decide, Nothing, Question, Repair,
  Serve, StartWorker, Telephone,
}
import trial.{accepted, eventually, execute, feb, jan}

pub fn main() -> Nil {
  let pool = trial.pool()
  let app = trial.open(pool)
  let events = process.new_subject()
  let observer = process.new_name("observer")
  let assert Ok(_) =
    telemetry.observer(observer, process.send(events, _)).start()
  let metering = runtime.observed(app.stores.metering, observer)
  let stores = [metering, app.stores.contracts, app.stores.billing]
  let look = fn() {
    let assert Ok(lines) =
      overview.look(overview.contexts(app), duration.milliseconds(1500))
    lines
  }
  let read = fn(id, command) {
    accepted(app.stores.metering, id, app.metering.reading, command)
  }
  let to_bill = fn(id, command) {
    accepted(app.stores.billing, id, app.billing.bill, command)
  }
  assert look() == []

  trial.working(stores, fn() { trial.moves_in(app, "h1") })
  // No worker runs.
  read("jan", Record("h1", jan, 200, 100))
  assert brief(look()) == [#("metering", "use_known", 1, Nothing)]
  eventually("nobody takes it", fn() {
    brief(look()) == [#("metering", "use_known", 1, StartWorker)]
  })

  trial.working(stores, fn() {
    // The bill is due in two weeks.
    let quiet = #("billing", "its own workflows", 1, Nothing)
    eventually("all is well", fn() { brief(look()) == [quiet] })

    // A question whose answer somebody has to look for.
    to_bill("dispute", Dispute("h1", jan))
    let owed = #("billing", "answers to doubts", 1, Nothing)
    let giving_up = #("metering", "its own workflows", 1, Nothing)
    eventually("an answer is owed", fn() { brief(look()) == [giving_up, owed] })
    let assert Some(Known(_, verifying: True)) = trial.month(app, "h1", jan)
    // It would be late if it had to be here at once.
    let assert [_, _, Context(name, store, [doubts], others)] =
      overview.contexts(app)
    let at_once = Question(..doubts, within: duration.seconds(0))
    let assert Ok(late) =
      overview.look(
        [Context(name, store, [at_once], others)],
        duration.minutes(1),
      )
    assert list.contains(brief(late), #(
      "billing",
      "answers to doubts",
      1,
      AskAgain,
    ))

    // The listener's table is gone.
    execute(pool, "ALTER TABLE billing.bills RENAME TO away")
    read("feb", Record("h1", feb, 200, 100))
    let reason = "rejected storage 42P01"
    let broken = #("metering", "use_known/billing", 1, Repair(reason))
    eventually("a repair is asked for", fn() {
      brief(look()) == [broken, giving_up, owed]
    })
    io.print(overview.to_text(look()))
    execute(pool, "ALTER TABLE billing.away RENAME TO bills")
    assert runtime.resume_all(metering, paused_for: reason) == Ok(1)
    read("looked", Confirm("h1", jan))
    let quiet = #("billing", "its own workflows", 2, Nothing)
    eventually("all is well again", fn() { brief(look()) == [quiet] })
  })

  // A switch, and whom it waits for at each stage.
  trial.working(stores, fn() {
    let store = app.stores.contracts
    let h1 = Household("h1")
    let to_offer = fn(id, command) {
      accepted(store, id, app.contracts.offer, command)
    }
    let waits_for = fn(whom, act) {
      eventually("a switch waits for " <> whom, fn() {
        list.contains(brief(look()), #("contracts", whom, 1, act))
      })
    }
    let offer = OfferId("night")
    let months = [Used(Month(jan), 1)]
    let terms = Terms(TariffId("flat"), present: 1, offered: 1, months:)
    to_offer("save", Save(h1, offer, terms))
    to_offer("accept", Accept(h1, offer))
    waits_for("answers to questions about meters", Nothing)
    let overdue = PaymentOverdue(h1, Month(jan))
    accepted(store, "overdue", app.contracts.switch, overdue)
    accepted(metering, "new meter", app.metering.meter, Exchanged("h1"))
    waits_for("a review", Decide)
    let approve = Reviewed(h1, 1, Approve)
    accepted(store, "approve", app.contracts.switch, approve)
    waits_for("the grid operator", Nothing)

    // It accepts, and has no time left to answer the next order.
    let waits = contracts.Waits(..contracts.waits(), grid: duration.seconds(0))
    let assert Ok(hasty) = contracts.new(sales.ports(), waits)
    let assert Ok(store) = runtime.open(hasty.definition, pool)
    let accept = GridAnswered(h1, 1, GridAccepted)
    accepted(store, "grid accepts", hasty.switch, accept)
    accepted(store, "withdraw", hasty.switch, Withdraw(h1, 1))
    waits_for("the grid operator", Telephone)
    io.print(overview.to_text(look()))
    let undone = GridAnswered(h1, 1, GridUndone)
    accepted(store, "telephoned", hasty.switch, undone)
    let quiet = #("billing", "its own workflows", 2, Nothing)
    eventually("no switch waits", fn() { brief(look()) == [quiet] })
  })

  // Another release that does not know the listeners.
  let assert Ok(bare) = metering.new(meters.ports(), metering.waits())
  let assert Ok(bare) = runtime.open(bare.definition, pool)
  let unserved = fn(count) {
    let assert Ok(lines) =
      overview.look(
        [Context("metering", bare, [], fn() { Ok([]) })],
        duration.minutes(1),
      )
    list.sort(brief(lines), fn(a, b) { string.compare(a.1, b.1) })
    == [
      #("metering", "use_known/billing", count, Serve),
      #("metering", "use_known/contracts", count, Serve),
    ]
  }
  assert unserved(0)
  use <- trial.working([bare])
  read("mar", Record("h1", feb + 1, 200, 100))
  eventually("a copy waits for each of them", fn() { unserved(1) })

  let #(said, taken) = heard(events, [], 0)
  assert list.contains(said, "metering: a worker started")
  assert list.any(said, string.ends_with(_, "for use_known/billing: rejected"))
  // Billing took each of the two versions once. Its other turns are the dispute
  // and the answer.
  assert taken == 2
  assert trial.turns(pool, "billing", "bill") == 4
  io.println(
    "overview: it named the missing worker, the broken listener, the question without an answer and what a switch waits for, and was quiet when nobody had to act",
  )
}

fn brief(lines: List(Line)) -> List(#(String, String, Int, Act)) {
  use line <- list.map(lines)
  #(line.context, line.whom, line.waiting, line.act)
}

/// What was worth a line in the log, and how many copies billing has taken.
fn heard(
  events: Subject(telemetry.Event),
  said: List(String),
  taken: Int,
) -> #(List(String), Int) {
  case process.receive(events, 100) {
    Error(Nil) -> #(said, taken)
    Ok(event) -> {
      let taken = case event {
        telemetry.Called(
          call: telemetry.Deliver(workflow: "use_known/billing", ..),
          ending: telemetry.Accepted,
          ..,
        ) -> taken + 1
        _ -> taken
      }
      heard(
        events,
        list.append(option.values([overview.heard(event)]), said),
        taken,
      )
    }
  }
}
