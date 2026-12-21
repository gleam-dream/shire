//// A receiver creates two links before their parent. On failure, the
//// entire proposal disappears while the incoming ticket stays consumed.

import folio
import folio/codec
import folio/columns
import folio/data
import folio/error
import folio/mapping
import gleam/erlang/process
import gleam/string
import pog
import timing

pub fn check(pool: process.Name(pog.Message)) -> Nil {
  family(pool)
  let ctx = folio.rooted("links", codec.text)
  let space = folio.space(ctx)
  let users = data.table(space, "users", codec.text, codec.unit)
  let tags = data.references(space, "tags", codec.text, users)
  let handles = data.references(space, "handles", codec.text, users)
  let request =
    folio.at(ctx, "request", fn(k) { k }, codec.text, codec.unit, codec.unit)
  let create =
    folio.at(ctx, "create", fn(k) { k }, codec.text, codec.unit, codec.unit)
  let producer =
    folio.member(
      request,
      fn(_) { data.yield(#(Nil, Nil)) },
      folio.rule(
        fn(_, _, k, _) { folio.Accept(Nil, k) },
        fn(_, _) { Nil },
        fn(_, k, _) { [folio.send(create, k)] },
      ),
      fn(_, _, _) { [] },
    )
  let receiver =
    folio.machine(
      create,
      fn(key) {
        use tag <- data.read(data.get(tags, key))
        use handle <- data.read(data.get(handles, key))
        use user <- data.read(data.get(users, key))
        data.yield(#(tag, handle, user))
      },
      fn(_) { #(Nil, Nil) },
      folio.rule(
        fn(_, _, k, _) { folio.Accept(Nil, k) },
        fn(_, _) { Nil },
        fn(_, k, t) { [folio.arm("followup", t + 1, request, k)] },
      ),
      fn(rows, _, k) {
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
    )
  let assert Ok(p) =
    folio.build(
      ctx,
      [data.define(tags), data.define(handles), data.define(users)],
      [producer, receiver],
    )
  let assert Ok(db) = folio.postgres(p, pool)
  run(db, timing.database(), request, create, users, tags, handles)
  run(folio.memory(p), timing.memory(), request, create, users, tags, handles)
}

fn run(
  start: folio.Store(m),
  clock: timing.Clock(m),
  request,
  create,
  users,
  tags,
  handles,
) -> Nil {
  let assert Error(error.Invalid("tags")) =
    folio.submit(start, "bad", create, "oversize")
  let assert Ok(#(s, folio.Accepted(Nil))) =
    folio.submit(start, "queue", request, "missing")
  let assert Ok([ticket]) = folio.ready(s, 1)
  let assert Ok(#(s, refused)) = folio.deliver(s, ticket)
  let assert folio.Delivered(_, folio.ReferenceViolation("handles")) = refused
  let s = clock.set(s, 1)
  let assert Ok(#(s, again)) = folio.deliver(s, ticket)
  let assert True = again == refused
  let assert Ok(folio.ConstraintDecision("handles")) =
    folio.replay_delivery(s, ticket)
  let assert Ok([]) = folio.inspect(s, data.all(users))
  let assert Ok([]) = folio.inspect(s, data.all(handles))
  let assert Ok([]) = folio.inspect(s, data.all(tags))
  let assert Ok([]) = folio.ready(clock.set(s, 10), 10)
  let assert Ok(#(s, folio.Accepted(Nil))) =
    folio.submit(s, "linked", create, "user")
  let assert Ok([#("user", "user")]) = folio.inspect(s, data.all(handles))
  let assert Ok([#("user", "user")]) = folio.inspect(s, data.all(tags))
  // The follow-up is armed one tick after the turn.
  let assert [_] = clock.ready(clock.set(s, 2), 1, 10)
  Nil
}

// Named-column links refer to the group key, while the original
// key/value links refer to the value. Both are checked at end of turn.
fn family(pool: process.Name(pog.Message)) -> Nil {
  let ctx = folio.rooted("family", codec.unit)
  let space = folio.space(ctx)
  let parents = data.records(space, "parents", "id", columns.text("name"))
  let children =
    data.children(
      space,
      "children",
      "parent_id",
      parents,
      "id",
      columns.boolean("active"),
    )
  let child = data.within(children, "p")
  let ep =
    folio.at(ctx, "change", fn(_) { Nil }, codec.text, codec.unit, codec.unit)
  let m =
    folio.mapped(
      ep,
      folio.rule(
        fn(_, _, cmd, _) { folio.Accept(Nil, cmd) },
        fn(s, _) { s },
        fn(_, _, _) { [] },
      ),
      mapping.rows(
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
    )
  let assert Ok(p) =
    folio.build(ctx, [data.grouped(children), data.define(parents)], [m])
  let assert Ok(db) = folio.postgres(p, pool)
  check_family(db, ep, parents, child)
  check_family(folio.memory(p), ep, parents, child)
  let drift =
    data.children(
      space,
      "children",
      "parent_id",
      parents,
      "id",
      columns.integer("active"),
    )
  let assert Ok(changed) =
    folio.build(ctx, [data.grouped(drift), data.define(parents)], [m])
  let assert Error(error.SchemaChanged) = folio.postgres(changed, pool)
  Nil
}

fn check_family(start: folio.Store(m), ep, parents, child) -> Nil {
  let assert Ok(#(s, folio.ReferenceViolation("children"))) =
    folio.submit(start, "a", ep, "orphan")
  let assert Ok(#(s, folio.Accepted(Nil))) = folio.submit(s, "b", ep, "both")
  let assert Ok(#(s, folio.ReferenceViolation("children"))) =
    folio.submit(s, "c", ep, "delete")
  let assert Ok([#("p", "parent")]) = folio.inspect(s, data.all(parents))
  let assert Ok([#("c", True)]) = folio.inspect(s, data.all(child))
  let assert Ok(#(s, folio.Accepted(Nil))) = folio.submit(s, "d", ep, "clear")
  let assert Ok([]) = folio.inspect(s, data.all(parents))
  let assert Ok([]) = folio.inspect(s, data.all(child))
  let assert Ok(folio.Reproduced) = folio.replay(s, "d")
  Nil
}
