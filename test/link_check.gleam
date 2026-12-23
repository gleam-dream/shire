//// Links between two contexts on PostgreSQL, run by `postgres_check`. The
//// asker and the helper are of `pair`; `simulation_test` runs the same links
//// in memory.

import gleam/bool
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/static_supervisor as supervisor
import gleam/result
import gleam/string
import gleam/time/duration
import installed
import pair.{type Asker, type Helper}
import pog
import rounds.{until_in_time}
import shire/error.{
  type Fault, Rejected, RetryLater, SchemaChanged, Storage, Unacknowledged,
}
import shire/internal/meter
import shire/link.{type Link}
import shire/port.{type Postgres}
import shire/runtime.{type Store, Accepted, Owed, Recorded, Refused}
import shire/telemetry

type World {
  World(
    pool: process.Name(pog.Message),
    asker: Asker(Postgres),
    helper: Helper(Postgres),
    /// The asker's store with both links.
    asking: Store(Postgres),
    helping: Store(Postgres),
  )
}

pub fn run(
  pool: process.Name(pog.Message),
  configured: fn(fn(pog.Config) -> pog.Config) -> process.Name(pog.Message),
) -> Nil {
  installed.new(pool, "asker", 1, [])
  installed.new(pool, "helper", 1, [])
  let w = opened(pool)
  wired(w)
  outcomes(w)
  raising(w)
  faults(w)
  limited(w)
  released(w)
  one_connection(configured(pog.pool_size(_, 1)))
  deployments(pool)
}

fn linked(
  asker: Asker(Postgres),
  helper: Helper(Postgres),
  asking: Store(Postgres),
  helping: Store(Postgres),
) -> Store(Postgres) {
  use store, link <- list.fold(
    [pair.questions(asker, helper), pair.news(asker, helper)],
    asking,
  )
  let assert Ok(store) = runtime.link(store, link, to: helping)
  store
}

fn opened(pool: process.Name(pog.Message)) -> World {
  let #(asker, helper) = #(pair.asker(), pair.helper())
  let asking = installed.open(asker.definition, pool)
  let helping = installed.open(helper.definition, pool)
  let asking = linked(asker, helper, asking, helping)
  World(pool:, asker:, helper:, asking:, helping:)
}

/// The words that a term has in another process.
@external(erlang, "shire_test_ffi", "copied")
fn copied(term: a) -> Int

/// A link joins only the two stores that it was written for.
fn wired(w: World) -> Nil {
  let bare = installed.open(w.asker.definition, w.pool)
  let questions = pair.questions(w.asker, w.helper)
  let wrong = fn(store, link: Link, to) {
    let assert Error(error.Mismatch("questions")) =
      runtime.link(store, link, to:)
    Nil
  }
  wrong(bare, questions, bare)
  wrong(w.helping, questions, w.helping)
  // Another value of the same definition has addresses of its own.
  wrong(bare, pair.questions(pair.asker(), w.helper), w.helping)
  wrong(bare, pair.questions(w.asker, pair.helper()), w.helping)
  // An outlet has one receiver.
  wrong(w.asking, questions, w.helping)
  // A link keeps nothing of the links that were made before it.
  let news = pair.news(w.asker, w.helper)
  let assert Ok(first) = runtime.link(bare, news, to: w.helping)
  let assert Ok(first) = runtime.link(first, questions, to: w.helping)
  let assert Ok(last) = runtime.link(bare, questions, to: w.helping)
  let assert Ok(last) = runtime.link(last, news, to: w.helping)
  assert copied(first) == copied(last)
  // A worker starts only when each outlet has one.
  let assert Ok(half) = runtime.link(bare, questions, to: w.helping)
  let assert Error(_) = runtime.start(half, duration.milliseconds(10))
  Nil
}

/// Publish the text, and return its due ticket.
fn published(w: World, id: String, address, text: String) -> runtime.Ticket {
  let assert Ok(#(_, Accepted(Nil))) =
    runtime.submit(w.asking, id, address, text)
  let assert Ok([ticket]) = runtime.ready(w.asking, 10)
  ticket
}

fn asked(w: World, text: String) -> runtime.Ticket {
  published(w, "ask " <> text, w.asker.ask, text)
}

fn delivered(w: World, ticket: runtime.Ticket) -> Result(Nil, Fault) {
  case runtime.deliver(w.asking, ticket) {
    Ok(_) -> Ok(Nil)
    Error(fault) -> Error(fault)
  }
}

/// What the helper recorded of an item, and what the asker did of the reply.
fn both(w: World, ticket: runtime.Ticket) {
  let id = "shire:asker:" <> runtime.id(ticket)
  let assert Ok(there) = runtime.audit(w.helping, id)
  let assert Ok(back) = runtime.audit(w.asking, id <> ":reply")
  #(
    option.map(there, fn(audit) { audit.recorded.outcome }),
    option.map(back, fn(audit) { audit.recorded.outcome }),
  )
}

