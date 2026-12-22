//// Two releases of the shop at once, for `scripts/event_race`. The old one links
//// billing and shipping, and the new one loyalty too. Both place orders, copy
//// and deliver, and are killed again and again. `judge` then reads what became
//// of every order.

import folio/event
import folio/runtime
import gleam/bool
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/otp/actor
import gleam/string
import gleam/time/duration
import installed
import pog
import shop.{Order}

@external(erlang, "folio_test_ffi", "env")
fn env(name: String) -> String

@external(erlang, "folio_test_ffi", "exists")
fn exists(path: String) -> Bool

@external(erlang, "folio_test_ffi", "os_pid")
fn os_pid() -> String

const all = ["billing", "shipping", "loyalty"]

/// Each release has a database role of its own, so that a trigger can say which
/// one wrote a receipt.
fn connect(role: String) -> process.Name(pog.Message) {
  let name = process.new_name("race")
  let assert Ok(actor.Started(_, _)) =
    pog.default_config(name)
    |> pog.host(env("FOLIO_SOCKET"))
    |> pog.user("race_" <> role)
    |> pog.database("race")
    |> pog.port(5432)
    |> pog.pool_size(16)
    |> pog.start
  name
}

pub fn setup() -> Nil {
  let admin = installed.connect("postgres", pog.pool_size(_, 2))
  list.each(["new", "old"], fn(role) {
    installed.execute(admin, "CREATE ROLE race_" <> role <> " SUPERUSER LOGIN")
  })
  installed.execute(admin, "CREATE DATABASE race")
  let pool = connect("new")
  installed.new(pool, "shop", 1, [shop.orders_table])
  list.each(all, fn(name) {
    installed.new(pool, name, 1, [shop.heard_table(name)])
  })
  list.each(
    [
      "CREATE SCHEMA race",
      "CREATE TABLE race.marks (at timestamptz DEFAULT clock_timestamp())",
      // Who copied which order, and for whom.
      "CREATE TABLE race.copied (id text PRIMARY KEY, by text, at timestamptz)",
      "CREATE FUNCTION race.note() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN INSERT INTO race.copied VALUES (NEW.id, current_user, clock_timestamp()); RETURN NULL; END $$",
      "CREATE TRIGGER note AFTER INSERT ON shop.folio_journal FOR EACH ROW WHEN (NEW.machine = 'order_placed') EXECUTE FUNCTION race.note()",
    ],
    installed.execute(pool, _),
  )
}

pub fn node() -> Nil {
  let role = env("ROLE")
  let pool = connect(role)
  let selling = shop.shop(shop.orders_postgres())
  let known = case role {
    "new" -> all
    _ -> ["billing", "shipping"]
  }
  let store =
    list.fold(known, installed.open(selling.definition, pool), fn(store, name) {
      let listener = shop.listener(name, shop.heard_postgres())
      let other = installed.open(listener.definition, pool)
      let assert Ok(store) =
        runtime.link(store, shop.heard_by(selling, name, listener), to: other)
      store
    })
  case role {
    "new" -> installed.execute(pool, "INSERT INTO race.marks DEFAULT VALUES")
    _ -> Nil
  }
  let assert Ok(_) = runtime.start(store, duration.milliseconds(5))
  list.each([1, 2, 3], fn(placer) {
    process.spawn(fn() { place(store, selling, role, placer, 1) })
  })
  case role == "new" && env("RACE") == "import" {
    True -> {
      let assert Ok(_) =
        event.import_past(store, selling.placed, "loyalty", shop.past(100))
      Nil
    }
    False -> Nil
  }
  process.sleep_forever()
}

fn place(store, selling: shop.Shop(_), role, placer, n) -> Nil {
  use <- bool.guard(exists(env("FOLIO_SOCKET") <> "/enough"), Nil)
  let id =
    string.join([role, os_pid(), int.to_string(placer), int.to_string(n)], "-")
  let _ = runtime.submit(store, id, selling.place, Order(id, 1))
  process.sleep(15)
  place(store, selling, role, placer, n + 1)
}

/// Wait until nothing is left that a process of the new release would do.
pub fn drained() -> Nil {
  let pool = connect("new")
  wait(pool, 1200)
}

fn wait(pool, left: Int) -> Nil {
  let pending =
    installed.number(
      pool,
      "SELECT count(*) FROM shop.folio_pending WHERE NOT paused",
    )
  use <- bool.guard(pending == 0, Nil)
  use <- bool.lazy_guard(left == 0, fn() {
    io.println("race: still pending " <> int.to_string(pending))
  })
  process.sleep(100)
  wait(pool, left - 1)
}

/// Read what became of every order. With `CONTROL` the library copies for the
/// listeners of the process that copies, and must have lost some.
pub fn judge() -> Nil {
  let pool = connect("new")
  let count = fn(sql) { installed.number(pool, "SELECT count(*) " <> sql) }
  // The ID of an order's event is not in its row, so the text joins them.
  let joined =
    "FROM shop.orders o JOIN shop.folio_journal j ON j.machine = 'order_placed' AND j.command = "
    <> encoded
    <> " JOIN race.copied c ON c.id = j.id LEFT JOIN loyalty.heard h ON h.id = o.id "
  let after = joined <> "WHERE c.at > (SELECT min(at) FROM race.marks)"
  let orders = count("FROM shop.orders")
  let by_old = count(after <> " AND c.by = 'race_old'")
  let missed = count(after <> " AND h.id IS NULL")
  let in_all =
    count(
      "FROM shop.orders o LEFT JOIN loyalty.heard h ON h.id = o.id WHERE h.id IS NULL",
    )
  let wrong = {
    use sum, name <- list.fold(["billing", "shipping"], 0)
    sum
    + count(
      "FROM shop.orders o LEFT JOIN "
      <> name
      <> ".heard h ON h.id = o.id WHERE h.times IS DISTINCT FROM 1",
    )
  }
  let doubled = count("FROM loyalty.heard WHERE times <> 1")
  let paused = count("FROM shop.folio_pending WHERE paused")
  let lost =
    orders
    - count(joined)
    + wrong
    + doubled
    + paused
    + count("FROM shop.folio_pending")
  let said =
    [
      #("orders", orders),
      #("copied by the older release after the subscription", by_old),
      #("of all copied after it missed by the new listener", missed),
      #("missed by it in all", in_all),
      #("otherwise lost, doubled, paused or left", lost),
    ]
    |> list.map(fn(one) { int.to_string(one.1) <> " " <> one.0 })
    |> string.join(", ")
  io.println("race: " <> said)
  // Both releases must have been at work, or this shows nothing.
  let assert True = orders > 100 && by_old > 20 as said
  let assert True = lost == 0 as said
  let assert True = case env("RACE") {
    "control" -> missed > 0
    "import" -> missed == 0 && in_all == 0
    _ -> missed == 0
  }
    as said
  Nil
}

/// The event's text as the codecs write it: two parts in unpadded base64url.
const encoded =
  "rtrim(translate(encode(convert_to(o.id, 'UTF8'), 'base64'), E'+/\\n', '-_'), '=') || '.' || rtrim(translate(encode(convert_to(o.total::text, 'UTF8'), 'base64'), '+/', '-_'), '=')"
