//// A shared fixture for context invariants: shifts with a capacity, staff
//// rows grouped under their shift, and workflows that each forget to read
//// the shift's staff. Only the context invariant keeps a shift within its
//// capacity. Used by the memory tests and by `postgres_check`.

import folio/codec
import folio/columns
import folio/context
import folio/data
import folio/storage
import folio/workflow.{type Address}
import gleam/option.{type Option, None, Some}

pub const invariant = "within_capacity"

pub type Crew(mode) {
  Crew(
    definition: context.Definition(mode),
    /// Open a shift, or change its capacity, without reading its staff.
    open: Address(#(String, Int), Nil, String),
    /// Put a person on a shift without counting who is already on it.
    join: Address(#(String, String), Nil, String),
    /// Take a person off a shift.
    leave: Address(#(String, String), Nil, String),
    /// Move a person between two shifts: an apart workflow keyed by the
    /// person, writing rows under two roots.
    move: Address(#(String, #(String, String)), Nil, String),
    /// Ask for a join later, through queued work.
    invite: Address(#(String, String), Nil, String),
    /// Write a row no invariant guards.
    note: Address(#(String, String), Nil, String),
    staff: fn(String) -> data.Read(Int),
    notes: fn(String) -> data.Read(Option(String)),
  )
}

fn noop(_, _) {
  None
}

fn quiet(_, _, _) {
  []
}

/// With `guarded` False the same workflows run without the invariant: the
/// negative control.
pub fn new(name: String, guarded: Bool) -> Result(Crew(mode), context.Problem) {
  let ctx = context.rooted(name, codec.text)
  let #(ctx, shifts) =
    storage.records(
      ctx,
      "shifts",
      key_column: "shift_id",
      fields: columns.integer("cap"),
    )
  let #(ctx, staff) =
    storage.children(
      ctx,
      "staff",
      group_column: "shift_id",
      parent: shifts,
      key_column: "person",
      fields: columns.text("role"),
    )
  let #(ctx, notes) = storage.table(ctx, "notes", codec.text, codec.text)
  let pair = codec.pair(codec.text, codec.text)
  let #(ctx, open) =
    workflow.at(
      ctx,
      "open",
      key: fn(c: #(String, Int)) { c.0 },
      command: codec.pair(codec.text, codec.integer),
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, join) =
    workflow.under(
      ctx,
      "join",
      part: codec.text,
      key: fn(c) { c },
      command: pair,
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, leave) =
    workflow.under(
      ctx,
      "leave",
      part: codec.text,
      key: fn(c) { c },
      command: pair,
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, move) =
    workflow.apart(
      ctx,
      "move",
      identity: codec.text,
      key: fn(c: #(String, #(String, String))) { c.0 },
      command: codec.pair(codec.text, pair),
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, invite) =
    workflow.apart(
      ctx,
      "invite",
      identity: pair,
      key: fn(c) { c },
      command: pair,
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, note) =
    workflow.apart(
      ctx,
      "note",
      identity: codec.text,
      key: fn(c: #(String, String)) { c.0 },
      command: pair,
      answer: codec.unit,
      refusal: codec.text,
    )
  let place = fn(c: #(String, String)) {
    data.get(data.within(staff, c.0), c.1)
  }
  let builder =
    ctx
    |> context.workflow(workflow.define(
      open,
      storage.rows(
        load: fn(c: #(String, Int)) { data.get(shifts, c.0) },
        project: fn(_) { #(None, Nil) },
        save: fn(cell, _, cap) { [data.put(cell, cap)] },
      ),
      decide: fn(_, _, c: #(String, Int), _) { workflow.Accept(Nil, c.1) },
      evolve: noop,
      react: quiet,
    ))
    |> context.workflow(workflow.define(
      join,
      storage.rows(
        load: place,
        project: fn(cell) { #(data.value(cell), Nil) },
        save: fn(cell, _, _) { [data.put(cell, "crew")] },
      ),
      decide: fn(current, _, _, _) {
        case current {
          Some(_) -> workflow.Refuse("already on shift")
          None -> workflow.Accept(Nil, Nil)
        }
      },
      evolve: noop,
      // An effect a breach must discard.
      react: fn(_, _, _) { [workflow.send(note, #("joined", "yes"))] },
    ))
    |> context.workflow(workflow.define(
      leave,
      storage.rows(
        load: place,
        project: fn(cell) { #(data.value(cell), Nil) },
        save: fn(cell, _, _) { [data.remove(cell)] },
      ),
      decide: fn(current, _, _, _) {
        case current {
          Some(_) -> workflow.Accept(Nil, Nil)
          None -> workflow.Refuse("not on shift")
        }
      },
      evolve: noop,
      react: quiet,
    ))
    |> context.workflow(workflow.define(
      move,
      storage.rows(
        load: fn(c: #(String, #(String, String))) {
          let #(person, #(from, to)) = c
          use leaving <- data.read(place(#(from, person)))
          use arriving <- data.read(place(#(to, person)))
          data.yield(#(leaving, arriving))
        },
        project: fn(cells) { #(data.value(cells.0), Nil) },
        save: fn(cells, _, _) {
          [data.remove(cells.0), data.put(cells.1, "crew")]
        },
      ),
      decide: fn(current, _, _, _) {
        case current {
          Some(_) -> workflow.Accept(Nil, Nil)
          None -> workflow.Refuse("not on shift")
        }
      },
      evolve: noop,
      react: quiet,
    ))
    |> context.workflow(
      workflow.define(
        invite,
        storage.rows(
          load: fn(_) { data.yield(Nil) },
          project: fn(_) { #(None, Nil) },
          save: fn(_, _, _) { [] },
        ),
        decide: fn(_, _, c, _) { workflow.Accept(Nil, c) },
        evolve: noop,
        react: fn(_, c, _) { [workflow.send(join, c)] },
      ),
    )
    |> context.workflow(workflow.define(
      note,
      storage.rows(
        load: fn(c: #(String, String)) { data.get(notes, c.0) },
        project: fn(_) { #(None, Nil) },
        save: fn(cell, _, text) { [data.put(cell, text)] },
      ),
      decide: fn(_, _, c: #(String, String), _) { workflow.Accept(Nil, c.1) },
      evolve: noop,
      react: quiet,
    ))
  let builder = case guarded {
    False -> builder
    True ->
      context.invariant(
        builder,
        name: invariant,
        over: fn(shift) {
          use cap <- data.read(data.get(shifts, shift))
          use on <- data.read(data.count(data.within(staff, shift)))
          data.yield(#(data.value(cap), on))
        },
        holds: fn(seen) {
          case seen {
            #(Some(cap), on) -> on <= cap
            #(None, _) -> True
          }
        },
        guards: [storage.by_key(shifts), storage.by_group(staff)],
      )
  }
  case context.build(builder) {
    Error(problem) -> Error(problem)
    Ok(definition) ->
      Ok(Crew(
        definition:,
        open:,
        join:,
        leave:,
        move:,
        invite:,
        note:,
        staff: fn(shift) { data.count(data.within(staff, shift)) },
        notes: data.reader(notes),
      ))
  }
}
