//// Every transaction of Folio has PostgreSQL end it when it is idle for longer
//// than its attempt may take, or a host that vanishes in one would leave its
//// locks behind. This reads the limit inside each kind of transaction, and
//// finds none left in the session. Run by `postgres_check`; what the limit does
//// is in the example `adversity_vanished`.

import folio/internal/moment
import folio/port
import folio/runtime.{Owed}
import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import gleam/time/duration
import installed
import owing
import owing_check.{until}
import pog
import read_check

type Pool =
  process.Name(pog.Message)

/// An attempt has at most 5 s, whatever the limit of its call.
const attempt = 5000

const limit =
  "(SELECT setting::bigint FROM pg_catalog.pg_settings
    WHERE name = 'idle_in_transaction_session_timeout')"

pub fn run(admin: Pool) -> Nil {
  installed.execute(admin, "CREATE DATABASE idle")
  // What this check writes itself is told apart by a setting
  // of its connection.
  let look =
    installed.connect("idle", fn(config) {
      pog.pool_size(config, 1)
      |> pog.connection_parameter("idle.look", "on")
    })
  installed.new(look, "office", 1, [owing.case_table])
  installed.execute(look, "CREATE TABLE public.written (what text, ms bigint)")
  installed.execute(
    look,
    "CREATE FUNCTION public.note() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN
      IF current_setting('idle.look', true) IS NULL THEN
        INSERT INTO public.written
        VALUES (TG_TABLE_NAME || ' ' || TG_OP, " <> limit <> ");
      END IF;
      RETURN NULL; END $$",
  )
  installed.execute(
    look,
    "DO $$ DECLARE t text; BEGIN
      FOR t IN SELECT tablename FROM pg_tables WHERE schemaname = 'office' LOOP
        EXECUTE format('CREATE TRIGGER note AFTER INSERT OR UPDATE OR DELETE
          ON office.%I EXECUTE FUNCTION public.note()', t);
      END LOOP; END $$",
  )
  // One connection: what a transaction leaves in its session, the look at the
  // end finds.
  let pool = installed.connect("idle", pog.pool_size(_, 1))
  let untouched = read_check.settings(pool)
  written(pool, look)
  let assert True = read_check.settings(pool) == untouched
  // The control: a setting that outlives its transaction is found.
  installed.execute(
    pool,
    "SELECT set_config('idle_in_transaction_session_timeout', '5600', false)",
  )
  let assert False = read_check.settings(pool) == untouched
  io.println(
    "postgres: every kind of transaction has a limit for an idle session, none before its attempt is over, and leaves none in the session",
  )
}

/// Turns, a delivery, a failure, a repair and each kind of erasure, by what they
/// write.
fn written(pool: Pool, look: Pool) -> Nil {
  let app = owing.office(owing.case_postgres(), owing.rule)
  let s = installed.open(app.definition, pool)
  let assert Ok(now) = runtime.now(s)
  let assert Ok(#(_, Owed)) =
    runtime.submit(s, "ask", app.cases, owing.Open("ada", moment.unix(now)))
  let assert Ok([ticket]) = runtime.ready(s, 10)
  let assert Ok(_) = runtime.deliver(s, ticket)
  installed.execute(
    look,
    "INSERT INTO office.folio_pending (id, due, machine, command)
      VALUES ('work:none', 0, 'cases', 'no command')",
  )
  let assert Ok(run) = runtime.start(s, duration.milliseconds(10))
  until("the pause", 500, fn() {
    installed.number(
      look,
      "SELECT count(*) FROM office.folio_pending WHERE paused",
    )
    == 1
  })
  let assert Ok(Nil) = runtime.stop(run.data)
  let assert Ok(Nil) = runtime.resume(s, "work:none")
  let assert Ok(_) = runtime.prune_traces(s, duration.milliseconds(1), 10)
  let assert Ok(_) = runtime.erase(s, owing.about("ada"))
  let assert Ok(_) = runtime.forget(s, duration.milliseconds(1), 10)
  let assert Ok(Nil) = runtime.detach(s, copy: "copy")

  let found =
    owing_check.rows(
      look,
      "SELECT what, min(ms) || ' ' || max(ms) FROM public.written
        GROUP BY what ORDER BY what",
    )
  list.each(found, fn(row) {
    let #(what, limits) = row
    let assert [Ok(least), Ok(most)] =
      list.map(string.split(limits, " "), int.parse)
    kept(what, least, attempt)
    kept(what, most, attempt)
  })
  let kinds = list.map(found, fn(row) { row.0 })
  list.each(
    [
      "folio_deployment UPDATE", "folio_erased INSERT", "folio_formats INSERT",
      "folio_instances INSERT", "folio_journal DELETE", "folio_journal INSERT",
      "folio_obligations INSERT", "folio_obligations UPDATE",
      "folio_pending DELETE", "folio_pending INSERT", "folio_pending UPDATE",
    ],
    fn(kind) {
      let assert True = list.contains(kinds, kind)
        as { kind <> " is not in " <> string.inspect(kinds) }
    },
  )

  // A read holds the names that a release changes. Its limit is that of the
  // call, if that is shorter.
  let read = fn(s) {
    let assert Ok(ms) =
      runtime.read(
        s,
        port.one(_, fn(db) {
          pog.query("SELECT " <> limit)
          |> pog.returning(d.at([0], d.int))
          |> pog.execute(db)
        }),
      )
    ms
  }
  kept("a read", read(s), attempt)
  kept(
    "a short read",
    read(runtime.within(s, duration.milliseconds(1000))),
    1000,
  )
}

/// No shorter than the attempt, of which a little had passed, and not much
/// longer.
fn kept(what: String, ms: Int, attempt: Int) -> Nil {
  let assert True = ms >= attempt && ms <= attempt * 11 / 10 + 100
    as { what <> ": " <> int.to_string(ms) }
  Nil
}
