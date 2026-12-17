//// Rough numbers for the Postgres backend, on the test database: round
//// trips per trivial turn, per repeated command, per turn that arms a
//// timer, per outside call performed, per turn that owes or settles an
//// answer and per ask answered later; and turns per second for a trivial turn (a counter's increment,
//// kept as a document) on one partition and on 50, with a pool of 10,
//// from 10 and 50 processes. Not a test: run it with `gleam run -m
//// canton_bench` while the test database runs.

import canton.{Accept, Applied, Reaction}
import canton/contract.{Codec, DecodeError}
import canton/storage
import canton/system
import canton_conformance/support/clerk
import canton_conformance/support/codecs
import canton_conformance/support/desk
import canton_conformance/support/notices
import canton_conformance/support/origin
import canton_postgres as postgres
import gleam/erlang/process
import gleam/float
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import rig

const turns = 4000

pub fn main() -> Nil {
  let assert Ok(_) = rig.database()
  let pool = rig.pool(user: "canton", size: 10)
  round_trips(pool)
  call_trips(pool)
  owed_trips(pool)
  list.each([#(1, 10), #(50, 10), #(50, 50)], fn(shape) {
    let #(partitions, processes) = shape
    let per_second = run(pool, partitions, processes)
    io.println(
      "pool 10, "
      <> int.to_string(partitions)
      <> " partition(s), "
      <> int.to_string(processes)
      <> " processes: "
      <> int.to_string(per_second)
      <> " turns/s",
    )
  })
}

/// Round trips per turn, counted by a proxy in front of a pool of one:
/// a new command on a partition that has had turns before.
fn round_trips(pool) -> Nil {
  let schema = rig.fresh_schema("bench")
  let assert Ok(Nil) = postgres.install(pool, schema)
  let #(port, proxy) = proxy_start(rig.port())
  let through = rig.pool_on(port, user: "canton", size: 1)
  let count = counter(through, schema, False)
  send(count, contract.id("warm"), "p")
  let before = proxy_sent(proxy)
  numbers(100)
  |> list.each(fn(i) { send(count, contract.id(int.to_string(i)), "p") })
  let trips = proxy_sent(proxy) - before
  io.println(
    "round trips per trivial turn: "
    <> float.to_string(int.to_float(trips) /. 100.0),
  )
  let before = proxy_sent(proxy)
  numbers(100)
  |> list.each(fn(i) { send(count, contract.id(int.to_string(i)), "p") })
  io.println(
    "round trips per repeated command (answered from its record): "
    <> float.to_string(int.to_float(proxy_sent(proxy) - before) /. 100.0),
  )
  let arming = counter(through, schema, True)
  send(arming, contract.id("warm arming"), "q")
  let before = proxy_sent(proxy)
  numbers(100)
  |> list.each(fn(i) {
    send(arming, contract.id("arm " <> int.to_string(i)), "q")
  })
  io.println(
    "round trips per turn that arms a timer: "
    <> float.to_string(int.to_float(proxy_sent(proxy) - before) /. 100.0),
  )
}

/// Round trips per outside call performed, counted by a proxy in front of
/// a pool of one: from the call offered (`pending` already took it) to its
/// result stored, the outside answering at once.
fn call_trips(pool) -> Nil {
  let schema = rig.fresh_schema("bench")
  let assert Ok(Nil) = postgres.install(pool, schema)
  let #(port, proxy) = proxy_start(rig.port())
  let through = rig.pool_on(port, user: "canton", size: 1)
  let assert Ok(backend) =
    postgres.backend(
      [postgres.store(contract.name("notices"), through, schema)],
      fn() { timestamp.from_unix_seconds(0) },
    )
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(
      notices.definition(
        storage.document(codec: codecs.term(), initial: fn(_) {
          notices.initial()
        }),
      ),
    )
  let plan =
    system.performs(plan, notices.mailer(), with: fn(_id, text) {
      system.Finished(Ok(text))
    })
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(sending) = system.get(started, handle)
  numbers(100)
  |> list.each(fn(i) {
    let notice = "n" <> int.to_string(i)
    let assert Applied(Nil) =
      system.send(
        sending,
        contract.id(notice),
        origin.a_test(),
        notices.Send(notice, "hello"),
      )
  })
  let assert Ok(calls) = system.pending(started, at_most: 1000)
  let before = proxy_sent(proxy)
  list.each(calls, fn(call) {
    let assert system.Settled = system.perform(started, call)
  })
  io.println(
    "round trips per outside call performed and its result stored: "
    <> float.to_string(
      int.to_float(proxy_sent(proxy) - before)
      /. int.to_float(list.length(calls)),
    ),
  )
}

