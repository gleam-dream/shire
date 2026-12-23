//// `runtime.erase` and `runtime.forget`: what they leave in every table, and
//// what each later use of an erased message ID comes to. `scripts/check` runs
//// it.

import gleam/dict
import gleam/dynamic.{type Dynamic}
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import installed
import owing.{Approve, Open}
import owing_check.{type World, insist, now, opened, until, working}
import pair
import pog
import reply_check
import rounds.{until_in_time}
import shire/codec
import shire/conformance.{call}
import shire/error.{type Fault, Erased, Rejected, Unacknowledged}
import shire/internal/moment
import shire/internal/protocol as p
import shire/internal/queries/sql as queries
import shire/link
import shire/runtime.{Accepted, Erasure, Owed, Refused}
import shire/workflow

/// `scripts/planted` runs them by name, each with one guard taken out.
const scenarios = [
  #("owed", owed),
  #("linked", linked),
  #("moving", moving),
  #("late", late),
  #("orphaned", orphaned),
  #("given", given),
  #("coupled", coupled),
  #("taken", taken),
  #("repeated", repeated),
  #("settling", settling),
  #("worker", worker),
  #("renewed", renewed),
  #("vanished", vanished),
  #("reused", reused),
  #("meanwhile", meanwhile),
  #("used_again", used_again),
  #("several", several),
  #("granted", granted),
  #("copied", copied),
  #("compared", compared),
  #("cut", cut),
  #("raced", raced),
  #("apart", apart),
]

pub fn main() -> Nil {
  let pool = installed.connect("postgres", pog.pool_size(_, 8))
  let only = scenario()
  use #(name, run) <- list.each(scenarios)
  case only == "" || only == name {
    True -> alone(fn() { run(pool) })
    False -> Nil
  }
}

/// Each scenario has pools of its own, and the server only so many places.
@external(erlang, "shire_test_ffi", "alone")
fn alone(scenario: fn() -> Nil) -> Nil

@external(erlang, "shire_test_ffi", "scenario")
fn scenario() -> String

@external(erlang, "file", "read_file")
fn read_file(path: String) -> Result(String, Dynamic)

