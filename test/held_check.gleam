//// What holds an item back and what must not, run by `postgres_check`: a
//// receiver's reason that PostgreSQL cannot store, a quarantined deadline that
//// a later turn renews, and an item that was postponed or paused after it was
//// read.

import folio/codec
import folio/context
import folio/error
import folio/port.{type Postgres}
import folio/runtime.{type Store, Accepted, Backlog}
import folio/workflow.{type Address, type Outlet}
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import installed
import pog
import timing

type Pool =
  process.Name(pog.Message)

type App {
  App(
    definition: context.Definition(Postgres),
    say: Address(String, Nil, Nil),
    /// Arms a deadline for the text, in this many milliseconds. With 0 it is
    /// the deadline itself.
    tick: Address(#(String, Int), Nil, Nil),
    said: Outlet(String),
  )
}

@external(erlang, "gleam_stdlib", "identity")
fn unchecked(bytes: BitArray) -> String

fn app() -> App {
  let ctx = context.new("held") |> context.revision(1)
  let #(ctx, said) = workflow.outlet(ctx, "said", codec.text)
  let #(ctx, say) =
    workflow.apart(
      ctx,
      "say",
      identity: codec.text,
      command: codec.text,
      key: fn(text) { text },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, tick) =
    workflow.apart(
      ctx,
      "tick",
      identity: codec.text,
      command: codec.pair(codec.text, codec.integer),
      key: fn(command) { command.0 },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, later) = workflow.deadline(ctx, "t", of: tick, to: tick)
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      always(say, fn(s, _) { [workflow.publish(said, s.command)] }),
    )
    |> context.workflow(
      always(tick, fn(s, now) {
        case s.command {
          #(_, 0) -> []
          #(text, ms) -> [
            workflow.arm(
              later,
              #(text, 0),
              due: timestamp.add(now, duration.milliseconds(ms)),
            ),
          ]
        }
      }),
    )
    |> context.build
  App(definition:, say:, tick:, said:)
}

fn always(address, react) {
  workflow.define(
    address,
    port.none(),
    decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
    evolve: fn(_, _) { Nil },
    react:,
  )
}

pub fn run(pool: Pool) -> Nil {
  installed.new(pool, "held", 1, [])
  let app = app()
  let store = installed.open(app.definition, pool)
  unstorable(store, pool, app)
  unrecorded(store, pool, app)
  renewed(store, pool, app)
  overtaken(store, pool, app)
}

