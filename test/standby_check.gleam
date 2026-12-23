//// The address of a database leads to a standby for a while, as in a failover.
//// `scripts/check` runs it on a cluster with one, and `scripts/planted` runs
//// scenarios by name.

import fan.{numbered}
import folio/codec
import folio/context
import folio/error
import folio/port.{type Postgres}
import folio/runtime.{type Store, Accepted, Queued}
import folio/workflow
import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/option.{Some}
import gleam/otp/static_supervisor as supervisor
import gleam/result
import gleam/time/duration
import installed
import owing_check.{insist, stop, until}
import pair
import pog
import reply_check.{again, database}

type Pool =
  process.Name(pog.Message)

/// The last one promotes the standby.
const scenarios = [
  #("called", called),
  #("lasting", lasting),
  #("failover", failover),
]

pub fn main() -> Nil {
  let admin = installed.connect("postgres", pog.pool_size(_, 2))
  let only = scenario()
  use #(name, run) <- list.each(scenarios)
  case only == "" || only == name {
    True -> alone(fn() { run(admin) })
    False -> Nil
  }
}

@external(erlang, "folio_test_ffi", "alone")
fn alone(scenario: fn() -> Nil) -> Nil

@external(erlang, "folio_test_ffi", "scenario")
fn scenario() -> String

@external(erlang, "folio_test_ffi", "lead")
fn lead(server: String) -> Nil

fn working(store: Store(Postgres), work: fn() -> a) -> a {
  let assert Ok(tree) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(runtime.supervised(store, duration.milliseconds(20)))
    |> supervisor.start
  let result = work()
  let assert Ok(Nil) = stop(tree.pid)
  result
}

fn at_address(name: String, size: Int) -> Pool {
  installed.connect_at("/address", name, pog.pool_size(_, size))
}

/// Lead the address to the standby, once that has all there is, and end the
/// connections by the old way.
fn away(admin: Pool, name: String) -> Nil {
  let there = installed.connect_at("/other", "postgres", pog.pool_size(_, 1))
  let written =
    installed.number(admin, "SELECT (pg_current_wal_lsn() - '0/0')::bigint")
  until("the standby", 500, fn() {
    installed.number(there, "SELECT (pg_last_wal_replay_lsn() - '0/0')::bigint")
    >= written
  })
  lead("other")
  let _ =
    installed.number(
      admin,
      "SELECT count(pg_terminate_backend(pid)) FROM pg_stat_activity WHERE datname = '"
        <> name
        <> "'",
    )
  Nil
}

