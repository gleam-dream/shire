//// State machines that share a schema: each is exactly as isolated from
//// the others as it would be in a schema of its own. The same partition
//// text in two of them is two partitions, with two locks, two sets of
//// timers, two sets of answers owed and two snapshots; one install serves
//// them all; and a plan may mix state machines that share a schema with
//// one that has a schema alone, asking and hearing across both.

import gleam/dynamic
import gleam/erlang/process
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/time/duration
import gleam/time/timestamp
import pog
import rig
import shire.{Applied}
import shire/backend.{type Backend}
import shire/contract
import shire/storage
import shire/system
import shire/work
import shire_conformance/support/clerk
import shire_conformance/support/codecs
import shire_conformance/support/desk
import shire_conformance/support/ledger
import shire_conformance/support/meter
import shire_conformance/support/origin
import shire_conformance/support/projection
import shire_conformance/support/reads
import shire_postgres as postgres

fn t0() {
  timestamp.from_unix_seconds(1_000_000)
}

fn name(text: String) -> contract.Name {
  contract.name(text)
}

fn p() -> contract.Partition {
  contract.partition("p")
}

fn installed(pool: pog.Connection, about: String) -> postgres.Schema {
  let schema = rig.fresh_schema(about)
  let assert Ok(Nil) = postgres.install(pool, schema)
  schema
}

/// A backend of the state machines named, all in `schema`.
fn sharing(
  pool: pog.Connection,
  schema: postgres.Schema,
  names: List(String),
) -> Backend {
  let assert Ok(backend) =
    postgres.backend(
      list.map(names, fn(one) { postgres.store(name(one), pool, schema) }),
      fn() { t0() },
    )
  backend
}

/// A turn of `state_machine` on the partition `p` that records `id`,
/// writes one fact, arms the signal `remind` an hour on, and owes its
/// answer.
fn owing_turn(
  backend: Backend,
  state_machine: String,
  id: String,
) -> Result(dynamic.Dynamic, backend.TurnFailure) {
  backend.turn(
    name(state_machine),
    p(),
    backend.Entry(contract.id(id), backend.Unguarded),
    fn(_) {
      #(
        backend.Commit(
          record: backend.Decided(
            id: contract.id(id),
            command: "command " <> id,
            outcome: backend.WasOwed,
            source: backend.Direct("a test"),
            at: t0(),
          ),
          lines: [
            backend.Line(
              cause: contract.id(id),
              message: backend.Fact(
                of: name(state_machine),
                kind: "k",
                body: id,
              ),
            ),
          ],
          timers: [
            backend.Arm(
              signal: "remind",
              due: timestamp.add(t0(), duration.hours(1)),
            ),
          ],
          owes: Some(backend.OwedToCaller(
            id: contract.id(id),
            command: "command " <> id,
            since: t0(),
          )),
          settled: [],
        ),
        dynamic.nil(),
      )
    },
  )
}

fn snapshot(backend: Backend, state_machine: String) {
  let assert Ok(found) =
    postgres.snapshot(
      of: backend,
      state_machine: name(state_machine),
      partition: p(),
    )
  found
}

fn owed_ids(backend: Backend, state_machine: String) -> List(contract.Id) {
  let assert Ok(owed) = backend.owed(name(state_machine))
  list.map(owed, fn(one) { { one.1 }.id })
}

/// The same partition text in two state machines of one schema is two
/// partitions: what one records, writes, arms and owes is not the
/// other's, its lines are numbered on their own, and each snapshot shows
/// only its own state machine.
pub fn the_same_partition_in_two_state_machines_of_a_schema_is_two_test() {
  use pool <- rig.on_postgres()
  let backend = sharing(pool, installed(pool, "shared"), ["a", "b"])
  let assert Ok(_) = owing_turn(backend, "a", "c1")
  // b holds nothing of a's.
  assert snapshot(backend, "b") == #([], [], [])
  assert backend.recorded(name("b"), p(), contract.id("c1")) == Ok(None)
  assert owed_ids(backend, "b") == []
  assert backend.contents(name("b"), None) == Ok([])
  let assert Ok(standing) =
    backend.query(name("b"), p(), fn(_) { dynamic.nil() })
  assert standing.1 == backend.Standing(turns: 0, armed: [], owed: [])
  // The same id in b is b's own, and its line is b's first.
  let assert Ok(_) = owing_turn(backend, "b", "c1")
  let assert Ok(_) = owing_turn(backend, "b", "c2")
  let #(a_records, a_lines, a_timers) = snapshot(backend, "a")
  let #(b_records, b_lines, b_timers) = snapshot(backend, "b")
  assert list.length(a_records) == 1
  assert list.length(b_records) == 2
  assert list.length(a_lines) == 1
  assert list.length(b_lines) == 2
  assert list.map(a_timers, fn(timer) { timer.generation }) == [1]
  assert list.map(b_timers, fn(timer) { timer.generation }) == [2]
  assert owed_ids(backend, "a") == [contract.id("c1")]
  assert owed_ids(backend, "b") == [contract.id("c1"), contract.id("c2")]
  let assert Ok(a_line) =
    backend.line(work.LineId(of: name("a"), partition: p(), seq: 1))
  let assert Ok(b_line) =
    backend.line(work.LineId(of: name("b"), partition: p(), seq: 2))
  assert option.map(a_line, fn(line) { line.message })
    == Some(backend.Fact(of: name("a"), kind: "k", body: "c1"))
  assert option.map(b_line, fn(line) { line.message })
    == Some(backend.Fact(of: name("b"), kind: "k", body: "c2"))
  assert backend.line(work.LineId(of: name("a"), partition: p(), seq: 2))
    == Ok(None)
}