/// Reasons that PostgreSQL refuses as text. Each item is paused at its third
/// failure like any other, and what waits behind it goes on.
fn unstorable(store: Store(Postgres), pool: Pool, app: App) -> Nil {
  let reasons = [
    #("bad 0", "plain", "rejected plain"),
    #("bad 1", "a\u{0000}b", "rejected a\\0b"),
    #("bad 2", unchecked(<<"a", 255, "b">>), "rejected (not UTF-8)"),
    #("bad 3", string.repeat("é", 300), "rejected " <> string.repeat("é", 200)),
  ]
  let calls = process.new_subject()
  let assert Ok(store) =
    runtime.connect(
      store,
      app.said,
      one_at_a_time_by: fn(_) { "" },
      to: fn(_, text, _) {
        process.send(calls, text)
        case list.find(reasons, fn(bad) { bad.0 == text }) {
          Ok(#(_, reason, _)) -> Error(error.Rejected(reason))
          Error(Nil) -> Ok(Nil)
        }
      },
    )
  let submit = fn(text) {
    let assert Ok(#(_, Accepted(Nil))) =
      runtime.submit(store, text, app.say, text)
    Nil
  }
  list.each(reasons, fn(bad) { submit(bad.0) })
  // More than a page of others behind them, and another workflow's deadline.
  let others = list.map(int.range(1, 41, [], list.prepend), int.to_string)
  list.each(others, submit)
  let assert Ok(#(_, Accepted(Nil))) =
    runtime.submit(store, "tick", app.tick, #("d", 1))
  let assert Ok(runner) = runtime.start(store, duration.milliseconds(5))
  let assert Ok(Nil) = settled(store, 4, 500)
  let assert Ok(Nil) = runtime.stop(runner.data)
  let seen = received(calls, [])
  let count = fn(text) { list.count(seen, fn(one) { one == text }) }
  let assert True = list.all(others, fn(text) { count(text) == 1 })
  let assert True = list.all(reasons, fn(bad) { count(bad.0) == 3 })
  let assert Ok(held) = runtime.quarantined(store, 10)
  let assert True =
    list.sort(list.map(held, fn(item) { item.reason }), string.compare)
    == list.sort(list.map(reasons, fn(bad) { bad.2 }), string.compare)
    as string.inspect(held)
  list.each(held, fn(item) {
    let assert Ok(Nil) = runtime.resume(store, item.id)
  })
  let assert Ok(accepting) =
    runtime.connect(
      installed.open(app.definition, pool),
      app.said,
      one_at_a_time_by: fn(_) { "" },
      to: fn(_, _, _) { Ok(Nil) },
    )
  delivered(accepting, 4)
  io.println(
    "postgres: a receiver's reason with a NUL, one that was no UTF-8 and a long one were each counted and paused at the third refusal, and the forty items and the deadline behind them were delivered",
  )
}

/// The failure itself cannot be written, for whatever reason: here a trigger
/// refuses it. The item is postponed, and what waits behind it goes on.
fn unrecorded(store: Store(Postgres), pool: Pool, app: App) -> Nil {
  installed.execute(
    pool,
    "CREATE FUNCTION held.refuse() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'refused'; END $$",
  )
  installed.execute(
    pool,
    "CREATE TRIGGER refuse BEFORE UPDATE OF failures ON held.folio_pending FOR EACH ROW EXECUTE FUNCTION held.refuse()",
  )
  let calls = process.new_subject()
  let assert Ok(serving) =
    runtime.connect(
      store,
      app.said,
      one_at_a_time_by: fn(_) { "" },
      to: fn(_, text, _) {
        process.send(calls, text)
        case text {
          "stuck" -> Error(error.Rejected("no"))
          _ -> Ok(Nil)
        }
      },
    )
  let others = list.map(int.range(101, 141, [], list.prepend), int.to_string)
  list.each(["stuck", ..others], fn(text) {
    let assert Ok(#(_, Accepted(Nil))) =
      runtime.submit(store, text, app.say, text)
  })
  let assert Ok(runner) = runtime.start(serving, duration.milliseconds(5))
  let assert Ok(Nil) = left(store, 1, 250)
  let assert Ok(Nil) = runtime.stop(runner.data)
  let seen = received(calls, [])
  let count = fn(text) { list.count(seen, fn(one) { one == text }) }
  let assert True = list.all(others, fn(text) { count(text) == 1 })
  let assert Ok(Backlog(pending: 1, paused: 0, ..)) = runtime.backlog(store)
  installed.execute(pool, "DROP TRIGGER refuse ON held.folio_pending")
  installed.execute(pool, "DELETE FROM held.folio_pending")
  io.println(
    "postgres: an item whose failure could not be recorded was postponed, and the forty behind it were delivered",
  )
}

/// Until this many are pending.
fn left(store: Store(Postgres), pending: Int, tries: Int) -> Result(Nil, Nil) {
  case runtime.backlog(store), tries {
    Ok(Backlog(pending: found, ..)), _ if found == pending -> Ok(Nil)
    _, 0 -> Error(Nil)
    _, _ -> {
      process.sleep(20)
      left(store, pending, tries - 1)
    }
  }
}

/// Until this many are paused and nothing else is left.
fn settled(store: Store(Postgres), paused: Int, left: Int) -> Result(Nil, Nil) {
  case runtime.backlog(store), left {
    Ok(Backlog(pending:, paused: held, ..)), _
      if pending == paused && held == paused
    -> Ok(Nil)
    _, 0 -> Error(Nil)
    _, _ -> {
      process.sleep(20)
      settled(store, paused, left - 1)
    }
  }
}

fn received(from: process.Subject(String), seen: List(String)) -> List(String) {
  case process.receive(from, 0) {
    Ok(text) -> received(from, [text, ..seen])
    Error(Nil) -> seen
  }
}

fn delivered(store: Store(Postgres), count: Int) -> Nil {
  let tickets = timing.ready(store, count, 10)
  let assert True = list.length(tickets) == count
  list.each(tickets, fn(ticket) {
    let assert Ok(_) = runtime.deliver(store, ticket)
  })
}

fn arm(store: Store(Postgres), app: App, id: String, ms: Int) -> Nil {
  let assert Ok(#(_, Accepted(Nil))) =
    runtime.submit(store, id, app.tick, #(id_of(id), ms))
  Nil
}

/// The instance that an ID is for: what stands before its first space.
fn id_of(id: String) -> String {
  let assert Ok(#(name, _)) = string.split_once(id, " ")
  name
}

/// A deadline is in the quarantine when a later turn of its instance sets
/// another in its place. The new one is due like any other.
fn renewed(store: Store(Postgres), pool: Pool, app: App) -> Nil {
  arm(store, app, "renewed 1", 600_000)
  installed.execute(
    pool,
    "UPDATE held.folio_pending SET paused = true, failures = 3, available = due, reason = 'callback'",
  )
  let assert Ok(Backlog(pending: 1, paused: 1, ..)) = runtime.backlog(store)
  arm(store, app, "renewed 2", 1)
  let assert Ok(Backlog(pending: 1, paused: 0, ..)) = runtime.backlog(store)
  delivered(store, 1)
  io.println(
    "postgres: a deadline that a later turn renewed left the quarantine and was delivered",
  )
}

/// A worker holds a page for a while. What another one paused or postponed in
/// the meantime is not run from the older page.
fn overtaken(store: Store(Postgres), pool: Pool, app: App) -> Nil {
  arm(store, app, "overtaken 1", 1)
  let assert [ticket] = timing.ready(store, 1, 10)
  let set = fn(values) {
    installed.execute(pool, "UPDATE held.folio_pending SET " <> values)
  }
  set("paused = true")
  let assert Error(error.Obsolete) = runtime.deliver(store, ticket)
  set("paused = false, available = due + 600000")
  let assert Error(error.Obsolete) = runtime.deliver(store, ticket)
  // The control: it was this that held it back.
  set("available = 0")
  let assert Ok(_) = runtime.deliver(store, ticket)
  // The same for a message of an outlet: its receiver is not called.
  let calls = process.new_subject()
  let assert Ok(serving) =
    runtime.connect(
      store,
      app.said,
      one_at_a_time_by: fn(_) { "" },
      to: fn(_, text, _) {
        process.send(calls, text)
        Ok(Nil)
      },
    )
  let assert Ok(#(_, Accepted(Nil))) =
    runtime.submit(serving, "overtaken", app.say, "overtaken")
  let assert [ticket] = timing.ready(serving, 1, 10)
  set("paused = true")
  let assert Error(error.Obsolete) = runtime.deliver(serving, ticket)
  set("paused = false, available = due + 600000")
  let assert Error(error.Obsolete) = runtime.deliver(serving, ticket)
  let assert [] = received(calls, [])
  set("available = 0")
  let assert Ok(_) = runtime.deliver(serving, ticket)
  let assert ["overtaken"] = received(calls, [])
  io.println(
    "postgres: a deadline and an outlet's message that were paused or postponed after they were read did not go out from the older page",
  )
}
