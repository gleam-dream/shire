//// Turn time on PostgreSQL, run by `postgres_check`. The database stamps
//// each turn with its own clock: sequential turns on one instance record
//// non-decreasing times close to `runtime.now`, work that is not yet due is
//// refused as too early, and an outlet receiver gets the stamped time.

import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/time/duration
import gleam/time/timestamp
import installed
import pog
import shire/codec
import shire/context
import shire/error
import shire/internal/engine
import shire/internal/moment
import shire/port
import shire/runtime
import shire/workflow

type Clocks {
  Clocks(
    definition: context.Definition(port.Postgres),
    stamp: workflow.Address(#(String, Int), Int, Nil),
    published: workflow.Outlet(Int),
  )
}

// The answer is the turn's time. A positive delay arms a follow-up that many
// milliseconds after the turn; a negative one publishes the turn's time.
fn clocks() -> Clocks {
  let ctx = context.rooted("clocks", codec.text) |> context.revision(1)
  let #(ctx, published) = workflow.outlet(ctx, "published", codec.integer)
  let #(ctx, stamp) =
    workflow.at(
      ctx,
      "stamp",
      command: codec.pair(codec.text, codec.integer),
      key: fn(c) { c.0 },
      answer: codec.integer,
      refusal: codec.unit,
    )
  let #(ctx, later) = workflow.deadline(ctx, "later", of: stamp, to: stamp)
  let stamping =
    workflow.define(
      stamp,
      turns(),
      decide: fn(_, _, _, now) { workflow.Accept(moment.unix(now), Nil) },
      evolve: fn(n, _) { n + 1 },
      react: fn(s, now) {
        let c: #(String, Int) = s.command
        case c.1 {
          0 -> []
          delay if delay > 0 -> [
            workflow.arm(
              later,
              #(c.0, 0),
              // The least that a `Timestamp` can be later.
              due: timestamp.add(now, duration.milliseconds(delay))
                |> timestamp.add(duration.nanoseconds(1)),
            ),
          ]
          _ -> [workflow.publish(published, moment.unix(now))]
        }
      },
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(stamping)
    |> context.build
  Clocks(definition, stamp, published)
}

/// How many turns the key had.
fn turns() -> port.Port(port.Postgres, #(String, Int), Int, Nil, Nil) {
  port.postgres(
    load: fn(db, c: #(String, Int)) {
      use n <- result.map(
        port.optional(db, fn(db) {
          pog.query("SELECT n FROM clocks.turns WHERE id = $1")
          |> pog.parameter(pog.text(c.0))
          |> pog.returning(d.at([0], d.int))
          |> pog.execute(db)
        }),
      )
      #(option.unwrap(n, 0), Nil)
    },
    save: fn(db, s) {
      use db <- port.wrote(db, rows: 1)
      pog.query(
        "INSERT INTO clocks.turns (id, n) VALUES ($1, $2)
          ON CONFLICT (id) DO UPDATE SET n = excluded.n",
      )
      |> pog.parameter(pog.text(s.command.0))
      |> pog.parameter(pog.int(s.after))
      |> pog.execute(db)
    },
  )
}

pub fn run(pool: process.Name(pog.Message)) -> Nil {
  installed.new(pool, "clocks", 1, [
    "CREATE TABLE clocks.turns (id text PRIMARY KEY, n bigint NOT NULL)",
  ])
  let app = clocks()
  let db = runtime.checked(installed.open(app.definition, pool))
  sequential(db, app)
  too_early(db, app)
  outlet(db, app)
}

fn turn_time(db: runtime.Store(port.Postgres), id: String) -> Int {
  let assert Ok(Some(audit)) = runtime.audit(db, id)
  moment.unix(audit.time)
}

// Each turn's answer is the time it saw, and its journal row records it.
fn sequential(db: runtime.Store(port.Postgres), app: Clocks) -> Nil {
  let assert Ok(before) = runtime.now(db)
  let ids =
    int.range(from: 0, to: 40, with: [], run: fn(acc, i) {
      ["turn-" <> int.to_string(i), ..acc]
    })
    |> list.reverse
  list.each(ids, fn(id) {
    let assert Ok(#(_, runtime.Accepted(seen))) =
      runtime.submit(db, id, app.stamp, #("one", 0))
    let assert True = seen == turn_time(db, id)
  })
  let assert Ok(after) = runtime.now(db)
  let moments = list.map(ids, turn_time(db, _))
  let assert True = moments == list.sort(moments, int.compare)
  let assert True =
    list.all(moments, fn(m) {
      moment.unix(before) <= m && m <= moment.unix(after)
    })
    as "turn times lie between the clock readings around them"
  io.println(
    "postgres: 40 sequential turns on one instance recorded non-decreasing database times between the clock readings around them",
  )
}

// A ticket for work armed a minute ahead is refused, and stays pending. Its
// due time is the first whole millisecond that is not before the one asked for.
fn too_early(db: runtime.Store(port.Postgres), app: Clocks) -> Nil {
  let assert Ok(#(_, runtime.Accepted(armed))) =
    runtime.submit(db, "arm-early", app.stamp, #("early", 60_000))
  let assert Ok([]) = runtime.ready(db, 10)
  let assert Ok([ticket]) = engine.upcoming(db, 10)
  let assert True = runtime.due(ticket) == moment.timestamp(armed + 60_001)
  let assert Error(error.TooEarly) = runtime.deliver(db, ticket)
  let assert Ok([still]) = engine.upcoming(db, 10)
  let assert True = still == ticket
  let assert Ok(None) = runtime.audit_delivery(db, runtime.id(ticket))
  io.println(
    "postgres: a ticket a minute from due was refused as too early and stayed pending",
  )
}

// The receiver gets the time of the turn that forwards the message: after
// the publishing turn, before the delivery's own recorded turn.
fn outlet(db: runtime.Store(port.Postgres), app: Clocks) -> Nil {
  let received = process.new_subject()
  let assert Ok(db) =
    runtime.connect(
      db,
      app.published,
      one_at_a_time_by: fn(_) { "" },
      to: fn(id, published, time) {
        process.send(received, #(id, published, time))
        Ok(Nil)
      },
    )
  let assert Ok(#(_, runtime.Accepted(turn))) =
    runtime.submit(db, "publish", app.stamp, #("outlet", -1))
  let assert Ok([ticket]) = runtime.ready(db, 10)
  let assert Ok(#(_, runtime.Recorded("published", runtime.Accepted("")))) =
    runtime.deliver(db, ticket)
  let assert Ok(#(_, published, time)) = process.receive(received, 1000)
  let assert True = published == turn
  let assert Ok(Some(delivery)) = runtime.audit_delivery(db, runtime.id(ticket))
  let assert True =
    turn <= moment.unix(time) && moment.unix(time) <= moment.unix(delivery.time)
    as "the receiver got a time between the publishing and delivering turns"
  io.println(
    "postgres: an outlet receiver got the database time of the turn that forwarded it",
  )
}