/// Give the database the functions that look through every table.
fn search(pool: Pool) -> Nil {
  let assert Ok(text) = read_file("scripts/named.sql")
  // The driver takes one statement at a time.
  let assert Ok(#(forms, named)) = string.split_once(text, "-- public.named")
  installed.execute(pool, forms)
  installed.execute(pool, "-- public.named" <> named)
}

/// The tables of the database that hold this text, of Shire and of the
/// application.
fn named(pool: Pool, text: String) -> List(String) {
  owing_check.rows(
    pool,
    "SELECT name, '' FROM public.named('" <> text <> "') ORDER BY 1",
  )
  |> list.map(fn(row) { row.0 })
}

/// Every command here is one text, or starts with one: whose is it?
fn of(person: String) -> fn(String, String, Timestamp) -> Result(Bool, Nil) {
  fn(_, command, _) {
    codec.decode(codec.text, command)
    |> result.map(string.contains(_, person))
    |> result.replace_error(Nil)
  }
}

fn owed(pool: process.Name(pog.Message)) -> Nil {
  installed.new(pool, "office", 1, [owing.case_table])
  let app = owing.office(owing.case_postgres(), owing.rule)
  let s = runtime.checked(installed.open(app.definition, pool))
  let submit = fn(id, command) { runtime.submit(s, id, app.cases, command) }
  let about = fn(_, _, _) { Ok(True) }
  let assert Ok(now) = runtime.now(s) |> result.map(moment.unix)
  let assert Ok(#(_, Owed)) = submit("ask", Open("ada", now + 60_000))
  // The request is open, and its deadline waits: both are named.
  let assert Ok(Erasure(0, [_, _] as waiting, [])) = runtime.erase(s, about)
  let assert ["input:ask", "work:" <> _] = list.sort(waiting, string.compare)
  let assert Ok(#(_, Owed)) = submit("ask", Open("ada", now + 60_000))
  let assert Ok(Some(runtime.Open)) = runtime.settlement(s, "ask", app.cases)
  let assert Ok(#(_, Accepted("approved"))) = submit("yes", Approve("ada"))
  let assert Ok(Erasure(2, [], [])) = runtime.erase(s, about)
  let assert Ok(Erasure(0, [], [])) = runtime.erase(s, about)
  let assert Error(Erased) = runtime.settlement(s, "ask", app.cases)
  let assert Ok(None) = runtime.settlement(s, "never", app.cases)
  let assert Error(Erased) = submit("ask", Open("ada", now + 60_000))
  let assert Error(Erased) = submit("yes", Approve("ada"))
  let assert 0 =
    installed.number(
      pool,
      "SELECT (SELECT count(*) FROM office.shire_obligations)
        + (SELECT count(*) FROM office.shire_instances)
        + (SELECT count(*) FROM office.shire_pending)",
    )
  io.println(
    "postgres: an open request blocks its erasure, and a settled one goes with it",
  )
}

fn linked(pool: process.Name(pog.Message)) -> Nil {
  installed.new(pool, "asker", 1, [])
  installed.new(pool, "helper", 1, [])
  let #(asker, helper) = #(pair.asker(), pair.helper())
  let helping = installed.open(helper.definition, pool)
  let asking = installed.open(asker.definition, pool)
  let assert Ok(asking) =
    runtime.link(asking, pair.questions(asker, helper), to: helping)
  let assert Ok(asking) =
    runtime.link(asking, pair.news(asker, helper), to: helping)

  // The receiver took the message, the sender does not know it yet, and the
  // receiver is erased first. `there` is the link's first step.
  let there = fn(ticket, text) {
    let id = "shire:asker:" <> runtime.id(ticket)
    let assert Ok(#(_, Accepted(_))) =
      runtime.submit(helping, id, helper.answer, text)
    id
  }
  let publish = fn(id, address, text) {
    let assert Ok(#(_, Accepted(Nil))) =
      runtime.submit(asking, id, address, text)
    let assert Ok([ticket]) = runtime.ready(asking, 10)
    ticket
  }
  let deliver = fn(ticket) {
    runtime.deliver(asking, ticket) |> result.replace(Nil)
  }
  let received = fn() {
    installed.number(pool, "SELECT count(*) FROM helper.shire_journal")
  }

  // Without a reply the item is done.
  let news = publish("n1", asker.tell, "yes ada 1")
  let _ = there(news, "yes ada 1")
  let assert Ok(Erasure(1, [], [])) = runtime.erase(helping, of("ada"))
  let assert Ok(Nil) = deliver(news)
  let assert 0 = received()

  // With a reply nobody can say what it was. The item waits for a person.
  let question = publish("q1", asker.ask, "yes ada 2")
  let _ = there(question, "yes ada 2")
  let assert Ok(Erasure(1, [], [])) = runtime.erase(helping, of("ada"))
  let assert Error(Unacknowledged(Rejected("erased"))) = deliver(question)
  let assert 0 = received()
  // The sender's erasure names it, so the sender goes first.
  let assert Ok(Erasure(_, [waiting], [])) = runtime.erase(asking, of("ada"))
  let assert True = waiting == runtime.id(question)

  // The control: with the ID forgotten, the receiver decides again.
  process.sleep(5)
  let assert Ok(2) = runtime.forget(helping, duration.milliseconds(1), 10)
  let assert Ok(Nil) = deliver(question)
  let assert 1 = received()

  // The answer is on its way once more, and both are erased before it arrives.
  let question = publish("q2", asker.ask, "yes ada 3")
  let assert Ok(Nil) = deliver(question)
  let slow =
    link.request(
      from: asker.questions,
      to: helper.answer,
      command: fn(text) { text },
      reply: asker.told,
      with: fn(text, outcome) {
        let all = fn(_, _, _) { Ok(True) }
        let assert Ok(Erasure(_, [], [])) = runtime.erase(asking, all)
        #(text, string.inspect(outcome))
      },
    )
  let assert Ok(again) =
    runtime.link(installed.open(asker.definition, pool), slow, to: helping)
  let assert Ok(Nil) = runtime.send_again(again, runtime.id(question))

  // In the right order both sides end clean, and a delivery once more finds
  // nothing to do.
  let assert Ok(Erasure(_, [], [])) = runtime.erase(asking, of("ada"))
  let assert Ok(Erasure(_, [], [])) = runtime.erase(helping, of("ada"))
  list.each([news, question], fn(t) {
    let assert Error(Erased) = deliver(t)
  })
  let assert 0 = received()
  io.println(
    "postgres: a link done again finds what was erased, and runs nothing",
  )
}

/// A pending message is delivered while the erasure looks. It is found where
/// it was or where it went. Looking at the receipts first would miss both.
fn moving(admin: Pool) -> Nil {
  let pool = database(admin, "moving")
  installed.new(pool, "asker", 1, [])
  installed.new(pool, "helper", 1, [])
  let #(asker, helper) = #(pair.asker(), pair.helper())
  let helping = installed.open(helper.definition, pool)
  let asking = installed.open(asker.definition, pool)
  let assert Ok(asking) =
    runtime.link(asking, pair.questions(asker, helper), to: helping)
  let assert Ok(asking) =
    runtime.link(asking, pair.news(asker, helper), to: helping)
  // Receipts of others, whose IDs lie on both sides of any new one.
  list.index_map(list.repeat(Nil, 9), fn(_, i) {
    let text = "yes other " <> string.repeat("x", i)
    let assert Ok(_) = runtime.submit(asking, text, asker.tell, text)
    let assert Ok([t]) = runtime.ready(asking, 10)
    let assert Ok(_) = runtime.deliver(asking, t)
  })
  let missed =
    list.index_map(list.repeat(Nil, 9), fn(_, i) {
      let text = "yes ada " <> string.repeat("y", i)
      let assert Ok(_) = runtime.submit(asking, text, asker.tell, text)
      let assert Ok(Erasure(1, [_], [])) = runtime.erase(asking, of("ada"))
      let assert Ok([ticket]) = runtime.ready(asking, 10)
      let about = fn(workflow, command, time) {
        let found = of("ada")(workflow, command, time)
        // It is delivered as soon as somebody else's receipt was looked at.
        let _ = case found {
          Ok(False) -> runtime.deliver(asking, ticket) |> result.replace(Nil)
          _ -> Ok(Nil)
        }
        found
      }
      let assert Ok(pass) = runtime.erase(asking, about)
      let assert Ok(_) = runtime.erase(asking, of("ada"))
      pass == Erasure(0, [], [])
    })
  let assert True = list.all(missed, fn(m) { !m }) as string.inspect(missed)
  // By age: what was decided before this moment goes, whoever it is about.
  let assert Ok(now) = runtime.now(asking)
  process.sleep(5)
  let assert Ok(_) = runtime.submit(asking, "new", asker.ask, "yes new")
  let old = fn(_, _, time) { Ok(timestamp.compare(time, now) != order.Gt) }
  let assert Ok(Erasure(18, [], [])) = runtime.erase(asking, old)
  let assert Error(Erased) = runtime.audit(asking, "yes other ")
  let assert Ok(Some(_)) = runtime.audit(asking, "new")
  io.println("postgres: a message that moves during the erasure is not missed")
}

// --- a request that is owed, over a link -----------------------------------

const person = "Adalgisa Unsworth"

type Pool =
  process.Name(pog.Message)

/// What the office owes names the case, so its reply holds the person too.
fn naming(status: Option(String), command: owing.Command) {
  case command, status {
    Approve(id), Some("open") ->
      workflow.Settle(
        owed: Ok("approved " <> id),
        answer: "approved",
        change: "approved",
      )
    _, _ -> owing.shared(status, command)
  }
}

/// The desk and the office in databases of their own, without workers.
fn world(admin: Pool, name: String) -> #(Pool, World) {
  let desk = database(admin, name <> "_desk")
  let hub = database(admin, name <> "_office")
  installed.new(desk, "desk", 1, [owing.told_table])
  installed.new(hub, "office", 1, [owing.case_table])
  list.each([desk, hub], search)
  #(desk, opened(desk, hub, naming))
}

fn database(admin: Pool, name: String) -> Pool {
  installed.create(admin, name)
  // Every scenario has two, and all their connections stay open.
  installed.connect(name, pog.pool_size(_, 2))
}

/// The desk asks for a case, and the office has the request.
fn ask(w: World, id: String) -> Nil {
  let assert Accepted(Nil) =
    insist(w.asking, id, w.desk.ask, #(id, now(w) + 600_000))
  deliver(w)
}

fn deliver(w: World) -> Nil {
  let assert Ok(tickets) = runtime.ready(w.asking, 10)
  use ticket <- list.each(tickets)
  let assert Ok(_) = runtime.deliver(w.asking, ticket)
}

fn approve(w: World, id: String) -> Nil {
  let assert Accepted("approved") =
    insist(w.cases, id <> " approve", w.office.cases, Approve(id))
  Nil
}

/// No reply waits in the office.
fn quiet(w: World) -> Bool {
  installed.number(
    w.pool,
    "SELECT count(*) FROM office.shire_pending WHERE machine LIKE 'shire_reply:%'",
  )
  == 0
}

/// Stands for a turn of the application that removes its own rows.
fn own_rows(pool: Pool, table: String, id: String) -> Nil {
  installed.execute(
    pool,
    "DELETE FROM " <> table <> " WHERE id = '" <> id <> "'",
  )
}

/// A reply that waits belongs to the person of its request. It is listed and
/// not erased, and its request stays until it was taken.
fn late(admin: Pool) -> Nil {
  let #(desk, w) = world(admin, "late")
  ask(w, person)
  ask(w, "other")
  approve(w, person)
  approve(w, "other")
  let assert [
    "office.cases",
    "office.shire_instances",
    "office.shire_journal",
    "office.shire_obligations",
    "office.shire_pending",
  ] = named(w.pool, person)
  let about = owing.about(person)
  // Of the person only the turn that settled is over.
  let assert Ok(Erasure(1, [reply], [])) = runtime.erase(w.cases, about)
  let assert 1 =
    installed.number(
      w.pool,
      "SELECT count(*) FROM office.shire_pending WHERE machine LIKE 'shire_reply:%' AND id = '"
        <> reply
        <> "'",
    )
  let assert Ok(Erasure(0, [same], [])) = runtime.erase(w.cases, about)
  let assert True = same == reply
  reply_check.until_idle(w, desk)
  let assert [#(_, "approved " <> _)] = reply_check.told(desk, person)
  // The request, and the record that its reply was taken.
  let assert Ok(Erasure(2, [], [])) = runtime.erase(w.cases, about)
  let assert Ok(Erasure(0, [], [])) = runtime.erase(w.cases, about)
  own_rows(w.pool, "office.cases", person)
  let assert [] = named(w.pool, person)
  let assert Ok(Erasure(3, [], [])) = runtime.erase(w.asking, about)
  let assert ["desk.told"] = named(desk, person)
  own_rows(desk, "desk.told", person)
  let assert [] = named(desk, person)
  // The other's request, its settlement and its reply are as they were.
  let assert Ok(Erasure(3, [], [])) =
    runtime.erase(w.cases, owing.about("other"))
  io.println(
    "postgres: a reply that waited was listed and kept with its request; once it was taken, no table of either context held the person",
  )
}

/// The desk erases a person while the office still owes it an answer. The
/// request is named and stays, and goes with its answer.
fn orphaned(admin: Pool) -> Nil {
  let #(desk, w) = world(admin, "orphaned")
  ask(w, person)
  ask(w, "other")
  let about = owing.about(person)
  let assert Ok(Erasure(1, [waits], [])) = runtime.erase(w.asking, about)
  let assert Ok([_, _] as open) = runtime.unanswered(w.asking, w.desk.questions)
  let assert True = list.contains(open, waits)
  let assert Ok(Erasure(0, [same], [])) = runtime.erase(w.asking, about)
  let assert True = same == waits
  approve(w, person)
  working(w, fn() {
    until("the reply", 500, fn() {
      reply_check.told(desk, person) != [] && quiet(w)
    })
  })
  let assert Ok([other]) = runtime.unanswered(w.asking, w.desk.questions)
  let assert False = other == waits
  let assert Ok(Erasure(2, [], [])) = runtime.erase(w.asking, about)
  own_rows(desk, "desk.told", person)
  let assert [] = named(desk, person)
  let assert Ok(Erasure(3, [], [])) = runtime.erase(w.cases, about)
  io.println(
    "postgres: a request that was owed its answer was listed and kept, and was erased with the answer",
  )
}

/// Nobody can answer any more: the office has erased the request, or is gone.
/// The desk gives the request an answer itself.
fn given(admin: Pool) -> Nil {
  let #(_, w) = world(admin, "given")
  ask(w, person)
  approve(w, person)
  let backup = reply_check.cloned(admin, "given_desk", "given_backup")
  let desk = reply_check.few("given_desk")
  let w = opened(desk, w.pool, naming)
  reply_check.until_idle(w, desk)
  let about = owing.about(person)
  let assert Ok(Erasure(3, [], [])) = runtime.erase(w.asking, about)
  let assert Ok(Erasure(_, [], [])) = runtime.erase(w.cases, about)

  let w = opened(backup, w.pool, naming)
  let assert Ok([id]) = runtime.unanswered(w.asking, w.desk.questions)
  let assert Error(Unacknowledged(Rejected("erased"))) =
    runtime.send_again(w.asking, id)
  let assert Ok(Erasure(1, [waits], [])) = runtime.erase(w.asking, about)
  let assert True = waits == id
  let answer = fn(store, id, status) {
    insist(store, "shire:desk:" <> id <> ":reply", w.desk.told, #(
      person,
      status,
    ))
  }
  let assert Accepted(Nil) = answer(w.asking, id, "nobody knows")
  let assert Ok([]) = runtime.unanswered(w.asking, w.desk.questions)
  let assert Ok(Erasure(2, [], [])) = runtime.erase(w.asking, about)
  own_rows(backup, "desk.told", person)
  let assert [] = named(backup, person)

  // The office answers after all. If the desk still has its own answer, somebody
  // has to look, and if that is erased nobody waits.
  let w = opened(desk, w.pool, naming)
  let owed = fn(id) {
    ask(w, id)
    let assert Ok([item]) = runtime.unanswered(w.asking, w.desk.questions)
    let assert Accepted(Nil) =
      insist(w.asking, "shire:desk:" <> item <> ":reply", w.desk.told, #(
        id,
        "nobody knows",
      ))
  }
  owed("kept")
  owed("erased")
  let assert Ok(Erasure(3, [], [])) =
    runtime.erase(w.asking, owing.about("erased"))
  approve(w, "erased")
  approve(w, "kept")
  let held = fn() {
    let assert Ok(held) = runtime.quarantined(w.cases, 10)
    held
  }
  working(w, fn() { until("the quarantine", 1500, fn() { held() != [] }) })
  let assert [item] = held()
  let assert "rejected reused id" = item.reason
  let assert Ok(runtime.Backlog(pending: 1, ..)) = runtime.backlog(w.cases)
  let assert [#(_, "nobody knows")] = reply_check.told(desk, "kept")
  let assert [#(_, "nobody knows")] = reply_check.told(desk, "erased")
  io.println(
    "postgres: a request that nobody could answer any more was given its answer by the desk, and could be erased; a late one was set aside if it differed, and done if the desk had erased its own",
  )
}

/// An erasure that picks only the answer takes the request with it. Otherwise it
/// would have no answer again as soon as the digest of that is forgotten.
fn coupled(admin: Pool) -> Nil {
  let #(desk, w) = world(admin, "coupled")
  let due = now(w) + 600_000
  let again = fn() {
    let assert Accepted(Nil) =
      insist(w.asking, person, w.desk.ask, #(person, due))
    deliver(w)
  }
  again()
  approve(w, person)
  reply_check.until_idle(w, desk)
  let told = fn(name, _, _) { Ok(name == "told") }
  let assert Ok(Erasure(2, [], [])) = runtime.erase(w.asking, told)
  process.sleep(5)
  let assert Ok(2) = runtime.forget(w.asking, duration.milliseconds(1), 10)
  let assert Ok([]) = runtime.unanswered(w.asking, w.desk.questions)

  // The desk asks again under IDs that it has forgotten, and of the answer it
  // still has the digest.
  let mine = owing.about(person)
  let assert Ok(Erasure(1, [], [])) = runtime.erase(w.asking, mine)
  process.sleep(5)
  let assert Ok(1) = runtime.forget(w.asking, duration.milliseconds(1), 10)
  again()
  installed.execute(
    desk,
    "CREATE TABLE public.replies AS SELECT id FROM desk.shire_journal WHERE machine = 'told'",
  )
  let assert Ok(Erasure(3, [], [])) = runtime.erase(w.asking, mine)
  installed.execute(
    desk,
    "DELETE FROM desk.shire_erased WHERE digest NOT IN (
      SELECT encode(sha256(convert_to(id, 'UTF8')), 'hex') FROM public.replies)",
  )
  again()
  let assert Ok([]) = runtime.unanswered(w.asking, w.desk.questions)

  // The answer is here, and the delivery of the request not yet recorded.
  let assert Accepted(Nil) =
    insist(w.asking, "early", w.desk.ask, #("early", 1))
  let assert Ok([ticket]) = runtime.ready(w.asking, 10)
  let id = runtime.id(ticket)
  let assert Accepted(Nil) =
    insist(w.asking, "shire:desk:" <> id <> ":reply", w.desk.told, #(
      "early",
      "done",
    ))
  let assert Ok(Erasure(0, [waits], [])) = runtime.erase(w.asking, told)
  let assert True = waits == id
  io.println(
    "postgres: an answer that was erased by itself took its request with it, and waited while that was on its way",
  )
}

/// The desk took a reply, the office could not record that, and the desk's
/// receipt is erased meanwhile. The reply comes again, and is done.
fn taken(admin: Pool) -> Nil {
  let #(desk, w) = world(admin, "taken")
  ask(w, person)
  installed.execute(
    w.pool,
    "CREATE FUNCTION public.short() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN
      RAISE EXCEPTION 'short' USING ERRCODE = '53400'; END $$",
  )
  installed.execute(
    w.pool,
    "CREATE TRIGGER short BEFORE DELETE ON office.shire_pending FOR EACH ROW WHEN (OLD.machine LIKE 'shire_reply:%') EXECUTE FUNCTION public.short()",
  )
  approve(w, person)
  working(w, fn() {
    until("the reply", 500, fn() { reply_check.told(desk, person) != [] })
  })
  let assert False = quiet(w)
  let assert Ok(Erasure(2, [], [])) =
    runtime.erase(w.asking, fn(name, _, _) { Ok(name == "told") })
  installed.execute(w.pool, "DROP TRIGGER short ON office.shire_pending")
  working(w, fn() { until("the office", 500, fn() { quiet(w) }) })
  let assert [_] = reply_check.told(desk, person)
  let assert Ok([]) = runtime.quarantined(w.cases, 10)
  io.println(
    "postgres: a reply that came again after its receipt was erased was done, and was not told twice",
  )
}

/// A desk that is restored from before the erasure sends its request again.
/// The office has erased it, and does not open the case a second time.
fn repeated(admin: Pool) -> Nil {
  let #(_, w) = world(admin, "repeated")
  list.each([person, "other"], fn(id) {
    insist(w.asking, id, w.desk.ask, #(id, now(w) + 600_000))
  })
  let backup = reply_check.cloned(admin, "repeated_desk", "repeated_backup")
  let desk = reply_check.few("repeated_desk")
  let w = opened(desk, w.pool, naming)
  deliver(w)
  approve(w, person)
  working(w, fn() {
    until("the reply", 500, fn() {
      reply_check.told(desk, person) != [] && quiet(w)
    })
  })
  let about = owing.about(person)
  let assert Ok(Erasure(_, [], [])) = runtime.erase(w.asking, about)
  let assert Ok(Erasure(3, [], [])) = runtime.erase(w.cases, about)
  own_rows(w.pool, "office.cases", person)

  let w = opened(backup, w.pool, naming)
  let held = fn() {
    let assert Ok(held) = runtime.quarantined(w.asking, 10)
    held
  }
  working(w, fn() {
    until("the quarantine", 1500, fn() { held() != [] })
    approve(w, "other")
    until("the other reply", 500, fn() {
      reply_check.told(backup, "other") != []
    })
  })
  let assert [item] = held()
  let assert #("questions", "rejected erased") = #(item.workflow, item.reason)
  let assert [] = named(w.pool, person)
  // The restored desk has its own list to run. What is quarantined is named.
  let assert Ok(Erasure(1, [listed], [])) = runtime.erase(w.asking, about)
  let assert True = listed == item.id
  installed.execute(
    backup,
    "DELETE FROM desk.shire_pending WHERE id = '" <> listed <> "'",
  )
  let assert Ok(Erasure(0, [], [])) = runtime.erase(w.asking, about)
  let assert [] = named(backup, person)
  io.println(
    "postgres: a request that a restored desk sent again after its erasure ran nothing, was quarantined as \"rejected erased\" and held no other back",
  )
}

/// A turn settles what another person's case owed. Its receipt is erased and
/// the obligation stays, which named that receipt.
fn settling(admin: Pool) -> Nil {
  let #(_, w) = world(admin, "settling")
  ask(w, "other")
  let id = person <> " says yes"
  let assert Accepted("approved") =
    insist(w.cases, id, w.office.cases, Approve("other"))
  let assert [
    "office.shire_instances",
    "office.shire_journal",
    "office.shire_obligations",
    ..
  ] = named(w.pool, person)
  // The approvals of this case, and not the request.
  let approvals = fn(workflow, body, time) {
    owing.about("other")(workflow, body, time)
    |> result.map(fn(is) { is && string.contains(body, "approve") })
  }
  let assert Ok(Erasure(1, [], [])) = runtime.erase(w.cases, approvals)
  let assert [] = named(w.pool, person)
  let assert Error(Erased) = runtime.audit(w.cases, id)
  let assert [#("shire:" <> _ as request, _)] =
    owing_check.rows(
      w.pool,
      "SELECT substr(id, 7), '' FROM office.shire_obligations",
    )
  let assert runtime.Settled(Ok("approved other")) =
    owing_check.settled(w, request)
  io.println(
    "postgres: an obligation outlived the receipt that settled it, and names it by its digest",
  )
}

// --- a worker, a copy and the comparisons ------------------

/// Work of the desk's own: a deadline that is delivered.
fn remind(w: World, id: String, of: String) -> Nil {
  let assert Accepted(Nil) = insist(w.asking, id, w.desk.later, #(of, True))
  Nil
}

/// The turn that queued an item is forgotten and runs again, and the item is
/// there again under an ID whose receipt was erased.
fn worker(admin: Pool) -> Nil {
  let #(desk, w) = world(admin, "worker")
  remind(w, "first", person)
  process.sleep(20)
  deliver(w)
  let about = owing.about(person)
  let assert Ok(Erasure(2, [], [])) = runtime.erase(w.asking, about)
  process.sleep(5)
  let assert Ok(1) = runtime.forget(w.asking, duration.milliseconds(1), 1)
  remind(w, "first", person)
  remind(w, "second", "other")
  let held = fn() {
    let assert Ok(held) = runtime.quarantined(w.asking, 10)
    held
  }
  working(w, fn() {
    until("the quarantine", 500, fn() { held() != [] })
    until("the other deadline", 500, fn() {
      let assert Ok(left) = runtime.backlog(w.asking)
      left.pending == 1
    })
  })
  let assert [item] = held()
  let assert #("later", "erased") = #(item.workflow, item.reason)
  let assert 1 =
    installed.number(desk, "SELECT count(*) FROM desk.shire_erased")
  io.println(
    "postgres: a worker quarantined an item whose receipt was erased, and went on",
  )
}

/// Only the sender is erased and forgotten. When it runs again its items have
/// their IDs of before, and what these did stands: each goes at its next
/// delivery, and the receiver of the outlet is not called again.
fn renewed(admin: Pool) -> Nil {
  let #(desk, w) = world(admin, "renewed")
  let seen = process.new_subject()
  let assert Ok(asking) =
    runtime.connect(
      installed.open(w.desk.definition, desk),
      w.desk.questions,
      one_at_a_time_by: fn(_) { "" },
      to: fn(id, _, _) {
        process.send(seen, id)
        Ok(Nil)
      },
    )
  let send = fn() {
    let assert Accepted(Nil) =
      insist(asking, "later", w.desk.later, #(person, True))
    let assert Accepted(Nil) = insist(asking, "ask", w.desk.ask, #(person, 1))
    process.sleep(20)
    let assert Ok([_, _] as tickets) = runtime.ready(asking, 10)
    list.map(tickets, fn(ticket) {
      let assert Ok(#(_, outcome)) = runtime.deliver(asking, ticket)
      #(runtime.id(ticket), outcome)
    })
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  }
  let first = send()
  let assert Ok(_) = process.receive(seen, 0)
  let commands = [
    codec.encode(codec.pair(codec.text, codec.boolean), #(person, True)),
    codec.encode(codec.pair(codec.text, codec.integer), #(person, 1)),
  ]
  let senders = fn(name, body, _) {
    Ok(name != "questions" && list.contains(commands, Ok(body)))
  }
  let assert Ok(Erasure(2, [], [])) = runtime.erase(asking, senders)
  process.sleep(5)
  let assert Ok(2) = runtime.forget(asking, duration.milliseconds(1), 10)
  let assert True = send() == first
  let assert Error(Nil) = process.receive(seen, 0)
  let assert Ok(left) = runtime.backlog(asking)
  let assert #(0, 0) = #(left.pending, left.paused)
  io.println(
    "postgres: items that a forgotten turn queued again were done at their next delivery, and called no receiver",
  )

  // The same IDs with other messages. Neither can ever be delivered.
  let assert Ok(Erasure(2, [], [])) = runtime.erase(asking, senders)
  process.sleep(5)
  let assert Ok(2) = runtime.forget(asking, duration.milliseconds(1), 10)
  let assert Accepted(Nil) =
    insist(asking, "later", w.desk.later, #("other", True))
  let assert Accepted(Nil) = insist(asking, "ask", w.desk.ask, #(person, 2))
  process.sleep(20)
  let assert Ok([_, _] as tickets) = runtime.ready(asking, 10)
  list.each(tickets, fn(ticket) {
    let found = runtime.deliver(asking, ticket) |> result.replace(Nil)
    let assert True = found == Error(error.ReusedId) as string.inspect(found)
  })
  let held = fn() {
    let assert Ok(held) = runtime.quarantined(asking, 10)
    list.map(held, fn(item) { #(item.workflow, item.reason) })
    |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
  }
  let assert Ok(runner) = runtime.start(asking, duration.milliseconds(5))
  until("both in the quarantine", 500, fn() { list.length(held()) == 2 })
  let assert Ok(Nil) = runtime.stop(runner.data)
  let assert [#("later", "reused id"), #("questions", "reused id")] = held()
  let assert Error(Nil) = process.receive(seen, 0)
  let assert Ok(left) = runtime.backlog(asking)
  let assert #(0, 2) = #(left.due, left.paused)
  io.println(
    "postgres: with other messages under those IDs a worker quarantined both items, and called no receiver",
  )
}

/// A delivery to an outlet looks at the receipt, and once more in its turn. In
/// between, the receipt is erased and forgotten. The receiver was not called,
/// so the turn may not write a receipt that says it was.
fn vanished(admin: Pool) -> Nil {
  let #(desk, w) = world(admin, "vanished")
  // This desk serves its questions by hand, and waits for no answer.
  installed.execute(desk, "DELETE FROM desk.shire_links")
  let late = standing(desk, "vanished_desk", "INSERT ON desk.shire_instances")
  let seen = process.new_subject()
  let connected = fn(pool) {
    let assert Ok(store) =
      runtime.connect(
        installed.open(w.desk.definition, pool),
        w.desk.questions,
        one_at_a_time_by: fn(_) { "" },
        to: fn(id, question, _) {
          process.send(seen, #(id, question))
          Ok(Nil)
        },
      )
    store
  }
  let asking = connected(desk)
  let slow = connected(late)
  let encoded = fn(question) {
    let assert Ok(text) =
      codec.encode(codec.pair(codec.text, codec.integer), question)
    text
  }
  // The item of the one turn that has just run.
  let queued = fn(id, question) {
    let assert Accepted(Nil) = insist(asking, id, w.desk.ask, question)
    let assert Ok([ticket]) = runtime.ready(asking, 10)
    ticket
  }
  let gone = fn(workflow, question) {
    let body = encoded(question)
    let assert Ok(Erasure(1, _, [])) =
      runtime.erase(asking, fn(name, found, _) {
        Ok(name == workflow && found == body)
      })
    process.sleep(5)
    let assert Ok(1) = runtime.forget(asking, duration.milliseconds(1), 10)
    Nil
  }
  // The same message under the old ID, and another one.
  use #(what, second) <- list.each([#("the same", 1), #("another", 2)])
  use round <- until_in_time("a receipt that vanished under " <> what)
  let who = person <> " " <> what <> round
  let ticket = queued(who, #(who, 1))
  let assert Ok(_) = runtime.deliver(asking, ticket)
  let id = runtime.id(ticket)
  let assert Ok(#(outside, _)) = process.receive(seen, 0)
  gone("ask", #(who, 1))
  let again = queued(who, #(who, second))
  let assert True = runtime.id(again) == id
  let assert Accepted(Nil) =
    insist(asking, "first " <> who, w.desk.ask, #("first " <> who, 0))
  let assert Ok([_, _] as tickets) = runtime.ready(slow, 10)
  let assert #([behind], [first]) =
    list.partition(tickets, fn(ticket) { runtime.id(ticket) == id })
  // The turns of one outlet follow each other. The first stands still, and
  // the second waits for it with what it has seen.
  let done = process.new_subject()
  use Nil <- result.try(
    beside(
      desk,
      [fn() { runtime.deliver(slow, first) |> told }],
      ends: Ok(Nil),
      with: fn() {
        process.spawn(fn() {
          process.send(done, runtime.deliver(slow, behind) |> told)
        })
        process.sleep(700)
        gone("questions", #(who, 1))
      },
    ),
  )
  let assert Ok(ended) = process.receive(done, 20_000)
  let assert Ok(_) = process.receive(seen, 0)
  let called = process.receive(seen, 0)
  let said = string.inspect(#(what, ended, called))
  let assert Ok(kept) = runtime.audit_delivery(asking, id)
  let assert True = option.is_some(kept) == result.is_ok(called) as said
  let assert Ok(left) = runtime.ready(asking, 10)
  case called {
    // It looked only when the receipt was gone, and so met no gap.
    Ok(_) -> {
      let assert #(Ok(Nil), []) = #(ended, left) as said
      Error(said)
    }
    Error(Nil) -> {
      let assert Error("Busy") = ended as said
      // Nothing was lost: it is there, and the next delivery calls.
      let assert Ok(_) = runtime.deliver(asking, again)
      let assert Ok(call) = process.receive(seen, 0)
      let assert True = call == #(outside, #(who, second))
        as string.inspect(call)
      let assert Ok([]) = runtime.ready(asking, 10)
      io.println(
        "postgres: a receipt of "
        <> what
        <> " message vanished inside a delivery, which then wrote none without a call",
      )
      Ok(Nil)
    }
  }
}

/// While `about` reads a page, its receipts are erased and forgotten and one ID
/// is used again. What stands there now was not asked about: `about` hears of it
/// too, and the answer says what became of it.
fn reused(admin: Pool) -> Nil {
  let #(desk, w) = world(admin, "reused")
  let submit = fn(id, command) { insist(w.cases, id, w.office.cases, command) }
  let about = owing.about(person)
  let time = fn() { moment_of(w.pool, "office") }
  let due = now(w) + 600_000
  let others = [
    #("another time", fn(name, _) {
      let assert Owed = submit("id", Open(name, due))
      Nil
    }),
    #("the same time", fn(name, before) {
      let assert Refused(_) = submit("id", Approve(name))
      set_back(w.pool, "office", before)
    }),
    #("open at the same time", fn(name, before) {
      let assert Owed = submit("id", Open(name, due))
      set_back(w.pool, "office", before)
    }),
  ]
  list.each(others, fn(other) {
    let assert Refused(_) = submit("id", Approve(person))
    let before = time()
    let again = fn() { other.1(other.0, before) }
    let assert Ok(Erasure(0, [], [])) = erase_during(w.cases, about, again)
      as other.0
    let assert [_] = named(w.pool, other.0) |> list.filter(is_journal)
      as other.0
    own_rows(w.pool, "office.cases", other.0)
    installed.execute(
      w.pool,
      "TRUNCATE office.shire_obligations, office.shire_pending",
    )
    id_is_free_of(w.cases, owing.about(other.0))
  })
  // The same text at another time, for an erasure by age.
  let assert Refused(_) = submit("id", Approve(person))
  let before = time()
  let old = fn(_, _, at) { Ok(moment.unix(at) <= before) }
  let assert Ok(Erasure(0, [], [])) =
    erase_during(w.cases, old, fn() {
      let assert Refused(_) = submit("id", Approve(person))
      Nil
    })
  let assert True = time() > before
  id_is_free_of(w.cases, about)
  // Another workflow's, at the same time and with the same text.
  let assert Ok(no) = codec.encode(codec.boolean, False)
  let assert Accepted(Nil) = insist(w.asking, "id", w.desk.told, #(person, no))
  let before = moment_of(desk, "desk")
  let told = fn(name, _, _) { Ok(name == "told") }
  let assert Ok(Erasure(0, [], [])) =
    erase_during(w.asking, told, fn() {
      let assert Accepted(Nil) =
        insist(w.asking, "id", w.desk.later, #(person, False))
      set_back(desk, "desk", before)
    })
  let assert True = list.any(named(desk, person), is_journal)
  // The same person again: nothing tells the two apart, and this one is open.
  let assert Owed = submit("id", Open(person, due))
  approve(w, person)
  let before = time()
  let assert Ok(Erasure(0, ["input:id"], [])) =
    erase_during(w.cases, about, fn() {
      own_rows(w.pool, "office.cases", person)
      let assert Owed = submit("id", Open(person, due))
      set_back(w.pool, "office", before)
    })
  let assert runtime.Open = owing_check.settled(w, "id")
  approve(w, person)
  // Another turn of the person, at another time. It goes, and is counted.
  let assert Ok(Erasure(1, [], [])) =
    erase_during(w.cases, about, fn() {
      own_rows(w.pool, "office.cases", person)
      let assert Refused(_) = submit("id", Approve(person))
      Nil
    })
  let assert [] = named(w.pool, person)
  io.println(
    "postgres: an erasure judged again what had taken the ID of a receipt it had read, also at the same time and with the same text",
  )
}

/// An erasure. While `about` reads the first receipt, another one erases and
/// forgets all that it picks, and then this happens.
fn erase_during(store, about, again: fn() -> Nil) -> Result(_, Fault) {
  let first = process.new_subject()
  process.send(first, Nil)
  runtime.erase(store, fn(name, body, at) {
    let is = about(name, body, at)
    case process.receive(first, 0) {
      Error(Nil) -> Nil
      Ok(Nil) -> {
        id_is_free_of(store, about)
        again()
      }
    }
    is
  })
}

fn id_is_free_of(store, about) -> Nil {
  let assert Ok(Erasure(_, [], [])) = runtime.erase(store, about)
  process.sleep(5)
  let assert Ok(_) = runtime.forget(store, duration.milliseconds(1), 100)
  Nil
}

fn is_journal(name: String) -> Bool {
  string.ends_with(name, ".shire_journal")
}

/// The time of the turn `id`.
fn moment_of(pool: Pool, schema: String) -> Int {
  installed.number(
    pool,
    "SELECT moment FROM " <> schema <> ".shire_journal WHERE id = 'input:id'",
  )
}

/// As if the clock had been set back before it.
fn set_back(pool: Pool, schema: String, moment: Int) -> Nil {
  installed.execute(
    pool,
    "UPDATE "
      <> schema
      <> ".shire_journal SET moment = "
      <> int.to_string(moment)
      <> " WHERE id = 'input:id'",
  )
}

/// The same while the statement runs that deletes. It stands at a request of the
/// person, and another receipt that it chose gives its ID to something else.
fn meanwhile(admin: Pool) -> Nil {
  let #(_, w) = world(admin, "meanwhile")
  let late =
    standing(w.pool, "meanwhile_office", "DELETE ON office.shire_obligations")
  let late = installed.open(w.office.definition, late)
  use round <- until_in_time("an erasure beside another")
  let person = person <> round
  let id = "id" <> round
  let submit = fn(id, command) { insist(w.cases, id, w.office.cases, command) }
  let assert Owed = submit("r" <> round, Open(person, now(w) + 600_000))
  approve(w, person)
  let assert Refused(_) = submit(id, owing.Cancel(person))
  let erase = fn() { runtime.erase(late, owing.about(person)) |> told }
  let ended =
    beside(w.pool, [erase], ends: Ok(Nil), with: fn() {
      let cancelling = fn(name, body, at) {
        owing.about(person)(name, body, at)
        |> result.map(fn(is) { is && string.starts_with(body, "cancel") })
      }
      let assert Ok(Erasure(1, [], [])) = runtime.erase(w.cases, cancelling)
      process.sleep(5)
      let assert Ok(1) = runtime.forget(w.cases, duration.milliseconds(1), 100)
      let assert Refused(_) = submit(id, Approve("new" <> round))
      Nil
    })
  let assert Ok(1) =
    runtime.erase(w.cases, owing.about("new" <> round))
    |> result.map(fn(erased) { erased.erased })
  let assert Ok(Erasure(_, [], [])) =
    runtime.erase(w.cases, owing.about(person))
  own_rows(w.pool, "office.cases", person)
  let assert [] = named(w.pool, person)
  use _ <- result.map(ended)
  io.println(
    "postgres: an ID was used again while the statement ran that erased what it stood for, and the statement ran again and left it alone",
  )
}

// --- whose reply it is ------------------------------------------------------

/// The turn `id` settles the case of `name`.
fn settled_by(w: World, id: String, name: String) -> Nil {
  let assert Accepted("approved") =
    insist(w.cases, id, w.office.cases, Approve(name))
  Nil
}

/// Erase the turn that settled the case of `name`, and not the request, and
/// forget its ID.
fn id_is_free(w: World, name: String) -> Nil {
  let approvals = fn(workflow, body, time) {
    owing.about(name)(workflow, body, time)
    |> result.map(fn(is) { is && string.contains(body, "approve") })
  }
  let assert Ok(Erasure(1, _, [])) = runtime.erase(w.cases, approvals)
  process.sleep(5)
  let assert Ok(_) = runtime.forget(w.cases, duration.milliseconds(1), 100)
  Nil
}

/// The office's record that the desk took the reply about `name`: every column
/// of the receipt. The command names the request, whose receipt has the name.
fn reply_receipts(w: World, name: String) -> List(#(String, String)) {
  owing_check.rows(w.pool, "SELECT r.id, r::text FROM office.shire_journal r
      JOIN office.shire_journal j ON starts_with(r.command, translate(encode(j.id::bytea, 'base64'), '+/=' || chr(10), '-_') || '.')
      WHERE r.machine LIKE 'shire_reply:%' AND j.owner = 'cases:" <> name <> "' ORDER BY 1")
}

/// The ID of a turn that settled is erased, forgotten and used again to settle
/// another case. Each case keeps a reply of its own, in both orders of erasing.
fn used_again(admin: Pool) -> Nil {
  let #(desk, w) = world(admin, "used_again")
  let taken = fn() { reply_check.until_idle(w, desk) }
  list.each([True, False], fn(first_goes_first) {
    let #(first, second) = case first_goes_first {
      True -> #("alpha", "bravo")
      False -> #("charlie", "delta")
    }
    ask(w, first)
    settled_by(w, "yes", first)
    taken()
    let assert [first_receipt] = reply_receipts(w, first)
    id_is_free(w, first)
    ask(w, second)
    settled_by(w, "yes", second)
    // The reply to the second waits, and the first has nothing that waits.
    let asked = fn(name) { fn(_, body, _) { Ok(opens(name, body)) } }
    let assert Ok(Erasure(0, [_], [])) = runtime.erase(w.cases, asked(second))
    let assert True = reply_receipts(w, first) == [first_receipt]
    taken()
    let assert [_] = reply_check.told(desk, first)
    let assert [_] = reply_check.told(desk, second)
    let assert [second_receipt] = reply_receipts(w, second)
    let #(one, other, others) = case first_goes_first {
      True -> #(first, second, second_receipt)
      False -> #(second, first, first_receipt)
    }
    let assert Ok(Erasure(2, [], [])) = runtime.erase(w.cases, asked(one))
    let assert True = reply_receipts(w, other) == [others]
    let assert Ok(Erasure(2, [], [])) = runtime.erase(w.cases, asked(other))
    let assert 0 = replies_taken(w)
    id_is_free(w, second)
  })
  io.println(
    "postgres: a settling ID that was used again gave each request a reply of its own, and erasing one left the receipt of the other's as it was",
  )
}

/// Whether this command opens the case of `name`.
fn opens(name: String, body: String) -> Bool {
  owing.about(name)("cases", body, timestamp.unix_epoch) == Ok(True)
  && string.starts_with(body, "open.")
}

fn replies_taken(w: World) -> Int {
  installed.number(
    w.pool,
    "SELECT count(*) FROM office.shire_journal WHERE machine LIKE 'shire_reply:%'",
  )
}

/// One turn settles three requests. The reply to one was taken, that to another
/// is paused and thrown away, and the third waits.
fn several(admin: Pool) -> Nil {
  let #(desk, w) = world(admin, "several")
  let due = now(w) + 600_000
  list.each(["1", "2", "3"], fn(id) {
    let assert Accepted(Nil) =
      insist(w.asking, id, w.desk.ask, #("one", due + digit(id)))
    deliver(w)
  })
  settled_by(w, "yes", "one")
  let about = fn(id) {
    let assert Ok(asked) =
      codec.encode(codec.pair(codec.text, codec.integer), #(
        "one",
        due + digit(id),
      ))
    fn(_, body, _) { Ok(body == "open." <> asked) }
  }
  let waits = fn(id) {
    let assert Ok(Erasure(0, [waits], [])) = runtime.erase(w.cases, about(id))
    waits
  }
  let #(first, second, third) = #(waits("1"), waits("2"), waits("3"))
  let assert 3 = list.length(list.unique([first, second, third]))
  let on = fn(sql, id) {
    installed.execute(w.pool, sql <> " WHERE id = '" <> id <> "'")
  }
  on("UPDATE office.shire_pending SET paused = true", second)
  on("UPDATE office.shire_pending SET available = 9e15", third)
  working(w, fn() {
    until("the first reply", 500, fn() { reply_check.told(desk, "one") != [] })
    until("its receipt", 500, fn() { replies_taken(w) == 1 })
  })
  let assert True = waits("2") == second
  on("DELETE FROM office.shire_pending", second)
  let assert [#(taken, whole)] = reply_receipts(w, "one")
  let assert True = taken == first
  // The second has no receipt of a reply, and the first's is not its own.
  let assert Ok(Erasure(1, [], [])) = runtime.erase(w.cases, about("2"))
  let assert True = waits("3") == third
  let assert [#(_, same)] = reply_receipts(w, "one")
  let assert True = same == whole
  let assert Ok(Erasure(2, [], [])) = runtime.erase(w.cases, about("1"))
  let assert 0 = replies_taken(w)
  on("UPDATE office.shire_pending SET available = 0", third)
  reply_check.until_idle(w, desk)
  let assert [_, _] = reply_check.told(desk, "one")
  let assert Ok(Erasure(2, [], [])) = runtime.erase(w.cases, about("3"))
  io.println(
    "postgres: of three requests that one turn settled, one's reply was taken, one's thrown away and one's waited, and each was erased with what was its own",
  )
}

fn digit(id: String) -> Int {
  let assert Ok(n) = int.parse(id)
  n
}

/// The rights that OPERATIONS.md names, beside those of an application role.
fn granted(admin: Pool) -> Nil {
  let #(desk, w) = world(admin, "granted")
  let assert Accepted(Nil) = insist(w.asking, "1", w.desk.told, #(person, "x"))
  let run = installed.execute(desk, _)
  list.each(
    [
      "CREATE ROLE keeper LOGIN",
      "GRANT USAGE ON SCHEMA desk TO keeper",
      "GRANT SELECT ON desk.shire_engine_1, desk.shire_revision_1, desk.shire_erased, desk.shire_links TO keeper",
      "GRANT SELECT, INSERT ON desk.shire_journal, desk.shire_deployment TO keeper",
      "GRANT SELECT, INSERT, UPDATE ON desk.shire_instances, desk.shire_formats, desk.shire_obligations TO keeper",
      "GRANT SELECT, INSERT, UPDATE, DELETE ON desk.shire_pending TO keeper",
    ],
    run,
  )
  let keeper =
    installed.connect("granted_desk", fn(config) { pog.user(config, "keeper") })
    |> installed.open(w.desk.definition, _)
  let denied = error.Storage("42501")
  let erased = fn() { runtime.erase(keeper, owing.about(person)) }
  let assert True = erased() == Error(denied)
  run("GRANT DELETE ON desk.shire_journal TO keeper")
  let assert True = erased() == Error(denied)
  run("GRANT DELETE ON desk.shire_instances TO keeper")
  let assert True = erased() == Error(denied)
  run("GRANT DELETE ON desk.shire_obligations TO keeper")
  let assert True = erased() == Error(denied)
  run("GRANT INSERT ON desk.shire_erased TO keeper")
  let assert Ok(Erasure(1, [], [])) = erased()
  process.sleep(5)
  let assert True =
    runtime.forget(keeper, duration.milliseconds(1), 10) == Error(denied)
  run("GRANT DELETE ON desk.shire_erased TO keeper")
  let assert True =
    runtime.forget(keeper, duration.milliseconds(1), 10) == Error(denied)
  run("GRANT UPDATE ON desk.shire_erased TO keeper")
  let assert Ok(1) = runtime.forget(keeper, duration.milliseconds(1), 10)
  io.println("postgres: an erasure needs four rights more, and forgetting two")
}

/// An erasure does not reach a copy, detached or not, and a copy has its own.
fn copied(admin: Pool) -> Nil {
  let #(desk, w) = world(admin, "copied")
  let gone = "Berenike Oyelaran"
  list.each([gone, person], fn(id) {
    ask(w, id)
    approve(w, id)
  })
  reply_check.until_idle(w, desk)
  ask(w, "waits")
  approve(w, "waits")
  let assert Ok(Erasure(3, [], [])) = runtime.erase(w.cases, owing.about(gone))
  let used = fn(store) {
    runtime.submit(store, gone <> " approve", w.office.cases, Approve(gone))
  }
  let assert Error(Erased) = used(w.cases)
  let copy = reply_check.cloned(admin, "copied_office", "copied_staging")
  let store = installed.open(w.office.definition, copy)
  let assert Ok(Nil) = runtime.detach(store, "staging")
  let assert Error(Erased) = used(store)
  let assert Ok(runtime.Comparison([], decided)) =
    runtime.compare(w.office.definition, copy, turns: 100)
  let assert True = decided >= 4

  let w = opened(desk, reply_check.few("copied_office"), naming)
  let about = owing.about(person)
  let assert Ok(Erasure(3, [], [])) = runtime.erase(w.cases, about)
  own_rows(w.pool, "office.cases", person)
  let assert [] = named(w.pool, person)
  let assert ["office.cases", ..] = named(copy, person)
  let assert Ok(Erasure(3, [], [])) = runtime.erase(store, about)
  own_rows(copy, "office.cases", person)
  let assert [] = named(copy, person)
  // The reply that waited when the copy was made is its original's to give.
  let assert Ok(Erasure(1, [reply], [])) =
    runtime.erase(store, owing.about("waits"))
  let assert Ok([held]) = runtime.quarantined(store, 10)
  let assert True = held.reason == "copied" && held.id == reply
  io.println(
    "postgres: a detached copy knew the IDs erased before it was made, kept the person that its original erased later, and erased them by itself",
  )
}

/// `shire/conformance` on a database that holds erased receipts.
fn compared(admin: Pool) -> Nil {
  let #(_, w) = world(admin, "compared")
  let assert runtime.Owed =
    insist(w.cases, "ask", w.office.cases, Open(person, now(w) + 600_000))
  approve(w, person)
  let assert Ok(Erasure(2, [], [])) =
    runtime.erase(w.cases, owing.about(person))
  own_rows(w.pool, "office.cases", person)
  let memory = owing.office(owing.case_memory(), naming)
  let due = now(w) + 600_000
  let steps = fn(cases, first) {
    [call(first, cases, Open("new", due)), call("end", cases, Approve("new"))]
  }
  let run = fn(first) {
    conformance.run(
      postgres: conformance.side(
        w.cases,
        fn(_) {
          owing_check.rows(w.pool, "SELECT id, status FROM office.cases")
          |> list.map(fn(row) { #(row.0, [row.1]) })
          |> dict.from_list
        },
        steps(w.office.cases, first),
      ),
      memory: conformance.side(
        runtime.memory(memory.definition, dict.new()),
        runtime.data,
        steps(memory.cases, first),
      ),
    )
  }
  let assert Error(report) = run("ask")
  let assert True = string.contains(report, "failed Erased") as report
  let assert Ok(["owed", "accepted \"approved\""]) = run("new")
  io.println(
    "postgres: conformance compared new IDs beside erased ones, and reported one that was erased",
  )
}

/// An erasure over three pages of receipts that ends between two of them. What a page left is
/// whole, and the next call finishes.
fn cut(admin: Pool) -> Nil {
  let #(desk, w) = world(admin, "cut")
  let about = owing.about(person)
  let count = fn(table) {
    installed.number(desk, "SELECT count(*) FROM desk." <> table)
  }
  // 1200 receipts of the person, whose times are their places in the order of
  // the journal's key. The 700th is on the second page.
  let assert Accepted(Nil) =
    insist(w.asking, "a", w.desk.told, #(person, "told"))
  installed.execute(
    desk,
    "INSERT INTO desk.shire_journal (id, owner, machine, command, moment, result, detail, trace)
      SELECT id || n, owner, machine, command, moment, result, detail, trace
      FROM desk.shire_journal, generate_series(1001, 2199) n",
  )
  installed.execute(
    desk,
    "UPDATE desk.shire_journal j SET moment = o.place
      FROM (SELECT id, row_number() OVER (ORDER BY shard, id) AS place FROM desk.shire_journal) o
      WHERE o.id = j.id",
  )
  let placed = fn(place) {
    let assert [#(id, _)] =
      owing_check.rows(
        desk,
        "SELECT substr(id, 7), '' FROM desk.shire_journal WHERE moment = "
          <> place,
      )
    id
  }
  let first = placed("1")
  let last = placed("1200")
  let reached = process.new_subject()
  let running =
    process.spawn_unlinked(fn() {
      use workflow, command, time <- runtime.erase(w.asking)
      case moment.unix(time) {
        700 -> {
          process.send(reached, Nil)
          process.sleep_forever()
        }
        _ -> Nil
      }
      about(workflow, command, time)
    })
  let assert Ok(Nil) = process.receive(reached, 5000)
  process.kill(running)
  // What is erased is gone, and what is not is as it was.
  let assert #(700, 500) = #(count("shire_journal"), count("shire_erased"))
  let assert Error(Erased) = runtime.audit(w.asking, first)
  let assert Ok(Some(_)) = runtime.audit(w.asking, last)
  let assert ["desk.shire_journal", "desk.told"] = named(desk, person)
  let assert Ok(Erasure(700, [], [])) = runtime.erase(w.asking, about)
  let assert Ok(Erasure(0, [], [])) = runtime.erase(w.asking, about)
  let assert #(0, 1200) = #(count("shire_journal"), count("shire_erased"))
  let assert ["desk.told"] = named(desk, person)
  io.println(
    "postgres: an erasure whose process was ended between two pages had erased the first and left the second, and the next call finished it",
  )
}

// --- a message that is decided while its receipt is erased -----------------

/// A first turn and a repeat of its message begin together, and the repeat
/// finds neither a receipt nor its digest. The first commits and is erased, and nothing is left that
/// the repeat could run into: neither the instance's row nor the ID. Each of
/// the two looked for the receipt that the other wrote, and that stops it.
fn raced(admin: Pool) -> Nil {
  let #(desk, w) = world(admin, "raced")
  let late = standing(desk, "raced_desk", "INSERT ON desk.shire_instances")
  let first = fn(id) {
    let assert Accepted(Nil) =
      insist(w.asking, id, w.desk.told, #(person, "told"))
    let assert Ok(Erasure(1, [], [])) =
      runtime.erase(w.asking, owing.about(person))
    Nil
  }
  let runs = fn() { installed.number(desk, "SELECT count(*) FROM desk.told") }

  let repeat = opened(late, w.pool, naming)
  {
    use round <- until_in_time("a repeat beside its first turn")
    let id = "m" <> round
    let again = fn() {
      runtime.submit(repeat.asking, id, repeat.desk.told, #(person, "told"))
      |> told
    }
    let before = runs()
    let ended =
      beside(desk, [again], ends: Error("Erased"), with: fn() { first(id) })
    // Whatever the repeat heard, it did not run.
    let assert 1 = runs() - before as string.inspect(ended)
    ended
  }

  // The control: the statements of a turn, at two levels. Only the one that
  // tracks its reads is stopped.
  let statements = fn(id, level, ends) {
    let turn = fn() {
      use db <- by_hand(late)
      list.try_each(
        [
          "SET TRANSACTION ISOLATION LEVEL " <> level,
          "SELECT 1 WHERE EXISTS (SELECT FROM desk.shire_journal WHERE shard = get_byte(sha256('input:"
            <> id
            <> "'), 0) AND id = 'input:"
            <> id
            <> "') OR EXISTS (SELECT FROM desk.shire_erased WHERE digest = '"
            <> p.digest("input:" <> id)
            <> "')",
          "INSERT INTO desk.shire_instances (owner, turn) VALUES ('told:"
            <> id
            <> "', 'input:"
            <> id
            <> "') ON CONFLICT (owner) DO UPDATE SET turn = excluded.turn",
          "INSERT INTO desk.told (id, told) VALUES ('by hand', 'told')",
          "INSERT INTO desk.shire_journal (id, owner, machine, command, moment, result, detail, trace)
            VALUES ('input:"
            <> id
            <> "', 'told:"
            <> id
            <> "', 'told', '', 0, 'ok', '', 'null') ON CONFLICT (shard, id) DO NOTHING",
        ],
        fn(sql) { pog.query(sql) |> pog.execute(db) },
      )
    }
    let before = runs()
    // It has no limit that a busy machine could reach.
    let assert Ok(Nil) = beside(desk, [turn], ends:, with: fn() { first(id) })
    runs() - before
  }
  let assert 1 = statements("n", "SERIALIZABLE", Error("40001"))
  let assert 2 = statements("o", "REPEATABLE READ", Ok(Nil))
  io.println(
    "postgres: a repeat that had missed the first receipt heard Erased and ran nothing; with reads that are not tracked it ran a second time",
  )
}

/// Two turns of different instances at one moment. A turn conflicts with
/// whoever writes where it has read, so what both have read is a place that no
/// turn writes to. An erasure writes to one of them and tracks no reads: it
/// makes nobody run again.
fn apart(admin: Pool) -> Nil {
  let #(desk, w) = world(admin, "apart")
  let late = standing(desk, "apart_desk", "INSERT ON desk.shire_instances")
  let turns = opened(late, w.pool, naming)
  // Receipts enough that `a` and `z` lie on different pages, whatever their
  // numbers in the key: about 400 for each of the 256.
  let assert Accepted(Nil) =
    insist(w.asking, "k", w.desk.told, #("other", "told"))
  installed.execute(
    desk,
    "INSERT INTO desk.shire_journal (id, owner, machine, command, moment, result, detail, trace)
      SELECT 'input:' || chr(98 + n % 24) || n, owner, machine, command, moment, result, detail, trace
      FROM desk.shire_journal, generate_series(1, 100000) n",
  )
  installed.execute(desk, "ANALYZE desk.shire_journal")
  // What both had read. Together they have to run again `reruns` times.
  let both = fn(what, run, reruns: Int, meanwhile) {
    use round <- until_in_time("two turns beside " <> what)
    let meanwhile = meanwhile(round)
    let before = stood(desk)
    let late = [fn() { run("a" <> round) }, fn() { run("z" <> round) }]
    let ended =
      beside(desk, late, ends: Ok(Nil), with: fn() {
        let read = owing_check.rows(desk, both_read)
        meanwhile()
        list.map(read, fn(row) { row.0 })
      })
    let again = stood(desk) - before - 2
    let said = string.inspect(#(ended, again))
    // A turn that ran out of its time does not run again, and may have ended
    // before its first try.
    let assert True = again <= reruns as said
    let assert True = again == reruns || result.is_error(ended) as said
    ended
  }
  let turn = fn(id) {
    runtime.submit(turns.asking, id, turns.desk.later, #(id, True)) |> told
  }
  let erase = fn(round) {
    let assert Accepted(Nil) =
      insist(w.asking, "m" <> round, w.desk.told, #(person, "told"))
    fn() {
      let assert Ok(Erasure(1, [], [])) =
        runtime.erase(w.asking, owing.about(person))
      Nil
    }
  }
  // With no erased receipt, with one, and once the planner knows of two.
  let undisturbed = fn(nth) {
    let turn = fn(id) { turn(id <> nth) }
    let erase = fn(round) { erase(round <> nth) }
    let assert ["shire_deployment", "shire_erased" <> _] =
      both("the " <> nth <> " erasure", turn, 0, erase)
  }
  undisturbed("first")
  undisturbed("second")
  installed.execute(desk, "ANALYZE desk.shire_erased")
  undisturbed("third")

  // The controls. Digests among the receipts, under one number, are one place
  // for all, where a turn writes. And an erasure that tracks its reads stops
  // both.
  let mixed = fn(id) {
    use db <- by_hand(late)
    list.try_each(
      [
        "SET TRANSACTION ISOLATION LEVEL SERIALIZABLE",
        "SELECT id FROM desk.shire_journal WHERE shard = 0 AND id IN ('input:"
          <> id
          <> "', 'erased:"
          <> p.digest(id)
          <> "')",
        "INSERT INTO desk.shire_instances (owner, turn) VALUES ('"
          <> id
          <> "', 'input:k')",
      ],
      fn(sql) { pog.query(sql) |> pog.execute(db) },
    )
  }
  let assert ["shire_journal_pkey"] =
    both("digests among the receipts", mixed, 0, fn(_) { fn() { Nil } })
  let tracked = fn(round) {
    let id = "p" <> round
    let assert Accepted(Nil) =
      insist(w.asking, id, w.desk.told, #(person, "told"))
    let moment =
      installed.number(
        desk,
        "SELECT moment FROM desk.shire_journal WHERE id = 'input:" <> id <> "'",
      )
    let assert [#(command, _)] =
      owing_check.rows(
        desk,
        "SELECT command, id FROM desk.shire_journal WHERE id = 'input:"
          <> id
          <> "'",
      )
    fn() {
      let assert Ok(1) =
        pog.transaction(pog.named_connection(desk), fn(db) {
          use _ <- result.try(
            list.try_each(
              [
                "SET TRANSACTION ISOLATION LEVEL SERIALIZABLE",
                "SET LOCAL search_path = desk",
              ],
              fn(sql) { pog.query(sql) |> pog.execute(db) },
            ),
          )
          queries.erase(
            db,
            ["input:" <> id],
            ["told"],
            [command],
            [moment],
            "input:shire:desk:",
          )
          |> result.map(fn(returned) { returned.count })
        })
      Nil
    }
  }
  both("an erasure that tracks its reads", turn, 2, tracked)
  io.println(
    "postgres: two unrelated turns had both read only what no turn writes, and an erasure beside them stopped neither; with digests among the receipts they shared a page of these, and an erasure that tracks its reads made both run again",
  )
}

/// The relations of which two transactions have read the same part.
const both_read =
  "SELECT DISTINCT c.relname::text, '' FROM pg_locks a
  JOIN pg_locks b ON b.relation = a.relation AND b.virtualtransaction > a.virtualtransaction
    AND (a.page IS NULL OR b.page IS NULL OR a.page = b.page)
    AND (a.tuple IS NULL OR b.tuple IS NULL OR a.tuple = b.tuple)
  JOIN pg_class c ON c.oid = a.relation
  WHERE a.mode = 'SIReadLock' AND b.mode = 'SIReadLock' ORDER BY 1"

/// A pool whose turns stand still between their look at the receipts and their
/// claim, while lock 7 is held.
fn standing(desk: Pool, database: String, at: String) -> Pool {
  installed.execute(desk, "CREATE SEQUENCE public.stands MINVALUE 0")
  let assert 0 = installed.number(desk, "SELECT nextval('public.stands')")
  installed.execute(
    desk,
    "CREATE FUNCTION public.stand() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN
      IF current_setting('raced.late', true) = 'on' THEN
        PERFORM nextval('public.stands');
        WHILE NOT pg_try_advisory_xact_lock_shared(7) LOOP PERFORM pg_sleep(0.005); END LOOP;
      END IF; RETURN coalesce(NEW, OLD); END $$",
  )
  installed.execute(
    desk,
    "CREATE TRIGGER stand BEFORE "
      <> at
      <> " FOR EACH ROW EXECUTE FUNCTION public.stand()",
  )
  use config <- installed.connect(database)
  config
  |> pog.pool_size(2)
  |> pog.connection_parameter("raced.late", "on")
}

/// How often a turn of such a pool has come to the place where it stands.
fn stood(desk: Pool) -> Int {
  installed.number(desk, "SELECT last_value FROM public.stands")
}

/// How a turn ended, or its fault.
fn told(ended: Result(a, Fault)) -> Result(Nil, String) {
  ended |> result.replace(Nil) |> result.map_error(string.inspect)
}

/// A transaction without Shire, and its SQLSTATE if it failed.
fn by_hand(
  pool: Pool,
  work: fn(pog.Connection) -> Result(Nil, pog.QueryError),
) -> Result(Nil, String) {
  case patiently(pool, work) {
    Ok(Nil) -> Ok(Nil)
    Error(pog.TransactionRolledBack(pog.PostgresqlError(code, _, _))) ->
      Error(code)
    Error(other) -> Error(string.inspect(other))
  }
}

/// The driver takes back a connection of `pog.transaction` after 5 s.
fn patiently(
  pool: Pool,
  work: fn(pog.Connection) -> Result(a, e),
) -> Result(a, pog.TransactionError(e)) {
  let until = clock() + 60_000
  let assert Ok(ended) =
    with_connection(pog.named_connection(pool), until, pog.transaction(_, work))
  ended
}

@external(erlang, "shire_ffi", "with_connection")
fn with_connection(
  pool: pog.Connection,
  until: Int,
  work: fn(pog.Connection) -> a,
) -> Result(a, Nil)

@external(erlang, "shire_ffi", "clock")
fn clock() -> Int

/// Run `late` until all of it stands still, then `meanwhile`, and then let it
/// go on. Each of `late` has to end as `ends` says.
///
/// On a busy machine a turn of Shire's can stand for longer than its 5 s. Then
/// PostgreSQL or the driver ends it, and the answer in words is an error, for
/// `until_in_time`. Every other ending fails here, with its fault and time.
fn beside(
  desk: Pool,
  late: List(fn() -> Result(Nil, String)),
  ends expected: Result(Nil, String),
  with meanwhile: fn() -> a,
) -> Result(a, String) {
  let holding = process.new_subject()
  process.spawn(fn() {
    let release = process.new_subject()
    let assert Ok(Nil) =
      patiently(desk, fn(db) {
        let assert Ok(_) =
          pog.query("SELECT 1 FROM pg_advisory_xact_lock(7)") |> pog.execute(db)
        process.send(holding, release)
        process.receive(release, 50_000)
      })
  })
  let assert Ok(release) = process.receive(holding, 20_000)
  let before = stood(desk)
  let running =
    list.map(late, fn(run) {
      let done = process.new_subject()
      let pid =
        process.spawn(fn() {
          let started = clock()
          let ended = run()
          process.send(done, #(ended, clock() - started))
        })
      #(pid, done)
    })
  // One that has ended already will not stand any more. It is judged below.
  until("the turns to stand still", 1000, fn() {
    let over = list.count(running, fn(turn) { !process.is_alive(turn.0) })
    stood(desk) - before + over >= list.length(late)
  })
  let between = meanwhile()
  process.send(release, Nil)
  let ended =
    list.map(running, fn(turn) {
      let assert Ok(ended) = process.receive(turn.1, 20_000)
      ended
    })
  let said =
    list.map(ended, fn(one) {
      string.inspect(one.0) <> " after " <> int.to_string(one.1) <> " ms"
    })
    |> string.join(", ")
  let #(as_expected, others) = list.partition(ended, fn(e) { e.0 == expected })
  let assert True = list.all(others, ran_out) as said
  case as_expected == ended {
    True -> Ok(between)
    False -> Error(said)
  }
}

/// Whether a turn ended because its time was over. An attempt has 5 s, and a
/// statement that PostgreSQL cancels then is `Storage("57014")`, or `Uncertain`
/// if it was the COMMIT. `Busy` comes at the call's own 10 s. Shire counts from
/// eight tenths of the time, as `sql.timed_out` does. The same fault earlier has
/// another reason.
fn ran_out(ended: #(Result(Nil, String), Int)) -> Bool {
  case ended {
    #(Error("Storage(\"57014\")"), ms) | #(Error("Uncertain"), ms) -> ms >= 4000
    #(Error("Busy"), ms) -> ms >= 8000
    _ -> False
  }
}
