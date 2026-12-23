//// An outlet more for a context that has a past, which is sent through it, and
//// the outlet's removal, which STORAGE.md quotes. `scripts/check` runs it.

import fan.{numbered}
import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/static_supervisor as supervisor
import gleam/result
import gleam/time/duration
import installed
import owing_check.{insist, stop, until}
import pog
import reply_check.{database}
import shire/codec
import shire/context
import shire/link
import shire/port.{type Port, type Postgres}
import shire/runtime.{type Store, Accepted, Outlet, Own, Queued}
import shire/workflow.{type Address, type Outlet}

type Pool =
  process.Name(pog.Message)

type Sale =
  #(String, Int)

type Shop {
  Shop(
    definition: context.Definition(Postgres),
    sell: Address(Sale, Nil, Nil),
    tell: Address(#(String, String), Nil, Nil),
    outlets: List(#(String, Outlet(Sale))),
  )
}

fn total(db, schema: String, sale: String) {
  use total <- result.map(
    port.optional(db, fn(conn) {
      pog.query("SELECT total FROM " <> schema <> ".sales WHERE id = $1")
      |> pog.parameter(pog.text(sale))
      |> pog.returning(d.at([0], d.int))
      |> pog.execute(conn)
    }),
  )
  #(total, Nil)
}

/// The sales of a schema. The state is the total, if there is one.
fn sales(schema: String) -> Port(Postgres, Sale, Option(Int), Nil, Int) {
  port.postgres(
    load: fn(db, sale: Sale) { total(db, schema, sale.0) },
    save: fn(db, s) {
      use conn <- port.wrote(db, rows: 1)
      pog.query("INSERT INTO " <> schema <> ".sales VALUES ($1, $2)")
      |> pog.parameter(pog.text(s.command.0))
      |> pog.parameter(pog.int(s.change))
      |> pog.execute(conn)
    },
  )
}

/// The same table, for a workflow that only reads it.
fn sold() -> Port(Postgres, #(String, String), Option(Int), Nil, Int) {
  port.postgres(
    load: fn(db, command: #(String, String)) { total(db, "shop", command.1) },
    save: fn(_, _) { Ok(Nil) },
  )
}

/// `serves` are the listeners that this release delivers to, and `tells` those
/// of them that still hear of new sales.
fn shop(serves: List(String), tells: List(String), rules: Int) -> Shop {
  let ctx = context.new("shop") |> context.revision(1) |> context.rules(rules)
  let sale = codec.pair(codec.text, codec.integer)
  let #(ctx, outlets) = {
    use ctx, name <- list.map_fold(serves, ctx)
    let #(ctx, outlet) = workflow.outlet(ctx, name, sale)
    #(ctx, #(name, outlet))
  }
  let #(ctx, sell) = keyed(ctx, "sell", sale)
  let #(ctx, tell) =
    workflow.apart(
      ctx,
      "tell",
      identity: codec.pair(codec.text, codec.text),
      command: codec.pair(codec.text, codec.text),
      key: fn(c) { c },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let selling =
    workflow.define(
      sell,
      sales("shop"),
      decide: once,
      evolve: fn(_, total) { Some(total) },
      react: fn(s, _) {
        use #(name, outlet) <- list.filter_map(outlets)
        case list.contains(tells, name) {
          True -> Ok(workflow.publish(outlet, s.command))
          False -> Error(Nil)
        }
      },
    )
  // Tell one listener, by its name, of a sale that is in the table.
  let telling =
    workflow.define(
      tell,
      sold(),
      decide: fn(sold, _, command: #(String, String), _) {
        case sold, list.key_find(outlets, command.0) {
          Some(total), Ok(_) -> workflow.Accept(Nil, total)
          _, _ -> workflow.Refuse(Nil)
        }
      },
      evolve: fn(sold, _) { sold },
      react: fn(s, _) {
        case list.key_find(outlets, s.command.0) {
          Ok(outlet) -> [workflow.publish(outlet, #(s.command.1, s.change))]
          Error(Nil) -> []
        }
      },
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(selling)
    |> context.workflow(telling)
    |> context.build
  Shop(definition:, sell:, tell:, outlets:)
}

fn keyed(ctx, name: String, sale) {
  workflow.apart(
    ctx,
    name,
    identity: codec.text,
    command: sale,
    key: fn(sale: Sale) { sale.0 },
    answer: codec.unit,
    refusal: codec.unit,
  )
}

/// The listener's rule: a sale that it has is refused, because it can hear of
/// one both as it happens and as part of the past.
fn once(known: Option(Int), _, sale: Sale, _) {
  case known {
    None -> workflow.Accept(Nil, sale.1)
    Some(_) -> workflow.Refuse(Nil)
  }
}

fn listener(name: String) {
  let ctx = context.new(name) |> context.revision(1)
  let #(ctx, note) = keyed(ctx, "note", codec.pair(codec.text, codec.integer))
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        note,
        sales(name),
        decide: once,
        evolve: fn(_, total) { Some(total) },
        react: fn(_, _) { [] },
      ),
    )
    |> context.build
  #(definition, note)
}

fn serving(shop: Shop, pool: Pool) -> Store(Postgres) {
  use store, #(name, outlet) <- list.fold(
    shop.outlets,
    installed.open(shop.definition, pool),
  )
  let #(definition, note) = listener(name)
  let link = link.forward(from: outlet, to: note, command: fn(sale) { sale })
  let assert Ok(store) =
    runtime.link(store, link, to: runtime.unopened(definition, pool))
  store
}

/// Send a listener what is in the table, a page after the other. The message ID
/// is made of the listener and the sale, so this may be stopped and run again.
fn send_past(shop: Shop, store: Store(Postgres), to: String, after: String) {
  let assert Ok(page) =
    runtime.read(store, fn(db) {
      use conn <- port.rows(db)
      pog.query("SELECT id FROM sales WHERE id > $1 ORDER BY id LIMIT 100")
      |> pog.parameter(pog.text(after))
      |> pog.returning(d.at([0], d.string))
      |> pog.execute(conn)
    })
  list.each(page, fn(sale) {
    insist(store, "past " <> to <> " " <> sale, shop.tell, #(to, sale))
  })
  case list.last(page) {
    Ok(last) -> send_past(shop, store, to, last)
    Error(Nil) -> Nil
  }
}

fn working(store: Store(Postgres), work: fn() -> a) -> a {
  let assert Ok(tree) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(runtime.supervised(store, duration.milliseconds(20)))
    |> supervisor.start
  let result = work()
  let assert Ok(Nil) = stop(tree.pid)
  result
}

/// Whether nothing waits for this outlet any more, paused or not, and no request
/// of it for an answer. In this order: what leaves the queue has none yet.
fn drained(store: Store(Postgres), name: String, outlet: Outlet(c)) -> Bool {
  let assert Ok(queues) = runtime.queues(store)
  let assert Ok(unanswered) = runtime.unanswered(store, outlet)
  let gone =
    list.all(queues, fn(queued) {
      queued.pending == 0 || queued.queue != Outlet(name)
    })
  gone && unanswered == []
}

fn done(shop: Shop, store: Store(Postgres), name: String) -> Bool {
  let assert Ok(outlet) = list.key_find(shop.outlets, name)
  drained(store, name, outlet)
}

pub fn main() -> Nil {
  let admin = installed.connect("postgres", pog.pool_size(_, 2))
  let pool = database(admin, "past")
  list.each(["shop", "stock", "report"], fn(name) {
    installed.new(pool, name, 1, [
      "CREATE TABLE "
      <> name
      <> ".sales (id text COLLATE \"C\" PRIMARY KEY, total bigint NOT NULL)",
    ])
  })
  let sell = fn(shop: Shop, store, who, n) {
    use sale <- list.each(numbered(who, n))
    let assert Accepted(Nil) = insist(store, sale, shop.sell, #(sale, 5))
  }
  let known = fn(name) {
    installed.number(pool, "SELECT count(*) FROM " <> name <> ".sales")
  }
  let first = shop(["stock"], ["stock"], 0)
  let old = serving(first, pool)
  sell(first, old, "before", 230)
  working(old, fn() {
    until("the first listener", 500, fn() { done(first, old, "stock") })
  })

  // The release that adds `report`, while an old node still sells.
  let second = shop(["stock", "report"], ["stock", "report"], 1)
  let new = serving(second, pool)
  sell(second, new, "new node", 10)
  sell(first, old, "old node", 10)
  working(new, fn() {
    until("both", 500, fn() {
      done(second, new, "stock") && done(second, new, "report")
    })
    let assert 10 = known("report")
    // The old nodes are gone: now nothing can be missed.
    send_past(second, new, "report", "")
    sell(second, new, "meanwhile", 10)
    send_past(second, new, "report", "")
    until("the past", 1500, fn() {
      done(second, new, "report") && done(second, new, "stock")
    })
  })
  let assert #(260, 260, 260) = #(
    known("shop"),
    known("stock"),
    known("report"),
  )
  // The past went only to the listener that lacked it.
  let assert 260 =
    installed.number(pool, "SELECT count(*) FROM stock.shire_journal")

  // Nothing new goes to `stock`, then what waits is delivered, and the release
  // after that does not have it.
  let third = shop(["stock", "report"], ["report"], 2)
  sell(second, new, "last", 5)
  let store = serving(third, pool)
  sell(third, store, "without", 5)
  let assert False = done(third, store, "stock")
  working(store, fn() {
    until("the last sales", 500, fn() {
      done(third, store, "stock") && done(third, store, "report")
    })
  })
  let fourth = shop(["report"], ["report"], 2)
  let assert Ok([Queued(Own, pending: 0, ..), Queued(Outlet("report"), ..)]) =
    runtime.queues(serving(fourth, pool))
  let assert #(270, 265, 270) = #(
    known("shop"),
    known("stock"),
    known("report"),
  )
  io.println(
    "postgres: a listener added beside an old node was sent the 240 sales that it had missed, twice, and took each once; another was removed when nothing waited for it",
  )
}
