//// What follows a turn, on PostgreSQL: messages that keep their order, chains
//// of messages that do not end, and deliveries that the receiver refused.
//// `scripts/check` runs it, and `scripts/planted` runs scenarios by name.

import folio/conformance
import folio/error.{TooEarly}
import folio/internal/engine
import folio/port.{type Postgres}
import folio/runtime.{
  Accepted, Diverged, Outlet, Own, Queued, Recorded, Refused, Reproduced,
}
import folio/telemetry
import gate.{gated, held, session}
import gleam/bool
import gleam/dict
import gleam/dynamic/decode as d
import gleam/erlang/process.{type Name}
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string
import gleam/time/duration
import installed
import owing_check.{insist, until}
import pog
import reply_check.{cloned}
import steps.{type Far, type Near}

pub type Pool =
  Name(pog.Message)

pub type Store =
  runtime.Store(Postgres)

/// Both contexts in one database, each with its links to the other.
pub type World {
  World(
    pool: Pool,
    near: Near(Postgres),
    far: Far(Postgres),
    here: Store,
    there: Store,
  )
}

const scenarios = [
  #("line", line),
  #("at_once", at_once),
  #("behind", behind),
  #("between", between),
  #("early", early),
  #("woken", woken),
  #("copied", copied),
  #("untracked", untracked),
  #("again", again),
  #("endless", endless),
  #("circle", circle),
  #("honest", honest),
  #("told", told),
  #("damaged", damaged),
  #("elsewhere", elsewhere),
  #("agreed", agreed),
  #("older", older),
]

pub fn main() -> Nil {
  let admin = installed.connect("postgres", pog.pool_size(_, 2))
  let only = scenario()
  use #(name, run) <- list.each(scenarios)
  case only == "" || only == name {
    True ->
      alone(fn() {
        installed.execute(admin, "CREATE DATABASE chains_" <> name)
        run(world("chains_" <> name))
      })
    False -> Nil
  }
}

@external(erlang, "folio_test_ffi", "alone")
fn alone(scenario: fn() -> Nil) -> Nil

@external(erlang, "folio_test_ffi", "scenario")
fn scenario() -> String

pub fn world(database: String) -> World {
  let pool = installed.connect(database, pog.pool_size(_, 16))
  installed.execute(pool, steps.numbers)
  installed.new(pool, "near", 1, [steps.table("near")])
  installed.new(pool, "far", 1, [steps.table("far")])
  opened(pool)
}

/// The two contexts of a database, as another process has them.
pub fn opened(pool: Pool) -> World {
  let near = steps.near(steps.on_postgres())
  let far = steps.far(steps.on_postgres())
  let here = installed.open(near.definition, pool)
  let there = installed.open(far.definition, pool)
  let #(out, back) = steps.links(near, far)
  let linked = fn(store, links, to) {
    use store, link <- list.fold(links, store)
    let assert Ok(store) = runtime.link(store, link, to:)
    store
  }
  World(
    pool:,
    near:,
    far:,
    here: linked(here, out, there),
    there: linked(there, back, here),
  )
}

pub fn go(w: World, id: String, how: String) -> Nil {
  let assert Accepted(Nil) = insist(w.here, id, w.near.go, #(id, how))
  Nil
}

pub fn working(store: Store, poll_ms: Int, then: fn() -> a) -> a {
  let assert Ok(worker) = runtime.start(store, duration.milliseconds(poll_ms))
  let value = then()
  let assert Ok(Nil) = runtime.stop(worker.data)
  value
}

pub fn texts(w: World, sql: String) -> List(String) {
  let assert Ok(pog.Returned(_, rows)) =
    pog.query(sql)
    |> pog.returning(d.at([0], d.string))
    |> pog.execute(pog.named_connection(w.pool))
    as sql
  rows
}

/// What both contexts noted, first to last.
pub fn noted(w: World) -> List(String) {
  texts(w, "SELECT text FROM " <> all_notes <> " ORDER BY n")
}

pub const all_notes =
  "(SELECT n, text FROM near.notes UNION ALL SELECT n, text FROM far.notes) all_notes"

/// How many turns of `go` had their three steps in another order, or not all.
pub const disordered =
  "SELECT count(*) FROM (SELECT array_agg(split_part(text, ' ', 2) ORDER BY n) AS seen
  FROM (SELECT n, text FROM near.notes UNION ALL SELECT n, text FROM far.notes) a
  GROUP BY split_part(text, ' ', 1)) b WHERE seen <> '{1,2,3}'"

pub fn numbers(n: Int) -> List(String) {
  int.range(from: n, to: 0, with: [], run: fn(all, i) {
    [int.to_string(i), ..all]
  })
}

