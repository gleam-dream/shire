//// A receiver creates two links before their parent. On failure, the
//// entire proposal disappears while the incoming ticket stays consumed.

import folio/codec
import folio/columns
import folio/context
import folio/data
import folio/error
import folio/runtime
import folio/storage
import folio/workflow
import gleam/erlang/process
import gleam/list
import gleam/string
import installed
import pog
import timing

type Links(mode) {
  Links(
    program: context.Definition(mode),
    request: workflow.Address(String, Nil, Nil),
    create: workflow.Address(String, Nil, Nil),
    users: storage.Table(storage.Whole(storage.Keyed), String, Nil),
    tags: storage.Table(storage.Whole(storage.Keyed), String, String),
    handles: storage.Table(storage.Whole(storage.Keyed), String, String),
  )
}

fn links() -> Links(mode) {
  let ctx = context.rooted("links", codec.text)
  let #(ctx, users) = storage.table(ctx, "users", codec.text, codec.unit)
  let #(ctx, tags) = storage.references(ctx, "tags", codec.text, users)
  let #(ctx, handles) = storage.references(ctx, "handles", codec.text, users)
  let #(ctx, request) =
    workflow.at(
      ctx,
      "request",
      key: fn(k) { k },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, create) =
    workflow.at(
      ctx,
      "create",
      key: fn(k) { k },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let producer =
    workflow.define(
      request,
      storage.rows(
        load: fn(_) { data.yield(#(Nil, Nil)) },
        project: fn(loaded) { loaded },
        save: fn(_, _, _) { [] },
      ),
      decide: fn(_, _, k, _) { workflow.Accept(Nil, k) },
      evolve: fn(_, _) { Nil },
      react: fn(_, k, _) { [workflow.send(create, k)] },
    )
  let receiver =
    workflow.define(
      create,
      storage.rows(
        load: fn(key) {
          use tag <- data.read(data.get(tags, key))
          use handle <- data.read(data.get(handles, key))
          use user <- data.read(data.get(users, key))
          data.yield(#(tag, handle, user))
        },
        project: fn(_) { #(Nil, Nil) },
        save: fn(rows, _, k) {
          let owner = case k {
            "oversize" -> string.repeat("z", 513)
            "missing" -> "unknown"
            _ -> k
          }
          [
            data.put(rows.0, owner),
            data.put(rows.1, owner),
            data.put(rows.2, Nil),
          ]
        },
      ),
      decide: fn(_, _, k, _) { workflow.Accept(Nil, k) },
      evolve: fn(_, _) { Nil },
      react: fn(_, k, t) {
        [workflow.arm(request, k, slot: "followup", due: t + 1)]
      },
    )
  let assert Ok(p) =
    ctx
    |> context.workflow(producer)
    |> context.workflow(receiver)
    |> context.build
  Links(p, request, create, users, tags, handles)
}

pub fn check(pool: process.Name(pog.Message)) -> Nil {
  family(pool)
  let app = links()
  let assert Ok(db) = installed.store(app.program, pool)
  // All work, due or future: the PostgreSQL backlog, and in memory what
  // a far later snapshot of the store would find ready.
  let backlog = fn(s) {
    let assert Ok(runtime.Backlog(pending: n, ..)) = runtime.backlog(s)
    n
  }
  let snapshot = fn(s) {
    let assert Ok(tickets) = runtime.ready(timing.at(s, 1_000_000_000), 100)
    list.length(tickets)
  }
  run(db, app, timing.database(), backlog)
  let app = links()
  run(runtime.memory(app.program, Nil), app, timing.memory(), snapshot)
}

fn run(
  start: runtime.Store(m),
  app: Links(m),
  clock: timing.Clock(m),
  pending: fn(runtime.Store(m)) -> Int,
) -> Nil {
  let Links(_, request, create, users, tags, handles) = app
  let assert Error(error.Invalid("tags")) =
    runtime.submit(start, "bad", create, "oversize")
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(start, "queue", request, "missing")
  let assert Ok([ticket]) = runtime.ready(s, 1)
  let assert Ok(#(s, refused)) = runtime.deliver(s, ticket)
  let assert runtime.Recorded(_, runtime.ReferenceViolation("handles")) =
    refused
  let s = clock.set(s, 1)
  let assert Ok(#(s, again)) = runtime.deliver(s, ticket)
  let assert True = again == refused
  let assert Ok(runtime.ReferenceViolated("handles")) =
    runtime.replay_delivery(s, ticket)
  let assert Ok([]) = runtime.inspect(s, data.all(users))
  let assert Ok([]) = runtime.inspect(s, data.all(handles))
  let assert Ok([]) = runtime.inspect(s, data.all(tags))
  // The violation discarded the follow-up too, not only its due copy.
  let assert Ok([]) = runtime.ready(clock.set(s, 10), 10)
  let assert 0 = pending(s)
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "linked", create, "user")
  let assert 1 = pending(s)
  let assert Ok([#("user", "user")]) = runtime.inspect(s, data.all(handles))
  let assert Ok([#("user", "user")]) = runtime.inspect(s, data.all(tags))
  // The follow-up is armed one tick after the turn.
  let assert [_] = clock.ready(clock.set(s, 2), 1, 10)
  Nil
}

type Family(mode) {
  Family(
    program: context.Definition(mode),
    // The same context with another shape of `children`.
    drifted: context.Definition(mode),
    change: workflow.Address(String, Nil, Nil),
    parents: storage.Table(storage.Whole(storage.Record), String, String),
    child: storage.Table(storage.Slice, String, Bool),
  )
}

// Named-column links refer to the group key, while the original
// key/value links refer to the value. Both are checked at end of turn.
fn family(pool: process.Name(pog.Message)) -> Nil {
  let app = related()
  let assert Ok(db) = installed.store(app.program, pool)
  check_family(db, app)
  let memory = related()
  check_family(runtime.memory(memory.program, Nil), memory)
  let assert Error(error.SchemaChanged) = installed.store(app.drifted, pool)
  Nil
}

fn related() -> Family(mode) {
  let ctx = context.rooted("family", codec.unit)
  let #(ctx, parents) =
    storage.records(
      ctx,
      "parents",
      key_column: "id",
      fields: columns.text("name"),
    )
  let #(ctx, ep) =
    workflow.at(
      ctx,
      "change",
      key: fn(_) { Nil },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  // The drift below declares another shape of `children` beside the same
  // parents, on a builder derived from `base`.
  let base = ctx
  let #(ctx, children) =
    storage.children(
      ctx,
      "children",
      group_column: "parent_id",
      parent: parents,
      key_column: "id",
      fields: columns.boolean("active"),
    )
  let child = data.within(children, "p")
  let m =
    workflow.define(
      ep,
      storage.rows(
        load: fn(_) {
          use p <- data.read(data.get(parents, "p"))
          use c <- data.read(data.get(child, "c"))
          data.yield(#(p, c))
        },
        project: fn(_) { #(Nil, Nil) },
        save: fn(rows, _, cmd) {
          case cmd {
            "orphan" -> [data.put(rows.1, True)]
            "both" -> [data.put(rows.1, True), data.put(rows.0, "parent")]
            "delete" -> [data.remove(rows.0)]
            _ -> [data.remove(rows.1), data.remove(rows.0)]
          }
        },
      ),
      decide: fn(_, _, cmd, _) { workflow.Accept(Nil, cmd) },
      evolve: fn(s, _) { s },
      react: fn(_, _, _) { [] },
    )
  let assert Ok(p) = ctx |> context.workflow(m) |> context.build
  let #(drift, _) =
    storage.children(
      base,
      "children",
      group_column: "parent_id",
      parent: parents,
      key_column: "id",
      fields: columns.integer("active"),
    )
  let assert Ok(drifted) = drift |> context.workflow(m) |> context.build
  Family(p, drifted, ep, parents, child)
}

fn check_family(start: runtime.Store(m), app: Family(m)) -> Nil {
  let Family(change: ep, parents:, child:, ..) = app
  let assert Ok(#(s, runtime.ReferenceViolation("children"))) =
    runtime.submit(start, "a", ep, "orphan")
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "b", ep, "both")
  let assert Ok(#(s, runtime.ReferenceViolation("children"))) =
    runtime.submit(s, "c", ep, "delete")
  let assert Ok([#("p", "parent")]) = runtime.inspect(s, data.all(parents))
  let assert Ok([#("c", True)]) = runtime.inspect(s, data.all(child))
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "d", ep, "clear")
  let assert Ok([]) = runtime.inspect(s, data.all(parents))
  let assert Ok([]) = runtime.inspect(s, data.all(child))
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "d")
  Nil
}
