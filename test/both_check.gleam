//// One random run that drives a memory store and a PostgreSQL store with the
//// same steps, and compares what each step came to, the receipt, the rows and
//// what waits. The steps are what callers, workers and operators do: posts with
//// the same event twice or two events under one key, repeats, deliveries with
//// old tickets, before their time and to subscribers, pauses and resumes, and
//// the ending, restart and discard of a subscription.
////
//// `scripts/check` runs it: four rounds that are always the same, and four from a
//// new seed. It prints the seeds, and `FOLIO_SEED=<seed>` runs that one again
//// after the first four. The steps follow from the seed, and only whether a
//// deadline is due yet depends on the clock.

import feed.{type Feed, type Posts, Post}
import folio/conformance.{type Side}
import folio/error.{type Fault}
import folio/event
import folio/internal/engine.{type Ticket}
import folio/internal/protocol as p
import folio/internal/simulator.{draw, pick}
import folio/link.{type Link}
import folio/port.{type Memory, type Postgres}
import folio/runtime.{type Store}
import gleam/bool
import gleam/dict
import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None}
import gleam/result
import gleam/string
import installed
import pog
import steps

/// These come to every outcome that `main` asks for.
const always = [1, 2, 3, 4]

const length = 250

@external(erlang, "folio_test_ffi", "env")
fn env(name: String) -> String

@external(erlang, "os", "system_time")
fn time() -> Int

pub fn main() -> Nil {
  let seed =
    int.parse(env("FOLIO_SEED"))
    |> result.lazy_unwrap(fn() { time() % 1_000_000 })
  io.println("postgres: both stores, FOLIO_SEED=" <> int.to_string(seed))
  let pool = installed.connect("postgres", pog.pool_size(_, 4))
  installed.execute(pool, steps.numbers)
  installed.new(pool, "feed", 1, [feed.table])
  installed.new(pool, "far", 1, [steps.table("far")])
  let counts = {
    let seeds = list.append(always, [seed, seed + 1, seed + 2, seed + 3])
    use counts, seed <- list.fold(seeds, dict.new())
    use counts, came_to <- list.fold(run(pool, seed), counts)
    let name = case string.split(came_to, " ") {
      ["failed", ..] | ["resume", "all"] -> came_to
      [first, ..] -> first
      [] -> ""
    }
    dict.upsert(counts, name, fn(n) { option.unwrap(n, 0) + 1 })
  }
  // A step that never came to anything would prove nothing.
  use name <- list.each([
    "accepted", "refused", "failed ReusedId", "failed TooEarly",
    "failed Obsolete", "heard", "unheard", "paused", "pause", "resume",
    "resume all", "unsubscribe", "resubscribe", "discard",
  ])
  let assert True = dict.has_key(counts, name)
    as { name <> " is not in " <> string.inspect(counts) }
  Nil
}

