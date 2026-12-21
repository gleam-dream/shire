//// A fixture for replaying refused proposals. A context invariant caps
//// each root's level at 10, and `aliases` references `owners`. Its writers
//// ignore what they read and propose what `writer` returns: a level, an
//// owner for an alias, and the text of one note, sent as two effects: a
//// command to the `note` workflow and a publication to the `out` outlet. A test
//// changes the writer between a turn and its replay, as a redeployment
//// with changed decision code would. Used by `replay_test` in memory and by
//// `replay_check` on PostgreSQL.

import folio/codec
import folio/context
import folio/data
import folio/storage
import folio/workflow.{type Address, type Outlet}
import gleam/option.{type Option}

pub const cap = "cap"

/// The traces 125af44, the release before refused proposals were kept,
/// wrote for a breach by the writer `Writer(11, "ghost", _, _)` setting root
/// `a`, and for its alias `x` breaking the reference. Captured from that
/// release.
pub const breach_before =
  "{\"reads\":[{\"table\":\"levels\",\"group\":\"\",\"key\":\"a\",\"guard\":false,\"rows\":[]}],\"writes\":[],\"effects\":[],\"invariants\":[{\"table\":\"levels\",\"group\":\"\",\"key\":\"a\",\"guard\":false,\"rows\":[[\"a\",\"11\"]]}]}"

pub const broken_before =
  "{\"reads\":[{\"table\":\"aliases\",\"group\":\"\",\"key\":\"x\",\"guard\":false,\"rows\":[]}],\"writes\":[],\"effects\":[]}"

/// What every writer proposes. With `owes` its decision owes the answer
/// instead of giving it, and proposes the same writes and effects.
pub type Writer {
  Writer(level: Int, owner: String, note: String, owes: Bool)
}

pub type Capped(mode) {
  Capped(
    definition: context.Definition(mode),
    /// Set a root's level to the writer's level, and send its note.
    set: Address(String, Nil, String),
    /// Point an alias at the writer's owner, and send its note.
    alias: Address(String, Nil, String),
    /// Record an owner an alias can name.
    own: Address(String, Nil, String),
    /// Where every writer publishes its note.
    out: Outlet(String),
    level: fn(String) -> data.Read(Option(Int)),
    alias_of: fn(String) -> data.Read(Option(String)),
    notes: data.Read(List(#(String, String))),
  )
}

fn keep(_, _) {
  Nil
}

pub fn new(
  name: String,
  writer: fn() -> Writer,
) -> Result(Capped(mode), context.Problem) {
  let ctx = context.rooted(name, codec.text)
  let #(ctx, levels) = storage.table(ctx, "levels", codec.text, codec.integer)
  let #(ctx, owners) = storage.table(ctx, "owners", codec.text, codec.text)
  let #(ctx, aliases) = storage.references(ctx, "aliases", codec.text, owners)
  let #(ctx, notes) = storage.table(ctx, "notes", codec.text, codec.text)
  let #(ctx, set) =
    workflow.at(
      ctx,
      "set",
      key: fn(k) { k },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, alias) =
    workflow.apart(
      ctx,
      "alias",
      identity: codec.text,
      key: fn(k) { k },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, own) =
    workflow.apart(
      ctx,
      "own",
      identity: codec.text,
      key: fn(k) { k },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, note) =
    workflow.apart(
      ctx,
      "note",
      identity: codec.text,
      key: fn(c: #(String, String)) { c.0 },
      command: codec.pair(codec.text, codec.text),
      answer: codec.unit,
      refusal: codec.text,
    )
  let #(ctx, out) = workflow.outlet(ctx, "out", codec.text)
  let proposes = fn(_, _, _, _) {
    let w = writer()
    case w.owes {
      True -> workflow.Owe(w)
      False -> workflow.Accept(Nil, w)
    }
  }
  let tells = fn(_, w: Writer, _) {
    [workflow.send(note, #(w.note, w.note)), workflow.publish(out, w.note)]
  }
  let builder =
    ctx
    |> context.workflow(workflow.define(
      set,
      storage.rows(
        load: fn(k) { data.get(levels, k) },
        project: fn(_) { #(Nil, Nil) },
        save: fn(cell, _, w: Writer) { [data.put(cell, w.level)] },
      ),
      decide: proposes,
      evolve: keep,
      react: tells,
    ))
    |> context.workflow(workflow.define(
      alias,
      storage.rows(
        load: fn(k) { data.get(aliases, k) },
        project: fn(_) { #(Nil, Nil) },
        save: fn(cell, _, w: Writer) { [data.put(cell, w.owner)] },
      ),
      decide: proposes,
      evolve: keep,
      react: tells,
    ))
    |> context.workflow(
      workflow.define(
        own,
        storage.rows(
          load: fn(k) { data.get(owners, k) },
          project: fn(_) { #(Nil, Nil) },
          save: fn(cell, _, _) { [data.put(cell, "owner")] },
        ),
        decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
        evolve: keep,
        react: fn(_, _, _) { [] },
      ),
    )
    |> context.workflow(
      workflow.define(
        note,
        storage.rows(
          load: fn(c: #(String, String)) { data.get(notes, c.0) },
          project: fn(_) { #(Nil, Nil) },
          save: fn(cell, _, text) { [data.put(cell, text)] },
        ),
        decide: fn(_, _, c: #(String, String), _) { workflow.Accept(Nil, c.1) },
        evolve: keep,
        react: fn(_, _, _) { [] },
      ),
    )
    |> context.invariant(
      name: cap,
      over: fn(k) { data.map(data.get(levels, k), data.value) },
      holds: fn(level) { option.unwrap(level, 0) <= 10 },
      guards: [storage.by_key(levels)],
    )
  case context.build(builder) {
    Error(problem) -> Error(problem)
    Ok(definition) ->
      Ok(Capped(
        definition:,
        set:,
        alias:,
        own:,
        out:,
        level: data.reader(levels),
        alias_of: data.reader(aliases),
        notes: data.all(notes),
      ))
  }
}
