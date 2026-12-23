//// Written ports on PostgreSQL, run by `postgres_check`: the scenarios
//// `port_test` runs in memory, every way a port can fail, and ports that try
//// to end the turn's transaction, in a submission and in a delivery. Every
//// turn runs on a pool of one connection, so a fault that spoiled the
//// connection would fail the next turn.

import folio/codec
import folio/error.{type Fault}
import folio/port.{type Db, type Postgres, type Reading, type Writing}
import folio/runtime.{Accepted, Refused}
import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import installed
import pog
import pog_lookalike
import ported.{type AddPort, type Ported, Rules, plain}
import read_check
import timing

@external(erlang, "replay_test_ffi", "writer")
fn rules() -> ported.Rules

@external(erlang, "replay_test_ffi", "use_writer")
fn use_rules(rules: ported.Rules) -> Nil

@external(erlang, "folio_test_ffi", "count")
fn count(key: String) -> Int

/// The driver reports each connection that ends to the log.
@external(erlang, "folio_test_ffi", "quietly")
fn quietly(work: fn() -> a) -> a

@external(erlang, "folio_test_ffi", "micros")
fn micros() -> Int

/// The pool the turns run on, and one to look with.
type Pools {
  Pools(turn: process.Name(pog.Message), look: pog.Connection)
}

/// `scripts/planted` runs the scenarios that hold a guard by name.
pub fn main() -> Nil {
  let connect = fn(configure) { installed.connect("postgres", configure) }
  let look = connect(pog.pool_size(_, 1))
  use_rules(plain)
  installed.new(look, "ported", 3, ported.tables)
  let on = Pools(connect(pog.pool_size(_, 1)), pog.named_connection(look))
  case scenario() {
    "hidden" -> hidden(on, connect)
    "lookalikes" -> lookalikes(on)
    "named_alike" -> named_alike(on)
    "cut_off" -> cut_off(Pools(..on, turn: connect(pog.pool_size(_, 4))))
    "retried" -> retried(on, connect(pog.pool_size(_, 4)))
    other -> panic as other
  }
}

@external(erlang, "folio_test_ffi", "scenario")
fn scenario() -> String

pub fn run(
  look: process.Name(pog.Message),
  connect: fn(fn(pog.Config) -> pog.Config) -> process.Name(pog.Message),
) -> Nil {
  use_rules(plain)
  installed.new(look, "ported", 3, ported.tables)
  let on = Pools(connect(pog.pool_size(_, 1)), pog.named_connection(look))
  shared(on)
  io.println(
    "postgres: two workflows shared one definition, and a recorded port's turns reproduced and diverged as in memory",
  )
  evidence(on)
  io.println(
    "postgres: turns recorded at another revision, in other formats or not at all replayed as insufficient evidence",
  )
  failures(on)
  io.println(
    "postgres: every failure of a port ended its turn with its own fault and left nothing",
  )
  hidden(on, connect)
  io.println(
    "postgres: a checked store found every write of a load, before and after the save, behind a read that may lock, in a function, a partition, a cascade and a table that its role cannot read, and kept none",
  )
  lookalikes(on)
  io.println(
    "postgres: a let assert on an error of the application that looks like the driver's reached the caller as it was, once, and counted in the worker",
  )
  named_alike(on)
  io.println(
    "postgres: an exception of an application's module whose name begins as the driver's reached the caller as it was, once, and counted in the worker",
  )
  let spare = connect(pog.pool_size(_, 4))
  cut_off(Pools(..on, turn: spare))
  retried(on, spare)
  io.println(
    "postgres: contention and a lost connection inside a port were retried, also behind a let assert",
  )
  crossed(on, connect)
  io.println(
    "postgres: two turns that wrote two rows in opposite orders waited in a circle, which the lock timeout ended before the server looked for a deadlock, or 40P01 where it looks sooner; both committed; by port.each there was no circle",
  )
  slow(on)
  io.println("postgres: a turn past the driver's 5 s ended with 57014, once")
  commands(on)
  io.println(
    "postgres: 14 statements that are not queries, such as COMMIT and SET, ended the turn and the read that sent them, left no row, and left the session as it was",
  )
  each(on)
  io.println(
    "postgres: each wrote in the order of its keys, refused one key twice, and stopped at the first failure",
  )
  let escaped = error.Port("the port ended the turn's transaction")
  ended(on, escaped, True)
  // Where the session itself finds Folio's tables, only the guard on the
  // receipt tells that the turn's transaction is over.
  let found =
    connect(fn(config) {
      config
      |> pog.pool_size(1)
      |> pog.connection_parameter("search_path", "ported")
    })
  ended(Pools(..on, turn: found), escaped, True)
  io.println(
    "postgres: a query that committed or rolled back early on the raw connection left no receipt, claim or pending row, and its ticket stayed pending; what it wrote afterwards stayed",
  )
  let reading =
    Pools(..on, turn: {
      use config <- connect
      config
      |> pog.pool_size(1)
      |> pog.connection_parameter("default_transaction_read_only", "on")
    })
  let assert Error(pog.PostgresqlError("25006", ..)) =
    ported.put("beside", 1)(pog.named_connection(reading.turn))
  // The first `open` of a revision records its formats.
  execute(on.look, "TRUNCATE ported.folio_formats")
  ended(reading, error.Storage("25006"), False)
  shared(reading)
  counted(reading)
  let #(_, s) = open(reading, ported.postgres())
  let assert Ok(2) = runtime.prune_traces(s, duration.milliseconds(1), 100)
  io.println(
    "postgres: on a pool that is read-only by default the same query left nothing, and open, turns, reads, the worker, a resume and pruning ran as on any other",
  )
  counted(on)
  io.println(
    "postgres: the worker counted a port's faults, paused the item at the third and delivered it after a repair",
  )
}

fn execute(db: pog.Connection, sql: String) -> Nil {
  let assert Ok(_) = pog.query(sql) |> pog.execute(db)
  Nil
}

fn open(
  on: Pools,
  port: AddPort(Postgres),
) -> #(Ported(Postgres), runtime.Store(Postgres)) {
  at(on, 3, port)
}

fn at(
  on: Pools,
  revision: Int,
  port: AddPort(Postgres),
) -> #(Ported(Postgres), runtime.Store(Postgres)) {
  under(on, revision, port, rules)
}

fn under(
  on: Pools,
  revision: Int,
  port: AddPort(Postgres),
  rules: fn() -> ported.Rules,
) -> #(Ported(Postgres), runtime.Store(Postgres)) {
  let app = ported.new(revision, port, ported.postgres_notes(), rules)
  let assert Ok(store) = runtime.open(app.definition, on.turn)
  #(app, store)
}

fn release(on: Pools, from: Int, to: Int) -> Nil {
  execute(
    on.look,
    "ALTER VIEW ported.folio_revision_"
      <> int.to_string(from)
      <> " RENAME TO folio_revision_"
      <> int.to_string(to),
  )
}

fn clear(on: Pools) -> Nil {
  execute(
    on.look,
    "TRUNCATE ported.tallies, ported.marks, ported.freezes, ported.notes, ported.folio_instances, ported.folio_pending, ported.folio_journal",
  )
}

