//// A mapping hides the type of the rows used to reconstruct a decision.
//// The continuation captures exactly the bundle read in this attempt.

import folio/internal/rows
import gleam/option

pub type Rows(c, s, f, d) =
  rows.Mapping(c, s, f, d)

/// Reconstruct a projection from any bundle of reads. The save function
/// receives the original bundle, evolved state and domain change.
pub fn rows(
  load load: fn(c) -> rows.Read(bundle),
  project project: fn(bundle) -> #(s, f),
  save save: fn(bundle, s, d) -> List(rows.Write),
) -> Rows(c, s, f, d) {
  rows.mapping(load, project, save)
}

/// Store one aggregate as a single keyed document. Its table supplies the
/// codec; a missing document starts at `initial`. `project` derives the
/// decision's state and facts from the document and the command, and
/// `save` the next document from the evolved state and change. Only an
/// accepted or owed decision saves, and a save replaces the whole document.
pub fn document(
  table: rows.Table(kind, k, doc),
  key key: fn(c) -> k,
  initial initial: doc,
  project project: fn(doc, c) -> #(s, f),
  save save: fn(doc, c, s, d) -> doc,
) -> Rows(c, s, f, d) {
  rows.mapping(
    fn(cmd) {
      use cell <- rows.map(rows.get(table, key(cmd)))
      #(cmd, cell, option.unwrap(rows.value(cell), initial))
    },
    fn(bundle) { project(bundle.2, bundle.0) },
    fn(bundle, next, change) {
      let #(cmd, cell, doc) = bundle
      [rows.put(cell, save(doc, cmd, next, change))]
    },
  )
}