/// Leave nothing pending for the next case.
fn discarded(w: World) -> Nil {
  installed.execute(w.pool, "DELETE FROM asker.shire_pending")
}

fn outcomes(w: World) -> Nil {
  let assert Ok([]) = runtime.ready(w.asking, 10)
  let check = fn(text, there, back) {
    let ticket = asked(w, text)
    let assert Ok(Nil) = delivered(w, ticket)
    let assert True = both(w, ticket) == #(Some(there), Some(back)) as text
    // Again: both sides answer from their receipts.
    let assert Ok(Nil) = delivered(w, ticket)
    let assert Ok([]) = runtime.ready(w.asking, 10)
    Nil
  }
  check("yes", Accepted("3"), Accepted(""))
  check("no", Refused("no"), Accepted(""))
  // The asker may refuse a reply. That is its recorded answer, and the
  // request is done.
  check("yes unwanted", Accepted("12"), Refused("unwanted"))
  // Whatever the helper records of a forwarded command ends the delivery. The
  // receipt here says that it was refused, and not why.
  list.each(
    [
      #("yes news", Accepted("8"), Accepted("")),
      #("no news", Refused("no"), Refused("")),
      #("owe", Owed, Accepted("")),
    ],
    fn(news) {
      let ticket = published(w, "tell " <> news.0, w.asker.tell, news.0)
      let assert Ok(#(_, Recorded("news", outcome))) =
        runtime.deliver(w.asking, ticket)
      let assert True = outcome == news.2
      let assert True = both(w, ticket) == #(Some(news.1), None)
    },
  )
  // A request that is owed is done. Its reply waits for the settlement.
  let ticket = asked(w, "owe an answer")
  let assert Ok(Nil) = delivered(w, ticket)
  let assert #(Some(Owed), None) = both(w, ticket)
  io.println(
    "postgres: over a link an answer and a refusal came back once, a refused reply and an owed forward ended the delivery, and an owed request ended without a reply",
  )
}

/// A mapping or a rule that raises fails the delivery, as a receiver's
/// exception does. What was committed before it stays.
fn raising(w: World) -> Nil {
  let check = fn(text, there) {
    let ticket = asked(w, text)
    let assert Error(error.CallbackFailed) = delivered(w, ticket)
    let assert True = both(w, ticket) == #(there, None) as text
    discarded(w)
  }
  check("yes unmappable", None)
  check("raise", None)
  check("yes unspeakable", Some(Accepted("15")))
  io.println(
    "postgres: a link whose mapping raised failed its delivery, before or after the other side's commit",
  )
}

/// Make each new receipt of a context fail with this SQLSTATE.
fn failing(w: World, context: String, code: String, work: fn() -> a) -> a {
  let on = fn(statements) {
    list.each(statements, installed.execute(w.pool, _))
  }
  on([
    "CREATE FUNCTION public.fail_"
      <> context
      <> "() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'made to fail' USING ERRCODE = '"
      <> code
      <> "'; END $$",
    "CREATE TRIGGER fail BEFORE INSERT ON "
      <> context
      <> ".shire_journal FOR EACH ROW EXECUTE FUNCTION public.fail_"
      <> context
      <> "()",
  ])
  let result = work()
  on([
    "DROP TRIGGER fail ON " <> context <> ".shire_journal",
    "DROP FUNCTION public.fail_" <> context <> "()",
  ])
  result
}

/// A fault of the other context is its answer: postponed if a later attempt
/// can clear it, and counted if somebody has to repair it, by the rules the
/// worker has for its own. A fault of the asker's own turn stays its own.
fn faults(w: World) -> Nil {
  let there = fn(code, text) {
    let ticket = asked(w, "yes " <> text)
    let started = clock()
    let fault = failing(w, "helper", code, fn() { delivered(w, ticket) })
    let ms = clock() - started
    let said = string.inspect(fault) <> " after " <> int.to_string(ms) <> " ms"
    let assert Ok(Nil) = delivered(w, ticket) as said
    #(fault, ms, said)
  }
  let postponed = fn(why: Fault) {
    Error(Unacknowledged(RetryLater(meter.reason(why))))
  }
  let counted = fn(code) {
    let #(fault, _, said) = there(code, code)
    let assert True =
      fault == Error(Unacknowledged(Rejected("storage " <> code)))
      as { code <> ": " <> said }
  }
  let #(fault, _, said) = there("53100", "53100")
  let assert True = fault == postponed(Storage("53100")) as said
  // The helper tries again until its 5 s are nearly over, so a busy machine can
  // be too late here as in `limited`.
  until_in_time("a delivery to a contended helper", fn(round) {
    let #(fault, ms, said) = there("40001", "40001" <> round)
    let in_time = fault == postponed(error.Busy)
    let ended = fault == Error(error.Unanswered) && ms > 4900
    let assert True = in_time || ended as said
    case in_time {
      True -> Ok(Nil)
      False -> Error(said)
    }
  })
  counted("42501")
  counted("57014")
  // The reply is the asker's own turn.
  let ticket = asked(w, "yes, a reply")
  let assert Error(Storage("42501")) =
    failing(w, "asker", "42501", fn() { delivered(w, ticket) })
  let assert #(Some(Accepted(_)), None) = both(w, ticket)
  let assert Ok(Nil) = delivered(w, ticket)
  let assert #(Some(Accepted(_)), Some(Accepted(_))) = both(w, ticket)
  io.println(
    "postgres: a passing fault of the other context postponed a delivery, a lasting one was counted, and the asker's own stayed its own",
  )
}

/// A turn over a link has what is left of its delivery's limit. If it took a
/// full one of its own, the delivery would end it, and answer
/// `Unanswered` where nothing was committed.
///
/// A turn gives up 100 ms before its delivery would end it. A machine that
/// stands still for longer than that gives the other answers here, and they are
/// right: none says that something was committed or refused, so the worker
/// postpones the item, and the next delivery finishes it. Each round holds
/// Shire to that. The answer of a machine that is in time is asked of one.
fn limited(w: World) -> Nil {
  let patient = runtime.within(w.asking, duration.milliseconds(1200))
  let later = fn(fault) { Unacknowledged(RetryLater(meter.reason(fault))) }
  let try = fn(context, in_time: Fault, late: List(Fault)) {
    use round <- until_in_time("a delivery to a contended " <> context)
    let ticket = asked(w, "yes, contended " <> context <> round)
    let #(ended, ms) =
      failing(w, context, "40001", fn() {
        let started = clock()
        let ended = runtime.deliver(patient, ticket) |> result.replace(Nil)
        #(ended, clock() - started)
      })
    let #(there, back) = both(w, ticket)
    let said =
      string.inspect(ended)
      <> " after "
      <> int.to_string(ms)
      <> " ms, with "
      <> string.inspect(there)
      <> " at the helper"
    // On any machine. No receipt could be written where turns contend, and
    // nobody gives up before the limit.
    let known = list.map([in_time, ..late], Error)
    let assert True = list.contains(known, ended) && ms > 900 as said
    let assert True = back == None && { there == None || context == "asker" }
      as said
    let assert Ok(Nil) = delivered(w, ticket) as said
    let assert #(Some(Accepted(_)), Some(Accepted(_))) = both(w, ticket)
    let arrived = there != None || context == "helper"
    case ended == Error(in_time) && ms < 1500 && arrived {
      True -> Ok(ms)
      False -> Error(said)
    }
  }
  // Late, the delivery ends while it looks at its own item, or is ended while
  // the helper still tries.
  let there = try("helper", later(error.Busy), [error.Busy, error.Unanswered])
  // Late, the delivery is ended while the reply still tries, or the helper has
  // had no time to answer or to hear that its answer was committed.
  let back =
    try("asker", error.Busy, [
      error.Unanswered,
      error.Uncertain,
      later(error.Busy),
      later(error.Uncertain),
    ])
  // The other store's own limit counts too, if it is shorter. Without it the
  // delivery would take 5 s.
  let hasty = runtime.within(w.helping, duration.milliseconds(300))
  let asking = installed.open(w.asker.definition, w.pool)
  let asking = linked(w.asker, w.helper, asking, hasty)
  {
    use round <- until_in_time("a delivery to a hasty helper")
    let ticket = asked(World(..w, asking:), "yes, in haste" <> round)
    let #(ended, ms) =
      failing(w, "helper", "40001", fn() {
        let started = clock()
        let ended = runtime.deliver(asking, ticket) |> result.replace(Nil)
        #(ended, clock() - started)
      })
    let said = string.inspect(ended) <> " after " <> int.to_string(ms) <> " ms"
    let assert True = ended == Error(later(error.Busy)) as said
    discarded(w)
    case ms < 1000 {
      True -> Ok(Nil)
      False -> Error(said)
    }
  }
  // A worker hands on its few attempts too, so that a contended receiver does
  // not keep its page. Without them it would keep it for 5 s.
  let postponed = fn() {
    installed.number(
      w.pool,
      "SELECT count(*) FROM asker.shire_pending WHERE available > due",
    )
    == 1
  }
  let gave_up = {
    use round <- until_in_time("a worker's postponement")
    let _ = asked(w, "yes, by a worker" <> round)
    let ms =
      failing(w, "helper", "40001", fn() {
        let started = clock()
        let assert Ok(worker) =
          runtime.start(w.asking, duration.milliseconds(5))
        until("the postponement", postponed)
        let ms = clock() - started
        let assert Ok(Nil) = runtime.stop(worker.data)
        ms
      })
    discarded(w)
    case ms < 1500 {
      True -> Ok(ms)
      False -> Error("after " <> int.to_string(ms) <> " ms")
    }
  }
  io.println(
    "postgres: a delivery over a link with a limit of 1200 ms ended after "
    <> int.to_string(there)
    <> " ms with a contended receiver and "
    <> int.to_string(back)
    <> " ms with a contended reply, both as certainly not committed; a worker gave up after "
    <> int.to_string(gave_up)
    <> " ms",
  )
}

@external(erlang, "shire_poller", "stop")
fn stop(supervisor: process.Pid) -> Result(Nil, Fault)

@external(erlang, "shire_ffi", "clock")
fn clock() -> Int

/// Collect what the worker says until `enough`.
fn events(
  from: process.Subject(telemetry.Event),
  seen: List(telemetry.Event),
  enough: fn(List(telemetry.Event)) -> Bool,
) -> List(telemetry.Event) {
  case enough(seen) {
    True -> seen
    False -> {
      let assert Ok(event) = process.receive(from, 10_000)
      events(from, [event, ..seen], enough)
    }
  }
}

/// While the helper is being released, the asker's work waits, however often
/// it is tried. The control is a receiver written by hand that rejects.
fn released(w: World) -> Nil {
  let ticket = asked(w, "yes, after the release")
  let id = runtime.id(ticket)
  let rename = fn(from, to) {
    installed.execute(
      w.pool,
      "ALTER VIEW helper.shire_revision_"
        <> from
        <> " RENAME TO shire_revision_"
        <> to,
    )
  }
  rename("1", "2")
  let assert Error(SchemaChanged) =
    runtime.submit(w.helping, "any", w.helper.answer, "yes")
  let watched = fn(store, enough) {
    let said = process.new_subject()
    let store = installed.observed(store, process.send(said, _))
    let assert Ok(tree) =
      supervisor.new(supervisor.OneForOne)
      |> supervisor.add(runtime.supervised(store, duration.milliseconds(5)))
      |> supervisor.start
    let seen = events(said, [], enough)
    #(seen, fn() { stop(tree.pid) })
  }
  // The outer call says that the receiver answered, and the reason is for the
  // one who delivers it by hand.
  let postponed = fn(event) {
    case event {
      telemetry.Called(call: telemetry.Deliver(name, work, _), ending:, ..) ->
        name == "questions"
        && work == id
        && ending == telemetry.Failed("retry later")
      _ -> False
    }
  }
  let assert True =
    delivered(w, ticket) == Error(Unacknowledged(RetryLater("schema changed")))
  let #(_, end) =
    watched(w.asking, fn(seen) { list.count(seen, postponed) >= 5 })
  let assert Ok([]) = runtime.quarantined(w.asking, 10)
  // The release is taken back, or the asker's node starts with the new code.
  rename("2", "1")
  until("the item", fn() { runtime.audit_delivery(w.asking, id) != Ok(None) })
  let assert Ok(Nil) = end()
  let assert #(Some(Accepted(_)), Some(Accepted(_))) = both(w, ticket)

  let bare = installed.open(w.asker.definition, w.pool)
  let assert Ok(rejecting) =
    runtime.connect(
      bare,
      w.asker.questions,
      one_at_a_time_by: fn(_) { "" },
      to: fn(_, _, _) { Error(Rejected("schema changed")) },
    )
  let assert Ok(rejecting) =
    runtime.link(rejecting, pair.news(w.asker, w.helper), to: w.helping)
  let control = asked(w, "yes, rejected")
  let #(_, end) =
    watched(rejecting, fn(seen) {
      list.any(seen, fn(event) {
        event
        == telemetry.Quarantined(
          "asker",
          "questions",
          runtime.id(control),
          "rejected",
        )
      })
    })
  until("the quarantine", fn() { runtime.quarantined(w.asking, 10) != Ok([]) })
  let assert Ok(Nil) = end()
  let assert Ok([runtime.Quarantined(id: paused, failures: 3, ..)]) =
    runtime.quarantined(w.asking, 10)
  let assert True = paused == runtime.id(control)
  discarded(w)
  io.println(
    "postgres: five deliveries to a context at another release paused nothing, and the item arrived afterwards; a receiver that rejected paused it at the third",
  )
}

fn until(what: String, holds: fn() -> Bool) -> Nil {
  until_loop(what, holds, 500)
}

fn until_loop(what: String, holds: fn() -> Bool, left: Int) -> Nil {
  use <- bool.guard(holds(), Nil)
  let assert True = left > 0 as { "waited for " <> what }
  process.sleep(20)
  until_loop(what, holds, left - 1)
}

/// Both contexts in one database and on one pool of one connection. The
/// delivery holds it in none of its steps while it needs it for another.
fn one_connection(pool: process.Name(pog.Message)) -> Nil {
  let w = opened(pool)
  let ticket = asked(w, "yes, on one connection")
  let started = clock()
  let assert Ok(Nil) = delivered(w, ticket)
  let assert True = clock() - started < 1000
  let assert #(Some(Accepted(_)), Some(Accepted(_))) = both(w, ticket)
  // The control: a delivery that needs a connection while its caller holds
  // the only one waits until the driver takes it from the caller, after 5 s.
  let ticket = asked(w, "yes, on a held connection")
  let waited = process.new_subject()
  let _ =
    pog.transaction(pog.named_connection(pool), fn(_) {
      let started = clock()
      let _ = delivered(w, ticket)
      Ok(process.send(waited, clock() - started))
    })
  let assert Ok(ms) = process.receive(waited, 0)
  let assert True = ms > 2000
  let assert Ok(Nil) = delivered(w, ticket)
  io.println(
    "postgres: a request between two contexts on one pool of one connection was delivered",
  )
}

/// Two deployments of the asker, a database each, send to one helper. Their
/// message IDs are equal, and what they send does not meet.
fn deployments(pool: process.Name(pog.Message)) -> Nil {
  installed.create(pool, "south")
  let other = installed.connect("south", pog.pool_size(_, 2))
  installed.new(other, "asker", 1, [])
  let north = opened(pool)
  let asker = pair.asker()
  let south =
    World(
      ..north,
      pool: other,
      asker:,
      asking: linked(
        asker,
        north.helper,
        installed.open(asker.definition, other),
        north.helping,
      ),
    )
  let send = fn(w: World, id, text) {
    let ticket = published(w, id, w.asker.tell, text)
    #(ticket, delivered(w, ticket))
  }
  let answers = fn() {
    installed.number(pool, "SELECT count(*) FROM helper.shire_journal")
  }
  let before = answers()
  // The control: other IDs do not meet.
  let assert #(_, Ok(Nil)) = send(north, "from the north", "yes")
  let assert #(_, Ok(Nil)) = send(south, "from the south", "yes")
  let assert True = answers() == before + 2
  let assert #(a, Ok(Nil)) = send(north, "same", "yes")
  let assert #(b, Ok(Nil)) = send(south, "same", "yes")
  let assert True = runtime.id(a) != runtime.id(b)
  let assert True = answers() == before + 4
  let assert #(_, Ok(Nil)) = send(north, "other", "yes, north")
  let assert #(_, Ok(Nil)) = send(south, "other", "yes, south")
  let assert True = answers() == before + 6
  io.println(
    "postgres: two deployments of one context sent equal message IDs to a shared receiver, and each command was taken",
  )
}
