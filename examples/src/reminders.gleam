//// Two workflows in one context, the smallest use of a deadline: scheduling
//// an item's review arms a reminder, which resumes ten milliseconds later as
//// a turn of its own and counts itself. An item is scheduled once.

import folio/codec
import folio/context
import folio/port.{type Memory, type Port, type Postgres}
import folio/runtime
import folio/workflow.{type Address, Accept, Refuse}
import gleam/dict.{type Dict}
import gleam/erlang/process
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/time/duration
import gleam/time/timestamp
import pog
import reminders/sql
import timing

pub type Reminders(mode) {
  Reminders(
    program: context.Definition(mode),
    start: Address(String, Nil, String),
  )
}

/// Both commands are the item's name.
pub type Ports(mode) {
  Ports(
    /// The state is whether the item's review is scheduled.
    start: Port(mode, String, Bool, Nil, Nil),
    /// The state is how often the item was reminded.
    remind: Port(mode, String, Int, Nil, Int),
  )
}

/// Scheduling keeps evidence for replay; a reminder does not.
pub fn new(ports: Ports(mode)) -> Result(Reminders(mode), context.Problem) {
  let ctx = context.rooted("reminders", codec.text) |> context.revision(1)
  let #(ctx, reminder) =
    workflow.at(
      ctx,
      "reminder",
      command: codec.text,
      key: fn(id) { id },
      answer: codec.integer,
      refusal: codec.unit,
    )
  let #(ctx, start) =
    workflow.at(
      ctx,
      "start",
      command: codec.text,
      key: fn(id) { id },
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, review) = workflow.deadline(ctx, "review", of: start, to: reminder)
  let schedule =
    workflow.define(
      start,
      ports.start |> port.recorded(state: codec.boolean, facts: codec.unit),
      decide: fn(scheduled, _, _, _) {
        case scheduled {
          True -> Refuse("already scheduled")
          False -> Accept(Nil, Nil)
        }
      },
      evolve: fn(_, _) { True },
      react: fn(s, t) {
        [
          workflow.arm(
            review,
            s.command,
            due: timestamp.add(t, duration.milliseconds(10)),
          ),
        ]
      },
    )
  let notify =
    workflow.define(
      reminder,
      ports.remind,
      decide: fn(n, _, _, _) { Accept(n + 1, 1) },
      evolve: fn(n, d) { n + d },
      react: fn(_, _) { [] },
    )
  use program <- result.map(
    ctx
    |> context.workflow(schedule)
    |> context.workflow(notify)
    |> context.build,
  )
  Reminders(program, start)
}

// --- memory ----------------------------------------------------------------

pub type Reviews {
  Reviews(scheduled: Set(String), counts: Dict(String, Int))
}

pub fn no_reviews() -> Reviews {
  Reviews(scheduled: set.new(), counts: dict.new())
}

pub fn memory() -> Ports(Memory(Reviews)) {
  Ports(
    start: port.memory(
      load: fn(db: Reviews, id) { #(set.contains(db.scheduled, id), Nil) },
      save: fn(db, s) {
        Reviews(..db, scheduled: set.insert(db.scheduled, s.command))
      },
    ),
    remind: port.memory(
      load: fn(db: Reviews, id) {
        #(dict.get(db.counts, id) |> result.unwrap(0), Nil)
      },
      save: fn(db, s) {
        Reviews(..db, counts: dict.insert(db.counts, s.command, s.after))
      },
    ),
  )
}

// --- PostgreSQL ------------------------------------------------------------

pub fn postgres() -> Ports(Postgres) {
  Ports(
    start: port.postgres(
      load: fn(db, id) {
        use review <- result.map(port.one(db, sql.scheduled(_, id)))
        #(review.found, Nil)
      },
      save: fn(db, s) { port.wrote(db, sql.schedule(_, s.command), rows: 1) },
    ),
    remind: port.postgres(
      load: fn(db, id) {
        use row <- result.map(port.optional(db, sql.count(_, id)))
        case row {
          Some(row) -> #(row.count, Nil)
          None -> #(0, Nil)
        }
      },
      save: fn(db, s) {
        port.wrote(db, sql.put_count(_, s.command, s.after), rows: 1)
      },
    ),
  )
}

/// How often an item was reminded, read outside any turn; `None` is never.
pub fn reminded(pool: process.Name(pog.Message), item: String) -> Option(Int) {
  case sql.count(pog.named_connection(pool), item) {
    Ok(pog.Returned(rows: [row], ..)) -> Some(row.count)
    Ok(pog.Returned(rows: [], ..)) -> None
    _ -> panic as { "the reminders of " <> item <> " cannot be read" }
  }
}

pub fn main() -> Nil {
  let assert Ok(app) = new(memory())
  let s = runtime.memory(app.program, no_reviews()) |> runtime.checked
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "first", app.start, "one")
  let assert Ok(s) = runtime.at(s, timing.moment(1))
  let assert Ok(#(s, runtime.Refused("already scheduled"))) =
    runtime.submit(s, "second", app.start, "one")
  let assert Ok(s) = runtime.at(s, timing.moment(9))
  let assert Ok([]) = runtime.ready(s, 10)
  let assert Ok(s) = runtime.at(s, timing.moment(10))
  let assert Ok([w]) = runtime.ready(s, 10)
  let assert Ok(#(s, runtime.Recorded("reminder", runtime.Accepted("1")))) =
    runtime.deliver(s, w)
  let assert Ok(s) = runtime.at(s, timing.moment(11))
  let assert Ok(#(s, runtime.Recorded("reminder", runtime.Accepted("1")))) =
    runtime.deliver(s, w)
  let assert Ok(1) = dict.get(runtime.data(s).counts, "one")
  Nil
}
