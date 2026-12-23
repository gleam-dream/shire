//// Two releases of one context on the same schema, each with its own ports
//// and tables. From the moment a release's migration commits, every handle
//// and worker of the other release refuses every transaction, and nothing
//// it refused is recorded, consumed or counted; before that moment, and
//// again after the migration's down, it serves. Covers an inbound
//// reference, a rule over a value, a renamed tag, a running worker, and
//// releases that commit, roll back, fail and stall. Copies of one release
//// serve together throughout.

import check
import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/time/duration
import pog
import releases
import shire/codec
import shire/context
import shire/error
import shire/port.{type Db, type Port, type Postgres, type Writing}
import shire/runtime
import shire/workflow.{type Address}
import timing

pub fn main() -> Nil {
  // Two releases never share a pool, as two nodes do not.
  let old = check.connect()
  let new = check.connect()
  inbound(old, new)
  capped(old, new)
  tones(old, new)
  worker(old, new)
  in_flight(old, new)
  undone(old, new)
}

type Name =
  process.Name(pog.Message)

type Store =
  runtime.Store(Postgres)

fn text_query(db: pog.Connection, query: String, id: String) {
  pog.query(query)
  |> pog.parameter(pog.text(id))
  |> pog.returning(d.at([0], d.string))
  |> pog.execute(db)
}

fn write(
  db: Db(Writing),
  query: String,
  values: List(pog.Value),
) -> Result(Nil, port.Failure) {
  use db <- port.wrote(db, rows: 1)
  list.fold(values, pog.query(query), pog.parameter)
  |> pog.execute(db)
}

/// Every operation of a store is refused, and it cannot open again.
fn fenced(
  definition: context.Definition(Postgres),
  store: Store,
  pool: Name,
) -> Nil {
  let assert Error(error.SchemaChanged) = runtime.ready(store, 10)
  let assert Error(error.SchemaChanged) = runtime.backlog(store)
  let assert Error(error.SchemaChanged) = runtime.quarantined(store, 10)
  let assert Error(error.SchemaChanged) = runtime.resume(store, "work:none")
  let assert Error(error.SchemaChanged) = runtime.audit(store, "none")
  let assert Error(error.SchemaChanged) =
    runtime.audit_delivery(store, "work:none")
  let assert Error(error.SchemaChanged) = runtime.replay(store, "none")
  let assert Error(error.SchemaChanged) =
    runtime.prune_traces(store, duration.milliseconds(1), 1)
  let assert Error(error.SchemaChanged) = runtime.now(store)
  let assert Error(error.SchemaChanged) = runtime.read(store, fn(_) { Ok(Nil) })
  let assert Error(error.SchemaChanged) = runtime.open(definition, pool)
  Nil
}

// --- An inbound reference --------------------------------------------------

