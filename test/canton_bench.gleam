//// Rough numbers for the Postgres backend, on the test database: round
//// trips per trivial turn, per repeated command, per turn that arms a
//// timer and per outside call performed; and turns per second for a trivial turn (a counter's increment,
//// kept as a document) on one partition and on 50, with a pool of 10,
//// from 10 and 50 processes. Not a test: run it with `gleam run -m
//// canton_bench` while the test database runs.

import canton.{Accept, Applied, Decider, Reaction}
import canton/contract.{Codec, DecodeError}
import canton/postgres
import canton/system
import gleam/erlang/process
import gleam/float
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import support/notices
import support/origin
import support/rig

const turns = 4000

pub fn main() -> Nil {
  let assert Ok(_) = rig.database()
  let pool = rig.pool(user: "canton", size: 10)
  round_trips(pool)
  call_trips(pool)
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
      notices.definition(postgres.document(
        codec: rig.term(),
        initial: notices.initial(),
      )),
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
  let decider =
    Decider(
      decide: fn(_, at, p) {
        Accept([1], case arms {
          True -> [
            canton.arm(at: timestamp.add(at, duration.minutes(1)), signal: p),
          ]
          False -> []
        })
      },
      react: fn(_, _, _) { Reaction([1], []) },
      evolve: fn(n, by) { n + by },
    )
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(
      canton.context(
        decider:,
        storage: postgres.document(codec: rig.term(), initial: 0),
        accepts: inbox,
        signals: contract.inbox_commands(inbox),
        answer: canton.no_answer,
        hears: [],
      ),
    )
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

@external(erlang, "canton_test_ffi", "proxy_start")
fn proxy_start(target: Int) -> #(Int, Proxy)

@external(erlang, "canton_test_ffi", "proxy_sent")
fn proxy_sent(proxy: Proxy) -> Int

@external(erlang, "canton_test_ffi", "monotonic_ms")
fn monotonic_ms() -> Int
