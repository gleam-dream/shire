//// One deadline slot under replacement, cancellation and delivery at once,
//// plus late, out-of-order and stale tickets.
////
//// A lease arms or cancels its "expiry" slot. Each armed version targets a
//// separate fire workflow that counts how often that version fired. A
//// ticket fetched before a replacement or cancellation must become
//// Obsolete without effect, every redelivery of a committed ticket must
//// return its receipt, and a cancelled slot must never come back.

import adversity_deadlines/sql
import adversity_support as s
import check
import folio/codec
import folio/context
import folio/error
import folio/port.{type Port}
import folio/runtime
import folio/workflow
import gleam/int
import gleam/io
import gleam/list
import gleam/option
import gleam/result
import gleam/string
import installed
import pog

/// The lease, and the version of its deadline. Version zero cancels.
type Change =
  #(String, Int)

type Lease {
  Lease(
    program: context.Definition(port.Postgres),
    lease: workflow.Address(Change, String, Nil),
    fire: workflow.Address(Change, Int, Nil),
  )
}

fn app() -> Lease {
  let ctx =
    context.rooted("adversity_deadlines", codec.text) |> context.revision(1)
  let command = codec.pair(codec.text, codec.integer)
  let #(ctx, lease) =
    workflow.at(
      ctx,
      "lease",
      key: fn(c: Change) { c.0 },
      command: command,
      answer: codec.text,
      refusal: codec.unit,
    )
  let #(ctx, fire) =
    workflow.at(
      ctx,
      "fire",
      key: fn(c: Change) { c.0 },
      command: command,
      answer: codec.integer,
      refusal: codec.unit,
    )
  // Any version but zero replaces the slot. The answer is the lease's whole
  // history, which tells in what order its turns committed.
  let leasing =
    workflow.define(
      lease,
      history(),
      decide: fn(past, _, c: Change, _) {
        workflow.Accept(describe(list.append(past, [c.1])), c)
      },
      evolve: fn(past, c: Change) { list.append(past, [c.1]) },
      react: fn(_, c: Change, now) {
        case c.1 {
          0 -> [workflow.disarm("expiry")]
          _ -> [workflow.arm(fire, c, slot: "expiry", due: now)]
        }
      },
    )
  let firing =
    workflow.define(
      fire,
      times() |> port.recorded(state: codec.integer, facts: codec.unit),
      decide: fn(n, _, _, _) { workflow.Accept(n + 1, n + 1) },
      evolve: fn(_, n) { n },
      react: fn(_, _, _) { [] },
    )
  let assert Ok(program) =
    ctx
    |> context.workflow(leasing)
    |> context.workflow(firing)
    |> context.build
  Lease(program, lease, fire)
}

fn describe(versions: List(Int)) -> String {
  list.map(versions, fn(version) {
    case version {
      0 -> "c"
      v -> "a" <> int.to_string(v)
    }
  })
  |> string.join(",")
}

/// The versions a lease was given, in order. A change adds one row.
fn history() -> Port(port.Postgres, Change, List(Int), Nil, Change) {
  port.postgres(
    load: fn(db, c: Change) {
      use rows <- result.map(port.rows(sql.changes(db, c.0)))
      #(list.map(rows, fn(row) { row.version }), Nil)
    },
    save: fn(db, s) {
      let #(lease, version) = s.command
      use version <- result.try(port.bigint(version))
      let position = list.length(s.after)
      port.wrote(sql.add_change(db, lease, position, version), rows: 1)
    },
  )
}

/// How often one version of a lease fired.
fn times() -> Port(port.Postgres, Change, Int, Nil, Int) {
  port.postgres(
    load: fn(db, c: Change) {
      use version <- result.try(port.bigint(c.1))
      use row <- result.map(port.optional(sql.times(db, c.0, version)))
      #(option.map(row, fn(row) { row.times }) |> option.unwrap(0), Nil)
    },
    save: fn(db, s) {
      let #(lease, version) = s.command
      use version <- result.try(port.bigint(version))
      use times <- result.try(port.bigint(s.after))
      port.wrote(sql.put_times(db, lease, version, times), rows: 1)
    },
  )
}

@external(erlang, "folio_ffi", "child_id")
fn child_id(parent: String, index: Int) -> String

fn work_of(id: String) -> String {
  child_id("input:" <> id, 0)
}

fn ticket(store: runtime.Store(m), id: String) -> runtime.Ticket {
  let work = work_of(id)
  let assert Ok(tickets) = runtime.ready(store, 1000)
  case list.find(tickets, fn(t) { runtime.id(t) == work }) {
    Ok(t) -> t
    Error(_) -> panic as { "no pending ticket for " <> id }
  }
}

