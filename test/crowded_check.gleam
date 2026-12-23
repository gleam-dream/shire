//// A context's schema that holds functions and operators, run by
//// `postgres_check`: a trigger function of the application's own, and
//// look-alikes of everything Folio's statements could call. PostgreSQL finds
//// a call with exact argument types in `pg_catalog` first. One without them
//// may choose a look-alike, and every look-alike fails.

import folio/codec
import folio/context
import folio/error
import folio/port.{type Port, type Postgres}
import folio/runtime.{Accepted}
import folio/workflow
import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/otp/static_supervisor as supervisor
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import installed
import pog

const tables = [
  "CREATE TABLE crowded.notes (
    id text COLLATE \"C\" PRIMARY KEY, n bigint NOT NULL, writes integer)",
  "CREATE FUNCTION crowded.touch() RETURNS trigger LANGUAGE plpgsql AS
    $$ BEGIN NEW.writes := pg_catalog.pg_trigger_depth(); RETURN NEW; END $$",
  "CREATE TRIGGER touched BEFORE INSERT OR UPDATE ON crowded.notes
    FOR EACH ROW EXECUTE FUNCTION crowded.touch()",
]

/// The types an argument of Folio's calls could have or be cast to.
const types = [
  "smallint", "integer", "bigint", "numeric", "real", "double precision", "text",
  "varchar", "name", "bpchar", "\"char\"", "boolean", "oid", "regclass", "json",
  "jsonb", "timestamptz", "timestamp", "date", "interval", "anyelement",
  "text[]", "smallint[]", "oid[]",
]

const operators = [
  "=", "<>", "<", "<=", ">", ">=", "+", "-", "*", "/", "<<", "||", "->>",
]

const functions = [
  "floor", "date_part", "extract", "current_setting", "set_config",
  "statement_timestamp", "clock_timestamp", "now", "count", "min", "max",
  "string_agg", "unnest", "format_type", "pg_get_expr", "to_jsonb",
]

/// Make each name for every one and every two of the types.
fn look_alikes(pool: process.Name(pog.Message)) -> Nil {
  let fails =
    " RETURNS boolean LANGUAGE plpgsql AS 'BEGIN RAISE EXCEPTION ''a look-alike ran''; END'"
  let function = fn(name, arguments) {
    "CREATE FUNCTION crowded." <> name <> "(" <> arguments <> ")" <> fails
  }
  let all = fn(statements) {
    installed.execute(
      pool,
      "DO $do$ BEGIN " <> string.join(statements, ";\n") <> "; END $do$",
    )
  }
  // One that a call without arguments could reach.
  all(list.map(functions, function(_, "inet DEFAULT NULL")))
  use left <- list.each(types)
  all(list.map(functions, function(_, left)))
  use right <- list.each(types)
  let both = left <> "," <> right
  all([
    function("look", both),
    ..list.append(
      list.map(functions, function(_, both)),
      list.map(operators, fn(name) {
        "CREATE OPERATOR crowded."
        <> name
        <> " (LEFTARG="
        <> left
        <> ",RIGHTARG="
        <> right
        <> ",FUNCTION=crowded.look)"
      }),
    )
  ])
}

/// The state is a note's number.
fn notes() -> Port(Postgres, String, Int, Nil, Int) {
  port.postgres(
    load: fn(db, id) {
      use n <- result.map(
        port.optional(db, fn(db) {
          pog.query("SELECT n FROM crowded.notes WHERE id = $1")
          |> pog.parameter(pog.text(id))
          |> pog.returning(d.at([0], d.int))
          |> pog.execute(db)
        }),
      )
      #(option.unwrap(n, 0), Nil)
    },
    save: fn(db, s) {
      use db <- port.wrote(db, rows: 1)
      pog.query(
        "INSERT INTO crowded.notes (id, n) VALUES ($1, $2) ON CONFLICT (id) DO UPDATE SET n = excluded.n",
      )
      |> pog.parameter(pog.text(s.command))
      |> pog.parameter(pog.int(s.after))
      |> pog.execute(db)
    },
  )
  |> port.recorded(state: codec.integer, facts: codec.unit)
}