/// Three workers of two processes' stores at one queue. The steps that say
/// nothing of their order come in any, or this would show nothing.
fn line(w: World) -> Nil {
  let other = opened(w.pool)
  let ids = numbers(80)
  let count = installed.number(w.pool, _)
  let round = fn(how) {
    list.each(ids, fn(id) { go(w, how <> id, how) })
    use <- working(w.here, 5)
    use <- working(other.here, 5)
    use <- working(other.here, 5)
    until("the steps", 3000, fn() {
      count("SELECT count(*) FROM near.folio_pending") == 0
    })
  }
  round("loose")
  let loose = count(disordered)
  let assert True = loose > 0
  round("line")
  round("across")
  let assert True = count(disordered) == loose
  let assert 720 = count("SELECT count(*) FROM " <> all_notes)
  io.println(
    "postgres: three workers took the messages of "
    <> int.to_string(loose)
    <> " of 80 turns out of their order, and of none that said it in 160",
  )
}

/// The worker polls once a minute, so only a loop that is woken can go on. By
/// luck a loop looks just when the other is done, but not 40 times.
fn at_once(w: World) -> Nil {
  go(w, "a", "across")
  go(w, "b", "line")
  go(w, "c", "to and fro")
  use <- working(w.here, 60_000)
  until("the last step", 3000, fn() { list.length(noted(w)) == 46 })
  let texts = noted(w)
  let of = fn(id) { list.filter(texts, string.starts_with(_, id <> " ")) }
  let assert ["a 1", "a 2", "a 3"] = of("a")
  let assert ["b 1", "b 2", "b 3"] = of("b")
  let assert True =
    of("c") == list.flat_map(numbers(20), fn(i) { ["c " <> i, "c " <> i] })
  io.println(
    "postgres: what followed went out at once, also from the queue of another loop",
  )
}

@external(erlang, "folio_test_ffi", "read")
fn read(path: String) -> String

/// A query that OPERATIONS.md quotes, in this schema.
fn documented(name: String) -> String {
  read("scripts/" <> name)
  |> string.replace("folio_", "near.folio_")
  |> string.replace(";", "")
}

fn queued(w: World, name: runtime.Queue) -> runtime.Queued {
  let assert Ok(all) = runtime.queues(w.here)
  let assert Ok(one) = list.find(all, fn(one) { one.queue == name })
  one
}

/// Behind an item that is paused only its own followers wait. An operator sees
/// for what, and lets them go by a resume or by discarding it.
fn behind(w: World) -> Nil {
  go(w, "a", "stuck there")
  go(w, "b", "stuck here")
  go(w, "c", "across")
  let events = process.new_subject()
  working(installed.observed(w.here, process.send(events, _)), 5, fn() {
    held_back(w)
  })
  // No worker tried one before its time.
  let assert [] =
    list.filter(delivered(events, []), fn(one) {
      one.1 == telemetry.Failed("too early")
    })
  io.println(
    "postgres: behind a paused message only what followed it waited, its queue said for which one, and it went on in order once that was discarded",
  )
}

fn held_back(w: World) -> Nil {
  let paused = fn() { runtime.quarantined(w.here, 10) |> result.unwrap([]) }
  until("the pauses", 1000, fn() { list.length(paused()) == 2 })
  until("the others", 1000, fn() { list.length(noted(w)) == 5 })
  let assert ["a beside", "b beside", "c 1", "c 2", "c 3"] =
    list.sort(noted(w), string.compare)
  // Nothing else is there to take.
  let assert Ok([]) = runtime.ready(w.here, 10)
  let assert Ok(runtime.Backlog(pending: 6, due: 0, paused: 2, ..)) =
    runtime.backlog(w.here)
  let heads = paused()
  let assert Ok(here) = list.find(heads, fn(one) { one.workflow == "step" })
  let assert Ok(there) = list.find(heads, fn(one) { one.workflow == "out" })
  let assert Queued(
    pending: 3,
    late: 2,
    paused: 1,
    following: 2,
    untaken: None,
    reason:,
    ..,
  ) = queued(w, Own)
  let assert True =
    list.contains(["waits for " <> here.id, "waits for " <> there.id], reason)
  let assert Queued(pending: 3, late: 2, paused: 1, following: 2, ..) =
    queued(w, Outlet("out"))
  // The first here holds back what is there, and the other way round.
  let assert True =
    texts(
      w,
      "SELECT machine || ' after ' || before_machine || ' ' || before_id || ' ' || paused FROM ("
        <> documented("waits_for.sql")
        <> ") found ORDER BY 1",
    )
    == [
      "out after out " <> there.id <> " true",
      "out after step " <> here.id <> " true",
      "step after out " <> there.id <> " true",
      "step after step " <> here.id <> " true",
    ]
  // A resume that does not help changes nothing for them.
  let assert Ok(Nil) = runtime.resume(w.here, here.id)
  until("the pause again", 1000, fn() { list.length(paused()) == 2 })
  let assert 5 = list.length(noted(w))
  // As OPERATIONS says how to discard an item.
  installed.execute(
    w.pool,
    "DELETE FROM near.folio_pending WHERE id = '" <> here.id <> "' AND paused",
  )
  until("those behind it", 1000, fn() { list.length(noted(w)) == 7 })
  let assert ["b 2", "b 3"] = list.drop(noted(w), 5)
  installed.execute(
    w.pool,
    "DELETE FROM near.folio_pending WHERE id = '" <> there.id <> "' AND paused",
  )
  until("those behind the other", 1000, fn() { list.length(noted(w)) == 9 })
  let assert ["a 2", "a 3"] = list.drop(noted(w), 7)
  Nil
}

