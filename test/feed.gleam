//// A context whose posts announce what they are told to, any number of times:
//// once, twice in one turn, or again in a later one.
////
//// A post without an item is refused. One with a wait arms a deadline, by which
//// it is posted again without one, and a wait below zero disarms it.

import gleam/dict.{type Dict}
import gleam/dynamic/decode as d
import gleam/list
import gleam/option.{None, Some}
import gleam/result
import gleam/time/duration
import gleam/time/timestamp
import pog
import shire/codec.{type Codec}
import shire/context
import shire/event.{type Event}
import shire/internal/engine
import shire/port.{type Memory, type Port, type Postgres}
import shire/runtime.{Accepted}
import shire/workflow.{type Address, Accept, Refuse}

/// Its key and its text.
pub type Item =
  #(String, String)

pub type Post {
  Post(id: String, items: List(Item), wait_ms: Int)
}

pub type Feed(mode) {
  Feed(
    definition: context.Definition(mode),
    /// It answers how often the post was posted.
    post: Address(Post, Int, String),
    posted: Event(Item),
  )
}

fn item() -> Codec(Item) {
  codec.pair(codec.text, codec.text)
}

pub fn feed(posts: Port(mode, Post, Int, Nil, String)) -> Feed(mode) {
  let ctx = context.new("feed") |> context.revision(1)
  let #(ctx, posted) =
    event.declare(ctx, "posted", command: item(), key: fn(item: Item) { item.0 })
  let #(ctx, post) =
    workflow.apart(
      ctx,
      "post",
      identity: codec.text,
      command: codec.map(
        codec.pair(codec.text, codec.pair(codec.list(item()), codec.integer)),
        format: "post",
        into: fn(post: Post) { #(post.id, #(post.items, post.wait_ms)) },
        from: fn(parts) {
          let #(id, #(items, wait_ms)) = parts
          Ok(Post(id, items, wait_ms))
        },
      ),
      key: fn(post) { post.id },
      answer: codec.integer,
      refusal: codec.text,
    )
  let #(ctx, again) = workflow.deadline(ctx, "again", of: post, to: post)
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        post,
        port.recorded(posts, state: codec.integer, facts: codec.unit),
        decide: fn(times, _, post: Post, _) {
          case post.items {
            [] -> Refuse("nothing to post")
            _ -> Accept(times + 1, post.id)
          }
        },
        evolve: fn(times, _) { times + 1 },
        react: fn(step, now) {
          let Post(items:, wait_ms:, ..) as post = step.command
          let deadline = case wait_ms {
            0 -> []
            wait if wait < 0 -> [workflow.disarm(again)]
            wait -> [
              workflow.arm(
                again,
                Post(..post, wait_ms: 0),
                due: timestamp.add(now, duration.milliseconds(wait)),
              ),
            ]
          }
          list.append(list.map(items, event.announce(posted, _)), deadline)
        },
      ),
    )
    |> context.build
  Feed(definition:, post:, posted:)
}

/// A ticket is used again after its event was copied, while another text waits
/// under the same key. Gives the items that wait then.
pub fn used_again(store: runtime.Store(mode), feed: Feed(mode)) -> List(Item) {
  let post = fn(store, id, text) {
    let assert Ok(#(store, Accepted(1))) =
      runtime.submit(store, id, feed.post, Post(id, [#("k", text)], 0))
    store
  }
  let store = post(store, "a", "text")
  let assert Ok([ticket]) = runtime.ready(store, 10)
  let assert Ok(#(store, first)) = runtime.deliver(store, ticket)
  let store = post(store, "b", "another")
  let assert Ok(#(store, again)) = runtime.deliver(store, ticket)
  let assert True = again == first
  let assert Ok(waiting) = engine.upcoming(store, 10)
  use ticket <- list.map(waiting)
  let assert Ok(item) = codec.decode(item(), engine.work(ticket).message.body)
  item
}

pub type Posts =
  Dict(String, Int)

pub fn in_memory() -> Port(Memory(Posts), Post, Int, Nil, String) {
  port.memory(
    load: fn(posts, post: Post) {
      #(dict.get(posts, post.id) |> result.unwrap(0), Nil)
    },
    save: fn(posts, step: port.Step(Post, Int, String)) {
      dict.insert(posts, step.change, step.after)
    },
  )
}

pub const table =
  "CREATE TABLE feed.posts (id text COLLATE \"C\" PRIMARY KEY, times bigint NOT NULL)"

pub fn on_postgres() -> Port(Postgres, Post, Int, Nil, String) {
  port.postgres(
    load: fn(db, post: Post) {
      port.optional(db, fn(conn) {
        pog.query("SELECT times FROM posts WHERE id = $1::text")
        |> pog.parameter(pog.text(post.id))
        |> pog.returning(d.at([0], d.int))
        |> pog.execute(conn)
      })
      |> result.map(fn(times) {
        case times {
          None -> #(0, Nil)
          Some(times) -> #(times, Nil)
        }
      })
    },
    save: fn(db, step: port.Step(Post, Int, String)) {
      port.wrote(db, rows: 1, query: fn(conn) {
        pog.query(
          "INSERT INTO posts VALUES ($1, $2) ON CONFLICT (id) DO UPDATE SET times = excluded.times",
        )
        |> pog.parameter(pog.text(step.change))
        |> pog.parameter(pog.int(step.after))
        |> pog.execute(conn)
      })
    },
  )
}