/// What the turns so far left: the tallies, then the numbers of receipts,
/// claims and pending items.
fn left(on: Pools) -> #(List(#(String, Int)), #(Int, Int, Int)) {
  let row = {
    use a <- d.field(0, d.string)
    use b <- d.field(1, d.int)
    d.success(#(a, b))
  }
  let numbers = {
    use a <- d.field(0, d.int)
    use b <- d.field(1, d.int)
    use c <- d.field(2, d.int)
    d.success(#(a, b, c))
  }
  let assert Ok(tallies) =
    pog.query("SELECT id,n FROM ported.tallies ORDER BY id")
    |> pog.returning(row)
    |> pog.execute(on.look)
  let assert Ok(pog.Returned(_, [found])) =
    pog.query(
      "SELECT (SELECT count(*) FROM ported.folio_journal),(SELECT count(*) FROM ported.folio_instances),(SELECT count(*) FROM ported.folio_pending)",
    )
    |> pog.returning(numbers)
    |> pog.execute(on.look)
  #(tallies.rows, found)
}

// --- the shared scenarios --------------------------------------------------

fn shared(on: Pools) -> Nil {
  clear(on)
  let #(app, s) = open(on, ported.postgres())
  let _ =
    ported.scenario(s, app, fn(s, limit) { timing.ready(s, limit, limit) })
  let assert #([#("a", 16), #("b", 1)], #(6, 3, 0)) = left(on)
  let assert Ok(pog.Returned(_, [1])) =
    number("SELECT n FROM ported.notes WHERE id = 'b'")(on.look)
  execute(on.look, "INSERT INTO ported.freezes VALUES ('now')")
  let assert Ok(#(_, Refused("frozen"))) =
    runtime.submit(s, "frozen", app.add, #("a", 5))
  clear(on)
  let #(app, s) = open(on, ported.recorded(ported.postgres()))
  let _ = ported.replays(s, app, use_rules)
  Nil
}

fn evidence(on: Pools) -> Nil {
  clear(on)
  let #(app, s) = at(on, 3, ported.recorded(ported.postgres()))
  let assert Ok(#(_, Accepted(5))) =
    runtime.submit(s, "five", app.add, #("a", 5))
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "five")
  // The same rules at another revision, and other rules there: neither is
  // compared.
  release(on, 3, 4)
  let #(_, next) = at(on, 4, ported.recorded(ported.postgres()))
  let assert Ok(runtime.InsufficientEvidence) = runtime.replay(next, "five")
  use_rules(Rules(..plain, bonus: 1))
  let assert Ok(runtime.InsufficientEvidence) = runtime.replay(next, "five")
  release(on, 4, 3)
  let assert Ok(runtime.Diverged) = runtime.replay(s, "five")
  use_rules(plain)
  // Another format of the facts.
  let word = codec.enum([#("open", False), #("frozen", True)])
  let #(_, reworded) =
    open(
      on,
      ported.postgres() |> port.recorded(state: codec.integer, facts: word),
    )
  let assert Ok(runtime.InsufficientEvidence) = runtime.replay(reworded, "five")
  // The port stopped recording; the receipt keeps what it had.
  let #(app, plainly) = open(on, ported.postgres())
  let assert Ok(runtime.InsufficientEvidence) = runtime.replay(plainly, "five")
  let assert Ok(#(_, Accepted(6))) =
    runtime.submit(plainly, "one", app.add, #("a", 1))
  let assert Ok(runtime.InsufficientEvidence) = runtime.replay(s, "one")
  Nil
}

// --- a failure ends the turn -----------------------------------------------

/// Submit through `port` and require this answer. A fault leaves nothing,
/// and the same connection then accepts the same message ID through a good
/// port.
fn faults(
  on: Pools,
  label: String,
  port: AddPort(Postgres),
  fault: Fault,
) -> Nil {
  clear(on)
  let #(app, s) = open(on, port)
  // Contention is retried until the limit. Another fault takes its own time.
  let s = case fault {
    error.Busy -> runtime.within(s, duration.milliseconds(1000))
    _ -> s
  }
  let answer = result.map(submitted(s, app), fn(pair) { pair.1 })
  let assert True = answer == Error(fault)
    as { label <> ": " <> string.inspect(answer) }
  unused(on, label)
}

fn submitted(s: runtime.Store(Postgres), app: Ported(Postgres)) {
  runtime.submit(s, "x", app.add, #("a", 5))
}

fn unused(on: Pools, label: String) -> Nil {
  let found = left(on)
  let assert True = found == #([], #(0, 0, 0))
    as { label <> " left " <> string.inspect(found) }
  let #(app, s) = open(on, ported.postgres())
  let assert Ok(#(_, Accepted(5))) = submitted(s, app) as label
  Nil
}

fn loading(
  load: fn(Db(Reading)) -> Result(Int, port.Failure),
) -> AddPort(Postgres) {
  port.postgres(
    load: fn(db, _) { result.map(load(db), fn(n) { #(n, False) }) },
    save: ported.save,
  )
}

fn saving(
  save: fn(Db(Writing)) -> Result(Nil, port.Failure),
) -> AddPort(Postgres) {
  port.postgres(load: ported.load, save: fn(db, _) { save(db) })
}

fn query(sql: String) -> port.Query(Nil) {
  fn(db) { pog.query(sql) |> pog.execute(db) }
}

/// A statement that fails with this SQLSTATE.
fn raising(code: String) -> port.Query(Nil) {
  query(
    "DO $$ BEGIN RAISE EXCEPTION 'raised' USING ERRCODE='"
    <> code
    <> "'; END $$",
  )
}

fn number(sql: String) -> port.Query(Int) {
  fn(db) {
    pog.query(sql) |> pog.returning(d.at([0], d.int)) |> pog.execute(db)
  }
}

/// A query whose one parameter has this value.
fn given(sql: String, value: pog.Value) -> port.Query(Nil) {
  fn(db) { pog.query(sql) |> pog.parameter(value) |> pog.execute(db) }
}

const huge = 18_446_744_073_709_551_621

fn failures(on: Pools) -> Nil {
  let refused = error.Port
  // Constraints, checked at once and at COMMIT.
  faults(
    on,
    "a constraint",
    saving(fn(db) { port.wrote(db, ported.put("a", -1), rows: 1) }),
    error.Constraint("tally_kept"),
  )
  faults(
    on,
    "a deferred constraint",
    saving(fn(db) {
      port.wrote(
        db,
        query("INSERT INTO ported.marks VALUES ('ghost')"),
        rows: 1,
      )
    }),
    error.Constraint("mark_tally"),
  )
  let mark = fn(db) {
    port.wrote(db, query("INSERT INTO ported.freezes VALUES ('a')"), rows: 1)
  }
  faults(
    on,
    "a duplicate key",
    saving(fn(db) {
      use _ <- result.try(mark(db))
      mark(db)
    }),
    error.Constraint("freezes_pkey"),
  )
  // Unlike a parameter, what a statement computes is the server's to refuse.
  faults(
    on,
    "a sum past its type",
    saving(fn(db) {
      use _ <- result.try(port.wrote(
        db,
        ported.put("a", 9_223_372_036_854_775_807),
        rows: 1,
      ))
      port.wrote(db, query("UPDATE ported.tallies SET n = n + 1"), rows: 1)
    }),
    error.Storage("22003"),
  )
  faults(
    on,
    "another SQLSTATE",
    loading(fn(db) { port.one(db, number("SELECT 1/0")) }),
    error.Storage("22012"),
  )
  // The number of rows.
  faults(
    on,
    "no row for one",
    loading(fn(db) { port.one(db, number("SELECT 1 WHERE false")) }),
    refused("read 0 rows, expected 1"),
  )
  faults(
    on,
    "two rows for one",
    loading(fn(db) { port.one(db, number("VALUES (1),(2)")) }),
    refused("read 2 rows, expected 1"),
  )
  faults(
    on,
    "two rows for optional",
    loading(fn(db) {
      port.optional(db, number("VALUES (1),(2)"))
      |> result.map(option.unwrap(_, 0))
    }),
    refused("read 2 rows, expected at most 1"),
  )
  faults(
    on,
    "a write that missed",
    saving(fn(db) {
      port.wrote(
        db,
        query("UPDATE ported.tallies SET n = 1 WHERE id = 'ghost'"),
        rows: 1,
      )
    }),
    refused("wrote 0 rows, expected 1"),
  )
  faults(
    on,
    "an unexpected row",
    loading(fn(_) { Error(port.unexpected("a status nobody knows")) }),
    error.Corrupt("port: a status nobody knows"),
  )
  // Integers. The driver would by itself store the first as 5.
  faults(
    on,
    "a tally past bigint",
    loading(fn(_) { Ok(huge) }),
    refused("a parameter does not fit int8"),
  )
  faults(
    on,
    "a number past integer",
    saving(fn(db) {
      port.wrote(
        db,
        given("SELECT 1 WHERE $1 = 1::int4", pog.int(2_147_483_648)),
        rows: 1,
      )
    }),
    refused("a parameter does not fit int4"),
  )
  faults(
    on,
    "a number past bigint in an array",
    loading(fn(db) {
      port.rows(
        db,
        given(
          "SELECT 1 WHERE 1 = ANY ($1::int8[])",
          pog.array(pog.int, [1, huge]),
        ),
      )
      |> result.replace(0)
    }),
    refused("a parameter does not fit _int8"),
  )
  // Values.
  let unreadable = refused("a value the driver cannot read or write")
  faults(
    on,
    "a void result",
    loading(fn(db) {
      port.rows(db, query("SELECT pg_catalog.pg_advisory_xact_lock(1)"))
      |> result.replace(0)
    }),
    unreadable,
  )
  faults(
    on,
    "text for a bigint parameter",
    loading(fn(db) {
      port.rows(db, given("SELECT 1 WHERE $1 = 1::bigint", pog.text("one")))
      |> result.replace(0)
    }),
    refused("a parameter does not fit int8"),
  )
  faults(
    on,
    "an integer for a text parameter",
    loading(fn(db) {
      port.rows(db, given("SELECT 1 WHERE $1 = 'one'::text", pog.int(1)))
      |> result.replace(0)
    }),
    unreadable,
  )
  faults(
    on,
    "a missing parameter",
    loading(fn(db) { port.one(db, number("SELECT $1::bigint")) }),
    refused("query parameters"),
  )
  faults(
    on,
    "a row that does not decode",
    loading(fn(db) { port.one(db, number("SELECT 'one'")) }),
    error.Corrupt("sql row"),
  )
  // Failures the port drops.
  faults(
    on,
    "a dropped helper failure",
    saving(fn(db) {
      let _ = port.wrote(db, ported.put("a", 1), rows: 2)
      Ok(Nil)
    }),
    refused("wrote 1 rows, expected 2"),
  )
  faults(
    on,
    "a dropped constraint",
    saving(fn(db) {
      let _ = port.wrote(db, ported.put("a", -1), rows: 1)
      Ok(Nil)
    }),
    error.Constraint("tally_kept"),
  )
  // The first failure stands, and nothing more is sent.
  faults(
    on,
    "a dropped failure before another",
    saving(fn(db) {
      let _ = port.wrote(db, ported.put("a", huge), rows: 1)
      port.wrote(db, ported.put("a", 1), rows: 2)
    }),
    refused("a parameter does not fit int8"),
  )
  faults(
    on,
    "a write after a dropped failure",
    saving(fn(db) {
      let _ = port.wrote(db, ported.put("a", 1), rows: 2)
      port.wrote(db, fn(_) { panic as "sent after a failure" }, rows: 1)
    }),
    refused("wrote 1 rows, expected 2"),
  )
  faults(
    on,
    "another failure after a dropped one",
    saving(fn(db) {
      let _ = port.wrote(db, ported.put("a", -1), rows: 1)
      Error(port.unexpected("the second"))
    }),
    error.Constraint("tally_kept"),
  )
  faults(
    on,
    "one key twice after a dropped failure",
    saving(fn(db) {
      let _ = port.wrote(db, ported.put("a", -1), rows: 1)
      port.each(db, [1, 1], key: fn(_) { "a" }, query: fn(raw, n) {
        ported.put("a", n)(raw)
      })
    }),
    error.Constraint("tally_kept"),
  )
  faults(
    on,
    "a write in load",
    loading(fn(db) { port.rows(db, ported.put("a", 1)) |> result.replace(0) }),
    refused("a read wrote rows"),
  )
  // Inside one query function an error can still be lost, and then PostgreSQL
  // refuses the rest of the transaction.
  faults(
    on,
    "a dropped raw error",
    saving(fn(db) {
      let hiding = fn(raw) {
        let _ = ported.put("a", -1)(raw)
        query("SELECT 1")(raw)
      }
      port.rows(db, hiding) |> result.replace(Nil)
    }),
    error.Storage("25P02"),
  )
  // Another connection of the pool of one is never free.
  faults(
    on,
    "another connection",
    loading(fn(db) {
      port.one(db, fn(_) { number("SELECT 1")(pog.named_connection(on.turn)) })
    }),
    error.Busy,
  )
  // Any other raise goes on to the caller, after a rollback.
  list.each(
    [
      #("a raise in load", loading(fn(_) { panic as "a raise in load" })),
      #(
        "a raise in save",
        saving(fn(db) {
          let _ = port.wrote(db, ported.put("a", 1), rows: 1)
          panic as "a raise in save"
        }),
      ),
      #(
        "a raise in a query function",
        saving(fn(db) {
          let raises = fn(raw) {
            let _ = ported.put("a", 1)(raw)
            panic as "a raise in a query function"
          }
          port.wrote(db, raises, rows: 1)
        }),
      ),
      #(
        "a let assert on another error",
        loading(fn(db) {
          port.rows(db, asserted(raising("42P01"))) |> result.replace(0)
        }),
      ),
      #(
        "a let assert on another failure",
        loading(fn(db) {
          let assert Ok(_) = port.rows(db, raising("42P01"))
          Ok(0)
        }),
      ),
      #("a handle of an earlier call", {
        let kept = process.new_subject()
        port.postgres(
          load: fn(db, _) {
            process.send(kept, db)
            Ok(#(0, False))
          },
          save: fn(_, _) {
            let assert Ok(db) = process.receive(kept, 0)
            port.one(db, number("SELECT 1")) |> result.replace(Nil)
          },
        )
      }),
      // A dropped failure does not hide the raise that follows it.
      #(
        "a raise after a dropped failure",
        loading(fn(db) {
          let _ = port.one(db, number("SELECT 1 WHERE false"))
          panic as "a raise in load"
        }),
      ),
    ],
    fn(case_) {
      let #(label, port) = case_
      clear(on)
      let #(app, s) = open(on, port)
      let assert True = ported.raises(fn() { submitted(s, app) }) as label
      unused(on, label)
    },
  )
  forgetful(on)
  written(on)
}

/// A load that writes and hides it. A turn that refuses would commit the write
/// although nothing was saved, so it ends in a fault. One that accepts does so
/// only when it is checked.
fn written(on: Pools) -> Nil {
  let fault = error.Port("load wrote, or locked rows without `port.locking`")
  let ended = fn(label, load, amount, check: fn(_) -> _) {
    clear(on)
    execute(on.look, "INSERT INTO ported.tallies VALUES ('there', 1)")
    let #(app, s) = open(on, loading(load))
    let answer =
      runtime.submit(check(s), "x", app.add, #("a", amount))
      |> result.map(fn(pair) { pair.1 })
    #(label <> ": " <> string.inspect(answer), answer, left(on))
  }
  let kept = #([#("there", 1)], #(0, 0, 0))
  let as_it_is = fn(s) { s }
  execute(
    on.look,
    "CREATE FUNCTION ported.sneak() RETURNS bigint LANGUAGE plpgsql AS $$ BEGIN
      UPDATE ported.tallies SET n = 7 WHERE id = 'there'; RETURN 0; END $$",
  )
  let there = "SELECT n FROM ported.tallies WHERE id = 'there' FOR SHARE"
  list.each(
    [
      #("insert", "INSERT INTO ported.tallies VALUES ('b', 0) RETURNING n"),
      #("no row", "DELETE FROM ported.tallies WHERE id = 'ghost' RETURNING n"),
      #("function", "SELECT ported.sneak()"),
      #(
        "with",
        "WITH w AS (UPDATE ported.tallies SET n = 7 RETURNING n) SELECT 0::bigint FROM w",
      ),
      #("lock", there),
    ],
    fn(case_) {
      let load = fn(db) { port.rows(db, number(case_.1)) |> result.replace(0) }
      let #(label, answer, found) = ended(case_.0, load, 0, as_it_is)
      let assert True = answer == Error(fault) && found == kept as label
      let #(label, answer, found) = ended(case_.0, load, 5, runtime.checked)
      let assert True = answer == Error(fault) && found == kept as label
    },
  )
  // Reads that say that they lock, and reads that do not lock.
  let ghost = "SELECT n FROM ported.tallies WHERE id = 'ghost' FOR SHARE"
  let load = fn(db) {
    use _ <- result.try(port.rows(port.locking(db), number(ghost)))
    use _ <- result.try(port.one(port.locking(db), number(there)))
    port.one(
      db,
      number(
        "SELECT coalesce((SELECT n FROM ported.tallies WHERE id = 'a'), 0)::bigint",
      ),
    )
  }
  let #(label, answer, found) = ended("locking", load, 0, as_it_is)
  let assert Ok(Refused("nothing")) = answer as label
  let assert True = found == #([#("there", 1)], #(1, 1, 0)) as label
  let #(label, answer, _) = ended("locking", load, 5, runtime.checked)
  let assert Ok(Accepted(5)) = answer as label
  // A locking read does not cover a write beside it.
  let beside = fn(db) {
    use _ <- result.try(port.one(port.locking(db), number(there)))
    port.one(db, number("SELECT ported.sneak()"))
  }
  let #(label, answer, found) = ended("beside a lock", beside, 0, as_it_is)
  let assert True = answer == Error(fault) && found == kept as label
  execute(on.look, "DROP FUNCTION ported.sneak()")
  clear(on)
  io.println(
    "postgres: a load that wrote, whatever its query returned, ended a turn that refused and every checked one; a read that locks said so and passed",
  )
}

/// Writes of a `load` that a turn of an unchecked store commits, because their
/// query returned every row, or because a query that may lock locked nothing.
/// Every one is found on a checked store, in the first `load` and in the one
/// after the save, whoever's table it went to.
fn hidden(
  on: Pools,
  connect: fn(fn(pog.Config) -> pog.Config) -> process.Name(pog.Message),
) -> Nil {
  list.each(
    [
      "CREATE SCHEMA aside",
      "CREATE TABLE aside.log (n bigint)",
      "CREATE FUNCTION ported.logs() RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER AS $$ BEGIN INSERT INTO aside.log VALUES (1); RETURN 0; END $$",
      "CREATE FUNCTION ported.empties() RETURNS bigint LANGUAGE plpgsql SECURITY DEFINER AS $$ BEGIN TRUNCATE aside.log; RETURN 0; END $$",
      "CREATE TABLE aside.parts (id bigint, n bigint) PARTITION BY RANGE (id)",
      "CREATE TABLE aside.low PARTITION OF aside.parts FOR VALUES FROM (0) TO (10)",
      "CREATE TABLE aside.high PARTITION OF aside.parts FOR VALUES FROM (10) TO (20)",
      "INSERT INTO aside.parts VALUES (1, 0)",
      "CREATE TABLE aside.owners (id bigint PRIMARY KEY)",
      "CREATE TABLE aside.owned (id bigint REFERENCES aside.owners ON DELETE CASCADE)",
      "INSERT INTO aside.owners VALUES (0), (1)",
      "INSERT INTO aside.owned VALUES (0), (0), (1)",
      "CREATE ROLE clerk",
      "GRANT USAGE ON SCHEMA ported, aside TO clerk",
      "GRANT SELECT, INSERT, UPDATE, DELETE ON ALL TABLES IN SCHEMA ported TO clerk",
      "GRANT SELECT, INSERT, UPDATE, DELETE ON aside.parts, aside.owners, aside.owned TO clerk",
    ],
    execute(on.look, _),
  )
  let elsewhere = fn() {
    let assert Ok(pog.Returned(_, [found])) =
      number(
        "SELECT (SELECT count(*) FROM aside.log) * 1000 + (SELECT sum(id) FROM aside.parts) * 100
          + (SELECT count(*) FROM aside.owners) * 10 + (SELECT count(*) FROM aside.owned)",
      )(on.look)
    found
  }
  execute(on.look, "INSERT INTO aside.log VALUES (0)")
  let before = elsewhere()
  let writes = [
    #(
      "insert",
      "INSERT INTO ported.tallies VALUES ('stray' || pg_catalog.clock_timestamp()::text, 0) RETURNING n",
    ),
    #("function", "SELECT ported.logs()"),
    #("truncate", "SELECT ported.empties()"),
    #("partition", "UPDATE aside.parts SET id = 11 RETURNING 0::bigint"),
    #("cascade", "DELETE FROM aside.owners WHERE id = 0 RETURNING id"),
  ]
  // The application's own role may read neither the log nor its statistics.
  let clerk =
    Pools(..on, turn: {
      use config <- connect
      config |> pog.pool_size(1) |> pog.connection_parameter("role", "clerk")
    })
  let fault = error.Port("load wrote, or locked rows without `port.locking`")
  // A server that does not count, or not for this role, is no check.
  let blind =
    Pools(..on, turn: {
      use config <- connect
      config
      |> pog.pool_size(1)
      |> pog.connection_parameter("track_counts", "off")
    })
  clear(on)
  let #(app, s) = open(blind, ported.postgres())
  let assert Error(error.Port("a checked store needs PostgreSQL's track_counts")) =
    submitted(runtime.checked(s), app)
  let assert Ok(#(_, Accepted(5))) = submitted(s, app)
  use on <- list.each([on, clerk])
  let turn = fn(label, port, check: fn(_) -> _) {
    clear(on)
    let #(app, s) = open(on, port)
    #(label, submitted(check(s), app) |> result.map(fn(pair) { pair.1 }))
  }
  // Two reads of the state, without and with a write beside them.
  let state = fn(db) {
    port.one(
      db,
      number(
        "SELECT coalesce((SELECT n FROM ported.tallies WHERE id = 'a'), 0)::bigint",
      ),
    )
  }
  list.each(writes, fn(write) {
    let #(label, sql) = write
    let sends = fn(db) { port.one(db, number(sql)) }
    let locks = fn(db) {
      port.one(port.locking(db), number("SELECT 1::bigint"))
    }
    let ports = [
      #("first load", fn(db) {
        use _ <- result.try(sends(db))
        state(db)
      }),
      #("behind a read that may lock", fn(db) {
        use _ <- result.try(locks(db))
        use _ <- result.try(sends(db))
        state(db)
      }),
      #("as a read that may lock", fn(db) {
        use _ <- result.try(sends(port.locking(db)))
        state(db)
      }),
      #("second load", fn(db) {
        use n <- result.try(state(db))
        case n {
          0 -> Ok(n)
          _ -> result.replace(sends(db), n)
        }
      }),
    ]
    use #(place, load) <- list.each(ports)
    let #(label, answer) =
      turn(label <> ", " <> place, loading(load), runtime.checked)
    let assert True = answer == Error(fault)
      as { label <> ": " <> string.inspect(answer) }
    let assert True = left(on) == #([], #(0, 0, 0)) as label
    let assert True = elsewhere() == before as label
  })
  // What the second load does to the session goes too, and a lock is no write.
  let lasting = fn(db) {
    use _ <- result.try(port.optional(
      port.locking(db),
      number("SELECT n FROM ported.tallies WHERE id = 'a' FOR UPDATE"),
    ))
    use n <- result.try(state(db))
    case n {
      0 -> Ok(n)
      _ ->
        port.rows(
          db,
          query("SELECT pg_catalog.set_config('ported.seen', 'yes', false)"),
        )
        |> result.replace(n)
    }
  }
  let #(label, answer) = turn("a lock", loading(lasting), runtime.checked)
  let assert True = answer == Ok(Accepted(5))
    as { label <> ": " <> string.inspect(answer) }
  let assert Ok(pog.Returned(_, [""])) =
    pog.query(
      "SELECT coalesce(pg_catalog.current_setting('ported.seen', true), '')",
    )
    |> pog.returning(d.at([0], d.string))
    |> pog.execute(pog.named_connection(on.turn))
  // One that ends the transaction in its second run.
  use commit <- list.each([True, False])
  let ending = fn(db) {
    use n <- result.try(state(db))
    case n {
      0 -> Nil
      _ -> spoiled(db, commit)
    }
    Ok(n)
  }
  let #(label, answer) =
    turn("ended in the second load", loading(ending), runtime.checked)
  let assert True =
    answer == Error(error.Port("the port ended the turn's transaction"))
    as { label <> ": " <> string.inspect(answer) }
  let assert #(_, #(0, 0, 0)) = left(on) as label
  Nil
}