/// Misuses the connection of a query to leave the turn's transaction for one of
/// its own in the same schema, so that Folio must ask whether the turn is over.
fn leaver() -> Port(Postgres, String, Nil, Nil, Int) {
  port.postgres(load: fn(_, _) { Ok(#(Nil, Nil)) }, save: fn(db, _) {
    port.rows(db, fn(raw) {
      list.each(
        ["ROLLBACK", "BEGIN", "SET LOCAL search_path = crowded"],
        fn(sql) {
          let assert Ok(_) = pog.query(sql) |> pog.execute(raw)
        },
      )
      pog.query("SELECT 1") |> pog.execute(raw)
    })
    |> result.replace(Nil)
  })
}

/// How often PostgreSQL read a table of the schema from end to end, and how
/// many rows its indexes gave.
fn scans(pool: process.Name(pog.Message), table: String) -> #(Int, Int) {
  let count = fn(column) {
    installed.number(
      pool,
      "SELECT "
        <> column
        <> " FROM pg_stat_user_tables, pg_stat_force_next_flush()
          WHERE schemaname = 'crowded' AND relname = '"
        <> table
        <> "'",
    )
  }
  // The first statement makes the session report what it did.
  let _ = count("seq_scan")
  #(count("seq_scan"), count("idx_tup_fetch"))
}

