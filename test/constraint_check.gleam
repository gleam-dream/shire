//// A refusal by a broken constraint on PostgreSQL, run by `postgres_check`:
//// when the turn runs again, what is undone and what is recorded, and what
//// stays a fault. `constraint_test` has the same scenario in memory.

import gleam/dict
import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import installed
import pair
import pog
import rooms.{type House, type Rooms, type TakePort, both, use_named}
import shire/conformance.{call, deliver, only_postgres, side}
import shire/error.{Constraint}
import shire/internal/meter
import shire/internal/protocol as p
import shire/internal/sql
import shire/link
import shire/port.{type Memory, type Postgres}
import shire/runtime.{type Store, Accepted, Recorded, Refused}
import shire/telemetry.{Called, RefusedBy}

@external(erlang, "shire_test_ffi", "count")
fn count(key: String) -> Int

type Pool =
  process.Name(pog.Message)

const quiet = telemetry.Conflicts(0, 0, 0, 0, 0)

const full = Constraint("room_not_full")

pub fn run(pool: Pool) -> Nil {
  installed.new(pool, "hotel", 1, rooms.tables)
  use_named(both)
  shared(pool)
  io.println(
    "postgres: a save that broke a named constraint was undone and its refusal recorded, replayed and compared as in memory",
  )
  faults(pool)
  io.println(
    "postgres: a constraint that nobody named, and a named one that is deferred, ended the turn with the fault and left its ID unused",
  )
  again(pool)
  io.println(
    "postgres: after a broken constraint the turn decided again on what was committed since, once and with a savepoint, which no other turn had",
  )
  limits(pool)
  io.println(
    "postgres: a call that was over before the turn had run again was Busy and left nothing, and running again took none of a worker's ten attempts",
  )
  events(pool)
  io.println(
    "postgres: the event of such a refusal named the constraint, and no text that only looked like one",
  )
  delivered(pool)
  io.println(
    "postgres: a delivery that ended in such a refusal was done, by the worker and over a link; one that ended in the fault was paused",
  )
  agreed(pool)
  io.println(
    "postgres: the memory port with the constraints gave the same receipts, and without them, or with one under another name, was found out",
  )
}

fn emptied(pool: Pool) -> Nil {
  list.each(rooms.emptied(), installed.execute(pool, _))
}

fn opened(
  pool: Pool,
  port: TakePort(Postgres),
) -> #(Rooms(Postgres), Store(Postgres)) {
  let app = rooms.new(port, rooms.named)
  #(app, installed.open(app.definition, pool))
}

/// The seats taken, how many are counted, and the numbers of receipts, claims
/// and pending items.
fn left(pool: Pool) -> #(Int, Int, #(Int, Int, Int)) {
  let n = fn(what) { installed.number(pool, "SELECT " <> what) }
  let rows = fn(table) { n("count(*) FROM hotel." <> table) }
  #(
    rows("seats"),
    n("sum(taken)::integer FROM hotel.rooms"),
    #(rows("shire_journal"), rows("shire_instances"), rows("shire_pending")),
  )
}

fn shared(pool: Pool) -> Nil {
  emptied(pool)
  let #(app, s) = opened(pool, rooms.postgres())
  let _ = rooms.scenario(runtime.checked(s), app)
  let assert #(1, 1, #(5, 4, 0)) = left(pool)
  let assert Ok(runtime.InsufficientEvidence) = runtime.replay(s, "two")
  emptied(pool)
  let #(app, s) = opened(pool, rooms.recorded(rooms.postgres()))
  let _ = rooms.scenario(runtime.checked(s), app)
  let assert #(1, 1, #(5, 4, 0)) = left(pool)
  rooms.replays(s)
  let compared = fn(names) {
    use_named(names)
    let found = runtime.compare(app.definition, pool, turns: 100)
    use_named(both)
    found
  }
  let assert Ok(runtime.Comparison([], 5)) = compared(both)
  let assert Ok(runtime.Comparison(
    [runtime.Turn(workflow: "take", replay: runtime.Diverged, ..)],
    5,
  )) = compared([])
  Nil
}