/// Each state machine's walk reads its own lines only, and each reader
/// its own place and marks: a reader of a and a reader of b in one schema
/// are each offered their own source's line.
pub fn walks_and_places_in_a_shared_schema_are_each_state_machine_s_own_test() {
  use pool <- rig.on_postgres()
  let backend = sharing(pool, installed(pool, "shared"), ["a", "b", "r"])
  let assert Ok(_) = owing_turn(backend, "a", "c1")
  let reading = fn(source) {
    backend.Reading(reader: name("r"), source: name(source), kinds: [
      #("k", backend.start),
    ])
  }
  let assert Ok(walked) =
    backend.walk(name("b"), [#(reading("b"), backend.start)], 100)
  assert list.flat_map(walked, fn(one) { one.lines }) == []
  let assert Ok([walked_a]) =
    backend.walk(name("a"), [#(reading("a"), backend.start)], 100)
  assert list.map(walked_a.lines, fn(line) { line.id.of }) == [name("a")]
  let claim =
    backend.Claim(
      holder: "me",
      now: t0(),
      until: timestamp.add(t0(), duration.minutes(1)),
    )
  let assert Ok(noted) = backend.note(name("r"), [walked_a], claim)
  assert list.map(noted, fn(one) { one.source }) == [name("a")]
  assert backend.places(name("r"), name("a")) == Ok([#(p(), 1)])
  assert backend.places(name("r"), name("b")) == Ok([])
  // Nothing of r's is a's or b's.
  assert backend.places(name("a"), name("a")) == Ok([])
}

/// The timers due of one state machine are offered to it alone, and a
/// holder letting go of its claims in one state machine lets go of
/// nothing in another of the same schema.
pub fn timers_and_claims_in_a_shared_schema_are_each_state_machine_s_own_test() {
  use pool <- rig.on_postgres()
  let backend = sharing(pool, installed(pool, "shared"), ["a", "b"])
  let assert Ok(_) = owing_turn(backend, "a", "c1")
  let late = timestamp.add(t0(), duration.hours(2))
  let claim =
    backend.Claim(
      holder: "me",
      now: late,
      until: timestamp.add(late, duration.minutes(1)),
    )
  let assert Ok(survey_b) = backend.survey(name("b"), [], 100, claim)
  assert survey_b.offers == []
  let assert Ok(survey_a) = backend.survey(name("a"), [], 100, claim)
  let assert [backend.Ready(fire, _)] = survey_a.offers
  let assert work.Fire(timer) = fire
  assert timer.of == name("a")
  // b cannot claim a's timer; a can.
  assert backend.claim(name("b"), [fire], claim) == Ok([])
  assert backend.claim(name("a"), [fire], claim) == Ok([fire])
  // b letting go of "me" leaves a's claim held.
  let assert Ok(Nil) = backend.release(name("b"), "me")
  let other =
    backend.Claim(
      ..claim,
      holder: "other",
      until: timestamp.add(late, duration.minutes(1)),
    )
  assert backend.claim(name("a"), [fire], other) == Ok([])
  let assert Ok(Nil) = backend.release(name("a"), "me")
  assert backend.claim(name("a"), [fire], other) == Ok([fire])
  // Each next wake is its own: b has nothing to wake for.
  assert backend.next_wake([name("b")], claim) == Ok(None)
  // Now b arms the very same timer, partition, signal and generation as
  // a's: claiming b's holds b's row alone.
  let assert Ok(_) = owing_turn(backend, "b", "c1")
  let fire_b = work.Fire(work.TimerId(..timer, of: name("b")))
  let assert Ok(Nil) = backend.release(name("a"), "other")
  assert backend.claim(name("b"), [fire_b], claim) == Ok([fire_b])
  assert backend.claim(name("a"), [fire], other) == Ok([fire])
  // And a's turn reads a's timers alone, whatever b armed.
  let assert Ok(_) =
    backend.turn(
      name("a"),
      p(),
      backend.Entry(contract.id("look"), backend.Unguarded),
      fn(session) {
        let assert Ok(None) = session.recorded(contract.id("look"))
        let assert Ok(timers) = session.timers()
        assert list.map(timers, fn(one) { one.generation }) == [1]
        #(backend.Rollback, dynamic.nil())
      },
    )
}

/// A turn on a state machine's partition waits only for that state
/// machine's lock: with a's partition `p` held by another session, a turn
/// of b on its own `p` goes through at once and a's is busy.
pub fn the_lock_of_a_partition_is_its_state_machine_s_own_test() {
  use pool <- rig.on_postgres()
  let schema = installed(pool, "shared")
  let budget = fn(store) {
    let assert Ok(store) =
      postgres.lock_budget(store, duration.milliseconds(200))
    store
  }
  let assert Ok(backend) =
    postgres.backend(
      [
        budget(postgres.store(name("a"), pool, schema)),
        budget(postgres.store(name("b"), pool, schema)),
      ],
      fn() { t0() },
    )
  let assert Ok(_) = owing_turn(backend, "a", "c0")
  let assert Ok(_) = owing_turn(backend, "b", "c0")
  let held = process.new_subject()
  process.spawn(fn() {
    let release = process.new_subject()
    let _ =
      pog.transaction(pool, fn(conn) {
        let assert Ok(_) =
          pog.query(
            "SELECT 1 FROM \""
            <> postgres.schema_name(schema)
            <> "\".shire_partitions WHERE state_machine = 'a'
              AND partition = 'p' FOR UPDATE",
          )
          |> pog.execute(conn)
        process.send(held, release)
        let _ = process.receive(release, 4000)
        Ok(Nil)
      })
    Nil
  })
  let assert Ok(release) = process.receive(held, 2000)
  let assert Ok(_) = owing_turn(backend, "b", "c1")
  assert owing_turn(backend, "a", "c1") == Error(backend.LockNotTaken)
  process.send(release, Nil)
  process.sleep(50)
  let assert Ok(_) = owing_turn(backend, "a", "c1")
  Nil
}

/// One install serves every state machine of a schema: installing again
/// changes nothing, two stores may name the same schema, and the same
/// state machine given twice is still refused.
pub fn one_install_serves_every_state_machine_of_a_schema_test() {
  use pool <- rig.on_postgres()
  let schema = installed(pool, "shared")
  let assert Ok(Nil) = postgres.install(pool, schema)
  let assert Ok(Nil) = postgres.install(pool, schema)
  let backend = sharing(pool, schema, ["a", "b"])
  assert backend.installation(name("a")) == Ok(backend.Installed)
  assert backend.installation(name("b")) == Ok(backend.Installed)
  assert result.is_error(
    postgres.backend(
      [
        postgres.store(name("a"), pool, schema),
        postgres.store(name("a"), pool, installed(pool, "other")),
      ],
      fn() { t0() },
    ),
  )
  assert postgres.backend(
      [
        postgres.store(name("a"), pool, schema),
        postgres.store(name("a"), pool, schema),
      ],
      fn() { t0() },
    )
    |> result.map(fn(_) { Nil })
    == Error(postgres.StoreGivenTwice(name("a")))
}

/// Two meters in one schema, with the ledger they tell, keep the state
/// of the same meter apart.
pub fn two_state_machines_keep_their_states_apart_in_one_schema_test() {
  use pool <- rig.on_postgres()
  let backend =
    sharing(pool, installed(pool, "shared"), ["ledger", "east", "west"])
  let #(plan, east) =
    system.plan(origins: origin.codec())
    |> ledger.joins(
      storage.document(codec: codecs.term(), initial: fn(_) { [] }),
    )
    |> system.add(meter.definition("east", meters()))
  let #(plan, west) = system.add(plan, meter.definition("west", meters()))
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(east) = system.get(started, east)
  let assert Ok(west) = system.get(started, west)
  let m1 = contract.partition("m1")
  assert system.send(
      east,
      contract.id("r"),
      origin.a_test(),
      meter.Read("m1", 3),
    )
    == Applied(Nil)
  assert reads.state(west, m1) == Ok(meter.initial())
  assert system.send(
      west,
      contract.id("r"),
      origin.a_test(),
      meter.Read("m1", 5),
    )
    == Applied(Nil)
  assert reads.state(east, m1) == Ok(meter.Meter(total: 3, readings: 1))
  assert reads.state(west, m1) == Ok(meter.Meter(total: 5, readings: 1))
  let assert Ok(#(east_records, east_lines, _)) =
    postgres.snapshot(of: backend, state_machine: name("east"), partition: m1)
  let assert Ok(#(_, west_lines, _)) =
    postgres.snapshot(of: backend, state_machine: name("west"), partition: m1)
  assert list.length(east_records) == 1
  assert list.map(east_lines, fn(one) { { one.0 }.message })
    |> list.filter(fn(message) {
      case message {
        backend.Fact(..) -> True
        _ -> False
      }
    })
    == [backend.Fact(of: name("east"), kind: "moved", body: "m1|3")]
  assert list.length(west_lines) == list.length(east_lines)
}

fn meters() {
  storage.document(codec: codecs.term(), initial: fn(_) { meter.initial() })
}

/// A plan that mixes state machines sharing a schema with ones alone in
/// theirs: the clerk asks the desk and hears its answer, and the
/// projection hears both meters, each within the shared schema in one
/// arrangement and across schemas in the other.
pub fn a_mixed_plan_asks_and_hears_within_and_across_schemas_test() {
  use pool <- rig.on_postgres()
  // Who is alone, in a schema of its own; the rest share one.
  list.each([["projection", "desk"], ["west"]], fn(alone) {
    let shared = installed(pool, "shared")
    let assert Ok(backend) =
      postgres.backend(
        list.map(
          ["ledger", "east", "west", "projection", "clerk", "desk"],
          fn(one) {
            case list.contains(alone, one) {
              True -> postgres.store(name(one), pool, installed(pool, one))
              False -> postgres.store(name(one), pool, shared)
            }
          },
        ),
        fn() { t0() },
      )
    let #(plan, east) =
      system.plan(origins: origin.codec())
      |> ledger.joins(
        storage.document(codec: codecs.term(), initial: fn(_) { [] }),
      )
      |> system.add(meter.definition("east", meters()))
    let #(plan, west) = system.add(plan, meter.definition("west", meters()))
    let #(plan, projected) =
      system.add(
        plan,
        projection.definition(
          storage.document(codec: codecs.term(), initial: fn(_) {
            projection.initial()
          }),
        ),
      )
    let #(plan, desk_handle) =
      system.add(
        plan,
        desk.definition(
          storage.document(codec: codecs.term(), initial: fn(_) {
            desk.initial()
          }),
        ),
      )
    let #(plan, clerk_handle) =
      system.add(
        plan,
        clerk.definition(
          storage.document(codec: codecs.term(), initial: fn(_) {
            clerk.initial()
          }),
        ),
      )
    let assert Ok(started) = system.start(plan, on: backend)
    let assert Ok(east) = system.get(started, east)
    let assert Ok(west) = system.get(started, west)
    let assert Ok(projected) = system.get(started, projected)
    let assert Ok(desk_machine) = system.get(started, desk_handle)
    let assert Ok(clerk_machine) = system.get(started, clerk_handle)
    assert system.send(
        east,
        contract.id("r"),
        origin.a_test(),
        meter.Read("m1", 3),
      )
      == Applied(Nil)
    assert system.send(
        west,
        contract.id("r"),
        origin.a_test(),
        meter.Read("m1", 5),
      )
      == Applied(Nil)
    assert system.send(
        clerk_machine,
        contract.id("f"),
        origin.a_test(),
        clerk.File("c", "d", "t"),
      )
      == Applied(Nil)
    let assert Ok(_) = system.settle(started)
    assert reads.state(projected, contract.partition("m1"))
      == Ok(projection.State(east: 3, west: 5, heard: 2))
    // Asked, owed, settled, answered and heard.
    let assert Applied(_) =
      system.send(
        desk_machine,
        contract.id("d"),
        origin.a_test(),
        desk.Decide("d", "t", True, desk.Own),
      )
    let assert Ok(_) = system.settle(started)
    let assert Ok(read) = system.read(clerk_machine, contract.partition("c"))
    assert read.state.heard == [#("t", contract.Answered(desk.Yes))]
    let assert Ok(report) = system.reconcile(started, duration.minutes(1), [])
    assert report.violations == []
  })
}
