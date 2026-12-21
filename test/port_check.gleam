//// Written ports on PostgreSQL, run by `postgres_check`: the scenarios
//// `port_test` runs in memory, every way a port can fail, and ports that
//// end the turn's transaction themselves, in a submission and in a
//// delivery. Every turn runs on a pool of one connection, so a fault that
//// spoiled the connection would fail the next turn.

import folio/codec
import folio/error.{type Fault}
import folio/port.{type Postgres}
import folio/runtime.{Accepted, Refused}
import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import installed
import pog
import ported.{type AddPort, type Ported, Rules, plain}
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
  retried(on, connect(pog.pool_size(_, 4)))
  io.println(
    "postgres: contention and a lost connection inside a port were retried, also behind a let assert",
  )
  slow(on)
  io.println("postgres: a turn past the driver's 5 s ended with 57014, once")
  ended(on)
  // Where the session itself finds Folio's tables, only the guard on the
  // receipt tells that the turn's transaction is over.
  ended(
    Pools(..on, turn: {
      use config <- connect
      config
      |> pog.pool_size(1)
      |> pog.connection_parameter("search_path", "ported")
    }),
  )
  io.println(
    "postgres: a port that committed or rolled back early left no receipt, claim or pending row, and its ticket stayed pending",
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
  let #(app, s) = open(on, ported.postgres())
  let _ =
    ported.scenario(s, app, fn(s, limit) { timing.ready(s, limit, limit) })
  let assert #([#("a", 16), #("b", 1)], #(6, 3, 0)) = left(on)
  let assert Ok(pog.Returned(_, [1])) =
    number("SELECT n FROM ported.notes WHERE id = 'b'", on.look)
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
  load: fn(pog.Connection) -> Result(Int, port.Failure),
) -> AddPort(Postgres) {
  port.postgres(
    load: fn(db, _) { result.map(load(db), fn(n) { #(n, False) }) },
    save: ported.save,
  )
}

fn saving(
  save: fn(pog.Connection) -> Result(Nil, port.Failure),
) -> AddPort(Postgres) {
  port.postgres(load: ported.load, save: fn(db, _) { save(db) })
}

fn query(
  sql: String,
  db: pog.Connection,
) -> Result(pog.Returned(Nil), pog.QueryError) {
  pog.query(sql) |> pog.execute(db)
}

/// A statement that fails with this SQLSTATE.
fn raising(db: pog.Connection, code: String) {
  query(
    "DO $$ BEGIN RAISE EXCEPTION 'raised' USING ERRCODE='"
      <> code
      <> "'; END $$",
    db,
  )
}

fn number(sql: String, db: pog.Connection) {
  pog.query(sql) |> pog.returning(d.at([0], d.int)) |> pog.execute(db)
}

const huge = 18_446_744_073_709_551_621

fn failures(on: Pools) -> Nil {
  let refused = error.Port
  // Constraints, checked at once and at COMMIT.
  faults(
    on,
    "a constraint",
    saving(fn(db) { port.wrote(ported.put(db, "a", -1), rows: 1) }),
    error.Constraint("tally_kept"),
  )
  faults(
    on,
    "a deferred constraint",
    saving(fn(db) {
      query("INSERT INTO ported.marks VALUES ('ghost')", db)
      |> port.wrote(rows: 1)
    }),
    error.Constraint("mark_tally"),
  )
  faults(
    on,
    "another SQLSTATE",
    loading(fn(db) { port.one(number("SELECT 1/0", db)) }),
    error.Storage("22012"),
  )
  // The number of rows.
  faults(
    on,
    "no row for one",
    loading(fn(db) { port.one(number("SELECT 1 WHERE false", db)) }),
    refused("read 0 rows, expected 1"),
  )
  faults(
    on,
    "two rows for one",
    loading(fn(db) { port.one(number("VALUES (1),(2)", db)) }),
    refused("read 2 rows, expected 1"),
  )
  faults(
    on,
    "two rows for optional",
    loading(fn(db) {
      port.optional(number("VALUES (1),(2)", db))
      |> result.map(option.unwrap(_, 0))
    }),
    refused("read 2 rows, expected at most 1"),
  )
  faults(
    on,
    "a write that missed",
    saving(fn(db) {
      query("UPDATE ported.tallies SET n = 1 WHERE id = 'ghost'", db)
      |> port.wrote(rows: 1)
    }),
    refused("wrote 0 rows, expected 1"),
  )
  faults(
    on,
    "an unexpected row",
    loading(fn(_) { Error(port.unexpected("a status nobody knows")) }),
    error.Corrupt("a status nobody knows"),
  )
  // Integers. The driver would store the first as 5.
  faults(
    on,
    "a tally past bigint",
    loading(fn(_) { Ok(huge) }),
    refused("an integer does not fit bigint"),
  )
  faults(
    on,
    "a number past integer",
    saving(fn(_) { port.integer(2_147_483_648) |> result.replace(Nil) }),
    refused("an integer does not fit integer"),
  )
  // Values.
  let unreadable = refused("a value the driver cannot read or write")
  faults(
    on,
    "a void result",
    loading(fn(db) {
      query("SELECT pg_catalog.pg_advisory_xact_lock(1)", db)
      |> port.rows
      |> result.replace(0)
    }),
    unreadable,
  )
  faults(
    on,
    "text for a bigint parameter",
    loading(fn(db) {
      pog.query("SELECT 1 WHERE $1 = 1::bigint")
      |> pog.parameter(pog.text("one"))
      |> pog.execute(db)
      |> port.rows
      |> result.replace(0)
    }),
    refused("query parameters"),
  )
  faults(
    on,
    "an integer for a text parameter",
    loading(fn(db) {
      pog.query("SELECT 1 WHERE $1 = 'one'::text")
      |> pog.parameter(pog.int(1))
      |> pog.execute(db)
      |> port.rows
      |> result.replace(0)
    }),
    unreadable,
  )
  faults(
    on,
    "a missing parameter",
    loading(fn(db) { port.one(number("SELECT $1::bigint", db)) }),
    refused("query parameters"),
  )
  faults(
    on,
    "a row that does not decode",
    loading(fn(db) { port.one(number("SELECT 'one'", db)) }),
    error.Corrupt("sql row"),
  )
  // Failures the port drops.
  faults(
    on,
    "a dropped helper failure",
    saving(fn(db) {
      let _ = port.wrote(ported.put(db, "a", 1), rows: 2)
      Ok(Nil)
    }),
    refused("wrote 1 rows, expected 2"),
  )
  faults(
    on,
    "a dropped constraint",
    saving(fn(db) {
      let _ = port.wrote(ported.put(db, "a", -1), rows: 1)
      Ok(Nil)
    }),
    error.Constraint("tally_kept"),
  )
  faults(
    on,
    "a dropped failure before another",
    saving(fn(db) {
      let _ = port.integer(huge)
      port.wrote(ported.put(db, "a", 1), rows: 2)
    }),
    refused("wrote 1 rows, expected 2"),
  )
  faults(
    on,
    "a dropped raw error",
    saving(fn(db) {
      let _ = ported.put(db, "a", -1)
      Ok(Nil)
    }),
    error.Storage("25P02"),
  )
  // Another connection of the pool of one is never free.
  faults(
    on,
    "another connection",
    loading(fn(_) {
      port.one(number("SELECT 1", pog.named_connection(on.turn)))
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
          let _ = ported.put(db, "a", 1)
          panic as "a raise in save"
        }),
      ),
      #(
        "a let assert on another error",
        loading(fn(db) {
          let assert Ok(_) = raising(db, "42P01")
          Ok(0)
        }),
      ),
      // A dropped failure does not hide the raise that follows it.
      #(
        "a raise after a dropped failure",
        loading(fn(_) {
          let _ = port.integer(huge)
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

/// The helper's failure returned, dropped, and behind a `let assert`.
fn retried(on: Pools, spare: process.Name(pog.Message)) -> Nil {
  let shapes = [
    #("returned", fn(result) { port.rows(result) |> result.replace(0) }),
    #("dropped", fn(result) {
      let _ = port.rows(result)
      Ok(0)
    }),
    #("asserted", fn(result) {
      let assert Ok(_) = result
      Ok(0)
    }),
    #("asserted after a helper", fn(result) {
      let assert Ok(_) = port.rows(result)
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
              n if n < 3 -> { shape.1 }(raising(db, code))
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
        { shape.1 }(raising(db, "40001"))
      }),
      error.Busy,
    )
    let assert 6 = count(label) as label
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
              { shape.1 }(query(
                "SELECT pg_catalog.pg_terminate_backend(pg_catalog.pg_backend_pid())::text",
                db,
              ))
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