/// Both stores, and what the run knows of them.
type World {
  World(
    pool: process.Name(pog.Message),
    ours: Side(Postgres, Posts),
    theirs: Side(Memory(Posts), Posts),
    our_feed: Feed(Postgres),
    their_feed: Feed(Memory(Posts)),
    /// The subscribers' context in memory, and their links by the queue.
    far: Store(Memory(List(String))),
    links: List(#(String, Link)),
    /// Every ticket that the stores gave, the first one last, also of items that
    /// are gone.
    tickets: List(#(Ticket, Ticket)),
    /// The posts so far, newest first, with their message IDs.
    posts: List(#(String, feed.Post)),
    random: Int,
    /// What was done, newest first, and what each came to.
    log: List(#(String, String)),
  )
}

const subscribers = ["hear", "answer"]

/// One round on empty tables. Gives what its steps came to.
fn run(pool: process.Name(pog.Message), seed: Int) -> List(String) {
  let start = begin(pool, int.absolute_value(seed) * 7919 + 1)
  let walked =
    int.range(from: 0, to: length, with: Ok(start), run: fn(w, _) {
      result.try(w, step)
    })
    |> result.try(drain)
  case walked {
    Ok(w) -> {
      let waiting = engine.pending(conformance.store(w.theirs))
      io.println(
        "postgres: seed "
        <> int.to_string(seed)
        <> ": "
        <> int.to_string(list.length(w.log))
        <> " steps came to the same in memory and on PostgreSQL, and left the same "
        <> int.to_string(list.length(waiting))
        <> " items that cannot go",
      )
      list.map(w.log, fn(step) { step.1 })
    }
    Error(#(w, why)) -> {
      let before =
        list.take(w.log, 15)
        |> list.reverse
        |> list.map(fn(step) { "\n  " <> step.0 <> " -> " <> step.1 })
      panic as {
        "FOLIO_SEED="
        <> int.to_string(seed)
        <> ": "
        <> why
        <> "\nafter"
        <> string.concat(before)
      }
    }
  }
}

fn begin(pool: process.Name(pog.Message), random: Int) -> World {
  installed.execute(
    pool,
    "TRUNCATE feed.posts, far.notes, feed.folio_subscriptions, "
      <> string.join(
      list.flat_map(["feed", "far"], fn(context) {
        use table <- list.map(["pending", "journal", "instances", "obligations"])
        context <> ".folio_" <> table
      }),
      ", ",
    )
      <> " CASCADE",
  )
  let our_feed = feed.feed(feed.on_postgres())
  let their_feed = feed.feed(feed.in_memory())
  let our_far = steps.far(steps.on_postgres())
  let their_far = steps.far(steps.in_memory())
  let far = installed.open(our_far.definition, pool)
  let store = installed.open(our_feed.definition, pool)
  // The IDs of the events follow from it, and their order from the IDs.
  installed.execute(
    pool,
    "UPDATE feed.folio_deployment SET id = '00000000-0000-4000-8000-000000000000'",
  )
  let store = {
    use store, link <- list.fold(links(our_feed, our_far), store)
    let assert Ok(store) = runtime.link(store, link, to: far)
    store
  }
  let read = fn(_) {
    let assert Ok(pog.Returned(_, rows)) =
      pog.query("SELECT id, times FROM feed.posts")
      |> pog.returning({
        use id <- d.field(0, d.string)
        use times <- d.field(1, d.int)
        d.success(#(id, times))
      })
      |> pog.execute(pog.named_connection(pool))
    dict.from_list(rows)
  }
  World(
    pool:,
    ours: conformance.side(store, read, []),
    theirs: conformance.side(
      runtime.memory(their_feed.definition, dict.new()),
      runtime.data,
      [],
    ),
    our_feed:,
    their_feed:,
    far: runtime.memory(their_far.definition, []),
    links: list.map2(subscribers, links(their_feed, their_far), fn(name, link) {
      #(p.copies("posted", name), link)
    }),
    tickets: [],
    posts: [],
    random:,
    log: [],
  )
  |> compared("the subscriptions", "began")
  |> unwrap
}

/// The subscribers' links, in the order of `subscribers`.
fn links(feed: Feed(m), far: steps.Far(n)) -> List(Link) {
  [
    event.subscribe(feed.posted, "hear", to: far.hear, command: fn(item) {
      #(item.1, 0)
    }),
    event.subscribe(feed.posted, "answer", to: far.answer, command: fn(item) {
      #(item.1, False)
    }),
  ]
}

fn unwrap(done: Result(World, #(World, String))) -> World {
  case done {
    Ok(w) -> w
    Error(#(_, why)) -> panic as why
  }
}

type Stepped =
  Result(World, #(World, String))

/// The next number of the walk, below `n`.
fn drawn(w: World, from: List(a)) -> #(World, a) {
  let random = draw(w.random)
  #(World(..w, random:), pick(from, draw(random)))
}

fn step(w: World) -> Stepped {
  let #(w, does) =
    drawn(w, [
      post, post, post, post, post_again, deliver, deliver, deliver, deliver,
      deliver, deliver, deliver, deliver, deliver_any, deliver_any, pause, pause,
      resume, resume_all, unsubscribe, resubscribe, resubscribe, discard,
      discard,
    ])
  does(w)
}

/// After a turn on both sides.
fn turned(
  w: World,
  name: String,
  ours: fn(Store(Postgres)) -> Result(#(Store(Postgres), p.Saved), Fault),
  theirs: fn(Store(Memory(Posts))) ->
    Result(#(Store(Memory(Posts)), p.Saved), Fault),
) -> Stepped {
  case conformance.turn(w.ours, w.theirs, name, ours, theirs) {
    Ok(#(theirs, came_to)) ->
      World(..w, theirs:, log: [#(name, came_to), ..w.log]) |> noticed |> Ok
    Error(why) -> Error(#(w, why))
  }
}

/// After something that an operator did on both sides, or that changed nothing.
fn compared(w: World, name: String, came_to: String) -> Stepped {
  case conformance.begin(w.ours, w.theirs) {
    Ok(#(ours, theirs)) ->
      World(..w, ours:, theirs:, log: [#(name, came_to), ..w.log])
      |> noticed
      |> Ok
    Error(why) -> Error(#(w, name <> ": " <> why))
  }
}

/// Keep the tickets of the items that are new or were changed.
fn noticed(w: World) -> World {
  let assert Ok(ours) = engine.upcoming(conformance.store(w.ours), 1000)
  let theirs = engine.pending(conformance.store(w.theirs))
  let new = {
    use ticket <- list.filter_map(ours)
    let same = fn(other) { engine.work(other) == engine.work(ticket) }
    use <- bool.guard(list.any(w.tickets, fn(t) { same(t.0) }), Error(Nil))
    list.find(theirs, same) |> result.map(fn(other) { #(ticket, other) })
  }
  World(..w, tickets: list.append(list.reverse(new), w.tickets))
}

// --- callers ---------------------------------------------------------------

/// The keys move on, so that the same come up again in a while and not for ever.
fn post(w: World) -> Stepped {
  let n = list.length(w.posts)
  let #(w, count) = drawn(w, [0, 1, 1, 1, 1, 2, 2, 3])
  let #(w, items) =
    list.fold(list.repeat(Nil, count), #(w, []), fn(so_far, _) {
      let #(w, items) = so_far
      let #(w, key) = drawn(w, [0, 1, 2])
      let #(w, text) = drawn(w, ["x", "x", "x", "x", "x", "x", "y", "denied"])
      #(w, [#("k" <> int.to_string(n / 4 + key), text), ..items])
    })
  let #(w, id) = drawn(w, ["a", "b", "c"])
  let #(w, wait_ms) = drawn(w, [0, 0, 0, 0, 1, 1, 30, 1_000_000, -1])
  submitted(w, "s" <> int.to_string(n), Post(id, items, wait_ms))
}

/// A repeat, or another command under a used ID.
fn post_again(w: World) -> Stepped {
  use <- bool.guard(w.posts == [], Ok(w))
  let #(w, #(id, post)) = drawn(w, w.posts)
  let #(w, same) = drawn(w, [True, True, False])
  submitted(w, id, case same {
    True -> post
    False -> Post(..post, wait_ms: post.wait_ms + 1)
  })
}

fn submitted(w: World, id: String, post: feed.Post) -> Stepped {
  let posts = case list.key_find(w.posts, id) {
    Ok(_) -> w.posts
    Error(Nil) -> [#(id, post), ..w.posts]
  }
  let w = World(..w, posts:)
  turned(
    w,
    id <> ": " <> string.inspect(post),
    fn(store) { accept(store, id, w.our_feed, post) },
    fn(store) { accept(store, id, w.their_feed, post) },
  )
}

fn accept(
  store: Store(mode),
  id: String,
  feed: Feed(mode),
  post: feed.Post,
) -> Result(#(Store(mode), p.Saved), Fault) {
  engine.submit(store, id, feed.post, post)
}

// --- the worker ------------------------------------------------------------

/// Something that waits.
fn deliver(w: World) -> Stepped {
  let waiting =
    engine.pending(conformance.store(w.theirs)) |> list.map(engine.work)
  let current =
    list.filter(w.tickets, fn(t) { list.contains(waiting, engine.work(t.1)) })
  use <- bool.guard(current == [], Ok(w))
  let #(w, ticket) = drawn(w, current)
  delivered(w, ticket)
}

/// Any ticket, also one whose item is gone, was replaced or resumed since.
fn deliver_any(w: World) -> Stepped {
  use <- bool.guard(w.tickets == [], Ok(w))
  let #(w, ticket) = drawn(w, list.take(w.tickets, 40))
  delivered(w, ticket)
}

fn delivered(w: World, ticket: #(Ticket, Ticket)) -> Stepped {
  let #(ours, theirs) = ticket
  let work = engine.work(theirs)
  let queue = work.message.target
  let name =
    "deliver "
    <> string.slice(work.id, 5, 8)
    <> " to "
    <> queue
    <> ", depth "
    <> int.to_string(work.depth)
  use <- bool.lazy_guard(list.contains(paused(w), work.id), fn() {
    // Memory has no quarantine. PostgreSQL may give a receipt that it has, and
    // the item stays.
    case engine.deliver(conformance.store(w.ours), ours) {
      Ok(_)
      | Error(error.Obsolete)
      | Error(error.TooEarly)
      | Error(error.ReusedId) -> compared(w, name, "paused")
      Error(fault) -> Error(#(w, name <> ": " <> string.inspect(fault)))
    }
  })
  let there = list.key_find(w.links, queue)
  let #(far, handed) = case there {
    Ok(link) -> hand_over(w, link, theirs)
    Error(Nil) -> #(w.far, p.Taken)
  }
  turned(World(..w, far:), name, engine.deliver(_, ours), fn(store) {
    case there {
      Ok(_) -> engine.consume(store, theirs, handed)
      Error(Nil) -> engine.deliver(store, theirs)
    }
  })
}

/// Over the link in memory, if the item is still there.
fn hand_over(w: World, link: Link, ticket: Ticket) {
  let work = engine.work(ticket)
  let waits =
    list.any(engine.pending(conformance.store(w.theirs)), fn(other) {
      engine.work(other) == work
    })
  use <- bool.guard(!waits, #(w.far, p.Taken))
  let id = engine.outward("feed", work.id)
  let assert Ok(engine.There(turn)) =
    engine.first_leg(link, id, work.message.body)
  let assert Ok(#(far, saved)) =
    engine.accept(
      w.far,
      turn.id,
      turn.message,
      engine.cause(turn, work.depth, None),
    )
  #(far, engine.handed(saved))
}

// --- operators -------------------------------------------------------------

fn paused(w: World) -> List(String) {
  let assert Ok(items) = runtime.quarantined(conformance.store(w.ours), 1000)
  list.map(items, fn(item) { item.id })
}

/// Put something that waits in the quarantine, as three failures do.
fn pause(w: World) -> Stepped {
  let there = paused(w)
  let free =
    list.filter(engine.pending(conformance.store(w.theirs)), fn(ticket) {
      !list.contains(there, engine.work_id(ticket))
    })
  use <- bool.guard(free == [], Ok(w))
  let #(w, ticket) = drawn(w, free)
  let id = engine.work_id(ticket)
  installed.execute(
    w.pool,
    "UPDATE feed.folio_pending SET paused = true, reason = 'by hand', failures = 3 WHERE id = '"
      <> id
      <> "'",
  )
  compared(w, "pause " <> string.slice(id, 5, 8), "pause")
}

fn requeued(w: World, with: fn(p.Work) -> Result(p.Work, Nil)) -> World {
  let store = engine.requeue(conformance.store(w.theirs), with)
  World(..w, theirs: conformance.side(store, runtime.data, []))
}

/// The chain begins anew with those that are resumed.
fn resumed(w: World, ids: List(String)) -> World {
  use work <- requeued(w)
  case list.contains(ids, work.id) {
    True -> Ok(p.Work(..work, depth: 0))
    False -> Ok(work)
  }
}

fn resume(w: World) -> Stepped {
  let there = paused(w)
  use <- bool.guard(there == [], Ok(w))
  let #(w, id) = drawn(w, there)
  let assert Ok(Nil) = runtime.resume(conformance.store(w.ours), id)
  compared(resumed(w, [id]), "resume " <> string.slice(id, 5, 8), "resume")
}

fn resume_all(w: World) -> Stepped {
  let there = paused(w)
  use <- bool.guard(there == [], Ok(w))
  let assert Ok(n) = runtime.resume_all(conformance.store(w.ours), "by hand")
  let assert True = n == list.length(there)
  compared(resumed(w, there), "resume all", "resume all")
}

fn unsubscribe(w: World) -> Stepped {
  changed(w, "unsubscribe", event.unsubscribe)
}

fn resubscribe(w: World) -> Stepped {
  changed(w, "resubscribe", event.resubscribe)
}

/// The rules for a subscription have no store, and memory takes the row.
fn changed(
  w: World,
  what: String,
  change: fn(Store(Postgres), event.Event(feed.Item), String) ->
    Result(Nil, Fault),
) -> Stepped {
  let #(w, name) = drawn(w, subscribers)
  let done = change(conformance.store(w.ours), w.our_feed.posted, name)
  let came_to = case done {
    Ok(Nil) -> what
    Error(fault) -> string.inspect(fault)
  }
  compared(w, what <> " " <> name, came_to)
}

fn discard(w: World) -> Stepped {
  let #(w, name) = drawn(w, subscribers)
  let queue = p.copies("posted", name)
  let all = engine.pending(conformance.store(w.theirs))
  let waiting = list.count(all, fn(t) { engine.destination(t) == queue })
  case event.discard(conformance.store(w.ours), w.our_feed.posted, name) {
    Ok(n) if n == waiting ->
      requeued(w, fn(work) {
        case work.message.target == queue {
          True -> Error(Nil)
          False -> Ok(work)
        }
      })
      |> compared("discard " <> name, "discard")
    Error(error.Invalid(_)) -> compared(w, "discard " <> name, "not ended")
    other ->
      Error(#(
        w,
        "discard "
          <> name
          <> " gave "
          <> string.inspect(other)
          <> " of "
          <> int.to_string(waiting),
      ))
  }
}

// --- the end ---------------------------------------------------------------

/// Deliver until nothing goes any more. What is left waits for the clock, or is a
/// second event under a used key.
fn drain(w: World) -> Stepped {
  use w <- result.try(resume_all(w))
  drain_after(w, list.length(w.log))
}

fn drain_after(w: World, before: Int) -> Stepped {
  let waiting =
    engine.pending(conformance.store(w.theirs)) |> list.map(engine.work)
  let current =
    list.filter(w.tickets, fn(t) { list.contains(waiting, engine.work(t.1)) })
  use w <- result.try(list.try_fold(current, w, delivered))
  let came_to =
    list.take(w.log, list.length(w.log) - before) |> list.map(fn(s) { s.1 })
  case list.all(came_to, string.starts_with(_, "failed ")) {
    True ->
      case
        list.all(came_to, fn(one) {
          one == "failed ReusedId" || one == "failed TooEarly"
        })
        && list.length(current) == list.length(waiting)
      {
        True -> Ok(w)
        False -> Error(#(w, "something is left: " <> string.inspect(came_to)))
      }
    False -> drain_after(w, list.length(w.log))
  }
}