/// Round trips per turn that owes its answer, per turn that settles one,
/// and per ask answered later, from the ask delivered to its answer heard,
/// counted by a proxy in front of a pool of one. The desk keeps its state
/// as a document, so a settling turn loads it again for the command owed.
fn owed_trips(pool) -> Nil {
  let desk_schema = rig.fresh_schema("bench")
  let clerk_schema = rig.fresh_schema("bench")
  let assert Ok(Nil) = postgres.install(pool, desk_schema)
  let assert Ok(Nil) = postgres.install(pool, clerk_schema)
  let #(port, proxy) = proxy_start(rig.port())
  let through = rig.pool_on(port, user: "canton", size: 1)
  let assert Ok(backend) =
    postgres.backend(
      [
        postgres.store(desk.name(), through, desk_schema),
        postgres.store(clerk.name(), through, clerk_schema),
      ],
      fn() { timestamp.from_unix_seconds(0) },
    )
  let #(plan, desk_handle) =
    system.plan(origins: origin.codec())
    |> system.add(
      desk.definition(
        storage.document(codec: codecs.term(), initial: fn(_) { desk.initial() }),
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
  let assert Ok(desks) = system.get(started, desk_handle)
  let assert Ok(clerks) = system.get(started, clerk_handle)
  let ticket = fn(i) { "t" <> int.to_string(i) }
  let to_desk = fn(id, command) {
    system.send(desks, contract.id(id), origin.a_test(), command)
  }
  let assert canton.Owed = to_desk("warm", desk.Request("p", "warm"))
  let before = proxy_sent(proxy)
  list.each(numbers(100), fn(i) {
    let assert canton.Owed =
      to_desk("r" <> ticket(i), desk.Request("p", ticket(i)))
  })
  io.println(
    "round trips per turn that owes its answer: "
    <> float.to_string(int.to_float(proxy_sent(proxy) - before) /. 100.0),
  )
  let before = proxy_sent(proxy)
  list.each(numbers(100), fn(i) {
    let assert Applied(desk.Yes) =
      to_desk("d" <> ticket(i), desk.Decide("p", ticket(i), True, desk.Own))
  })
  io.println(
    "round trips per turn that settles an answer owed: "
    <> float.to_string(int.to_float(proxy_sent(proxy) - before) /. 100.0),
  )
  // Asks: filed, then measured from the asks delivered to their answers
  // heard, the settling turns included.
  list.each(numbers(100), fn(i) {
    let assert Applied(Nil) =
      system.send(
        clerks,
        contract.id("f" <> ticket(i)),
        origin.a_test(),
        clerk.File("c", "q", ticket(i)),
      )
  })
  let before = proxy_sent(proxy)
  let assert Ok(asks) = system.pending(started, at_most: 1000)
  list.each(asks, fn(ask) {
    let assert system.Settled = system.perform(started, ask)
  })
  list.each(numbers(100), fn(i) {
    let assert Applied(desk.Yes) =
      to_desk("q" <> ticket(i), desk.Decide("q", ticket(i), True, desk.Own))
  })
  let assert Ok(answers) = system.pending(started, at_most: 1000)
  list.each(answers, fn(answer) {
    let assert system.Settled = system.perform(started, answer)
  })
  io.println(
    "round trips per ask answered later (delivered, settled, heard): "
    <> float.to_string(int.to_float(proxy_sent(proxy) - before) /. 100.0),
  )
}

/// A counter of turns per partition; `arms`: each turn also arms a timer
/// that fires its own command a minute later.
fn counter(pool, schema, arms: Bool) {
  let assert Ok(backend) =
    postgres.backend(
      [postgres.store(contract.name("count"), pool, schema)],
      fn() { timestamp.from_unix_seconds(0) },
    )
  let inbox =
    contract.inbox(
      of: contract.name("count"),
      commands: Codec(encode: fn(p) { p }, decode: fn(text) {
        case text {
          "" -> Error(DecodeError("empty"))
          _ -> Ok(text)
        }
      }),
      key: contract.partition,
    )
  let definition =
    canton.context(
      named: contract.name("count"),
      storage: storage.document(codec: codecs.term(), initial: fn(_) { 0 }),
      evolve: fn(n, by) { n + by },
    )
    |> canton.accepts(inbox, decide: fn(_, at, p) {
      Accept([1], case arms {
        True -> [
          canton.arm(at: timestamp.add(at, duration.minutes(1)), timer: p),
        ]
        False -> []
      })
    })
    |> canton.timers(codec: contract.inbox_commands(inbox), fire: fn(_, _, _) {
      Reaction([1], [])
    })
  let #(plan, handle) =
    system.plan(origins: origin.codec()) |> system.add(definition)
  let assert Ok(started) = system.start(plan, on: backend)
  let assert Ok(count) = system.get(started, handle)
  count
}

fn run(pool, partitions: Int, processes: Int) -> Int {
  let schema = rig.fresh_schema("bench")
  let assert Ok(Nil) = postgres.install(pool, schema)
  let count = counter(pool, schema, False)
  let done = process.new_subject()
  let each = turns / processes
  let began = monotonic_ms()
  numbers(processes)
  |> list.each(fn(p) {
    process.spawn(fn() {
      numbers(each)
      |> list.each(fn(i) {
        let partition = "p" <> int.to_string({ p * each + i } % partitions)
        let id = contract.id(int.to_string(p) <> "-" <> int.to_string(i))
        send(count, id, partition)
      })
      process.send(done, Nil)
    })
  })
  list.each(numbers(processes), fn(_) {
    let assert Ok(Nil) = process.receive(done, 600_000)
  })
  let took = monotonic_ms() - began
  each * processes * 1000 / int.max(took, 1)
}

fn numbers(to: Int) -> List(Int) {
  int.range(from: to, to: 0, with: [], run: fn(acc, i) { [i, ..acc] })
}

/// Send until it applies: a lock not taken in time answers Busy.
fn send(count, id, partition) -> Nil {
  case system.send(count, id, origin.a_test(), partition) {
    Applied(Nil) -> Nil
    canton.NotWritten(canton.Busy) -> send(count, id, partition)
    other -> panic as { "the bench's turn answered " <> string.inspect(other) }
  }
}

type Proxy

@external(erlang, "postgres_test_ffi", "proxy_start")
fn proxy_start(target: Int) -> #(Int, Proxy)

@external(erlang, "postgres_test_ffi", "proxy_sent")
fn proxy_sent(proxy: Proxy) -> Int

@external(erlang, "postgres_test_ffi", "monotonic_ms")
fn monotonic_ms() -> Int
