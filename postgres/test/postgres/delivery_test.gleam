//// Delivery on Postgres: a line changed in its table after it was written,
//// and a flow whose pool dies under it.

import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/otp/static_supervisor as supervisor
import pog
import postgres/flow
import rig
import shire
import shire_conformance/flow/app.{Issued, limited}
import shire_conformance/flow/expect
import shire_conformance/flow/numbers
import shire_conformance/support/codecs

/// A line whose content no longer matches its id is parked for a person,
/// never delivered. Shire keeps no digest of a line's content, so a line
/// changed in the table is delivered as it now reads: pending.
pub fn a_line_whose_content_does_not_match_its_id_is_parked_test() {
  use pool <- rig.on_postgres
  let s = flow.on_pool(pool)
  let key = "tamper" <> int.to_string(expect.unique())
  assert app.open(s, key, "cu", 10) == shire.Owed
  // The ask for a number of series A now asks for one of series B.
  let changed = codecs.term().encode(numbers.Take("B", key))
  let assert Ok(_) =
    pog.query(
      "DO $$ DECLARE s text; BEGIN FOR s IN SELECT nspname FROM pg_namespace
       WHERE starts_with(nspname, '" <> rig.run_prefix() <> "')
         AND nspname LIKE '%\\_orders' LOOP EXECUTE format(
       'UPDATE %I.shire_outbox SET body = %L WHERE partition = %L
        AND kind = ''ask'' AND addressee = ''numbers''', s, '" <> changed <> "', '" <> key <> "'); END LOOP; END $$",
    )
    |> pog.execute(pool)
  app.settle(s)
  expect.pending("a line's content is not checked against its id", fn() {
    let assert [_] = app.parked(s, "numbers")
    assert app.numbers_of(s, "B").taken == app.numbers_of(s, "none").taken
  })
  // What happens instead: the changed line is delivered as it now reads,
  // and series B gave the order a number it never asked for.
  assert app.parked(s, "numbers") == []
  let assert Ok(#(1, _)) = numbers.of_order(app.numbers_of(s, "B"), key)
}

/// The store's pool dies, three times: when the application supervises
/// its pool, the pool is started again under its name, and an order
/// reaches its end. Shire holds no pool of its own: what it needs is
/// that the pool's name outlives the pool.
pub fn the_flow_recovers_after_its_pool_dies_test() {
  use _ <- rig.on_postgres
  let name = process.new_name("flow_pool")
  let config =
    pog.default_config(pool_name: name)
    |> pog.host("127.0.0.1")
    |> pog.port(rig.port())
    |> pog.database("shire_test")
    |> pog.user("shire")
    |> pog.pool_size(2)
  let assert Ok(sup) =
    app.in_process(
      fn() {
        let assert Ok(started) =
          supervisor.new(supervisor.OneForOne)
          |> supervisor.restart_tolerance(intensity: 10, period: 5)
          |> supervisor.add(pog.supervised(config))
          |> supervisor.start
        process.unlink(started.pid)
        started.pid
      },
      5000,
    )
  let pool = pog.named_connection(name)
  let s = flow.on_pool(wait_ready(pool, 100))
  limited(s, 100)
  list.each([1, 2, 3], fn(_) {
    let assert Ok(pid) = process.named(name)
    process.kill(pid)
    let _ = wait_ready(pool, 100)
    Nil
  })
  assert eventually(fn() { app.open(s, "i1", "cu", 10) == shire.Owed }, 50)
  app.settle(s)
  assert app.act(s, "i1") == Issued(1)
  assert app.posted(s, "cu") == 10
  process.kill(sup)
}

fn wait_ready(pool: pog.Connection, tries: Int) -> pog.Connection {
  // A query of a pool whose name is not registered exits: caught.
  let ready =
    !expect.fails(fn() {
      let assert Ok(_) = pog.query("SELECT 1") |> pog.execute(pool)
    })
  case ready, tries {
    True, _ -> pool
    False, 0 -> panic as "the pool never came back"
    False, _ -> {
      process.sleep(50)
      wait_ready(pool, tries - 1)
    }
  }
}

fn eventually(check: fn() -> Bool, tries: Int) -> Bool {
  case check(), tries {
    True, _ -> True
    False, 0 -> False
    False, _ -> {
      process.sleep(50)
      eventually(check, tries - 1)
    }
  }
}
