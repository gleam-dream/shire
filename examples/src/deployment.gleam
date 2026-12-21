//// A migration owner and an application role have different privileges.

import check
import folio
import folio/error
import folio/runtime
import gleam/erlang/process
import gleam/io
import gleam/option
import gleam/otp/actor
import pog
import reminders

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
  let name = process.new_name("pilot_app")
  let assert Ok(actor.Started(_, _)) =
    pog.default_config(name)
    |> pog.host(check.socket())
    |> pog.user("pilot_app")
    |> pog.database("postgres")
    |> pog.pool_size(6)
    |> pog.start
  let assert Ok(s) = runtime.open(definition, name)
  let assert Ok(_) = runtime.submit(s, "id", 0, start, "one")
  let assert Ok([w]) = runtime.ready(s, 10, 10)
  let assert Ok(_) = runtime.deliver(s, w, 10)
  let assert Ok(option.Some(1)) = runtime.inspect(s, read("one"))
  let assert Ok(folio.Reproduced) = folio.replay(s, "id")
  sql(pool, "ALTER TABLE pilot.counts RENAME COLUMN value TO drift")
  let assert Error(error.SchemaChanged) = runtime.open(definition, name)
  io.println(
    "Restricted role opened without DDL, delivered, and refused catalog drift",
  )
}
