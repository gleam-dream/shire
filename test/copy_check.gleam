//// The identity of a deployment, run by `postgres_check`: two deployments, a
//// database that was copied, and one that was restored, each sending to one
//// receiver.

import folio/codec
import folio/context
import folio/error
import folio/internal/protocol as p
import folio/port.{type Postgres}
import folio/runtime.{type Store, Accepted, Reproduced}
import folio/workflow.{type Address, type Outlet}
import gleam/erlang/process
import gleam/io
import gleam/list
import installed
import pog

type Pool =
  process.Name(pog.Message)

type App {
  App(
    definition: context.Definition(Postgres),
    say: Address(String, Nil, Nil),
    said: Outlet(String),
  )
}

/// A command is published as it is, and once more to a workflow beside it.
fn app() -> App {
  let ctx = context.new("copies") |> context.revision(1)
  let #(ctx, said) = workflow.outlet(ctx, "said", codec.text)
  let #(ctx, say) = by_text(ctx, "say")
  let #(ctx, note) = by_text(ctx, "note")
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      define(say, fn(s, _) {
        [workflow.publish(said, s.command), workflow.send(note, s.command)]
      }),
    )
    |> context.workflow(define(note, fn(_, _) { [] }))
    |> context.build
  App(definition, say, said)
}

pub fn run(pool: Pool) -> Nil {
  let north = database(pool, "copies_north")
  let south = database(pool, "copies_south")
  list.each([north, south], installed.new(_, "copies", 1, []))
  // The same submission in two deployments.
  let assert True = sent(north, "one") != sent(south, "one")
  // What stays in the context has the ID that it has in memory.
  let note =
    installed.number(
      north,
      "SELECT count(*) FROM copies.folio_journal WHERE machine = 'note' AND id = '"
        <> p.child_id("", "input:one", 1)
        <> "'",
    )
  let assert 1 = note
  // Work that waits from before deployments had an identity keeps its ID.
  let old = p.child_id("", "input:old", 0)
  submitted(north, "old")
  installed.execute(
    north,
    "UPDATE copies.folio_pending SET id = '"
      <> old
      <> "' WHERE machine = 'said'",
  )
  let assert ["folio:copies:" <> kept] = delivered(north)
  let assert True = kept == old
  io.println(
    "postgres: two deployments gave equal submissions work IDs of their own; work inside the context and an item that waited from before kept theirs",
  )
  restored(pool)
  copied(pool)
  earlier(pool)
}

/// The copy is detached with a definition from before the outlet was added. It
/// does not know that the item is for one, and holds it back all the same.
fn earlier(admin: Pool) -> Nil {
  let original = database(admin, "earlier_original")
  installed.new(original, "copies", 1, [])
  submitted(original, "waiting")
  let pool = copy(admin, "earlier_original", "earlier_copy")
  let ctx = context.new("copies") |> context.revision(1)
  let #(ctx, note) = by_text(ctx, "note")
  let assert Ok(before) =
    ctx |> context.workflow(define(note, fn(_, _) { [] })) |> context.build
  let assert Ok(Nil) = runtime.detach(installed.open(before, pool), "staging")
  let assert Ok([item]) = runtime.quarantined(open(pool), 10)
  let assert #("said", "copied") = #(item.workflow, item.reason)
  let assert Ok(Nil) = runtime.detach(open(pool), "staging")
  let assert [] = delivered(pool)
  let assert [_] = delivered(again("earlier_original"))
  io.println(
    "postgres: a copy detached with a definition that lacks the outlet held back what waited for it",
  )
}

fn by_text(ctx, name) {
  workflow.apart(
    ctx,
    name,
    identity: codec.text,
    command: codec.text,
    key: fn(k) { k },
    answer: codec.unit,
    refusal: codec.unit,
  )
}

fn define(address, react) {
  workflow.define(
    address,
    port.none() |> port.recorded(state: codec.unit, facts: codec.unit),
    decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
    evolve: fn(_, _) { Nil },
    react:,
  )
}

fn database(admin: Pool, name: String) -> Pool {
  installed.create(admin, name)
  installed.connect(name, pog.pool_size(_, 2))
}

/// A copy of the database, made as a clone is: with everything in it.
fn copy(admin: Pool, from: String, to: String) -> Pool {
  let allow = fn(allowed) {
    installed.execute(
      admin,
      "ALTER DATABASE " <> from <> " ALLOW_CONNECTIONS " <> allowed,
    )
  }
  allow("false")
  let _ =
    installed.number(
      admin,
      "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE datname = '"
        <> from
        <> "'",
    )
  installed.create(admin, to <> " TEMPLATE " <> from)
  allow("true")
  installed.connect(to, pog.pool_size(_, 2))
}

fn again(name: String) -> Pool {
  installed.connect(name, pog.pool_size(_, 2))
}

fn open(pool: Pool) -> Store(Postgres) {
  runtime.checked(installed.open(app().definition, pool))
}

