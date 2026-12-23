//// Events in memory: every listener hears every order once, under every
//// schedule that is tried, with deliveries that stop halfway.

import feed.{Post}
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/result
import gleam/string
import shire/error
import shire/internal/engine
import shire/runtime
import shire/schedule.{Deliver, Faulted, Settle, Submit}
import shire/simulation
import shop.{type Book, Order}

/// One test alone, for `scripts/planted`.
pub fn main() -> Nil {
  case scenario() {
    "one_key_twice_test" -> one_key_twice_test()
    "a_ticket_used_again_test" -> a_ticket_used_again_test()
    other -> panic as other
  }
}

@external(erlang, "shire_test_ffi", "scenario")
fn scenario() -> String

type World =
  Dict(String, Book)

fn world(links, always, settled) {
  let selling = shop.shop(shop.orders_memory())
  let names = ["billing", "loyalty", "shipping"]
  let listeners =
    list.map(names, fn(name) { shop.listener(name, shop.heard_memory()) })
  let see = fn(name) {
    fn(world, s) { dict.insert(world, name, runtime.data(s)) }
  }
  let calls = [
    simulation.call("one", selling.place, Order("1", 5)),
    simulation.call("two", selling.place, Order("2", 7)),
    simulation.call("three", selling.place, Order("3", -1)),
  ]
  simulation.new(
    world: dict.new(),
    contexts: [
      simulation.context(
        runtime.memory(selling.definition, dict.new()),
        see("shop"),
      ),
      ..list.map2(names, listeners, fn(name, listener) {
        simulation.context(
          runtime.memory(listener.definition, dict.new()),
          see(name),
        )
      })
    ],
    links: links(selling, listeners),
    calls:,
    always:,
    idle: fn(_) { Ok(Nil) },
    settled:,
  )
}

fn all(selling, listeners) {
  let assert [billing, loyalty, shipping] = listeners
  [
    shop.heard_by(selling, "billing", billing),
    shop.heard_by(selling, "loyalty", loyalty),
    shop.heard_by(selling, "shipping", shipping),
  ]
}

fn book(world: World, name: String) -> Book {
  dict.get(world, name) |> result.unwrap(dict.new())
}

fn once(world: World) -> Result(Nil, String) {
  use name <- list.try_each(["billing", "loyalty", "shipping"])
  case list.all(dict.values(book(world, name)), fn(times) { times == 1 }) {
    True -> Ok(Nil)
    False -> Error(name <> " heard an order twice")
  }
}

/// Each listener refuses the third order, so it has two.
fn everyone(names) {
  fn(world: World) {
    use name <- list.try_each(names)
    case dict.keys(book(world, name)) |> list.sort(string.compare) {
      ["1", "2"] -> Ok(Nil)
      heard -> Error(name <> " heard " <> string.inspect(heard))
    }
  }
}

pub fn explored_test() -> Nil {
  let three = ["billing", "loyalty", "shipping"]
  let assert Ok(sim) = world(all, once, everyone(three))
  use seed <- list.each(int.range(0, 300, [], fn(all, n) { [n, ..all] }))
  let assert Ok(run) = simulation.explore(sim, seed, 60)
  assert simulation.run(sim, run.schedule) == Ok(run)
}

/// The names that a schedule uses, and what a trace says.
pub fn named_test() -> Nil {
  let assert Ok(sim) = world(all, once, fn(_) { Ok(Nil) })
  let assert Ok(run) =
    simulation.run(sim, [
      Submit("one"),
      Deliver("one.order_placed"),
      Deliver("one.order_placed/loyalty"),
    ])
  assert dict.size(book(run.world, "loyalty")) == 1
  assert dict.size(book(run.world, "billing")) == 0
  let assert [_, copied, delivered] = run.trace
  let assert [commit] = copied.commits
  assert commit.outcome == "heard by billing, loyalty, shipping"
  assert list.length(delivered.commits) == 2
}

/// The control: a listener that is left out is found, with a short schedule.
pub fn left_out_test() -> Nil {
  let two = fn(selling, listeners) { list.drop(all(selling, listeners), 1) }
  let assert Ok(sim) = world(two, once, everyone(["billing"]))
  let assert Error(failure) = simulation.explore(sim, 1, 60)
  assert failure.problem == schedule.Broken("billing heard []")
}

pub fn refused_links_test() -> Nil {
  let twice = fn(selling, listeners) {
    let assert [billing, loyalty, _] = listeners
    [
      shop.heard_by(selling, "billing", billing),
      shop.heard_by(selling, "billing", loyalty),
    ]
  }
  let assert Error(error.Invalid("link")) =
    world(twice, once, fn(_) { Ok(Nil) }) |> result.replace(Nil)
  // Nobody has to listen.
  let assert Ok(_) = world(fn(_, _) { [] }, once, fn(_) { Ok(Nil) })
  Nil
}

/// A memory store holds a link to its subscription as PostgreSQL does.
pub fn another_address_test() -> Nil {
  let selling = shop.shop(shop.orders_memory())
  let billing = shop.listener("billing", shop.heard_memory())
  let link = shop.heard_by(selling, "billing", billing)
  let assert Ok(store) =
    runtime.memory(selling.definition, dict.new())
    |> engine.keep_in_memory(link, "billing.hear")
  let assert Ok(_) = engine.keep_in_memory(store, link, "billing.hear")
  let assert Error(error.Invalid(_)) =
    engine.keep_in_memory(store, link, "loyalty.hear") |> result.replace(Nil)
  Nil
}

/// One key twice, in one turn or in two, before the first was copied and after:
/// the same text is one event, which leaves nothing in the queue, and another
/// text is refused.
pub fn one_key_twice_test() -> Nil {
  let run = fn(posts, schedule) {
    let feed = feed.feed(feed.in_memory())
    let assert Ok(sim) =
      simulation.new(
        world: dict.new(),
        contexts: [
          simulation.context(
            runtime.memory(feed.definition, dict.new()),
            fn(_, store) { runtime.data(store) },
          ),
        ],
        links: [],
        calls: list.map(posts, fn(post: #(String, List(feed.Item))) {
          simulation.call(post.0, feed.post, Post(post.0, post.1, 0))
        }),
        always: fn(_) { Ok(Nil) },
        idle: fn(_) { Ok(Nil) },
        settled: fn(_) { Ok(Nil) },
      )
    simulation.run(sim, schedule)
    |> result.map(fn(run) { dict.size(run.world) })
    |> result.map_error(fn(failure) { failure.problem })
  }
  let item = #("k", "text")
  let other = #("k", "another")
  let reused = Error(Faulted(error.ReusedId))
  let together = fn(items) { run([#("a", items)], [Submit("a"), Settle]) }
  assert together([item, item]) == Ok(1)
  assert together([item, other]) == reused
  let waiting = fn(second) {
    run([#("a", [item]), #("b", [second])], [Submit("a"), Submit("b"), Settle])
  }
  assert waiting(item) == Ok(2)
  assert waiting(other) == reused
  let copied = fn(second) {
    run([#("a", [item]), #("b", [second])], [
      Submit("a"),
      Settle,
      Submit("b"),
      Settle,
    ])
  }
  assert copied(item) == Ok(2)
  assert copied(other) == reused
}

/// A repeat takes its own item from the queue, and not one that came since.
pub fn a_ticket_used_again_test() -> Nil {
  let feed = feed.feed(feed.in_memory())
  let store = runtime.memory(feed.definition, dict.new())
  assert feed.used_again(store, feed) == [#("k", "another")]
}