fn faults(pool: Pool) -> Nil {
  let #(app, s) = opened(pool, rooms.postgres())
  let ends = fn(names, seat, fault) {
    emptied(pool)
    let assert Ok(_) = runtime.submit(s, "one", app.take, #("small", "a"))
    use_named(names)
    let ended = runtime.submit(s, "two", app.take, #("small", seat))
    let assert True = ended == Error(fault) as string.inspect(ended)
    let assert Ok(None) = runtime.audit(s, "two")
    let assert #(1, 1, #(1, 1, 0)) = left(pool)
    use_named(both)
    let assert Ok(#(_, Refused("full of 1"))) =
      runtime.submit(s, "two", app.take, #("small", "b"))
    Nil
  }
  ends([], "b", full)
  ends([#("seat_free", "taken")], "b", full)
  // What a load wrote does not outlive the undone save either.
  emptied(pool)
  let writes =
    port.postgres(
      load: fn(db, c) {
        use _ <- result.try(
          port.rows(db, fn(db) {
            pog.query("UPDATE hotel.house SET open = true RETURNING 1")
            |> pog.execute(db)
          }),
        )
        rooms.load(db, c)
      },
      save: rooms.save,
    )
  let #(writing, w) = opened(pool, writes)
  let assert Ok(#(_, Accepted(_))) =
    runtime.submit(w, "one", writing.take, #("small", "a"))
  let assert Error(error.Port("load wrote" <> _)) =
    runtime.submit(w, "two", writing.take, #("small", "b"))
  let assert Ok(None) = runtime.audit(w, "two")
  // PostgreSQL checks this one at COMMIT, in a room with places.
  emptied(pool)
  use_named([#("guest_known", "unknown"), ..both])
  let assert Error(Constraint("guest_known")) =
    runtime.submit(s, "ghost", app.take, #("large", "ghost"))
  let assert Ok(None) = runtime.audit(s, "ghost")
  let assert #(0, 0, #(0, 0, 0)) = left(pool)
  use_named(both)
}

/// Whether the seat just written is a savepoint's: a row holds the transaction
/// that wrote it, and a savepoint has its own. One that somebody deleted since
/// this turn's snapshot is still seen, and is older.
fn in_savepoint(db, c: rooms.Take) -> Result(Bool, port.Failure) {
  use db <- port.one(db)
  pog.query(
    "SELECT max(xmin::text::bigint) <> pg_current_xact_id()::text::bigint % 4294967296 FROM hotel.seats WHERE room = $1 AND seat = $2",
  )
  |> pog.parameter(pog.text(c.0))
  |> pog.parameter(pog.text(c.1))
  |> pog.returning(d.at([0], d.bool))
  |> pog.execute(db)
}

/// Another program's writes, committed by themselves.
fn elsewhere(pool: Pool, statement: String) -> Nil {
  installed.execute(pool, statement)
}

/// Submit #(room, "a") through a port that calls `before` in each attempt after
/// it has loaded, and `raise` in each save. Give the outcome, how many
/// attempts there were, and which of them saved within a savepoint.
fn attempts(
  pool: Pool,
  room: String,
  before: fn(Int) -> Nil,
  saved: fn(port.Db(port.Writing), Int) -> Result(Nil, port.Failure),
) {
  let label = string.inspect(process.new_subject())
  let saves = process.new_subject()
  let port =
    port.postgres(
      load: fn(db, _: rooms.Take) {
        // The house only: whoever reads the seats and meets a new one is run
        // again as contention.
        use open <- result.map(rooms.open(db))
        before(count(label))
        #([], open)
      },
      save: fn(db, s) {
        let n = count(label <> " saves")
        use _ <- result.try(port.wrote(
          db,
          rooms.seat(_, s.command.0, s.change),
          rows: 1,
        ))
        use within <- result.try(in_savepoint(db, s.command))
        process.send(saves, within)
        use _ <- result.try(saved(db, n))
        use db <- port.wrote(db, rows: 1)
        pog.query("UPDATE hotel.rooms SET taken = taken + 1 WHERE id = $1")
        |> pog.parameter(pog.text(s.command.0))
        |> pog.execute(db)
      },
    )
  let #(app, s) = opened(pool, port)
  let ended = runtime.submit(s, "turn", app.take, #(room, "a"))
  let outcome = result.map(ended, fn(pair) { pair.1 })
  #(outcome, count(label) - 1, drained(saves))
}

fn drained(from: process.Subject(a)) -> List(a) {
  case process.receive(from, 0) {
    Ok(value) -> [value, ..drained(from)]
    Error(Nil) -> []
  }
}

fn again(pool: Pool) -> Nil {
  let nothing = fn(_) { Nil }
  let fine = fn(_, _) { Ok(Nil) }
  // Nothing is broken, so there is one attempt and no savepoint.
  emptied(pool)
  let found = attempts(pool, "large", nothing, fine)
  let assert #(Ok(Accepted(1)), 1, [False]) = found as string.inspect(found)
  let assert #(1, 1, #(1, 1, 0)) = left(pool)

  // Nobody is in the way, and the rule stays broken.
  emptied(pool)
  elsewhere(pool, "UPDATE hotel.rooms SET taken = places")
  let found = attempts(pool, "small", nothing, fine)
  let assert #(Ok(Refused("full of 0")), 2, [False, True]) = found
    as string.inspect(found)
  let assert #(0, 4, #(1, 1, 0)) = left(pool)

  // Another program takes the seat and closes the house after the turn has
  // loaded. On its old snapshot the seat is taken, but the turn is to answer
  // as the rules do on what is committed.
  emptied(pool)
  let found =
    attempts(
      pool,
      "large",
      fn(n) {
        case n {
          1 -> {
            elsewhere(pool, "UPDATE hotel.house SET open = false")
            elsewhere(pool, "INSERT INTO hotel.seats VALUES ('large', 'a')")
          }
          _ -> Nil
        }
      },
      fine,
    )
  let assert #(Ok(Refused("closed")), 2, []) = found as string.inspect(found)
  let assert #(1, 0, #(1, 1, 0)) = left(pool)

  // It gives the seat back before the turn saves again.
  emptied(pool)
  elsewhere(pool, "INSERT INTO hotel.seats VALUES ('large', 'a')")
  let found =
    attempts(
      pool,
      "large",
      fn(n) {
        case n {
          2 -> elsewhere(pool, "DELETE FROM hotel.seats")
          _ -> Nil
        }
      },
      fine,
    )
  let assert #(Ok(Accepted(1)), 2, [True]) = found as string.inspect(found)
  let assert #(1, 1, #(1, 1, 0)) = left(pool)

  // Contention in the second attempt: the third can still take its save back.
  emptied(pool)
  elsewhere(pool, "UPDATE hotel.rooms SET taken = places")
  let found =
    attempts(pool, "small", nothing, fn(db, n) {
      case n {
        2 ->
          port.rows(db, fn(db) {
            pog.query(
              "DO $$ BEGIN RAISE EXCEPTION USING ERRCODE='40001'; END $$",
            )
            |> pog.execute(db)
          })
          |> result.replace(Nil)
        _ -> Ok(Nil)
      }
    })
  let assert #(Ok(Refused("full of 0")), 3, [False, True, True]) = found
    as string.inspect(found)
  let assert #(0, 4, #(1, 1, 0)) = left(pool)

  // Another constraint breaks in the second attempt, and nobody named it.
  emptied(pool)
  elsewhere(pool, "UPDATE hotel.rooms SET taken = places")
  use_named([#("room_not_full", "full")])
  let found =
    attempts(
      pool,
      "small",
      fn(n) {
        case n {
          2 -> elsewhere(pool, "INSERT INTO hotel.seats VALUES ('small', 'a')")
          _ -> Nil
        }
      },
      fine,
    )
  use_named(both)
  let assert #(Error(Constraint("seat_free")), 2, [False]) = found
    as string.inspect(found)
  let assert #(1, 4, #(0, 0, 0)) = left(pool)
  Nil
}

/// A port whose `load` takes 200 ms.
fn slow() -> TakePort(Postgres) {
  port.postgres(
    load: fn(db, c) {
      use _ <- result.try(
        port.one(db, fn(db) {
          pog.query("SELECT pg_sleep(0.2)::text") |> pog.execute(db)
        }),
      )
      rooms.load(db, c)
    },
    save: rooms.save,
  )
}

fn limits(pool: Pool) -> Nil {
  emptied(pool)
  elsewhere(pool, "UPDATE hotel.rooms SET taken = places")
  let events = process.new_subject()
  let #(app, s) = opened(pool, slow())
  let s = installed.observed(s, process.send(events, _))
  let ask = fn(s) { runtime.submit(s, "slow", app.take, #("small", "a")) }
  // The first attempt breaks the rule within the limit, and the second one
  // does not get that far.
  let assert Error(error.Busy) =
    ask(runtime.within(s, duration.milliseconds(300)))
  let assert Ok(Called(ending: telemetry.Busy, attempts: 2, conflicts:, ..)) =
    process.receive(events, 1000)
  let assert True = conflicts == quiet
  let assert #(0, 4, #(0, 0, 0)) = left(pool)
  // Its ID is unused, and with more time it has its answer.
  let assert Ok(#(_, Refused("full of 0"))) = ask(s)

  // A worker's call: nothing begins after `begin`, also not the second attempt.
  let schema = p.Schema("hotel", [], 1)
  let ran = process.new_subject()
  let worker = fn(begin, run) {
    let call =
      sql.call(
        pog.named_connection(pool),
        schema,
        sql.Pace(..sql.worker, begin:),
        meter.new(False),
      )
    let ended =
      sql.serial(call, fn(tx) {
        let n = list.length(drained(ran)) + 1
        list.each(list.repeat(Nil, n), process.send(ran, _))
        run(tx, n)
      })
    #(ended, list.length(drained(ran)))
  }
  let assert #(Error(error.Busy), 1) =
    worker(100, fn(tx, _) {
      process.sleep(150)
      sql.undo(tx)
    })
  // Ten attempts are lost to contention, and one more was the broken one.
  let assert #(Error(error.Busy), 11) =
    worker(5000, fn(tx, n) {
      case n {
        3 -> sql.undo(tx)
        _ -> sql.contend(sql.Serialization)
      }
    })
  let assert #(Error(error.Busy), 10) =
    worker(5000, fn(_, _) { sql.contend(sql.Serialization) })
  // One that waited for a lock counts as two, also as the last one.
  let assert #(Error(error.Busy), 5) =
    worker(5000, fn(_, _) { sql.contend(sql.Lock) })
  let assert #(Error(error.Busy), 6) =
    worker(5000, fn(_, n) {
      case n {
        1 -> sql.contend(sql.Serialization)
        _ -> sql.contend(sql.Lock)
      }
    })
  Nil
}

fn events(pool: Pool) -> Nil {
  let events = process.new_subject()
  let #(app, s) = opened(pool, rooms.recorded(rooms.postgres()))
  let s = installed.observed(s, process.send(events, _))
  let ends = fn(id, seat) {
    let _ = runtime.submit(s, id, app.take, #("small", seat))
    let assert Ok(Called(ending:, attempts:, conflicts:, ..)) =
      process.receive(events, 1000)
    let assert True = conflicts == quiet
    #(ending, attempts)
  }
  emptied(pool)
  let assert #(telemetry.Accepted, 1) = ends("one", "a")
  let assert #(RefusedBy("room_not_full"), 2) = ends("two", "b")
  let assert #(RefusedBy("seat_free"), 2) = ends("three", "a")
  let assert #(telemetry.Repeated, 1) = ends("two", "b")
  elsewhere(pool, "UPDATE hotel.house SET open = false")
  let assert #(telemetry.Refused, 1) = ends("four", "c")
  elsewhere(pool, "UPDATE hotel.house SET open = true")
  use_named([])
  let assert #(telemetry.Failed("constraint room_not_full"), 1) =
    ends("five", "d")
  // The name is the application's own, and may be any text.
  let renamed = fn(from, to) {
    elsewhere(
      pool,
      "ALTER TABLE hotel.rooms RENAME CONSTRAINT \""
        <> from
        <> "\" TO \""
        <> to
        <> "\"",
    )
  }
  renamed("room_not_full", "Mrs Smith")
  use_named([#("Mrs Smith", "full")])
  let assert #(RefusedBy(""), 2) = ends("five", "d")
  renamed("Mrs Smith", "room_not_full")
  use_named(both)
}

fn delivered(pool: Pool) -> Nil {
  // The worker decides in processes of its own.
  let working = fn(named) {
    emptied(pool)
    let app = rooms.new(rooms.postgres(), named)
    let s = installed.open(app.definition, pool)
    let assert Ok(#(_, Accepted(1))) =
      runtime.submit(s, "one", app.take, #("small", "a"))
    let assert Ok(#(_, Accepted(Nil))) =
      runtime.submit(s, "ask", app.ask, #("small", "b"))
    let assert Ok([ticket]) = runtime.ready(s, 10)
    let assert Ok(worker) = runtime.start(s, duration.milliseconds(5))
    #(s, runtime.id(ticket), fn() {
      let assert Ok(Nil) = runtime.stop(worker.data)
      Nil
    })
  }
  let #(s, item, stop) = working(fn() { both })
  let assert Some(Recorded("take", Refused("full of 1"))) = done(s, item, 200)
  stop()
  let assert #(1, 1, #(3, 3, 0)) = left(pool)
  let #(s, item, stop) = working(fn() { [] })
  let assert None = done(s, item, 200)
  stop()
  let assert Ok([stuck]) = runtime.quarantined(s, 2)
  let assert True = stuck.id == item && stuck.failures == 3
  let assert #(1, 1, #(2, 2, 1)) = left(pool)

  // The receiver of a link refuses so, and the source's item is done.
  emptied(pool)
  over_links(pool)
}

/// What was recorded of the item, or None once it is paused.
fn done(s: Store(Postgres), item: String, tries: Int) {
  case runtime.audit_delivery(s, item), runtime.quarantined(s, 2) {
    Ok(Some(audit)), _ -> Some(audit.recorded)
    _, Ok([_]) -> None
    _, _ if tries > 0 -> {
      process.sleep(50)
      done(s, item, tries - 1)
    }
    _, other -> panic as { "neither done nor paused: " <> string.inspect(other) }
  }
}

/// The asker with both links to `take`, whose decision names these.
fn linked(pool: Pool, named: List(rooms.Named)) {
  let asker = pair.asker()
  // The turn of a link runs in a process of its own.
  let app = rooms.new(rooms.postgres(), fn() { named })
  let there = installed.open(app.definition, pool)
  let seat = fn(name) { #("small", name) }
  let request =
    link.request(
      from: asker.questions,
      to: app.take,
      command: seat,
      reply: asker.told,
      with: fn(name, outcome) { #(name, string.inspect(outcome)) },
    )
  let forward = link.forward(from: asker.news, to: app.take, command: seat)
  let here = installed.open(asker.definition, pool)
  let assert Ok(here) = runtime.link(here, request, to: there)
  let assert Ok(here) = runtime.link(here, forward, to: there)
  #(asker, here, there)
}

fn over_links(pool: Pool) -> Nil {
  installed.execute(
    pool,
    "TRUNCATE asker.shire_journal, asker.shire_instances, asker.shire_pending, asker.shire_links",
  )
  let #(app, s) = opened(pool, rooms.postgres())
  let assert Ok(#(_, Accepted(1))) =
    runtime.submit(s, "one", app.take, #("small", "a"))
  let #(asker, here, there) = linked(pool, both)
  let #(_, bare, _) = linked(pool, [])
  list.each([#(asker.ask, "b"), #(asker.tell, "c")], fn(sent) {
    let assert Ok(#(_, Accepted(Nil))) =
      runtime.submit(here, sent.1, sent.0, sent.1)
    // The control: the fault leaves the item.
    let assert Ok([ticket]) = runtime.ready(bare, 10)
    let assert Error(error.Unacknowledged(error.Rejected(_))) =
      runtime.deliver(bare, ticket)
    let assert Ok([ticket]) = runtime.ready(here, 10)
    let assert Ok(#(_, Recorded(_, Refused("")))) =
      runtime.deliver(here, ticket)
    let assert Ok([]) = runtime.ready(here, 10)
    let id = "shire:asker:" <> runtime.id(ticket)
    let assert Ok(Some(audit)) = runtime.audit(there, id)
    let assert Refused("full of 1") = audit.recorded.outcome
  })
  // The request brought the refusal back.
  let assert 1 =
    installed.number(
      pool,
      "SELECT count(*) FROM asker.shire_journal WHERE machine = 'told'",
    )
  Nil
}

fn agreed(pool: Pool) -> Nil {
  let compared = fn(port: TakePort(Memory(House)), steps) {
    emptied(pool)
    let app = rooms.new(rooms.recorded(rooms.postgres()), rooms.named)
    let model = rooms.new(rooms.recorded(port), rooms.named)
    conformance.run(
      postgres: side(
        runtime.checked(installed.open(app.definition, pool)),
        fn(_) { house(pool) },
        steps(app.take, app.ask),
      ),
      memory: side(
        runtime.checked(runtime.memory(model.definition, rooms.house())),
        runtime.data,
        steps(model.take, model.ask),
      ),
    )
  }
  let steps = fn(take, ask) {
    [
      call("one", take, #("small", "a")),
      call("two", take, #("small", "b")),
      call("two", take, #("small", "b")),
      call("again", take, #("small", "a")),
      call("owed", take, #("small", "later")),
      call("large", take, #("large", "later")),
      call("pair", take, #("small", "pair")),
      call("ask", ask, #("small", "c")),
      deliver(within: duration.milliseconds(1000)),
    ]
  }
  let told = compared(rooms.memory(), steps)
  let assert Ok([
    "accepted 1",
    "refused \"full of 1\"",
    "refused \"full of 1\"",
    "refused \"taken of 1\"",
    "refused \"full of 1\"",
    "owed",
    "refused \"full of 1\"",
    "accepted Nil",
    "refused \"full of 1\"",
  ]) = told
    as string.inspect(told)
  let differs = fn(told, texts) {
    let assert Error(report) = told as string.inspect(told)
    use text <- list.each(texts)
    let assert True = string.contains(report, text) as report
  }
  compared(rooms.unkept(), steps)
  |> differs(["at two:", "PostgreSQL: refused", "memory:     accepted 2"])
  let renamed = fn(name) {
    port.constrained(rooms.unkept(), by: fn(house) {
      rooms.broken(house) |> result.replace_error(name)
    })
  }
  compared(renamed("room_is_full"), steps)
  |> differs(["at two:", "memory:     failed Constraint(\"room_is_full\")"])
  // The refusals say the same, and only the receipt tells the constraints
  // apart.
  use_named([#("room_not_full", "no"), #("seat_free", "no")])
  compared(renamed("seat_free"), steps)
  |> differs(["at two:", "the receipt", "room_not_full", "seat_free"])
  // Without names both end with the fault.
  use_named([])
  let told =
    compared(rooms.memory(), fn(take, _) {
      [
        call("one", take, #("small", "a")),
        call("two", take, #("small", "b")),
        call("ghost", take, #("large", "ghost"))
          |> only_postgres(fails: Constraint("guest_known")),
      ]
    })
  let assert Ok([
    "accepted 1",
    "failed Constraint(\"room_not_full\")",
    "failed Constraint(\"guest_known\") on PostgreSQL alone",
  ]) = told
    as string.inspect(told)
  use_named(both)
}

/// What the tables hold.
fn house(pool: Pool) -> House {
  let db = pog.named_connection(pool)
  use house, room <- list.fold(rooms.places, dict.new())
  let assert Ok(seats) = rooms.seated(db, room.0)
  dict.insert(house, room.0, #(room.1, seats.rows))
}