type Items {
  Items(
    definition: context.Definition(Postgres),
    place: Address(String, Nil, Nil),
    drop: Address(String, Nil, String),
    retire: Address(String, Nil, Nil),
    claim: Address(#(String, String), Nil, Nil),
    unclaim: Address(#(String, String), Nil, Nil),
    notices: workflow.Outlet(String),
  )
}

/// Whether a row exists.
fn present(
  table: String,
  key: fn(c) -> String,
  insert: fn(Db(Writing), c) -> Result(Nil, port.Failure),
) -> Port(Postgres, c, Bool, Nil, Bool) {
  port.postgres(
    load: fn(db, c) {
      use found <- result.map(
        port.optional(db, text_query(
          _,
          "SELECT id FROM " <> table <> " WHERE id=$1",
          key(c),
        )),
      )
      #(option.is_some(found), Nil)
    },
    save: fn(db, s) {
      case s.before, s.after {
        False, True -> insert(db, s.command)
        True, False ->
          write(db, "DELETE FROM " <> table <> " WHERE id=$1", [
            pog.text(key(s.command)),
          ])
        _, _ -> Ok(Nil)
      }
    },
  )
}

fn set(
  address: Address(c, Nil, Nil),
  rows: Port(Postgres, c, Bool, Nil, Bool),
  to: Bool,
) {
  workflow.define(
    address,
    rows,
    decide: fn(_, _, _, _) { workflow.Accept(Nil, to) },
    evolve: fn(_, after) { after },
    react: fn(_, _) { [] },
  )
}

const no_claims = "SELECT ''::text WHERE $1::text IS NULL"

const claims = "SELECT id FROM safety_items.claims WHERE item=$1"

/// The first release places, drops and retires items; retiring queues a drop
/// and publishes a notice. The second adds claims, whose rows refer to an
/// item, and does not drop an item that is claimed.
fn items(second: Bool) -> Items {
  let ctx =
    context.rooted("safety_items", codec.text)
    |> context.revision(case second {
      False -> 0
      True -> 1
    })
  let same = fn(id) { id }
  let #(ctx, place) =
    workflow.at(
      ctx,
      "place",
      command: codec.text,
      key: same,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, drop) =
    workflow.at(
      ctx,
      "drop",
      command: codec.text,
      key: same,
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, retire) =
    workflow.at(
      ctx,
      "retire",
      command: codec.text,
      key: same,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, notices) = workflow.outlet(ctx, "notice", codec.text)
  let item = {
    use db, id <- present("safety_items.items", same)
    write(db, "INSERT INTO safety_items.items (id) VALUES ($1)", [pog.text(id)])
  }
  let claimed = case second {
    False -> no_claims
    True -> claims
  }
  let dropping =
    workflow.define(
      drop,
      port.postgres(
        load: fn(db, id) {
          port.rows(db, text_query(_, claimed, id))
          |> result.map(fn(found) { #(Nil, found != []) })
        },
        save: fn(db, s) {
          write(db, "DELETE FROM safety_items.items WHERE id=$1", [
            pog.text(s.command),
          ])
        },
      ),
      decide: fn(_, claimed, _, _) {
        case claimed {
          True -> workflow.Refuse("claimed")
          False -> workflow.Accept(Nil, Nil)
        }
      },
      evolve: fn(_, _) { Nil },
      react: fn(_, _) { [] },
    )
  let retiring =
    workflow.define(
      retire,
      port.none(),
      decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react: fn(s, _) {
        [workflow.send(drop, s.command), workflow.publish(notices, s.command)]
      },
    )
  let ctx =
    ctx
    |> context.workflow(set(place, item, True))
    |> context.workflow(dropping)
    |> context.workflow(retiring)
  let first_of = fn(c: #(String, String)) { c.0 }
  let #(later, claim) =
    workflow.at(
      ctx,
      "claim",
      command: codec.pair(codec.text, codec.text),
      key: first_of,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(later, unclaim) =
    workflow.at(
      later,
      "unclaim",
      command: codec.pair(codec.text, codec.text),
      key: first_of,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let rows = {
    use db, c: #(String, String) <- present("safety_items.claims", first_of)
    write(db, "INSERT INTO safety_items.claims (id,item) VALUES ($1,$2)", [
      pog.text(c.0),
      pog.text(c.1),
    ])
  }
  let later =
    later
    |> context.workflow(set(claim, rows, True))
    |> context.workflow(set(unclaim, rows, False))
  let assert Ok(definition) =
    context.build(case second {
      False -> ctx
      True -> later
    })
  Items(definition, place, drop, retire, claim, unclaim, notices)
}

pub fn inbound(old: Name, new: Name) -> Nil {
  let db = pog.named_connection(new)
  releases.install(db, "safety_items", [
    "CREATE TABLE $s.items (id text PRIMARY KEY)",
  ])
  let v1 = items(False)
  let called = process.new_subject()
  let assert Ok(h1) = runtime.open(v1.definition, old)
  let assert Ok(h1) =
    runtime.connect(
      h1,
      v1.notices,
      one_at_a_time_by: fn(_) { "" },
      to: fn(_, id, _) {
        process.send(called, id)
        Ok(Nil)
      },
    )
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(h1, "place-a", v1.place, "a")
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(h1, "retire-a", v1.retire, "a")
  // The first release prefetches the drop and the notice.
  let tickets = timing.ready(h1, 2, 10)
  let assert Ok(drop) = list.find(tickets, is(_, "drop"))
  let assert Ok(notice) = list.find(tickets, is(_, "notice"))
  let v2 = items(True)
  // The code of a release does not open before its migration.
  let assert Error(error.SchemaChanged) = runtime.open(v2.definition, new)
  releases.release(db, "safety_items", 0, 1, [
    "CREATE TABLE $s.claims (id text PRIMARY KEY, item text NOT NULL REFERENCES $s.items (id))",
  ])
  let assert Ok(h2) = runtime.open(v2.definition, new)
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(h2, "claim-c", v2.claim, #("c", "a"))
  let assert Error(error.SchemaChanged) =
    runtime.submit(h1, "drop-old", v1.drop, "a")
  let assert Error(error.SchemaChanged) = runtime.deliver(h1, drop)
  // Its receiver is not called either.
  let assert Error(error.SchemaChanged) = runtime.deliver(h1, notice)
  let assert Error(Nil) = process.receive(called, 0)
  // Not even a duplicate answers from its receipt.
  let assert Error(error.SchemaChanged) =
    runtime.submit(h1, "place-a", v1.place, "a")
  fenced(v1.definition, h1, old)
  // The ID stayed unused and both tickets pending.
  let assert Ok(None) = runtime.audit(h2, "drop-old")
  let assert Ok(runtime.Backlog(pending: 2, due: 2, paused: 0, oldest_due: _)) =
    runtime.backlog(h2)
  // The second release delivers the drop once, with a durable refusal.
  let assert Ok(again) =
    timing.ready(h2, 2, 10)
    |> list.find(fn(t) { runtime.id(t) == runtime.id(drop) })
  let assert Ok(#(_, runtime.Recorded("drop", runtime.Refused("claimed")))) =
    runtime.deliver(h2, again)
  let assert Ok(runtime.Backlog(pending: 1, ..)) = runtime.backlog(h2)
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(h2, "unclaim-c", v2.unclaim, #("c", "a"))
  let assert Ok(#(_, runtime.Recorded("drop", runtime.Refused("claimed")))) =
    runtime.deliver(h2, again)
  let assert 1 = releases.number(db, "SELECT count(*) FROM safety_items.items")
  // The ID the first release could not use is free for the second.
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(h2, "drop-old", v2.drop, "a")
  let assert 0 = releases.number(db, "SELECT count(*) FROM safety_items.items")
  // Control: a separately built copy of the release serves beside it.
  let copy = items(True)
  let assert Ok(beside) = runtime.open(copy.definition, old)
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(beside, "place-b", copy.place, "b")
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(h2, "place-c", v2.place, "c")
  io.println(
    "Inbound reference: the older release was refused every operation, called no receiver and consumed nothing; the newer one delivered its ticket once",
  )
}

fn is(ticket: runtime.Ticket, name: String) -> Bool {
  runtime.workflow(ticket) == name
}

// --- A rule over a value ---------------------------------------------------

type Totals {
  Totals(
    definition: context.Definition(Postgres),
    propose: Address(#(String, Int), Nil, Nil),
  )
}

/// Writes the number it is given unless it is over the cap. `loaded` runs
/// inside each turn, after its load.
fn totals(
  schema: String,
  revision: Int,
  cap: Int,
  loaded: fn() -> Nil,
) -> Totals {
  let ctx = context.new(schema) |> context.revision(revision)
  let #(ctx, propose) =
    workflow.apart(
      ctx,
      "propose",
      identity: codec.text,
      command: codec.pair(codec.text, codec.integer),
      key: fn(c) { c.0 },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let rows =
    port.postgres(
      load: fn(db, c: #(String, Int)) {
        use found <- result.map(
          port.optional(db, fn(db) {
            pog.query("SELECT n FROM " <> schema <> ".totals WHERE id=$1")
            |> pog.parameter(pog.text(c.0))
            |> pog.returning(d.at([0], d.int))
            |> pog.execute(db)
          }),
        )
        loaded()
        #(found, Nil)
      },
      save: fn(db, s) {
        write(
          db,
          "INSERT INTO "
            <> schema
            <> ".totals (id,n) VALUES ($1,$2) ON CONFLICT (id) DO UPDATE SET n=excluded.n",
          [pog.text(s.command.0), pog.int(option.unwrap(s.after, 0))],
        )
      },
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        propose,
        rows,
        decide: fn(_, _, c: #(String, Int), _) {
          case c.1 > cap {
            True -> workflow.Refuse(Nil)
            False -> workflow.Accept(Nil, c.1)
          }
        },
        evolve: fn(_: Option(Int), n) { Some(n) },
        react: fn(_, _) { [] },
      ),
    )
    |> context.build
  Totals(definition, propose)
}

const totals_table =
  "CREATE TABLE $s.totals (id text PRIMARY KEY, n bigint NOT NULL)"

const uncapped = 1000

fn nothing() -> Nil {
  Nil
}

/// The next release's migration, after which `old` is refused 11 under `id`
/// without using it, and the next release refuses it by its own rule.
fn cut_over(
  db: pog.Connection,
  old: #(Totals, Store, Name),
  next: Totals,
  to: #(Int, Name),
  id: String,
) -> Store {
  let schema = "safety_cap"
  releases.release(db, schema, to.0 - 1, to.0, [])
  let #(before, store, pool) = old
  let assert Error(error.SchemaChanged) =
    runtime.submit(store, id, before.propose, #(id, 11))
  fenced(before.definition, store, pool)
  let assert Ok(fresh) = runtime.open(next.definition, to.1)
  let assert Ok(None) = runtime.audit(fresh, id)
  let assert Ok(#(_, runtime.Refused(Nil))) =
    runtime.submit(fresh, id, next.propose, #(id, 11))
  fresh
}

pub fn capped(old: Name, new: Name) -> Nil {
  let db = pog.named_connection(new)
  let schema = "safety_cap"
  releases.install(db, schema, [totals_table])
  let plain = totals(schema, 0, uncapped, nothing)
  let assert Ok(h0) = runtime.open(plain.definition, old)
  // Control: without a cap, 11 is accepted.
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(h0, "before", plain.propose, #("before", 11))
  // A cap of 10, then of 5. The tables and formats are the same in all
  // three: only the number tells the releases apart.
  let ten = totals(schema, 1, 10, nothing)
  let h1 = cut_over(db, #(plain, h0, old), ten, #(1, new), "stale-1")
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(h1, "nine", ten.propose, #("nine", 9))
  let five = totals(schema, 2, 5, nothing)
  let h2 = cut_over(db, #(ten, h1, new), five, #(2, old), "stale-2")
  let assert Ok(#(_, runtime.Refused(Nil))) =
    runtime.submit(h2, "six", five.propose, #("six", 6))
  let assert 2 = releases.number(db, "SELECT count(*) FROM safety_cap.totals")
  // Half a release: the number without the migration, then the migration
  // without the number.
  let three = totals(schema, 3, 5, nothing)
  let assert Error(error.SchemaChanged) = runtime.open(three.definition, new)
  releases.release(db, schema, 2, 3, [])
  let assert Error(error.SchemaChanged) = runtime.open(five.definition, new)
  let assert Ok(_) = runtime.open(three.definition, new)
  io.println(
    "Rule: a new cap and then a tighter one each refused the older release's open handle, and half a release did not open",
  )
}

// --- A renamed tag ---------------------------------------------------------

type Painted {
  Painted(
    definition: context.Definition(Postgres),
    paint: Address(String, Nil, String),
  )
}

/// Writes its release's only tag, and faults on a row with another one.
fn painted(revision: Int, tag: String) -> Painted {
  let ctx = context.new("safety_tones") |> context.revision(revision)
  let #(ctx, paint) =
    workflow.apart(
      ctx,
      "paint",
      identity: codec.text,
      command: codec.text,
      key: fn(id) { id },
      answer: codec.unit,
      refusal: codec.text,
    )
  let rows =
    port.postgres(
      load: fn(db, id) {
        use found <- result.try(
          port.optional(db, text_query(
            _,
            "SELECT tone FROM safety_tones.notes WHERE id=$1",
            id,
          )),
        )
        case found {
          Some(other) if other != tag -> Error(port.unexpected("tone " <> other))
          _ -> Ok(#(found, Nil))
        }
      },
      save: fn(db, s) {
        write(
          db,
          "INSERT INTO safety_tones.notes (id,tone) VALUES ($1,$2) ON CONFLICT (id) DO UPDATE SET tone=excluded.tone",
          [pog.text(s.command), pog.text(tag)],
        )
      },
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        paint,
        rows,
        decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
        evolve: fn(_, _) { Some(tag) },
        react: fn(_, _) { [] },
      ),
    )
    |> context.build
  Painted(definition, paint)
}

pub fn tones(old: Name, new: Name) -> Nil {
  let db = pog.named_connection(new)
  releases.install(db, "safety_tones", [
    "CREATE TABLE $s.notes (id text PRIMARY KEY, tone text NOT NULL)",
  ])
  let blue = painted(0, "blue")
  let assert Ok(h) = runtime.open(blue.definition, old)
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(h, "paint-n1", blue.paint, "n1")
  let green = painted(1, "green")
  // A release that fails after its rename changes nothing: the first release
  // keeps serving and the second does not open.
  let convert = "UPDATE $s.notes SET tone='green' WHERE tone='blue'"
  let assert Error(_) =
    releases.apply(db, "safety_tones", 0, 1, [
      convert,
      "ALTER TABLE $s.absent ADD COLUMN x int",
    ])
  let assert Error(error.SchemaChanged) = runtime.open(green.definition, new)
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(h, "paint-n2", blue.paint, "n2")
  releases.release(db, "safety_tones", 0, 1, [convert])
  // The older writer cannot put its tag back beside the converted rows.
  let assert Error(error.SchemaChanged) =
    runtime.submit(h, "paint-n3", blue.paint, "n3")
  let assert Ok(fresh) = runtime.open(green.definition, new)
  let assert Ok(None) = runtime.audit(fresh, "paint-n3")
  list.each(["n1", "n2", "n3"], fn(id) {
    let assert Ok(#(_, runtime.Accepted(Nil))) =
      runtime.submit(fresh, "green-" <> id, green.paint, id)
  })
  io.println(
    "Renamed tag: a failed release changed nothing, and after the next one no row got the older tag",
  )
}

// --- A running worker ------------------------------------------------------

type Queue {
  Queue(
    definition: context.Definition(Postgres),
    fill: Address(Int, Nil, Nil),
    done: process.Subject(Int),
  )
}

/// `fill` queues that many items, and each item's turn writes which release
/// took it. They all belong to one instance, so a worker takes a page of
/// them one after another.
fn queue(revision: Int) -> Queue {
  let done = process.new_subject()
  let ctx = context.new("safety_queue") |> context.revision(revision)
  let #(ctx, item) =
    workflow.apart(
      ctx,
      "item",
      identity: codec.unit,
      command: codec.integer,
      key: fn(_) { Nil },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, fill) =
    workflow.apart(
      ctx,
      "fill",
      identity: codec.unit,
      command: codec.integer,
      key: fn(_) { Nil },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        item,
        port.postgres(
          load: fn(_, _) {
            process.sleep(20)
            Ok(#(Nil, Nil))
          },
          save: fn(db, s) {
            write(db, "INSERT INTO safety_queue.done (n,by) VALUES ($1,$2)", [
              pog.int(s.command),
              pog.int(revision),
            ])
          },
        ),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
        evolve: fn(_, _) { Nil },
        react: fn(s, _) {
          process.send(done, s.command)
          []
        },
      ),
    )
    |> context.workflow(
      workflow.define(
        fill,
        port.none(),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
        evolve: fn(_, _) { Nil },
        react: fn(s, _) {
          list.repeat(Nil, 12)
          |> list.index_map(fn(_, i) { workflow.send(item, s.command + i) })
        },
      ),
    )
    |> context.build
  Queue(definition, fill, done)
}

fn taken(db: pog.Connection, by: Int) -> Int {
  releases.number(
    db,
    "SELECT count(*) FROM safety_queue.done WHERE by=" <> int.to_string(by),
  )
}

/// Items pending, and those with a failure counted.
fn waiting(db: pog.Connection) -> #(Int, Int) {
  #(
    releases.number(db, "SELECT count(*) FROM safety_queue.shire_pending"),
    releases.number(
      db,
      "SELECT count(*) FROM safety_queue.shire_pending WHERE failures>0 OR paused",
    ),
  )
}

fn settled(db: pog.Connection, tries: Int) -> Nil {
  case waiting(db), tries {
    #(0, _), _ -> Nil
    _, 0 -> panic as "the queue did not drain"
    _, _ -> {
      process.sleep(20)
      settled(db, tries - 1)
    }
  }
}

pub fn worker(old: Name, new: Name) -> Nil {
  let db = pog.named_connection(new)
  releases.install(db, "safety_queue", [
    "CREATE TABLE $s.done (n bigint PRIMARY KEY, by bigint NOT NULL)",
  ])
  let v1 = queue(0)
  let v2 = queue(1)
  let assert Ok(h1) = runtime.open(v1.definition, old)
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(h1, "fill-1", v1.fill, 100)
  let assert Ok(first) = runtime.start(h1, duration.milliseconds(20))
  // The first worker holds a page of twelve and has started on it.
  let assert Ok(_) = process.receive(v1.done, 5000)
  let assert Ok(_) = process.receive(v1.done, 5000)
  releases.release(db, "safety_queue", 0, 1, [])
  let before = taken(db, 0)
  let assert True = before >= 1 && before < 12
  process.sleep(400)
  // It took nothing after the release, and counted nothing.
  let assert True = taken(db, 0) == before
  let assert True = waiting(db) == #(12 - before, 0)
  let assert Ok(h2) = runtime.open(v2.definition, new)
  let assert Ok(second) = runtime.start(h2, duration.milliseconds(20))
  settled(db, 250)
  let assert True = #(taken(db, 0), taken(db, 1)) == #(before, 12 - before)
  // The down: the same first worker, never restarted, takes over again.
  releases.release(db, "safety_queue", 1, 0, [])
  let assert Error(error.SchemaChanged) =
    runtime.submit(h2, "fill-2", v2.fill, 200)
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(h1, "fill-2", v1.fill, 200)
  settled(db, 250)
  let assert True = taken(db, 0) == before + 12
  let assert Ok(Nil) = runtime.stop(first.data)
  let assert Ok(Nil) = runtime.stop(second.data)
  io.println(
    "Worker: the older release's worker stopped inside its page, counted no failure, and took over again after the down",
  )
}

// --- The moment of the release ---------------------------------------------

/// A turn that loaded before the release's rename commits, and the rename
/// waits for it: a table the release copies has its row.
pub fn in_flight(old: Name, new: Name) -> Nil {
  let db = pog.named_connection(new)
  let schema = "safety_flight"
  releases.install(db, schema, [totals_table])
  let loaded = process.new_subject()
  // The turn tells that it loaded and waits to be let go.
  let slow =
    totals(schema, 0, uncapped, fn() {
      let go = process.new_subject()
      process.send(loaded, go)
      let assert Ok(Nil) = process.receive(go, 4000)
      Nil
    })
  let assert Ok(h) = runtime.open(slow.definition, old)
  let turn =
    releases.spawn(fn() { runtime.submit(h, "late", slow.propose, #("x", 7)) })
  let assert Ok(go) = process.receive(loaded, 4000)
  let copy = "CREATE TABLE $s.copied AS SELECT * FROM $s.totals"
  let released =
    releases.spawn(fn() { releases.apply(db, schema, 0, 1, [copy]) })
  releases.blocked(db, schema, "shire_revision_0")
  process.send(go, Nil)
  let assert Ok(#(_, runtime.Accepted(Nil))) = releases.answer(turn)
  let assert Ok(Nil) = releases.answer(released)
  let assert 7 =
    releases.number(db, "SELECT sum(n)::bigint FROM safety_flight.copied")
  let assert Error(error.SchemaChanged) =
    runtime.submit(h, "later", slow.propose, #("y", 1))
  io.println(
    "In flight: the release waited for the turn, whose row is in the table it copied",
  )
}

/// Turns that start while a release is not committed wait for it. One that
/// commits refuses them, one that rolls back serves them, and one that
/// stalls answers `Busy`, with every ID still free. Then the same downwards.
pub fn undone(old: Name, new: Name) -> Nil {
  let db = pog.named_connection(new)
  let schema = "safety_moment"
  releases.install(db, schema, [totals_table])
  let zero = totals(schema, 0, uncapped, nothing)
  let one = totals(schema, 1, uncapped, nothing)
  let assert Ok(h0) = runtime.open(zero.definition, old)
  let meet = fn(from, to, app: Totals, store, id, end) {
    let turn = process.new_subject()
    let ended =
      releases.held(db, schema, from, to, [], fn() {
        let reply =
          releases.spawn(fn() {
            runtime.submit(store, id, app.propose, #(id, 1))
          })
        releases.blocked(
          pog.named_connection(old),
          schema,
          "shire_revision_" <> int.to_string(from),
        )
        process.send(turn, reply)
        end(reply)
      })
    let assert Ok(reply) = process.receive(turn, 0)
    #(ended, reply)
  }
  let commits = fn(_) { Ok(Nil) }
  let rolls_back = fn(_) { Error(pog.QueryTimeout) }
  // Rolled back: served.
  let assert #(Error(_), reply) = meet(0, 1, zero, h0, "a", rolls_back)
  let assert Ok(#(_, runtime.Accepted(Nil))) = releases.answer(reply)
  // Stalled until the caller gave up, then rolled back: the ID is free.
  let busy = process.new_subject()
  let assert #(Error(_), _) =
    meet(
      0,
      1,
      zero,
      runtime.within(h0, duration.milliseconds(2000)),
      "b",
      fn(reply) {
        process.send(busy, releases.answer(reply))
        rolls_back(reply)
      },
    )
  let assert Ok(Error(error.Busy)) = process.receive(busy, 0)
  let assert Ok(None) = runtime.audit(h0, "b")
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(h0, "b", zero.propose, #("b", 1))
  // Committed: refused.
  let assert #(Ok(Nil), reply) = meet(0, 1, zero, h0, "c", commits)
  let assert Error(error.SchemaChanged) = releases.answer(reply)
  let assert Ok(h1) = runtime.open(one.definition, new)
  let assert Ok(None) = runtime.audit(h1, "c")
  // The down, in the other direction.
  let assert #(Error(_), reply) = meet(1, 0, one, h1, "d", rolls_back)
  let assert Ok(#(_, runtime.Accepted(Nil))) = releases.answer(reply)
  let assert #(Ok(Nil), reply) = meet(1, 0, one, h1, "e", commits)
  let assert Error(error.SchemaChanged) = releases.answer(reply)
  let assert Ok(None) = runtime.audit(h0, "e")
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(h0, "e", zero.propose, #("e", 1))
  let assert Ok(_) = runtime.open(zero.definition, old)
  io.println(
    "Release: a turn that met it waited, and was served after a rollback, Busy during a stall and refused after a commit, up and down",
  )
  Nil
}