/// Over 100,000 receipts and 20,000 pending items, a comparison reads the
/// latest receipts by the index on their age and pages through the work by its
/// ID. `one` has a single session, so its counters hold all of it.
fn large(
  one: process.Name(pog.Message),
  definition: context.Definition(Postgres),
) -> Nil {
  installed.execute(
    one,
    "INSERT INTO crowded.folio_journal
        (id, owner, machine, command, moment, result, detail, trace, recorded_at)
      SELECT 'input:m' || n, 'o', 'write', 'a', 0, 'ok', '1',
        '{\"v\":1,\"revision\":1}', now() - n * interval '1 second'
      FROM generate_series(1, 100000) AS n",
  )
  installed.execute(
    one,
    "INSERT INTO crowded.folio_pending (id, due, machine, command, depth)
      SELECT 'work:' || n, 9000000000000000, 'ring', 'a', 0
      FROM generate_series(1, 20000) AS n",
  )
  installed.execute(one, "ANALYZE crowded.folio_journal, crowded.folio_pending")
  let before = #(scans(one, "folio_journal"), scans(one, "folio_pending"))
  let assert Ok(runtime.Comparison([], 0)) =
    runtime.compare(definition, one, turns: 1000)
  let after = #(scans(one, "folio_journal"), scans(one, "folio_pending"))
  let assert True =
    after.0.0 == before.0.0
    && after.0.1 - before.0.1 == 1000
    && after.1.0 == before.1.0
    // The planner looks up a few more.
    && after.1.1 - before.1.1 < 21_000
    as string.inspect(#(before, after))
  io.println(
    "postgres: a comparison over 100,000 receipts and 20,000 pending items read each table by an index, and 1,000 receipts",
  )
}

@external(erlang, "folio_ffi", "clock")
fn clock() -> Int

/// Each step of a comparison has the limit of a call, and the whole has none:
/// it takes as long as the pending work does. Here 5,000 items have a key that
/// takes 2 ms each. Then a lock holds up a step, which gives up.
fn bounded(
  pool: process.Name(pog.Message),
  definition: context.Definition(Postgres),
) -> Nil {
  let timed = fn() {
    let started = clock()
    let found = runtime.compare(definition, pool, turns: 1000)
    #(found, clock() - started)
  }
  installed.execute(
    pool,
    "UPDATE crowded.folio_pending SET command = 'slow'
      WHERE id IN (SELECT 'work:' || n FROM generate_series(1, 5000) AS n)",
  )
  let assert #(Ok(runtime.Comparison([], _)), whole) = timed()
  let assert True = whole > 10_000 as int.to_string(whole)
  // The driver gives this up after 5 s, and the server goes on with it.
  process.spawn_unlinked(fn() {
    pog.query(
      "DO $$ BEGIN LOCK TABLE crowded.folio_pending; PERFORM pg_sleep(60); END $$",
    )
    |> pog.execute(pog.named_connection(pool))
  })
  process.sleep(200)
  let assert #(Error(error.Busy), blocked) = timed()
  let assert True = blocked > 9000 && blocked < 11_000 as int.to_string(blocked)
  installed.execute(
    pool,
    "SELECT pg_terminate_backend(pid) FROM pg_stat_activity
      WHERE query LIKE 'DO %folio_pending%' AND pid <> pg_backend_pid()",
  )
  io.println(
    "postgres: a comparison of slow items took "
    <> int.to_string(whole)
    <> " ms, and one behind a held lock gave up after "
    <> int.to_string(blocked)
    <> " ms",
  )
}

pub fn run(
  pool: process.Name(pog.Message),
  configured: fn(fn(pog.Config) -> pog.Config) -> process.Name(pog.Message),
) -> Nil {
  installed.new(pool, "crowded", 1, tables)
  look_alikes(pool)
  // The control: this call has no exact match, and finds a look-alike.
  let assert Error(pog.PostgresqlError(code: "P0001", ..)) =
    pog.transaction(pog.named_connection(pool), fn(db) {
      let run = fn(sql) { pog.query(sql) |> pog.execute(db) }
      let assert Ok(_) = run("SET LOCAL search_path = crowded")
      let assert Error(found) = run("SELECT date_part('epoch', now()) * 1000")
      Error(found)
    })
    |> result.map_error(fn(e) {
      let assert pog.TransactionRolledBack(found) = e
      found
    })

  let ctx = context.new("crowded") |> context.revision(1)
  let #(ctx, news) = workflow.outlet(ctx, "news", codec.text)
  let address = fn(ctx, name) {
    workflow.apart(
      ctx,
      name,
      identity: codec.text,
      command: codec.text,
      key: fn(id) {
        case id {
          "slow" -> process.sleep(2)
          _ -> Nil
        }
        id
      },
      answer: codec.integer,
      refusal: codec.unit,
    )
  }
  let #(ctx, write) = address(ctx, "write")
  let #(ctx, ring) = address(ctx, "ring")
  let #(ctx, leave) = address(ctx, "leave")
  let adds = fn(address, react) {
    workflow.define(
      address,
      notes(),
      decide: fn(n, _, _, _) { workflow.Accept(n + 1, n + 1) },
      evolve: fn(_, n) { n },
      react:,
    )
  }
  let #(ctx, later) = workflow.deadline(ctx, "later", of: write, to: ring)
  let #(ctx, soon) = workflow.deadline(ctx, "soon", of: write, to: ring)
  // The second write moves both deadlines. The last cancels one.
  let writing =
    adds(write, fn(s: port.Step(String, Int, Int), now) {
      case s.after {
        4 -> [workflow.disarm(later)]
        _ -> [
          workflow.arm(
            later,
            s.command,
            due: timestamp.add(now, duration.milliseconds(3_600_000)),
          ),
          workflow.arm(soon, s.command, due: now),
          workflow.publish(news, s.command),
        ]
      }
    })
  let assert Ok(definition) =
    ctx
    |> context.workflow(writing)
    |> context.workflow(adds(ring, fn(_, _) { [] }))
    |> context.workflow(
      workflow.define(
        leave,
        leaver(),
        decide: fn(_, _, _, _) { workflow.Accept(1, 1) },
        evolve: fn(s, _) { s },
        react: fn(_, _) { [] },
      ),
    )
    |> context.build
  let assert Ok(store) = runtime.open(definition, pool)
  // The formats are stored by now, and the second open compares them.
  let assert Ok(_) = runtime.open(definition, pool)
  let calls = process.new_subject()
  let assert Ok(s) =
    runtime.connect(
      store,
      news,
      one_at_a_time_by: fn(_) { "" },
      to: fn(_, _, _) {
        let reply = process.new_subject()
        process.send(calls, reply)
        let assert Ok(answer) = process.receive(reply, 5000)
        answer
      },
    )

  let assert Ok(#(_, Accepted(1))) = runtime.submit(s, "1", write, "a")
  let assert Ok(#(_, Accepted(1))) = runtime.submit(s, "1", write, "a")
  let assert Error(error.ReusedId) = runtime.submit(s, "1", write, "b")
  let assert Ok(#(_, Accepted(2))) = runtime.submit(s, "2", write, "a")
  let assert Ok(due) = runtime.ready(s, 10)
  let assert Ok(ticket) =
    list.find(due, fn(t) { runtime.workflow(t) == "ring" })
  let assert Ok(#(_, runtime.Recorded("ring", Accepted("3")))) =
    runtime.deliver(s, ticket)
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "2")
  let assert Ok(runtime.Reproduced) =
    runtime.replay_delivery(s, runtime.id(ticket))
  let assert Ok(Some(_)) = runtime.audit(s, "2")
  let assert Ok(None) = runtime.audit(s, "none")
  let assert Ok(runtime.Comparison([], 3)) =
    runtime.compare(definition, pool, turns: 1000)
  let assert Ok(#(_, Accepted(4))) = runtime.submit(s, "3", write, "a")
  let assert Ok([4]) =
    runtime.read(s, fn(db) {
      use db <- port.rows(db)
      pog.query("SELECT n FROM notes WHERE n >= 4")
      |> pog.returning(d.at([0], d.int))
      |> pog.execute(db)
    })
  let assert 1 = installed.number(pool, "SELECT writes FROM crowded.notes")
  let assert Error(error.Port("the port ended the turn's transaction")) =
    runtime.submit(s, "4", leave, "a")

  // The worker postpones an item, then counts it until it is quarantined.
  let assert Ok(worker) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(runtime.supervised(s, duration.milliseconds(5)))
    |> supervisor.start
  // The worker reports no failure to postpone, so look at the rows. The first
  // item can be due again, and called again, before the second was called.
  let later = Error(error.RetryLater("later"))
  let #(Nil, _) = {
    use <- answering(calls, later)
    case
      installed.number(
        pool,
        "SELECT count(*) FROM crowded.folio_pending WHERE available > due",
      )
    {
      2 -> Ok(Nil)
      _ -> Error(Nil)
    }
  }
  let #(quarantined, refused) = {
    use <- answering(calls, Error(error.Rejected("no")))
    let assert Ok(found) = runtime.quarantined(s, 10)
    case found {
      [_, _] -> Ok(found)
      _ -> Error(Nil)
    }
  }
  let assert 6 = refused as "three refusals for each item"
  let assert [first, second] = quarantined
  list.each([first, second], fn(item) {
    let assert runtime.Quarantined(workflow: "news", failures: 3, ..) = item
  })
  let assert Ok([_, runtime.Queued(runtime.Outlet("news"), paused: 2, ..)]) =
    runtime.queues(s)
  let assert Ok(Nil) = runtime.resume(s, first.id)
  let assert Ok(1) = runtime.resume_all(s, paused_for: second.reason)
  let #(Nil, accepted) = {
    use <- answering(calls, Ok(Nil))
    case runtime.backlog(s) {
      Ok(runtime.Backlog(0, 0, 0, None)) -> Ok(Nil)
      _ -> Error(Nil)
    }
  }
  let assert 2 = accepted as "one acceptance for each item"
  process.unlink(worker.pid)
  process.kill(worker.pid)
  process.sleep(2)
  let assert Ok(6) = runtime.prune_traces(s, duration.milliseconds(1), 100)
  io.println(
    "postgres: every call ran in a schema with a trigger function and look-alikes of the functions and operators Folio uses",
  )
  large(configured(pog.pool_size(_, 1)), definition)
  bounded(pool, definition)
}

/// Give every call of the receiver this answer until `probe` finds its state,
/// and count the answers. A call that comes later waits for the next answer.
fn answering(
  calls: process.Subject(process.Subject(answer)),
  answer: answer,
  probe: fn() -> Result(state, Nil),
) -> #(state, Int) {
  answer_until(calls, answer, probe, 0, 250)
}

fn answer_until(
  calls: process.Subject(process.Subject(answer)),
  answer: answer,
  probe: fn() -> Result(state, Nil),
  given: Int,
  left: Int,
) -> #(state, Int) {
  case probe() {
    Ok(found) -> #(found, given)
    Error(Nil) -> {
      let assert True = left > 0
        as {
          "still waiting after 5 s and "
          <> int.to_string(given)
          <> " answers "
          <> string.inspect(answer)
        }
      case process.receive(calls, 20) {
        Ok(reply) -> {
          process.send(reply, answer)
          answer_until(calls, answer, probe, given + 1, left - 1)
        }
        Error(Nil) -> answer_until(calls, answer, probe, given, left - 1)
      }
    }
  }
}
