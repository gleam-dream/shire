//// A mapping hides the type of the rows used to reconstruct a decision.
//// The continuation captures exactly the bundle read in this attempt.

import folio/data
import gleam/option

pub opaque type Mapping(model, command, state, facts, change, output) {
  Mapping(
    load: fn(model, command) -> data.Read(Loaded(state, facts, change, output)),
  )
}

pub type Rows(c, s, f, d) =
  Mapping(Nil, c, s, f, d, List(data.Write))

pub type Native(model, c, s, f, d) =
  Mapping(model, c, s, f, d, model)

@internal
pub type Loaded(s, f, d, out) {
  Loaded(state: s, facts: f, save: fn(s, d) -> out)
}

/// Reconstruct a projection from any bundle of reads. The save function
/// receives the original bundle, evolved state and domain change.
pub fn rows(
  load load: fn(c) -> data.Read(bundle),
  project project: fn(bundle) -> #(s, f),
  save save: fn(bundle, s, d) -> List(data.Write),
) -> Rows(c, s, f, d) {
  Mapping(fn(_, command) {
    use bundle <- data.map(load(command))
    let #(state, facts) = project(bundle)
    Loaded(state, facts, fn(next, change) { save(bundle, next, change) })
  })
}

/// Focus on a typed projection of one immutable in-memory context value.
/// Save updates the shared model so sibling projections see the change.
pub fn native(
  project project: fn(model, c) -> #(s, f),
  save save: fn(model, c, s, d) -> model,
) -> Native(model, c, s, f, d) {
  Mapping(fn(model, command) {
    let #(state, facts) = project(model, command)
    data.yield(
      Loaded(state, facts, fn(next, change) {
        save(model, command, next, change)
      }),
    )
  })
}

@internal
pub fn load(
  mapping: Mapping(m, c, s, f, d, out),
  model: m,
  command: c,
) -> data.Read(Loaded(s, f, d, out)) {
  mapping.load(model, command)
}

/// Lift a mapping for one value into a larger shared context. The route
/// is derived once, then reused for both lookup and replacement.
pub fn focus(
  view: Native(part, c, s, f, d),
  key key: fn(c) -> k,
  get get: fn(whole, k) -> part,
  put put: fn(whole, k, part) -> whole,
) -> Native(whole, c, s, f, d) {
  Mapping(fn(model, cmd) {
    let id = key(cmd)
    use loaded <- data.map(view.load(get(model, id), cmd))
    Loaded(loaded.state, loaded.facts, fn(next, change) {
      put(model, id, loaded.save(next, change))
    })
  })
}

/// Store each focused aggregate as a single keyed document. Its table
/// supplies the codec. A successful save replaces the entire document.
pub fn document(
  view: Native(part, c, s, f, d),
  table: data.Table(k, part),
  key key: fn(c) -> k,
  initial initial: part,
) -> Rows(c, s, f, d) {
  Mapping(fn(_, cmd) {
    use cell <- data.read(data.get(table, key(cmd)))
    use loaded <- data.map(view.load(
      option.unwrap(data.value(cell), initial),
      cmd,
    ))
    Loaded(loaded.state, loaded.facts, fn(next, change) {
      [data.put(cell, loaded.save(next, change))]
    })
  })
}

/// Use the complete native context value as state. Useful for one
/// aggregate and as the inner view of focus or document.
pub fn whole() -> Native(s, c, s, Nil, d) {
  native(fn(state, _) { #(state, Nil) }, fn(_, _, next, _) { next })
}