/// A save that stores something else is silent unless the store is checked.
fn forgetful(on: Pools) -> Nil {
  let port = saving(fn(_) { Ok(Nil) })
  clear(on)
  let #(app, s) = open(on, port)
  let assert Error(error.Port(
    "the state loaded after the save is not the evolved state",
  )) = submitted(runtime.checked(s), app)
  let assert #([], #(0, 0, 0)) = left(on)
  let assert Ok(#(_, Accepted(5))) = submitted(s, app)
  let assert #([], #(1, 1, 0)) = left(on)
  Nil
}

// --- a failure worth another attempt ---------------------------------------

/// The same query, with a `let assert` on its result.
fn asserted(query: port.Query(a)) -> port.Query(a) {
  fn(db) {
    let assert Ok(returned) = query(db)
    Ok(returned)
  }
}

/// The helper's failure returned, dropped, and behind a `let assert`.
fn retried(on: Pools, spare: process.Name(pog.Message)) -> Nil {
  let shapes = [
    #("returned", fn(db, query) { port.rows(db, query) |> result.replace(0) }),
    #("dropped", fn(db, query) {
      let _ = port.rows(db, query)
      Ok(0)
    }),
    #("asserted", fn(db, query) {
      port.rows(db, asserted(query)) |> result.replace(0)
    }),
    #("asserted after a helper", fn(db, query) {
      let assert Ok(_) = port.rows(db, query)
      Ok(0)
    }),
  ]
  list.each(shapes, fn(shape) {
    list.each(["40001", "40P01", "55P03"], fn(code) {
      let label = code <> " " <> shape.0
      clear(on)
      let #(app, s) =
        open(
          on,
          loading(fn(db) {
            case count(label) {
              n if n < 3 -> { shape.1 }(db, raising(code))
              _ -> Ok(0)
            }
          }),
        )
      let assert Ok(#(_, Accepted(5))) = submitted(s, app) as label
      let assert 4 = count(label) as label
      let assert #([#("a", 5)], #(1, 1, 0)) = left(on) as label
    })
    let label = "contention " <> shape.0
    faults(
      on,
      label,
      loading(fn(db) {
        count(label)
        { shape.1 }(db, raising("40001"))
      }),
      error.Busy,
    )
    let assert True = count(label) > 6 as label
  })
  // The server ends the session under the port. The next attempt needs
  // another connection of the pool.
  let on = Pools(..on, turn: spare)
  use <- quietly
  list.each(shapes, fn(shape) {
    let label = "terminated " <> shape.0
    clear(on)
    let #(app, s) =
      open(
        on,
        loading(fn(db) {
          case count(label) {
            1 ->
              { shape.1 }(
                db,
                query(
                  "SELECT pg_catalog.pg_terminate_backend(pg_catalog.pg_backend_pid())::text",
                ),
              )
            _ -> Ok(0)
          }
        }),
      )
    let assert Ok(#(_, Accepted(5))) = submitted(s, app) as label
    let assert 3 = count(label) as label
    let assert #([#("a", 5)], #(1, 1, 0)) = left(on) as label
    // Until the pool has replaced the connection.
    process.sleep(100)
  })
}

/// Errors of the application's own. At run time each looks like one of the
/// driver's.
type Own {
  QueryTimeout
  ConnectionUnavailable
  PostgresqlError(code: String, name: String, message: String)
}

/// A `let assert` on such an error is an exception like any other: it reaches
/// the caller as it was raised, or counts as a failure of the delivery.
fn lookalikes(on: Pools) -> Nil {
  let errors = [
    QueryTimeout,
    ConnectionUnavailable,
    ..list.map(
      ["40001", "40P01", "55P03", "57P01", "25P03", "08006"],
      PostgresqlError(_, "own", "own"),
    )
  ]
  use error <- list.each(errors)
  let label = string.inspect(error)
  let load = fn(_) {
    count(label)
    own(error)
    Ok(0)
  }
  let save = fn(db) {
    let assert Ok(Nil) = port.wrote(db, ported.put("a", 1), rows: 1)
    count(label)
    own(error)
    Ok(Nil)
  }
  use port <- list.each([loading(load), saving(save)])
  let before = count(label)
  clear(on)
  let #(app, s) = open(on, port)
  let raised = raised_in(fn() { submitted(s, app) })
  let assert True = raised == Ok(#(string.inspect(error), "own"))
    as { label <> ": " <> string.inspect(raised) }
  // It ran once.
  let assert True = count(label) == before + 2 as label
  unused(on, label)
  paused_and_repaired(on, "raised", port)
}

/// A module is the driver's by its package. A name that begins as one of the
/// driver's does not make an exception a lost connection, which is tried again
/// and never counted.
fn named_alike(on: Pools) -> Nil {
  let raising = fn(_) {
    count("named alike")
    pog_lookalike.checked(Error("own"))
    Ok(0)
  }
  let before = count("named alike")
  clear(on)
  let #(app, s) = open(on, loading(raising))
  let raised = raised_in(fn() { submitted(s, app) })
  let assert Ok(#("\"own\"", "checked")) = raised as string.inspect(raised)
  let assert True = count("named alike") == before + 2
  unused(on, "named alike")
  paused_and_repaired(on, "raised", loading(raising))
}

fn own(error: Own) -> Nil {
  let assert Ok(Nil) = result.replace_error(Error(Nil), error)
  Nil
}

/// The error of the failed `let assert` that this raises, and the function that
/// is on top of its stack.
@external(erlang, "folio_test_ffi", "raised_in")
fn raised_in(work: fn() -> a) -> Result(#(String, String), Nil)

/// The server ends the session under the port, which notices nothing. The query
/// after that meets a closed connection, behind a `let assert`.
fn cut_off(on: Pools) -> Nil {
  use <- quietly
  clear(on)
  let #(app, s) =
    open(
      on,
      loading(fn(db) {
        case count("cut off") {
          1 -> {
            let ends = fn(raw) {
              let _ =
                query(
                  "SELECT pg_catalog.pg_terminate_backend(pg_catalog.pg_backend_pid())::text",
                )(raw)
              let left = query("SELECT 1")(raw)
              let assert True = left == Error(pog.QueryTimeout)
              let assert Ok(_) = left
            }
            port.rows(db, ends) |> result.replace(0)
          }
          _ -> Ok(0)
        }
      }),
    )
  let assert Ok(#(_, Accepted(5))) = submitted(s, app)
  let assert 3 = count("cut off")
  let assert #([#("a", 5)], #(1, 1, 0)) = left(on)
  Nil
}

/// Two turns that write the rows a and b, each its own first, and meet between
/// the two writes. One of them has to end, and runs again. `port.each` takes
/// the rows in one order, so there is no circle.
fn crossed(
  on: Pools,
  connect: fn(fn(pog.Config) -> pog.Config) -> process.Name(pog.Message),
) -> Nil {
  let one_by_one = fn(db, order, write) {
    list.try_each(order, fn(id) {
      port.wrote(db, fn(raw) { write(raw, id) }, rows: 1)
    })
  }
  let ordered = fn(db, order, write) {
    port.each(db, order, key: fn(id) { id }, query: write)
  }
  // Folio's lock timeout is 750 ms, and the server looks after a second.
  let usual = Pools(..on, turn: connect(pog.pool_size(_, 2)))
  let assert ["55P03", ..] = met(usual, "crossed", one_by_one, 4000)
  let sooner =
    Pools(..on, turn: {
      use config <- connect
      config
      |> pog.pool_size(2)
      |> pog.connection_parameter("deadlock_timeout", "50ms")
    })
  let assert ["40P01", ..] = met(sooner, "crossed sooner", one_by_one, 4000)
  let assert False =
    list.contains(met(sooner, "ordered", ordered, 500), "40P01")
  Nil
}

/// The SQLSTATEs that the writes of the two turns met. The first waits so long
/// for the other's first write before it goes on.
fn met(
  on: Pools,
  label: String,
  save: fn(
    Db(Writing),
    List(String),
    fn(pog.Connection, String) -> Result(pog.Returned(Nil), pog.QueryError),
  ) -> Result(Nil, port.Failure),
  patience: Int,
) -> List(String) {
  clear(on)
  let failed = process.new_subject()
  let between = process.new_subject()
  let done = process.new_subject()
  let write = fn(raw, id) {
    let wrote = ported.put(id, 5)(raw)
    case wrote {
      Error(pog.PostgresqlError(code, ..)) -> process.send(failed, code)
      _ -> Nil
    }
    // Each turn's process counts its own writes: the first one waits.
    case count(label) {
      1 -> {
        let go = process.new_subject()
        process.send(between, go)
        let _ = process.receive(go, 5000)
        Nil
      }
      _ -> Nil
    }
    wrote
  }
  let port =
    port.postgres(
      load: fn(_, _: ported.Add) { Ok(#(0, False)) },
      save: fn(db, s) {
        let order = case s.command.0 {
          "a" -> ["a", "b"]
          _ -> ["b", "a"]
        }
        save(db, order, write)
      },
    )
  let #(app, s) = open(on, port)
  list.each(["a", "b"], fn(id) {
    process.spawn(fn() {
      use_rules(plain)
      process.send(done, runtime.submit(s, label <> id, app.add, #(id, 5)))
    })
  })
  // In one order the second turn cannot write before the first has committed,
  // and waiting for it is in vain.
  let assert Ok(first) = process.receive(between, 5000)
  let second = process.receive(between, patience)
  process.send(first, Nil)
  let assert Ok(second) =
    result.lazy_or(second, fn() { process.receive(between, 5000) })
  process.send(second, Nil)
  list.each(["a", "b"], fn(_) {
    let assert Ok(Ok(#(_, Accepted(5)))) = process.receive(done, 10_000)
      as label
  })
  let assert #([#("a", 5), #("b", 5)], #(2, 2, 0)) = left(on) as label
  drain(failed, [])
}

fn slow(on: Pools) -> Nil {
  let zero = number("SELECT 0")
  use #(label, load) <- list.each([
    #("a slow turn", fn(db) {
      process.sleep(5200)
      port.one(db, zero)
    }),
    #("a slow query function", fn(db) {
      port.one(db, fn(raw) {
        process.sleep(5200)
        zero(raw)
      })
    }),
  ])
  let from = micros()
  faults(
    on,
    label,
    loading(fn(db) {
      count(label)
      load(db)
    }),
    error.Storage("57014"),
  )
  let assert 2 = count(label)
  let assert True = micros() - from < 8_000_000
  Nil
}

// --- statements that are not queries ---------------------------------------

/// A row that a `load` writes and returns, which the helper does not notice.
fn insert(id: String) -> port.Query(Int) {
  number(
    "INSERT INTO ported.tallies (id, n) VALUES ('" <> id <> "', 1) RETURNING n",
  )
}

/// Write, send this statement, and write again, whatever came of it.
fn disturbed(db: Db(access), statement: String) -> Nil {
  let assert Ok(1) = port.one(db, insert("before"))
  let _ = port.rows(db, query(statement))
  let _ = port.one(db, insert("stray"))
  Nil
}

/// The session of the pool's one connection: its process, what it holds as
/// another session sees it, and what a turn or a port could have set.
fn session(on: Pools) -> #(Int, List(String)) {
  let turn = pog.named_connection(on.turn)
  let assert Ok(pog.Returned(_, [pid])) =
    number("SELECT pg_backend_pid()")(turn)
  let texts = fn(db, sql) {
    let assert Ok(pog.Returned(_, [found])) =
      pog.query(sql)
      |> pog.returning(d.at([0], d.list(d.string)))
      |> pog.execute(db)
      as sql
    found
  }
  let pid_text = int.to_string(pid)
  let held =
    texts(
      on.look,
      "SELECT ARRAY[state, (SELECT count(*) FROM pg_locks WHERE pid = "
        <> pid_text
        <> ")::text,
        (SELECT count(*) FROM pg_prepared_xacts)::text]
      FROM pg_stat_activity WHERE pid = "
        <> pid_text,
    )
  let own =
    texts(
      turn,
      "SELECT ARRAY[session_user::text, (SELECT count(*) FROM pg_listening_channels())::text]",
    )
  #(pid, list.flatten([held, own, read_check.settings(on.turn)]))
}

/// Each statement ends the turn or the read that sends it, before the next one
/// is sent.
fn commands(on: Pools) -> Nil {
  let refused = error.Port("a statement that is not a query")
  let #(good, before) = open(on, ported.postgres())
  let untouched = session(on)
  let assert #(_, ["idle", "0", "0", "folio_test", "0", ..]) = untouched
  use #(statement, fault) <- list.each([
    #("COMMIT", refused),
    #("ROLLBACK", refused),
    #("END", refused),
    #("ABORT", refused),
    #("COMMIT AND CHAIN", refused),
    #("ROLLBACK AND CHAIN", refused),
    #("BEGIN", refused),
    #("SAVEPOINT s", refused),
    #("SET search_path = public", refused),
    #("SET CONSTRAINTS ALL IMMEDIATE", refused),
    #("PREPARE TRANSACTION 'x'", refused),
    #("LISTEN x", refused),
    #("LOCK TABLE ported.tallies", refused),
    #("DO $$ BEGIN COMMIT; END $$", error.Storage("2D000")),
  ])
  let same = fn(label) {
    let found = session(on)
    let assert True = found == untouched
      as { label <> ": " <> string.inspect(#(found, untouched)) }
    Nil
  }
  let ports = [
    port.postgres(
      load: fn(db, c) {
        disturbed(db, statement)
        ported.load(db, c)
      },
      save: ported.save,
    ),
    port.postgres(load: ported.load, save: fn(db, s) {
      disturbed(db, statement)
      ported.save(db, s)
    }),
  ]
  list.each(ports, fn(port) {
    clear(on)
    let #(app, s) = open(on, port)
    let answer = result.map(submitted(s, app), fn(pair) { pair.1 })
    let assert True = answer == Error(fault)
      as { statement <> ": " <> string.inspect(answer) }
    let found = left(on)
    let assert True = found == #([], #(0, 0, 0))
      as { statement <> " left " <> string.inspect(found) }
    same(statement)
    unused(on, statement)
    // A delivery, which leaves the ticket for a good port.
    clear(on)
    let assert Ok(#(_, Accepted(10))) =
      runtime.submit(before, "ten", good.add, #("a", 10))
    let assert [ticket] = timing.ready(s, 1, 2)
    let answer = result.map(runtime.deliver(s, ticket), fn(pair) { pair.1 })
    let assert True = answer == Error(fault)
      as { statement <> " delivered: " <> string.inspect(answer) }
    let found = left(on)
    let assert True = found == #([#("a", 10)], #(1, 1, 1))
      as { statement <> " delivered left " <> string.inspect(found) }
    same(statement)
    let assert Ok([ticket]) = runtime.ready(before, 2)
    let assert Ok(#(_, runtime.Recorded("add", Accepted("11")))) =
      runtime.deliver(before, ticket)
    Nil
  })
  // A read has no receipt whose key would refuse an early COMMIT.
  let answer =
    runtime.read(before, fn(db) {
      let _ = port.rows(db, query(statement))
      port.one(db, number("SELECT 1"))
    })
  let fault = case statement {
    // This server allows none.
    "PREPARE TRANSACTION 'x'" -> error.Storage("55000")
    _ -> fault
  }
  let assert True = answer == Error(fault)
    as { statement <> " read: " <> string.inspect(answer) }
  same(statement)
}

// --- several rows of one table ---------------------------------------------

fn each(on: Pools) -> Nil {
  let writing = fn(items: List(#(String, Int)), sent) {
    saving(fn(db) {
      port.each(db, items, key: fn(item) { item.0 }, query: fn(raw, item) {
        process.send(sent, item.0)
        ported.put(item.0, item.1)(raw)
      })
    })
  }
  let drained = fn(sent) { drain(sent, []) }
  // The order of the keys, which is the database's own for COLLATE "C".
  let sent = process.new_subject()
  clear(on)
  let items = [#("b", 1), #("é", 2), #("B", 3), #("a", 4), #("", 5), #("ab", 6)]
  let #(app, s) = open(on, writing(items, sent))
  let assert Ok(#(_, Accepted(5))) = submitted(s, app)
  let assert ["", "B", "a", "ab", "b", "é"] as order = drained(sent)
  let assert #(rows, #(1, 1, 0)) = left(on)
  let assert True = list.map(rows, fn(row) { row.0 }) == order
  // Nothing to write is no write.
  clear(on)
  let #(app, s) = open(on, writing([], sent))
  let assert Ok(#(_, Accepted(5))) = submitted(s, app)
  let assert #([], #(1, 1, 0)) = left(on)
  let assert [] = drained(sent)
  // One key twice is found before anything is sent.
  let twice = [#("b", 1), #("a", 1), #("b", 1)]
  let once = error.Port("two writes of one key")
  faults(on, "one key twice", writing(twice, sent), once)
  let assert [] = drained(sent)
  // A failure in the middle ends the turn, and the rest is not sent.
  let middle = [#("d", 1), #("c", -1), #("b", 1), #("a", 1)]
  let kept = error.Constraint("tally_kept")
  faults(on, "a failure in the middle", writing(middle, sent), kept)
  let assert ["a", "b", "c"] = drained(sent)
  faults(
    on,
    "a write that missed in the middle",
    saving(fn(db) {
      port.each(db, ["1", "2", "3"], key: fn(id) { id }, query: fn(raw, id) {
        process.send(sent, id)
        case id {
          "2" ->
            query("UPDATE ported.tallies SET n = 1 WHERE id = 'ghost'")(raw)
          _ -> ported.put(id, 1)(raw)
        }
      })
    }),
    error.Port("wrote 0 rows, expected 1"),
  )
  let assert ["1", "2"] = drained(sent)
  Nil
}

fn drain(from: process.Subject(a), found: List(a)) -> List(a) {
  case process.receive(from, 0) {
    Ok(item) -> drain(from, [item, ..found])
    Error(Nil) -> list.reverse(found)
  }
}

// --- the raw connection ----------------------------------------------------

/// The control. The helpers cannot see what one query function does with its
/// connection: this one ends the turn's transaction and writes again. The
/// first write is lost with the turn; the second commits by itself.
fn spoiled(db: Db(access), commit: Bool) -> Nil {
  let assert Ok([Nil]) =
    port.rows(db, fn(raw) {
      let _ = ported.put("before", 1)(raw)
      let _ =
        pog.transaction(raw, fn(tx) {
          let _ = ported.put("inside", 1)(tx)
          case commit {
            True -> Ok(Nil)
            False -> Error(Nil)
          }
        })
      let _ = ported.put("stray", 1)(raw)
      query("SELECT 1")(raw)
    })
  Nil
}

/// On a session that writes by itself, what the port wrote after its
/// transaction had ended stays, and Folio's receipt does not. On a read-only
/// one that write is refused too.
fn ended(on: Pools, fault: Fault, escapes: Bool) -> Nil {
  use commit <- list.each([True, False])
  // Each with its fault on a checked store, which writes once more between
  // `load` and `save`, and so notices the first one there on any pool.
  let ports = [
    #(
      port.postgres(
        load: fn(db, c) {
          spoiled(db, commit)
          ported.load(db, c)
        },
        save: ported.save,
      ),
      error.Port("the port ended the turn's transaction"),
    ),
    #(
      port.postgres(load: ported.load, save: fn(db, s) {
        spoiled(db, commit)
        ported.save(db, s)
      }),
      fault,
    ),
  ]
  use #(port, checked) <- list.each(ports)
  let label = "ended early: " <> string.inspect(commit)
  let after = fn(tally, more) {
    case escapes {
      True -> [#("a", tally + more), #("stray", 1)]
      False if tally == 0 -> []
      False -> [#("a", tally)]
    }
  }
  // A submission.
  clear(on)
  let #(app, s) = open(on, port)
  let assert Error(found) = submitted(s, app) as label
  let assert True = found == fault as label
  let assert True = left(on) == #(after(0, 5), #(0, 0, 0)) as label
  clear(on)
  let answer = submitted(runtime.checked(s), app) |> result.replace(Nil)
  let assert True = answer == Error(checked)
    as { label <> ", checked: " <> string.inspect(answer) }
  let assert #(_, #(0, 0, 0)) = left(on) as label
  // A delivery, whose turn would also arm nothing and consume the ticket.
  clear(on)
  let #(good, before) = open(on, ported.postgres())
  let assert Ok(#(_, Accepted(10))) =
    runtime.submit(before, "ten", good.add, #("a", 10))
  let assert [ticket] = timing.ready(s, 1, 2)
  let assert Error(found) = runtime.deliver(s, ticket) as label
  let assert True = found == fault as label
  let assert True = left(on) == #(after(10, 1), #(1, 1, 1)) as label
  let assert Ok(None) = runtime.audit_delivery(s, runtime.id(ticket))
  // The ticket is still there for a good port, which adds again.
  let assert Ok([ticket]) = runtime.ready(before, 2)
  let last = case escapes {
    True -> "12"
    False -> "11"
  }
  let assert Ok(#(_, runtime.Recorded("add", Accepted(tally)))) =
    runtime.deliver(before, ticket)
  let assert True = tally == last as label
  let assert #(_, #(2, 1, 0)) = left(on) as label
  Nil
}

// --- the worker ------------------------------------------------------------

/// A worker that delivers through this port counts three failures and pauses the
/// item with this reason. A good port takes it afterwards.
fn paused_and_repaired(
  on: Pools,
  reason: String,
  port: AddPort(Postgres),
) -> Nil {
  // The worker decides in processes of its own.
  let open = fn(on, port) { under(on, 3, port, fn() { plain }) }
  clear(on)
  let #(good, s) = open(on, ported.postgres())
  let assert Ok(#(_, Accepted(10))) =
    runtime.submit(s, "ten", good.add, #("a", 10))
  let #(_, bad) = open(on, port)
  let assert Ok(worker) = runtime.start(bad, duration.milliseconds(5))
  let stuck = paused(bad, 200)
  let assert Ok(Nil) = runtime.stop(worker.data)
  let assert True = #(stuck.failures, stuck.reason) == #(3, reason)
    as string.inspect(stuck)
  let assert Ok(Nil) = runtime.resume(s, stuck.id)
  let assert [ticket] = timing.ready(s, 1, 2)
  let assert Ok(#(s, _)) = runtime.deliver(s, ticket)
  let assert Ok(Some(_)) = runtime.audit_delivery(s, stuck.id)
  let assert #([#("a", 11)], #(2, 1, 0)) = left(on)
  Nil
}

fn counted(on: Pools) -> Nil {
  let repaired = fn(reason, port) { paused_and_repaired(on, reason, port) }
  repaired(
    "port wrote 1 rows, expected 2",
    saving(fn(db) { port.wrote(db, ported.put("a", 1), rows: 2) }),
  )
  repaired(
    "constraint tally_kept",
    saving(fn(db) { port.wrote(db, ported.put("a", -1), rows: 1) }),
  )
  repaired(
    "corrupt port",
    loading(fn(_) { Error(port.unexpected("a status nobody knows")) }),
  )
  repaired("raised", loading(fn(_) { panic as "a raise in load" }))
}

fn paused(s: runtime.Store(Postgres), tries: Int) -> runtime.Quarantined {
  case runtime.quarantined(s, 2) {
    Ok([stuck]) -> stuck
    _ if tries > 0 -> {
      process.sleep(50)
      paused(s, tries - 1)
    }
    other -> panic as { "not paused: " <> string.inspect(other) }
  }
}