fn slow(on: Pools) -> Nil {
  let from = micros()
  faults(
    on,
    "a slow turn",
    loading(fn(db) {
      count("slow")
      process.sleep(5200)
      port.one(number("SELECT 0", db))
    }),
    error.Storage("57014"),
  )
  let assert 2 = count("slow")
  let assert True = micros() - from < 8_000_000
  Nil
}

// --- a port that ends the transaction --------------------------------------

/// End the turn's transaction from inside it, then write again. The first
/// write is lost with the turn; the second commits by itself.
fn spoiled(db: pog.Connection, commit: Bool) -> Nil {
  let _ = ported.put(db, "before", 1)
  let _ =
    pog.transaction(db, fn(tx) {
      let _ = ported.put(tx, "inside", 1)
      case commit {
        True -> Ok(Nil)
        False -> Error(Nil)
      }
    })
  let _ = ported.put(db, "stray", 1)
  Nil
}

fn ended(on: Pools) -> Nil {
  let fault = error.Port("the port ended the turn's transaction")
  use commit <- list.each([True, False])
  let ports = [
    port.postgres(
      load: fn(db, c) {
        spoiled(db, commit)
        ported.load(db, c)
      },
      save: ported.save,
    ),
    port.postgres(load: ported.load, save: fn(db, s) {
      spoiled(db, commit)
      ported.save(db, s)
    }),
  ]
  use port <- list.each(ports)
  let label = "ended early: " <> string.inspect(commit)
  // A submission. The port's own later writes escape, Folio's do not.
  clear(on)
  let #(app, s) = open(on, port)
  let assert Error(found) = submitted(s, app) as label
  let assert True = found == fault as label
  let assert #([#("a", 5), #("stray", 1)], #(0, 0, 0)) = left(on) as label
  // A delivery, whose turn would also arm nothing and consume the ticket.
  clear(on)
  let #(good, before) = open(on, ported.postgres())
  let assert Ok(#(_, Accepted(10))) =
    runtime.submit(before, "ten", good.add, #("a", 10))
  let assert [ticket] = timing.ready(s, 1, 2)
  let assert Error(found) = runtime.deliver(s, ticket) as label
  let assert True = found == fault as label
  let assert #([#("a", 11), #("stray", 1)], #(1, 1, 1)) = left(on) as label
  let assert Ok(None) = runtime.audit_delivery(s, runtime.id(ticket))
  // The ticket is still there for a good port, which adds again.
  let assert Ok([ticket]) = runtime.ready(before, 2)
  let assert Ok(#(_, runtime.Recorded("add", Accepted("12")))) =
    runtime.deliver(before, ticket)
  let assert #(_, #(2, 1, 0)) = left(on) as label
  Nil
}

// --- the worker ------------------------------------------------------------

fn counted(on: Pools) -> Nil {
  // The worker decides in processes of its own.
  let open = fn(on, port) { under(on, 3, port, fn() { plain }) }
  let repaired = fn(reason: String, port: AddPort(Postgres)) {
    clear(on)
    let #(good, s) = open(on, ported.postgres())
    let assert Ok(#(_, Accepted(10))) =
      runtime.submit(s, "ten", good.add, #("a", 10))
    let #(_, bad) = open(on, port)
    let assert Ok(worker) = runtime.start(bad, 5)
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
  repaired(
    "port wrote 1 rows, expected 2",
    saving(fn(db) { port.wrote(ported.put(db, "a", 1), rows: 2) }),
  )
  repaired(
    "invalid",
    saving(fn(db) { port.wrote(ported.put(db, "a", -1), rows: 1) }),
  )
  repaired(
    "corrupt",
    loading(fn(_) { Error(port.unexpected("a status nobody knows")) }),
  )
  repaired("callback", loading(fn(_) { panic as "a raise in load" }))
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