fn submitted(pool: Pool, id: String) -> Nil {
  let app = app()
  let store = installed.open(app.definition, pool)
  let assert Ok(#(_, Accepted(Nil))) = runtime.submit(store, id, app.say, id)
  Nil
}

/// Deliver all that is due, and give the message IDs that the receiver saw.
fn delivered(pool: Pool) -> List(String) {
  let app = app()
  let seen = process.new_subject()
  let assert Ok(store) =
    runtime.connect(
      installed.open(app.definition, pool),
      app.said,
      one_at_a_time_by: fn(_) { "" },
      to: fn(id, _, _) {
        process.send(seen, id)
        Ok(Nil)
      },
    )
  let assert Ok(tickets) = runtime.ready(store, 100)
  list.each(tickets, fn(ticket) {
    let assert Ok(_) = runtime.deliver(store, ticket)
    let assert Ok(Reproduced) =
      runtime.replay_delivery(store, runtime.id(ticket))
  })
  received(seen, [])
}

fn received(seen, ids: List(String)) -> List(String) {
  case process.receive(seen, 0) {
    Ok(id) -> received(seen, [id, ..ids])
    Error(Nil) -> list.reverse(ids)
  }
}

fn sent(pool: Pool, id: String) -> List(String) {
  submitted(pool, id)
  let ids = delivered(pool)
  let assert [_] = ids
  let assert Ok(Reproduced) = runtime.replay(open(pool), id)
  ids
}

/// A backup takes the place of its original. What the original sent since is
/// decided again under the same IDs, which the receiver knows.
fn restored(admin: Pool) -> Nil {
  let backup = copy(admin, "copies_south", "copies_backup")
  let assert True = sent(again("copies_south"), "lost") == sent(backup, "lost")
  io.println(
    "postgres: a restored database went on with the message IDs of its original and was asked nothing",
  )
}

fn copied(admin: Pool) -> Nil {
  let south = again("copies_south")
  submitted(south, "waiting")
  // The danger: nothing tells a copy from its original.
  let careless = copy(admin, "copies_south", "copies_careless")
  let south = again("copies_south")
  let assert True = delivered(careless) == delivered(south)

  submitted(south, "still waiting")
  let pool = copy(admin, "copies_south", "copies_staging")
  let south = again("copies_south")
  let store = open(pool)
  let identity = fn() {
    installed.number(
      pool,
      "SELECT hashtextextended(id, 0) FROM copies.folio_deployment",
    )
  }
  let held = fn() {
    let assert Ok(held) = runtime.quarantined(store, 10)
    list.map(held, fn(item: runtime.Quarantined) {
      #(item.workflow, item.reason)
    })
  }
  let before = identity()
  // Stopped after the new identity: nothing of it stays.
  installed.execute(
    pool,
    "CREATE FUNCTION public.stop() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN RAISE EXCEPTION 'stop'; END $$",
  )
  installed.execute(
    pool,
    "CREATE TRIGGER stop BEFORE UPDATE ON copies.folio_pending FOR EACH ROW EXECUTE FUNCTION public.stop()",
  )
  let assert Error(error.Storage("P0001")) = runtime.detach(store, "staging")
  let assert True = identity() == before && held() == []
  installed.execute(pool, "DROP TRIGGER stop ON copies.folio_pending")

  let assert Ok(Nil) = runtime.detach(store, "staging")
  let new = identity()
  let assert True = new != before
  let assert [#("said", "copied")] = held()
  // The deadline inside the context is the copy's own to keep.
  let assert Ok([note]) = runtime.ready(store, 10)
  let assert "note" = runtime.workflow(note)
  // New work of the copy is its own, and the same name again leaves it alone.
  submitted(pool, "after")
  submitted(south, "after")
  let assert Ok(Nil) = runtime.detach(store, "staging")
  let assert True = identity() == new
  let assert [_] = held()
  let theirs = delivered(south)
  let assert [own] = delivered(pool)
  let assert False = list.contains(theirs, own)
  let assert [_, _] = theirs
  // A turn from before the copy is still reproduced.
  let assert Ok(Reproduced) = runtime.replay(store, "one")
  // A copy of the copy, with a name of its own.
  let third = copy(admin, "copies_staging", "copies_third")
  let assert Ok(Nil) = runtime.detach(open(third), "third")
  let assert True = sent(third, "last") != sent(again("copies_staging"), "last")

  let assert Error(error.Invalid(_)) = runtime.detach(open(third), "")
  let app = app()
  let serving = installed.open(app.definition, third)
  let assert Ok(serving) =
    runtime.connect(
      serving,
      app.said,
      one_at_a_time_by: fn(_) { "" },
      to: fn(_, _, _) { Ok(Nil) },
    )
  let assert Error(error.Invalid(_)) = runtime.detach(serving, "fourth")
  io.println(
    "postgres: a copied database sent what its original sent, until it was detached: then it held back what had waited, and sent new work under IDs of its own; a detach that was stopped left nothing, and the same name again changed nothing",
  )
}