fn fired(admin: pog.Connection, key: String) -> List(#(Int, Int)) {
  let assert Ok(fired) = sql.fired(admin, key)
  list.map(fired.rows, fn(row) { #(row.version, row.times) })
}

fn lease(store, app: Lease, id: String, key: String, version: Int) {
  let assert Ok(#(_, runtime.Accepted(history))) =
    s.settle(
      fn() { runtime.submit(store, id, app.lease, #(key, version)) },
      40,
      s.Contention,
    )
  history
}

fn pending(admin: pog.Connection, ids: List(String)) -> Int {
  s.scalar(
    admin,
    "SELECT count(*) FROM adversity_deadlines.folio_pending WHERE id IN ('"
      <> string.join(list.map(ids, work_of), "','")
      <> "')",
  )
}

fn deterministic(pool, admin: pog.Connection) -> Nil {
  let app = app()
  installed.emptied(pool, "adversity_deadlines")
  let store = installed.open(app.program, pool) |> runtime.checked
  let k = "det"
  // The slot is armed for the turn's own time, so it is due at once: an
  // early delivery is covered by `clock_check` and the memory tests.
  let _ = lease(store, app, "v1", k, 1)
  let t1 = ticket(store, "v1")
  // Replaced before delivery: the fetched ticket is now stale.
  let _ = lease(store, app, "v2", k, 2)
  let assert Error(error.Obsolete) = runtime.deliver(store, t1)
  s.check(pending(admin, ["v1", "v2"]) == 1, "one item per slot")
  let t2 = ticket(store, "v2")
  let assert Ok(_) = runtime.deliver(store, t2)
  let assert Ok(_) = runtime.deliver(store, t2)
  // Delivering the replacement does not revive the stale ticket.
  let assert Error(error.Obsolete) = runtime.deliver(store, t1)
  s.check(fired(admin, k) == [#(2, 1)], "only v2 fired, once")
  // Cancelled before delivery.
  let _ = lease(store, app, "v3", k, 3)
  let t3 = ticket(store, "v3")
  let _ = lease(store, app, "cancel3", k, 0)
  let assert Error(error.Obsolete) = runtime.deliver(store, t3)
  s.check(pending(admin, ["v3"]) == 0, "cancelled slot is gone")
  // Out of order: a later arm, a late duplicate cancel with a new ID that
  // finds nothing to cancel, and the old ticket arriving last.
  let _ = lease(store, app, "v4", k, 4)
  let t4 = ticket(store, "v4")
  let assert Ok(_) = runtime.deliver(store, t4)
  let assert "a1,a2,a3,c,a4,c" = lease(store, app, "cancel4", k, 0)
  let assert Error(error.Obsolete) = runtime.deliver(store, t3)
  let assert Ok(_) = runtime.deliver(store, t4)
  s.check(fired(admin, k) == [#(2, 1), #(4, 1)], "v2 and v4 fired once")
  // A ticket is tied to the store that fetched it.
  let reopened = installed.open(app.program, pool)
  let assert Error(error.Mismatch(_)) = runtime.deliver(reopened, t4)
  let assert Ok(runtime.Reproduced) = runtime.replay_delivery(store, t4)
  let assert Ok([]) = runtime.ready(store, 10)
  Nil
}

type Round {
  Round(
    key: String,
    deliveries: List(Result(Nil, error.Fault)),
    replaced: String,
    cancelled: String,
  )
}

type Reply {
  Delivery(Result(Nil, error.Fault))
  Replaced(String)
  Cancelled(String)
}

fn race(pool, admin: pog.Connection, rounds: Int) -> #(Int, Int, Int) {
  let app = app()
  installed.emptied(pool, "adversity_deadlines")
  let store = installed.open(app.program, pool) |> runtime.checked
  let keys = s.repeat(rounds, fn(i) { "k" <> int.to_string(i) })
  // Arm version one everywhere and fetch every ticket before racing.
  list.each(keys, fn(k) {
    let _ = lease(store, app, "a1-" <> k, k, 1)
    Nil
  })
  let tickets = list.map(keys, fn(k) { #(k, ticket(store, "a1-" <> k)) })
  let jobs =
    list.map(tickets, fn(pair) {
      let #(k, t1) = pair
      fn() {
        let deliver = fn() {
          s.settle(fn() { runtime.deliver(store, t1) }, 40, s.Contention)
          |> result_nil
        }
        let replies =
          s.concurrent(
            [
              fn() { Delivery(deliver()) },
              fn() { Delivery(deliver()) },
              fn() { Delivery(deliver()) },
              fn() { Replaced(lease(store, app, "a2-" <> k, k, 2)) },
              fn() { Cancelled(lease(store, app, "c-" <> k, k, 0)) },
            ],
            30_000,
          )
        let assert [Replaced(replaced)] =
          list.filter(replies, fn(r) {
            case r {
              Replaced(_) -> True
              _ -> False
            }
          })
        let assert [Cancelled(cancelled)] =
          list.filter(replies, fn(r) {
            case r {
              Cancelled(_) -> True
              _ -> False
            }
          })
        let deliveries =
          list.filter_map(replies, fn(r) {
            case r {
              Delivery(d) -> Ok(d)
              _ -> Error(Nil)
            }
          })
        Round(k, deliveries, replaced, cancelled)
      }
    })
  let results = s.concurrent(jobs, 60_000)
  let counts =
    list.fold(results, #(0, 0, 0), fn(acc, round) {
      let k = round.key
      let assert Ok(t1) = list.key_find(tickets, k)
      // All three deliveries agree: either the ticket committed once and
      // every redelivery returned its receipt, or it was superseded.
      let delivered = case list.unique(round.deliveries) {
        [Ok(Nil)] -> True
        [Error(error.Obsolete)] -> False
        other -> panic as { "deliveries disagreed: " <> string.inspect(other) }
      }
      let fires = fired(admin, k)
      case delivered {
        True -> s.check(fires == [#(1, 1)], "v1 fired exactly once")
        False -> s.check(fires == [], "a superseded ticket had no effect")
      }
      // The final history orders the replacement and the cancellation.
      let last = case round.replaced, round.cancelled {
        "a1,a2", "a1,a2,c" -> "c"
        "a1,c,a2", "a1,c" -> "a2"
        r, c ->
          panic as {
            "replace and cancel did not serialize: " <> r <> " / " <> c
          }
      }
      let assert Ok(changes) = sql.changes(admin, k)
      let final = describe(list.map(changes.rows, fn(row) { row.version }))
      s.check(
        string.ends_with(final, "," <> last),
        "final history ends with the later turn",
      )
      s.check(pending(admin, ["a1-" <> k]) == 0, "v1 never stays pending")
      // A cancelled slot is not resurrected by the late replacement.
      case last {
        "c" ->
          s.check(
            pending(admin, ["a2-" <> k]) == 0,
            "cancelled last: no pending",
          )
        _ ->
          s.check(
            pending(admin, ["a2-" <> k]) == 1,
            "replaced last: v2 pending",
          )
      }
      // The stale ticket keeps its verdict.
      let again = runtime.deliver(store, t1) |> result_nil
      case delivered {
        True -> s.check(again == Ok(Nil), "redelivery returned the receipt")
        False -> s.check(again == Error(error.Obsolete), "still obsolete")
      }
      case delivered, last {
        True, "c" -> #(acc.0 + 1, acc.1, acc.2 + 1)
        True, _ -> #(acc.0 + 1, acc.1, acc.2)
        False, "c" -> #(acc.0, acc.1 + 1, acc.2 + 1)
        False, _ -> #(acc.0, acc.1 + 1, acc.2)
      }
    })
  // Drain what remains: only replacements armed last, each fires once.
  let assert Ok(left) = runtime.ready(store, 1000)
  s.check(
    list.length(left) == rounds - counts.2,
    "one pending per slot replaced last",
  )
  list.each(left, fn(t) {
    let assert Ok(_) = runtime.deliver(store, t)
    let assert Ok(_) = runtime.deliver(store, t)
  })
  list.each(keys, fn(k) {
    s.check(
      list.all(fired(admin, k), fn(row) { row.1 == 1 }),
      "no version fired twice",
    )
  })
  let assert Ok([]) = runtime.ready(store, 10)
  counts
}

fn result_nil(r: Result(a, error.Fault)) -> Result(Nil, error.Fault) {
  case r {
    Ok(_) -> Ok(Nil)
    Error(e) -> Error(e)
  }
}

pub fn main() -> Nil {
  let pool = check.connect()
  let admin = pog.named_connection(pool)
  deterministic(pool, admin)
  let rounds = 32
  let #(delivered, superseded, cancelled) = race(pool, admin, rounds)
  io.println(
    "Deadline slot: stale, cancelled and out-of-order tickets had no effect; "
    <> int.to_string(rounds)
    <> " races of 3 deliveries vs replace vs cancel gave "
    <> int.to_string(delivered)
    <> " delivered once, "
    <> int.to_string(superseded)
    <> " obsolete, "
    <> int.to_string(cancelled)
    <> " ending cancelled with nothing pending and no version firing twice",
  )
  s.report("Adversity deadlines")
}