/// One that is discarded from the middle leaves the last behind the first.
fn between(w: World) -> Nil {
  go(w, "a", "stuck here")
  installed.execute(w.pool, "DELETE FROM near.folio_pending WHERE place = 1")
  use <- working(w.here, 5)
  until("the pause", 1000, fn() {
    runtime.quarantined(w.here, 10) |> result.map(list.length) == Ok(1)
  })
  let assert Queued(following: 1, untaken: None, ..) = queued(w, Own)
  let assert ["a beside"] = noted(w)
  installed.execute(w.pool, "DELETE FROM near.folio_pending WHERE paused")
  until("the last", 1000, fn() { noted(w) == ["a beside", "a 3"] })
  io.println(
    "postgres: with the middle one discarded the last still waited for the first",
  )
}

/// A ticket for an item that follows another is refused, whatever its queue,
/// until that one is gone. Nothing was called or written by then.
fn early(w: World) -> Nil {
  go(w, "a", "across")
  let assert Ok(all) = engine.upcoming(w.here, 10)
  let assert 3 = list.length(all)
  let place = fn(n) {
    let assert Ok(ticket) =
      list.find(all, fn(ticket) {
        case engine.work(ticket).line {
          Some(line) -> line.place == n
          None -> False
        }
      })
    ticket
  }
  let refused = fn(n) {
    let assert Error(TooEarly) = runtime.deliver(w.here, place(n))
    Nil
  }
  let taken = fn(n) {
    // Only this one is there to take.
    let assert Ok([ready]) = runtime.ready(w.here, 10)
    let assert True = runtime.id(ready) == runtime.id(place(n))
    let assert Ok(_) = runtime.deliver(w.here, place(n))
    Nil
  }
  refused(1)
  refused(2)
  let assert [] = noted(w)
  // A receiver that took the first is not enough: its receipt is.
  installed.execute(
    w.pool,
    "UPDATE near.folio_pending SET available = 9000000000000000 WHERE place = 0",
  )
  refused(1)
  installed.execute(w.pool, "UPDATE near.folio_pending SET available = 0")
  taken(0)
  refused(2)
  taken(1)
  taken(2)
  let assert ["a 1", "a 2", "a 3"] = noted(w)
  // Again, and late: the same receipts.
  let assert Ok(#(_, Recorded("step", Accepted(_)))) =
    runtime.deliver(w.here, place(1))
  let assert [_, _, _] = noted(w)
  io.println(
    "postgres: a ticket for a message was refused while the one before it was in the queue",
  )
}

type Looked {
  Looked(loop: String, times: Int, go: process.Subject(Bool))
}

@external(erlang, "folio_poller", "start")
fn start_loops(
  first: Int,
  lost: fn() -> Nil,
  own: List(fn(Int, fn() -> Bool, fn() -> Nil) -> #(Int, Int)),
  others: List(fn(Int, fn() -> Bool, fn() -> Nil) -> #(Int, Int)),
) -> actor.StartResult(Nil)

/// A loop looks again at once when another loop wakes it, also if its own look
/// had begun before. One of another context is left alone. No loop here would
/// look again within a minute.
fn woken(_: World) -> Nil {
  let looks = process.new_subject()
  let done = process.new_subject()
  let loop = fn(name) {
    fn(times, _halted, wake: fn() -> Nil) {
      let go = process.new_subject()
      process.send(looks, Looked(name, times, go))
      let assert Ok(wakes) = process.receive(go, 20_000)
      case wakes {
        True -> wake()
        False -> Nil
      }
      process.send(done, name)
      #(times + 1, 60_000)
    }
  }
  let looked = fn() {
    let assert Ok(one) = process.receive(looks, 10_000) as "no loop looked"
    one
  }
  let goes = fn(one: Looked, wakes) {
    process.send(one.go, wakes)
    let assert Ok(_) = process.receive(done, 10_000)
    Nil
  }
  let by_name = fn(all) {
    list.sort(all, fn(a: Looked, b: Looked) { string.compare(a.loop, b.loop) })
  }
  let assert Ok(worker) =
    start_loops(0, fn() { Nil }, [loop("a"), loop("b")], [loop("other")])
  let assert [Looked("a", 0, _) as a, Looked("b", 0, _) as b, other] =
    by_name([looked(), looked(), looked()])
  goes(other, False)
  // `b` is at work while `a` wakes it.
  goes(a, True)
  goes(b, False)
  let assert [Looked("a", 1, _) as a, Looked("b", 1, _) as b] =
    by_name([looked(), looked()])
  // And here it waits for its next look.
  goes(b, False)
  goes(a, True)
  let assert [Looked("a", 2, _) as a, Looked("b", 2, _) as b] =
    by_name([looked(), looked()])
  goes(a, False)
  goes(b, False)
  let assert Error(Nil) = process.receive(looks, 0)
  process.unlink(worker.pid)
  process.kill(worker.pid)
  io.println(
    "poller: a loop that was woken looked again at once, also while it looked, and one of another context did not",
  )
}

/// A copied database holds back what leaves it, and what follows that.
fn copied(w: World) -> Nil {
  go(w, "a", "across")
  let pool =
    cloned(
      installed.connect("postgres", pog.pool_size(_, 1)),
      "chains_copied",
      "chains_clone",
    )
  let store = installed.open(w.near.definition, pool)
  let assert Ok(Nil) = runtime.detach(store, copy: "clone")
  let clone = opened(pool)
  let assert Ok([]) = runtime.ready(clone.here, 10)
  let assert Queued(following: 1, reason: "waits for work:" <> _, ..) =
    queued(clone, Own)
  let assert Ok(2) = runtime.resume_all(clone.here, paused_for: "copied")
  use <- working(clone.here, 5)
  until("the steps", 1000, fn() { noted(clone) == ["a 1", "a 2", "a 3"] })
  io.println(
    "postgres: in a detached copy what follows a held message waits with it, and goes on in order after `resume_all`",
  )
}

/// The turns of a line take no tracked read that other turns do not take.
fn untracked(w: World) -> Nil {
  let read = fn(w: World, id, how, skip) {
    go(w, id, how)
    let assert Ok(all) = engine.upcoming(w.here, 10)
    let assert Ok(ticket) =
      list.find(all, fn(ticket) {
        case engine.work(ticket).line {
          Some(line) -> line.place == skip
          None -> True
        }
      })
    let assert Ok(ticket) = case skip {
      0 -> Ok(ticket)
      _ -> {
        let assert Ok([first]) = runtime.ready(w.here, 10)
        let assert Ok(_) = runtime.deliver(w.here, first)
        Ok(ticket)
      }
    }
    let locks = process.new_subject()
    // As long as this one is open, the server keeps the tracked reads of a
    // transaction that ends meanwhile.
    use <- session(
      w.pool,
      [
        "BEGIN ISOLATION LEVEL SERIALIZABLE",
        "SELECT text FROM near.notes WHERE text = ''",
      ],
      "COMMIT",
    )
    let assert Ok(_) =
      held(w.pool, fn() { runtime.deliver(w.here, ticket) }, fn() {
        texts(
          w,
          "SELECT DISTINCT relation::regclass::text || ' ' || locktype FROM pg_locks
             WHERE mode = 'SIReadLock' AND database = (SELECT oid FROM pg_database WHERE datname = current_database())
               AND relation::regclass::text LIKE '%folio%' ORDER BY 1",
        )
        |> process.send(locks, _)
      })
    let assert Ok(found) = process.receive(locks, 0)
    installed.execute(w.pool, "DELETE FROM near.folio_pending")
    found
  }
  // Enough rows that PostgreSQL reads by the index, as in a queue in use.
  installed.execute(
    w.pool,
    "INSERT INTO near.folio_pending (id, due, machine, command, line, place)
       SELECT 'work:' || i, 9000000000000000, 'gone', '', 'line ' || i, 0 FROM generate_series(1, 5000) i",
  )
  installed.execute(w.pool, "ANALYZE near.folio_pending")
  gated(w.pool, "near.folio_journal", "step")
  let alone = read(w, "a", "loose", 0)
  let following = read(w, "b", "line", 1)
  let assert True = alone != []
  let assert True = following == alone as string.inspect(#(alone, following))
  io.println(
    "postgres: a turn that takes a following message held the tracked reads of any other: "
    <> string.join(alone, ", "),
  )
}

/// A replay gives the same messages in the same order.
fn again(w: World) -> Nil {
  go(w, "a", "across")
  go(w, "b", "loose")
  let assert Ok(Reproduced) = runtime.replay(w.here, "a")
  let assert Ok(Reproduced) = runtime.replay(w.here, "b")
  let keeps = fn(id) {
    let assert Ok(Some(audit)) = runtime.audit(w.here, id)
    string.contains(audit.trace, "\"place\"")
  }
  let assert #(True, False) = #(keeps("a"), keeps("b"))
  io.println("postgres: the trace holds an order that was asked for")
}

/// One that sends to itself is paused, and goes on for as long again.
fn endless(w: World) -> Nil {
  let events = process.new_subject()
  let store = installed.observed(w.here, process.send(events, _))
  let assert Accepted(Nil) = insist(w.here, "s", w.near.spin, #("s", -1))
  let turns = fn() {
    installed.number(
      w.pool,
      "SELECT count(*) FROM near.folio_journal WHERE machine = 'spin'",
    )
  }
  use <- working(store, 5)
  use <- working(store, 5)
  let paused = fn(after) {
    until("the pause", 2000, fn() {
      runtime.quarantined(w.here, 10) |> result.map(list.length) == Ok(1)
      || turns() > after
    })
    let assert True = turns() == after
    let assert Ok([item]) = runtime.quarantined(w.here, 10)
    let assert #("spin", "chain of more than 100 turns", 1) = #(
      item.workflow,
      item.reason,
      item.failures,
    )
    item
  }
  // The command itself, and a hundred that followed.
  let item = paused(101)
  let assert Ok(1) = runtime.resume_all(w.here, item.reason)
  let item = paused(202)
  let assert Ok(Nil) = runtime.resume(w.here, item.id)
  let _ = paused(303)
  let assert 3 = quarantined(events, 3)
  io.println(
    "postgres: a workflow that sent to itself was paused after 101 turns, and after each resume went on for as many",
  )
}

/// Wait until the observer was told of so many, each with the name of its fault.
fn quarantined(events: process.Subject(telemetry.Event), left: Int) -> Int {
  use <- bool.guard(left == 0, 0)
  case process.receive(events, 10_000) {
    Ok(telemetry.Quarantined(fault:, ..)) -> {
      let assert "long chain" = fault
      1 + quarantined(events, left - 1)
    }
    Ok(_) -> quarantined(events, left)
    Error(Nil) -> 0
  }
}

/// Two that send to each other count each other's turns, over a link, by the
/// answer to a request, early or late, and by an event.
fn circle(w: World) -> Nil {
  let count = installed.number(w.pool, _)
  // The turns of the workflows and the copying, and not those of the outlets.
  let turns = fn() {
    count(
      "SELECT count(*) FROM (SELECT machine FROM near.folio_journal UNION ALL SELECT machine FROM far.folio_journal) all_turns
         WHERE machine IN ('ping', 'pong', 'ask', 'answer', 'ring', 'rang', 'hear')",
    )
  }
  use <- working(w.here, 5)
  use <- working(w.there, 5)
  let paused = fn(store) { runtime.quarantined(store, 10) |> result.unwrap([]) }
  let round = fn(id, begin: fn(String) -> runtime.Outcome(Nil, Nil)) {
    let before = turns()
    let assert Accepted(Nil) = begin(id)
    until("the pause of " <> id, 2000, fn() {
      paused(w.here) != [] || paused(w.there) != [] || turns() - before > 101
    })
    let assert [runtime.Quarantined(reason: "chain of more than 100 turns", ..)] =
      list.append(paused(w.here), paused(w.there))
    let assert #(_, 101) = #(id, turns() - before)
    list.each(["near", "far"], fn(context) {
      installed.execute(
        w.pool,
        "DELETE FROM " <> context <> ".folio_pending WHERE paused",
      )
    })
  }
  round("p", insist(w.here, _, w.near.ping, "p"))
  round("a", insist(w.here, _, w.near.ask, "now"))
  round("l", insist(w.here, _, w.near.ask, "late"))
  round("r", insist(w.here, _, w.near.ring, #("r", 0)))
  io.println(
    "postgres: two contexts that sent to each other were stopped after 101 turns of both, by links, answers, late answers and events",
  )
}

/// A chain that ends in time, and a longer one that waits at each turn. One that
/// arms a deadline for now does not wait.
fn honest(w: World) -> Nil {
  let assert Accepted(Nil) = insist(w.here, "s", w.near.spin, #("s", 100))
  let assert Accepted(Nil) = insist(w.here, "t", w.near.tick, #("t", #(150, 1)))
  let assert Accepted(Nil) = insist(w.here, "u", w.near.tick, #("u", #(150, 0)))
  let turns = fn(name) {
    installed.number(
      w.pool,
      "SELECT count(*) FROM near.folio_journal WHERE owner = '" <> name <> "'",
    )
  }
  let whole =
    dict.from_list([#("spin:s", 101), #("tick:t", 151), #("tick:u", 151)])
  use <- working(w.here, 1)
  until("the chains", 3000, fn() {
    let assert Ok(paused) = runtime.quarantined(w.here, 10)
    // Whatever becomes of each, it ends or is paused.
    let ended =
      list.count(["spin:s", "tick:t", "tick:u"], fn(owner) {
        turns(owner) == dict.get(whole, owner) |> result.unwrap(0)
      })
    ended + list.length(paused) == 3
  })
  let assert #(101, 151, 101) = #(
    turns("spin:s"),
    turns("tick:t"),
    turns("tick:u"),
  )
  let assert Ok([item]) = runtime.quarantined(w.here, 10)
  let assert Error(error.Obsolete) = runtime.resume(w.here, "work:none")
  let assert Ok(Nil) = runtime.resume(w.here, item.id)
  until("the rest", 1000, fn() { turns("tick:u") == 151 })
  let assert Ok([]) = runtime.quarantined(w.here, 10)
  io.println(
    "postgres: a chain of 101 turns ended, and so did one of 151 that waited a millisecond at each",
  )
}

/// The sender's receipt and its observer say that a delivery was refused, and
/// not why. The item is done.
fn told(w: World) -> Nil {
  let events = process.new_subject()
  let store = installed.observed(w.here, process.send(events, _))
  go(w, "a", "refused")
  let assert Ok(all) = runtime.ready(w.here, 10)
  // The first call of each is lost after the other side's commit.
  installed.execute(
    w.pool,
    "CREATE FUNCTION public.lost() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'lost' USING ERRCODE = '53100'; END $$",
  )
  installed.execute(
    w.pool,
    "CREATE TRIGGER lost BEFORE INSERT ON near.folio_journal FOR EACH ROW EXECUTE FUNCTION public.lost()",
  )
  list.each(all, fn(ticket) {
    let assert Error(error.Storage("53100")) = runtime.deliver(w.here, ticket)
  })
  installed.execute(w.pool, "DROP TRIGGER lost ON near.folio_journal")
  working(store, 5, fn() {
    until("an empty queue", 1000, fn() {
      installed.number(w.pool, "SELECT count(*) FROM near.folio_pending") == 0
    })
  })
  let came_to = fn(ticket) {
    let id = runtime.id(ticket)
    let assert Ok(Some(audit)) = runtime.audit_delivery(w.here, id)
    let assert Ok(Reproduced) = runtime.replay_delivery(w.here, id)
    // Taken again it is answered from the receipt.
    let assert Ok(#(_, again)) = runtime.deliver(w.here, ticket)
    let assert True = again == audit.recorded
    #(audit.command, audit.recorded)
  }
  let found = list.map(all, came_to)
  let assert [
    #("a no", Recorded("out", Refused(""))),
    #("a no", Recorded("step", Refused("a name"))),
    #("a yes", Recorded("out", Accepted(""))),
  ] =
    list.sort(found, fn(a, b) {
      string.compare(string.inspect(a), string.inspect(b))
    })
  let assert ["a yes"] = noted(w)
  // The refusal's text is where the refusing turn is, and nowhere else.
  let assert 1 =
    installed.number(
      w.pool,
      "SELECT count(*) FROM near.folio_journal j WHERE j::text LIKE '%a name%'",
    )
  let assert [
    #("out", telemetry.Accepted),
    #("out", telemetry.Refused),
    #("step", telemetry.Refused),
  ] =
    list.sort(delivered(events, []), fn(a, b) {
      string.compare(string.inspect(a), string.inspect(b))
    })
  let assert ["out 1", "step 1"] =
    texts(
      w,
      "SELECT machine || ' ' || count FROM ("
        <> documented("refused.sql")
        <> ") found",
    )
  // A receipt of the release before: it says `ok`, and replays as it did.
  installed.execute(
    w.pool,
    "UPDATE near.folio_journal SET result = 'ok', trace = '" <> before <> "'
       WHERE machine = 'out' AND result = 'no'",
  )
  let assert ["2"] =
    texts(
      w,
      "SELECT count(*)::text FROM near.folio_journal WHERE machine = 'out' AND trace::text = '"
        <> before
        <> "'",
    )
  list.each(all, fn(ticket) {
    let assert Ok(Reproduced) =
      runtime.replay_delivery(w.here, runtime.id(ticket))
  })
  let assert Ok(runtime.Comparison([], decided: 4)) =
    runtime.compare(w.near.definition, w.pool, 100)
  io.println(
    "postgres: the receipts and the observer said of a message, here and over a link, that it was refused, and an older receipt replayed as it did",
  )
}

/// What a record of an order or of an outlet says is read, or it is corrupt. It
/// diverges only if it can be read.
fn damaged(w: World) -> Nil {
  go(w, "a", "across")
  go(w, "b", "refused")
  working(w.here, 5, fn() {
    until("an empty queue", 1000, fn() {
      installed.number(w.pool, "SELECT count(*) FROM near.folio_pending") == 0
    })
  })
  // One receipt with these edits, one at a time.
  let edited = fn(which, edits) {
    let row = "FROM near.folio_journal WHERE " <> which
    let assert [id] = texts(w, "SELECT id " <> row)
    let assert [trace] = texts(w, "SELECT trace::text " <> row)
    let assert [result] = texts(w, "SELECT result " <> row)
    let write = fn(result, detail, trace) {
      let assert Ok(pog.Returned(1, _)) =
        pog.query(
          "UPDATE near.folio_journal SET result = $2, detail = $3, trace = $4::text::json WHERE id = $1",
        )
        |> pog.parameter(pog.text(id))
        |> pog.parameter(pog.text(result))
        |> pog.parameter(pog.text(detail))
        |> pog.parameter(pog.text(trace))
        |> pog.execute(pog.named_connection(w.pool))
      Nil
    }
    let replayed = fn() {
      case id {
        "input:" <> id -> runtime.replay(w.here, id)
        _ -> runtime.replay_delivery(w.here, id)
      }
    }
    let assert Ok(Reproduced) = replayed()
    list.each(edits, fn(edit) {
      let #(result, detail, from, to, expected) = edit
      let assert Ok(#(before, rest)) = string.split_once(trace, from)
      write(result, detail, before <> to <> rest)
      let found = replayed()
      let assert True = found == expected
        as string.inspect(#(which, edit, found))
    })
    write(result, "", trace)
    let assert Ok(Reproduced) = replayed()
    Nil
  }
  let journal = Error(error.Corrupt("journal"))
  let receipt = Error(error.Corrupt("receipt"))
  edited("id = 'input:a'", [
    #("ok", "", "\"place\":1", "\"place\":2", Ok(Diverged)),
    #("ok", "", "\"line\":\"", "\"line\":\"x", Ok(Diverged)),
    #("ok", "", "\"place\":1", "\"place\":\"1\"", journal),
    #("ok", "", "\"line\":", "\"lime\":", journal),
    #("ok", "", ",\"place\":1", "", journal),
  ])
  edited("machine = 'out' AND result = 'no'", [
    #("no", "", "\"facts\":\"refused\"", "\"facts\":\"gone\"", journal),
    #("no", "", "\"state\":\"\"", "\"state\":\"x\"", journal),
    #("no", "", "\"facts\":\"refused\"", "\"facts\":\"\"", Ok(Diverged)),
    #("no", "x", "{", "{", receipt),
    #("maybe", "", "{", "{", receipt),
    #("ok", "", "{", "{", Ok(Diverged)),
  ])
  edited("machine = 'out' AND result = 'ok' AND command = 'a 1'", [
    #("ok", "", "\"facts\":\"\"", "\"facts\":\"gone\"", journal),
    #("ok", "x", "{", "{", receipt),
    #("no", "", "{", "{", Ok(Diverged)),
  ])
  io.println(
    "postgres: a recorded order, and what an outlet's receipt says, were corrupt to replay if they cannot be read, and diverged if they say something else",
  )
}

/// The receipts of what each context sent, by its queue.
fn said(w: World) -> List(String) {
  texts(
    w,
    "SELECT j.context || ' ' || regexp_replace(j.machine, ':[0-9a-f-]{36}:', ':') || ' ' || j.result || ' ' || j.detail FROM (
         SELECT 'near' AS context, id, machine, result, detail FROM near.folio_journal
         UNION ALL SELECT 'far', id, machine, result, detail FROM far.folio_journal) j
       WHERE id LIKE 'work:%' ORDER BY 1",
  )
}

/// What becomes of a refusal by a subscriber, by the end of a request and by the
/// one that asked.
fn elsewhere(w: World) -> Nil {
  use <- working(w.here, 5)
  use <- working(w.there, 5)
  let sent = fn(id, address, command) {
    let assert Accepted(Nil) = insist(w.here, id, address, command)
    Nil
  }
  sent("a", w.near.ask, "denied")
  sent("b", w.near.ask, "late unwanted")
  let assert Accepted(Nil) = insist(w.here, "c", w.near.ring, #("denied", 0))
  until("empty queues", 1000, fn() {
    installed.number(
      w.pool,
      "SELECT (SELECT count(*) FROM near.folio_pending) + (SELECT count(*) FROM far.folio_pending)",
    )
    == 0
  })
  let assert [
    "far answer ok ",
    "far folio_reply:near:asks no ",
    "near asks no ",
    "near asks ok ",
    "near rang ok heard by far",
    "near rang/far no ",
  ] = said(w)
  let assert Ok(runtime.Comparison([], decided: 9)) =
    runtime.compare(w.near.definition, w.pool, 100)
  let assert Ok(runtime.Comparison([], decided: 5)) =
    runtime.compare(w.far.definition, w.pool, 100)
  io.println(
    "postgres: a refusal by a subscriber, by the one that was asked and by the one that got a late answer was in the receipt of the one that sent",
  )
}

/// The trace of a delivery to an outlet as the release before wrote it.
const before =
  "{\"v\":2,\"revision\":1,\"formats\":\"c62f0d65f5c0519cafa5bc9615cab0184eddb96750ca3ee9d6227149cf84b312\",\"state\":\"\",\"facts\":\"\",\"after\":\"e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855\",\"effects\":[]}"

/// The deliveries that the observer was told of, but for those that failed.
fn delivered(events: process.Subject(telemetry.Event), seen) {
  case process.receive(events, 100) {
    Ok(telemetry.Called(call: telemetry.Deliver(workflow:, ..), ending:, ..)) ->
      delivered(events, [#(workflow, ending), ..seen])
    Ok(_) -> delivered(events, seen)
    Error(Nil) -> seen
  }
}

/// Memory and PostgreSQL queue the same lines and take them in the same order.
fn agreed(w: World) -> Nil {
  let model = steps.near(steps.in_memory())
  let next = conformance.deliver(duration.milliseconds(1000))
  let run = fn(how, deliveries) {
    let taken = list.repeat(next, deliveries)
    installed.execute(w.pool, "DELETE FROM near.folio_pending")
    installed.execute(w.pool, "DELETE FROM near.notes")
    conformance.run(
      postgres: conformance.side(
        w.here,
        fn(_) { texts(w, "SELECT text FROM near.notes ORDER BY n DESC") },
        [conformance.call(how, w.near.go, #(how, how)), ..taken],
      ),
      memory: conformance.side(
        runtime.memory(model.definition, []),
        runtime.data,
        [conformance.call(how, model.go, #(how, how)), ..taken],
      ),
    )
  }
  let assert Ok(["accepted Nil", "accepted Nil", "accepted Nil", "accepted Nil"]) =
    run("line", 3)
  let assert ["line 1", "line 2", "line 3"] = noted(w)
  let assert Error(why) = run("across", 1)
  let assert True =
    string.contains(why, "the queued work follows a message to an outlet")
  io.println("postgres: memory and PostgreSQL kept the same order")
}

/// Items that an engine 4 queued go on after the upgrade: due, paused and with a
/// deadline.
fn older(w: World) -> Nil {
  installed.execute(w.pool, "DROP SCHEMA near CASCADE")
  installed.first(w.pool, "near")
  installed.execute(
    w.pool,
    "INSERT INTO near.folio_pending (id, due, machine, command, slot, paused, failures, reason) VALUES
       ('work:1', 1, 'step', 'old 1', NULL, false, 0, ''),
       ('work:2', 2, 'out', 'old 2', NULL, false, 0, ''),
       ('work:3', 3, 'step', 'old 3', NULL, true, 3, 'raised'),
       ('work:4', 4, 'step', 'old 4', 'a slot', false, 1, 'busy')",
  )
  installed.upgrade(w.pool, "near")
  installed.release(w.pool, "near", 1, [steps.table("near")])
  let w = opened(w.pool)
  use <- working(w.here, 5)
  until("what was due", 1000, fn() { list.length(noted(w)) == 3 })
  let assert Ok(1) = runtime.resume_all(w.here, paused_for: "raised")
  until("what was paused", 1000, fn() { list.length(noted(w)) == 4 })
  go(w, "a", "line")
  until("the new ones", 1000, fn() { list.length(noted(w)) == 7 })
  let assert ["a 1", "a 2", "a 3"] = list.drop(noted(w), 4)
  io.println(
    "postgres: what an engine 4 had queued was delivered after the upgrade, and what it had paused was after a resume",
  )
}
