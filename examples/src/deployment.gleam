//// A migration owner and an application role have different privileges.

import check
import folio/error
import folio/runtime
import gleam/erlang/process
import gleam/io
import gleam/option
import gleam/otp/actor
import mapped_reminders as reminders
import pog
import timing

fn sql(pool: pog.Connection, statement: String) {
  let assert Ok(_) = pog.execute(pog.query(statement), pool)
  Nil
}

pub fn main() {
  let admin = check.connect()
  let pool = pog.named_connection(admin)
  let #(definition, start, read) = reminders.app("pilot")
  let assert Error(error.SchemaChanged) = runtime.open(definition, admin)
  let assert Ok(Nil) = runtime.migrate(definition, admin)
  let assert Ok(Nil) = runtime.migrate(definition, admin)
  sql(pool, "CREATE ROLE pilot_app LOGIN")
  sql(pool, "GRANT USAGE ON SCHEMA pilot TO pilot_app")
  sql(pool, "GRANT SELECT ON ALL TABLES IN SCHEMA pilot TO pilot_app")
  sql(
    pool,
    "GRANT INSERT, UPDATE, DELETE ON pilot.counts,pilot.started,pilot.folio_instances,pilot.folio_pending TO pilot_app",
  )
  sql(pool, "GRANT INSERT ON pilot.folio_journal TO pilot_app")
  sql(pool, "GRANT INSERT, UPDATE ON pilot.folio_formats TO pilot_app")
  let name = process.new_name("pilot_app")
  let assert Ok(actor.Started(_, _)) =
    pog.default_config(name)
    |> pog.host(check.socket())
    |> pog.user("pilot_app")
    |> pog.database(check.own_database())
    |> pog.pool_size(6)
    |> pog.start
  let assert Ok(s) = runtime.open(definition, name)
  let assert Ok(_) = runtime.submit(s, "id", start, "one")
  // The reminder is armed ten milliseconds after the turn.
  let assert [w] = timing.ready(s, 1, 10)
  let assert Ok(_) = runtime.deliver(s, w)
  let assert Ok(option.Some(1)) = runtime.inspect(s, read("one"))
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "id")
  // This process keeps a live store and a prefetched ticket across a migration.
  let assert Ok(_) = runtime.submit(s, "pending", start, "two")
  let assert [ticket] = timing.ready(s, 1, 10)
  let #(next, begin, read_next, reset) = reminders.expanded("pilot")
  // Two more workflows over the same tables need no release and no migration.
  let assert Ok(_) = runtime.open(next, name)
  let assert Ok(Nil) = runtime.migrate(next, admin)
  // The older definition declares a subset of the installation: it still
  // opens, and migrating it again changes nothing (a code rollback).
  let assert Ok(older) = runtime.open(definition, name)
  let assert Ok(Nil) = runtime.migrate(definition, admin)
  let assert Ok(fresh) = runtime.open(next, name)
  // Reset queues work for recount, which only the new definition declares.
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(fresh, "reset", reset, "one")
  // Older handles keep serving their own contracts and never fetch it.
  let assert Ok(_) = runtime.deliver(s, ticket)
  let assert Ok(option.Some(1)) = runtime.inspect(s, read("two"))
  let assert Ok([]) = runtime.ready(s, 10)
  let assert Ok([]) = runtime.ready(older, 10)
  let assert Ok([recount]) = runtime.ready(fresh, 10)
  // Older handles keep accepting their own commands; the reminder this
  // arms waits beside the recount they cannot deliver.
  let assert Ok(#(_, runtime.Accepted(_))) =
    runtime.submit(s, "after", start, "three")
  let assert Ok(runtime.Backlog(pending: 2, due: _, paused: 0, oldest_due: _)) =
    runtime.backlog(older)
  let assert Ok(_) = runtime.deliver(fresh, recount)
  let assert Ok(option.Some(1)) = runtime.inspect(fresh, read_next("two"))
  io.println(
    "Older handles kept their own contracts and left new workflows' work after an additive migration",
  )
  // A newer engine fences every handle built for this one, mid-flight.
  sql(pool, "ALTER VIEW pilot.folio_engine_4 RENAME TO folio_engine_5")
  let assert Error(error.SchemaChanged) =
    runtime.submit(s, "fenced", start, "four")
  let assert Error(error.SchemaChanged) = runtime.ready(fresh, 10)
  let assert Error(error.SchemaChanged) = runtime.open(next, name)
  let assert Error(error.SchemaChanged) = runtime.migrate(next, admin)
  sql(pool, "ALTER VIEW pilot.folio_engine_5 RENAME TO folio_engine_4")
  // The fenced submission left its message ID unused.
  let assert Ok(#(_, runtime.Accepted(_))) =
    runtime.submit(fresh, "fenced", begin, "five")
  io.println("A newer engine fenced open handles without consuming message IDs")
  sql(pool, "ALTER TABLE pilot.counts RENAME COLUMN value TO drift")
  let assert Error(error.SchemaChanged) = runtime.open(next, name)
  io.println(
    "Restricted role opened without DDL, delivered, and refused catalog drift",
  )
}