/// Every kind of call says that it met a standby, and its connection is closed.
/// Once the address leads back, the pool's one connection still leads to the
/// standby, so one more call says it, and the next is served.
fn called(admin: Pool) -> Nil {
  let pool = database(admin, "called")
  let hub = fan.hub(["one"])
  installed.new(pool, "hub", 1, [])
  let store = installed.open(hub.definition, at_address("called", 1))
  away(admin, "called")
  // The connection that was ended answers one call, or none.
  let _ = runtime.now(store)
  let submit = fn() { runtime.submit(store, "a", hub.note, "a") }
  let assert Error(error.Standby) = submit()
  let assert Error(error.Standby) = runtime.read(store, fn(_) { Ok(Nil) })
  let assert Error(error.Standby) = runtime.queues(store)
  let assert Error(error.Standby) = runtime.ready(store, 10)
  let assert Error(error.Standby) =
    runtime.open(hub.definition, at_address("called", 1)) |> result.replace(Nil)
  lead("")
  let assert Error(error.Standby) = submit()
  let assert Ok(#(_, Accepted(Nil))) = submit()
  let assert 1 =
    installed.number(again("called"), "SELECT count(*) FROM hub.folio_journal")
  io.println(
    "postgres: calls that met a standby said so, and closed their connections to it, so later ones were served",
  )
}

/// The listener's address leads to a standby, which is promoted after some
/// seconds. Nothing was paused, and each event is there once.
fn failover(admin: Pool) -> Nil {
  let pool = database(admin, "failover")
  let one = database(admin, "failover_one")
  let hub = fan.hub(["one", "two"])
  installed.new(pool, "hub", 1, [])
  installed.new(one, "one", 1, [])
  let helper = pair.helper_in("one")
  let assert [link, _] = fan.links(hub, [helper, helper])
  let served = installed.open(helper.definition, at_address("failover_one", 8))
  let assert Ok(store) =
    runtime.link(installed.open(hub.definition, pool), link, to: served)
  let assert [_, two] = hub.outlets
  let assert Ok(store) =
    runtime.connect(store, two, one_at_a_time_by: fn(_) { "" }, to: fn(_, _, _) {
      Ok(Nil)
    })
  let tell = fn(texts) {
    use text <- list.each(texts)
    let assert Accepted(Nil) = insist(store, text, hub.note, text)
  }
  let sent = fn() {
    installed.number(pool, "SELECT count(*) FROM hub.folio_pending")
  }
  let promoted = installed.connect_at("/other", "postgres", pog.pool_size(_, 1))
  let there =
    installed.connect_at("/other", "failover_one", pog.pool_size(_, 1))
  use <- working(store)
  tell(numbered("before", 20))
  until("the events before", 500, fn() { sent() == 0 })
  away(admin, "failover_one")
  tell(numbered("meanwhile", 200))
  // Three failures that count take less than a second.
  process.sleep(4000)
  let assert Ok([
    _,
    Queued(late: 200, paused: 0, oldest: Some(_), reason:, ..),
    _,
  ]) = runtime.queues(store)
  let assert "standby" = reason
  installed.execute(promoted, "SELECT pg_promote()")
  tell(numbered("after", 20))
  until("the rest", 1500, fn() { sent() == 0 })
  let assert 240 =
    installed.number(there, "SELECT count(*) FROM one.folio_journal")
  io.println(
    "postgres: 200 events waited while the address of their listener led to a standby, none was paused, and once it was promoted each arrived once",
  )
}

/// The same codes from a statement of a port are no standby: the server had
/// taken a write before. They repeat, so they are counted, and the third
/// failure pauses the item.
fn lasting(admin: Pool) -> Nil {
  let pool = database(admin, "lasting")
  let ctx = context.new("strict") |> context.revision(1)
  let by_text = fn(ctx, name) {
    workflow.apart(
      ctx,
      name,
      identity: codec.text,
      command: codec.text,
      key: fn(text) { text },
      answer: codec.unit,
      refusal: codec.unit,
    )
  }
  let #(ctx, start) = by_text(ctx, "start")
  let #(ctx, fail) = by_text(ctx, "fail")
  let failing =
    port.postgres(
      load: fn(_, _) { Ok(#(Nil, Nil)) },
      save: fn(db, s: port.Step(String, Nil, Nil)) {
        port.wrote(db, rows: 1, query: fn(conn) {
          pog.query("SELECT public.failed($1)")
          |> pog.parameter(pog.text(s.command))
          |> pog.returning(d.success(Nil))
          |> pog.execute(conn)
        })
      },
    )
  let define = fn(address, port, react) {
    workflow.define(
      address,
      port,
      decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react:,
    )
  }
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      define(start, port.none(), fn(s, _) { [workflow.send(fail, s.command)] }),
    )
    |> context.workflow(define(fail, failing, fn(_, _) { [] }))
    |> context.build
  installed.new(pool, "strict", 1, [
    "CREATE FUNCTION public.failed(code text) RETURNS void LANGUAGE plpgsql AS $$
     BEGIN RAISE EXCEPTION 'failed' USING ERRCODE = code; END $$",
  ])
  let store = installed.open(definition, pool)
  use <- working(store)
  list.each(["0A000", "25006"], fn(code) {
    let assert Accepted(Nil) = insist(store, code, start, code)
  })
  let found = fn() { runtime.quarantined(store, 10) |> result.unwrap([]) }
  until("the quarantine", 500, fn() { list.length(found()) == 2 })
  let reasons = list.map(found(), fn(item) { #(item.reason, item.failures) })
  let assert True = list.contains(reasons, #("storage 0A000", 3))
  let assert True = list.contains(reasons, #("storage 25006", 3))
  io.println(
    "postgres: the codes of a standby from a port's own statement were counted, and paused their items at the third",
  )
}
