//// Reads and writes. A read is a description: only the store interprets it,
//// against its current transaction. A cell confers write authority for one
//// attempt.

import folio/internal/rows
import gleam/option.{type Option}

/// A declared table: a key-value table, a records table, or one group of a
/// grouped table.
pub type Table(k, v) =
  rows.Table(k, v)

/// A grouped table: `within` selects one group.
pub type Groups(g, k, v) =
  rows.Groups(g, k, v)

/// A read, composed with `read` and `map` and ended with `yield`.
pub type Read(a) =
  rows.Read(a)

/// A point read with the authority to write that row in this attempt.
pub type Cell(v) =
  rows.Cell(v)

/// A write proposed by a cell, saved only if the decision commits.
pub type Write =
  rows.Write

/// A whole group read with write authority over every key in it, present
/// or absent. The read records the group's predicate, so an absent key can
/// be inserted as safely as through a point cell for it.
pub type Cells(k, v) =
  rows.Cells(k, v)

/// One group of a grouped table, read and written as a table.
pub fn within(groups: Groups(g, k, v), group: g) -> Table(k, v) {
  rows.within(groups, group)
}

pub fn value(cell: Cell(v)) -> Option(v) {
  rows.value(cell)
}

pub fn put(cell: Cell(v), value: v) -> Write {
  rows.put(cell, value)
}

pub fn remove(cell: Cell(v)) -> Write {
  rows.remove(cell)
}

/// The rows read, in canonical key order.
pub fn entries(cells: Cells(k, v)) -> List(#(k, v)) {
  rows.entries(cells)
}

/// Write each row whose value differs from the one read, inserting rows
/// whose key was absent. Rows equal to what was read produce no write. A
/// key listed twice is always written twice, so the turn fails with
/// `DuplicateWrite` instead of choosing one.
pub fn upsert(cells: Cells(k, v), rows: List(#(k, v))) -> List(Write) {
  rows.upsert(cells, rows)
}

/// Delete the row with this key from the group. An absent key deletes
/// nothing.
pub fn delete(cells: Cells(k, v), key: k) -> Write {
  rows.delete(cells, key)
}

/// End a read with a typed value.
pub fn yield(value: a) -> Read(a) {
  rows.yield(value)
}

/// Compose dependent reads with Gleam's use syntax.
pub fn read(first: Read(a), next: fn(a) -> Read(b)) -> Read(b) {
  rows.read(first, next)
}

pub fn map(first: Read(a), transform: fn(a) -> b) -> Read(b) {
  rows.map(first, transform)
}

pub fn get(table: Table(k, v), key: k) -> Read(Cell(v)) {
  rows.get(table, key)
}

/// Hold this existing fact through commit. An absent row cannot be pinned.
pub fn protect(table: Table(k, v), key: k) -> Read(Cell(v)) {
  rows.protect(table, key)
}

/// Read a group, or a whole ungrouped table, in canonical key order.
/// Includes the empty range. An ungrouped table is read whole and
/// unbounded: use `at_most` to bound it.
pub fn all(table: Table(k, v)) -> Read(List(#(k, v))) {
  rows.all(table)
}

/// Read the current group as `Cells`: its rows, and the authority to write
/// any key of the group in this attempt. Includes the empty range.
pub fn cells(table: Table(k, v)) -> Read(Cells(k, v)) {
  rows.cells(table)
}

/// Pass only this capability to code that must observe a point without
/// receiving a cell it could use to propose a mutation.
pub fn reader(table: Table(k, v)) -> fn(k) -> Read(Option(v)) {
  rows.reader(table)
}

/// Observe a predicate's cardinality. No domain values are decoded or
/// recorded in the journal. Empty groups are observed as zero.
pub fn count(table: Table(k, v)) -> Read(Int) {
  rows.count(table)
}

/// Read the entire group or fail without returning partial facts. Both
/// operations run against one snapshot. Size-check before decoding rows.
pub fn at_most(table: Table(k, v), limit: Int) -> Read(List(#(k, v))) {
  rows.at_most(table, limit)
}
