//// A read is a description. Only the store can interpret it against its
//// current transaction. A cell confers write authority for one attempt.

import folio/codec.{type Codec}
import folio/columns
import folio/error.{type Fault}
import folio/internal/protocol as p
import gleam/erlang/reference.{type Reference}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string

pub opaque type Space {
  Space(id: Reference)
}

@internal
pub fn new_space() -> Space {
  Space(reference.new())
}

pub opaque type Definition {
  Definition(relation: p.Relation)
}

pub opaque type Table(k, v) {
  Table(
    definition: Definition,
    group: Result(String, Nil),
    key: Codec(k),
    value: Codec(v),
  )
}

pub opaque type Groups(g, k, v) {
  Groups(base: Table(k, v), group: Codec(g))
}

fn relation(
  space: Space,
  name: String,
  key: Codec(k),
  value: Codec(v),
  parent: Option(#(String, Reference)),
  group: String,
) -> Table(k, v) {
  let shape = codec.pack(group, codec.pack(key.format, value.format))
  Table(
    Definition(p.Relation(space.id, reference.new(), name, shape, parent, None)),
    Ok(""),
    key,
    value,
  )
}

fn record_table(
  space: Space,
  name: String,
  layout: p.Layout,
  fields: columns.Fields(v),
  parent: Option(#(String, Reference)),
) -> Table(String, v) {
  let value = columns.codec(fields, layout)
  let rel =
    p.Relation(
      space.id,
      reference.new(),
      name,
      value.format,
      parent,
      Some(layout),
    )
  Table(Definition(rel), Ok(""), codec.text, value)
}

/// A table with a named text primary key and typed, named columns.
pub fn records(
  space: Space,
  name: String,
  key: String,
  fields: columns.Fields(v),
) -> Table(String, v) {
  record_table(
    space,
    name,
    p.Layout(None, key, columns.describe(fields)),
    fields,
    None,
  )
}

/// Rows grouped by their parent key. A group read is an indexed
/// predicate and a child must reference an existing records row.
pub fn children(
  space: Space,
  name: String,
  group: String,
  parent: Table(String, t),
  key: String,
  fields: columns.Fields(v),
) -> Groups(String, String, v) {
  let rel = parent.definition.relation
  let layout = p.Layout(Some(group), key, columns.describe(fields))
  Groups(
    record_table(space, name, layout, fields, Some(#(rel.name, rel.token))),
    codec.text,
  )
}

/// A table with a unique key. An absent key can be claimed in the same turn.
pub fn table(
  space: Space,
  name: String,
  key: Codec(k),
  value: Codec(v),
) -> Table(k, v) {
  relation(space, name, key, value, None, "single")
}

/// A group is one component of the primary key and an indexed range.
pub fn groups(
  space: Space,
  name: String,
  group: Codec(g),
  key: Codec(k),
  value: Codec(v),
) -> Groups(g, k, v) {
  Groups(
    relation(space, name, key, value, None, "group:" <> group.format),
    group,
  )
}

pub fn within(groups: Groups(g, k, v), group: g) -> Table(k, v) {
  Table(..groups.base, group: codec.verified(groups.group, group))
}

/// The value must name a key of the parent table. The parent must be
/// unpartitioned. Its key codec is inherited rather than supplied again.
pub fn references(
  space: Space,
  name: String,
  key: Codec(k),
  parent: Table(v, t),
) -> Table(k, v) {
  let rel = parent.definition.relation
  relation(space, name, key, parent.key, Some(#(rel.name, rel.token)), "single")
}

pub fn define(table: Table(k, v)) -> Definition {
  table.definition
}

pub fn grouped(groups: Groups(g, k, v)) -> Definition {
  groups.base.definition
}

/// Rows whose key, or whose group, is the root of a rooted context. A guard
/// names the rows an invariant constrains: an edit to any of them makes the
/// runtime check the invariant for that row's root.
pub opaque type Guard(root) {
  Guard(relation: p.Relation, component: Component, format: String)
}

@internal
pub type Component {
  ByKey
  ByGroup
}

@internal
pub fn by_key(table: Table(k, v)) -> Guard(k) {
  Guard(table.definition.relation, ByKey, table.key.format)
}

@internal
pub fn by_group(groups: Groups(g, k, v)) -> Guard(g) {
  Guard(groups.base.definition.relation, ByGroup, groups.group.format)
}

/// The guarded relation, which component of a row is the root, and that
/// component's codec format.
@internal
pub fn guarded(guard: Guard(r)) -> #(p.Relation, Component, String) {
  #(guard.relation, guard.component, guard.format)
}

@internal
pub type Rejected {
  ForeignSpace(table: String)
  InvalidParent(table: String)
}

@internal
pub fn describe(
  space: Space,
  definitions: List(Definition),
) -> Result(List(p.Relation), Rejected) {
  let relations = list.map(definitions, fn(d) { d.relation })
  use _ <- result.map(
    list.try_each(relations, fn(r) {
      let parent_ok = case r.parent {
        None -> True
        Some(#(_, token)) ->
          list.any(relations, fn(parent) {
            parent.token == token
            && case r.layout, parent.layout {
              Some(_), Some(p.Layout(None, _, _)) -> True
              None, None ->
                case codec.unpack(parent.shape) {
                  Ok(#("single", _)) -> True
                  _ -> False
                }
              _, _ -> False
            }
          })
      }
      case r.space == space.id, parent_ok {
        False, _ -> Error(ForeignSpace(r.name))
        True, False -> Error(InvalidParent(r.name))
        True, True -> Ok(Nil)
      }
    }),
  )
  relations
}

pub opaque type Cell(v) {
  Cell(
    stamp: Reference,
    row: p.Location,
    codec: Codec(v),
    foreign_key: Bool,
    value: Option(v),
  )
}

pub opaque type Write {
  Write(
    stamp: Reference,
    row: p.Location,
    encoded: Result(Option(String), Nil),
    before: Option(String),
  )
}

pub fn value(cell: Cell(v)) -> Option(v) {
  cell.value
}

pub fn put(cell: Cell(v), value: v) -> Write {
  // A child stores its parent key as an indexed value. Apply the same
  // encoded key limit before either backend attempts to write the row.
  let encoded = {
    use text <- result.try(codec.verified(cell.codec, value))
    case cell.foreign_key && !p.bounded(text) {
      True -> Error(Nil)
      False -> Ok(Some(text))
    }
  }
  Write(
    cell.stamp,
    cell.row,
    encoded,
    option.map(cell.value, cell.codec.encode),
  )
}

pub fn remove(cell: Cell(v)) -> Write {
  Write(cell.stamp, cell.row, Ok(None), None)
}

@internal
pub fn check(
  writes: List(Write),
  stamp: Reference,
) -> Result(List(p.Edit), Fault) {
  use #(_, edits) <- result.map(
    list.try_fold(writes, #([], []), fn(acc, w) {
      case w.stamp == stamp, list.contains(acc.0, w.row), w.encoded {
        False, _, _ -> Error(error.StaleWrite(w.row.table))
        _, True, _ -> Error(error.DuplicateWrite(w.row.table))
        _, _, Error(_) -> Error(error.Invalid(w.row.table))
        True, False, Ok(encoded) ->
          Ok(#([w.row, ..acc.0], [p.Edit(w.row, encoded, w.before), ..acc.1]))
      }
    }),
  )
  // A ring of transfers can otherwise leave each transaction holding
  // its debit while waiting for the next debit. Each row occurs once,
  // so the order of edits has no domain meaning.
  list.sort(edits, fn(a, b) {
    case string.compare(a.row.table, b.row.table) {
      order.Eq ->
        case string.compare(a.row.group, b.row.group) {
          order.Eq -> string.compare(a.row.item, b.row.item)
          different -> different
        }
      different -> different
    }
  })
}

pub opaque type Read(a) {
  Read(
    run: fn(p.Source, List(p.Observation)) ->
      Result(#(a, List(p.Observation)), Fault),
  )
}

/// End a read with a typed value.
pub fn yield(value: a) -> Read(a) {
  Read(fn(_, log) { Ok(#(value, log)) })
}

/// Compose dependent reads with Gleam's use syntax.
pub fn read(first: Read(a), next: fn(a) -> Read(b)) -> Read(b) {
  Read(fn(source, log) {
    use #(a, log) <- result.try(first.run(source, log))
    next(a).run(source, log)
  })
}

pub fn map(first: Read(a), transform: fn(a) -> b) -> Read(b) {
  use a <- read(first)
  yield(transform(a))
}

@internal
pub fn run(
  read: Read(a),
  source: p.Source,
) -> Result(#(a, List(p.Observation)), Fault) {
  use #(a, log) <- result.map(read.run(source, []))
  #(a, list.reverse(log))
}

fn fetch(
  t: Table(k, v),
  make: fn(String, String) -> Result(p.Query, Fault),
  decode: fn(Reference, p.Query, p.Rows) -> Result(a, Fault),
) -> Read(a) {
  Read(fn(source, log) {
    let rel = t.definition.relation
    use group <- result.try(result.replace_error(
      t.group,
      error.Invalid(rel.name),
    ))
    case p.known(source.relations, rel) && p.bounded(group) {
      False -> Error(error.Mismatch(rel.name))
      True -> {
        use query <- result.try(make(rel.name, group))
        use rows <- result.try(source.read(query))
        use value <- result.map(decode(source.attempt, query, rows))
        #(value, [p.Observation(query, rows), ..log])
      }
    }
  })
}

fn canonical(c: Codec(a), text: String, table: String) -> Result(a, Fault) {
  case c.decode(text) {
    Ok(value) ->
      case c.encode(value) == text {
        True -> Ok(value)
        False -> Error(error.Corrupt(table))
      }
    _ -> Error(error.Corrupt(table))
  }
}

fn point(t: Table(k, v), key: k, protect: Bool) -> Read(Cell(v)) {
  let name = t.definition.relation.name
  let foreign_key =
    t.definition.relation.parent != None && t.definition.relation.layout == None
  fetch(
    t,
    fn(table, group) {
      use item <- result.try(result.replace_error(
        codec.verified(t.key, key),
        error.Invalid(table),
      ))
      case p.bounded(item) {
        True -> Ok(p.Point(p.Location(table, group, item), protect))
        False -> Error(error.Invalid(table))
      }
    },
    fn(stamp, query, rows) {
      case query, rows {
        p.Point(_, True), [] -> Error(error.MissingGuard(name))
        p.Point(row, _), [] -> Ok(Cell(stamp, row, t.value, foreign_key, None))
        p.Point(row, _), [#(_, s)] -> {
          use value <- result.map(canonical(t.value, s, name))
          Cell(stamp, row, t.value, foreign_key, Some(value))
        }
        _, _ -> Error(error.Corrupt(name))
      }
    },
  )
}

pub fn get(table: Table(k, v), key: k) -> Read(Cell(v)) {
  point(table, key, False)
}

/// Hold this existing fact through commit. An absent row cannot be pinned.
pub fn protect(table: Table(k, v), key: k) -> Read(Cell(v)) {
  point(table, key, True)
}

/// Read the current group in canonical key order. Includes the empty range.
pub fn all(table: Table(k, v)) -> Read(List(#(k, v))) {
  let name = table.definition.relation.name
  fetch(table, fn(table, group) { Ok(p.Range(table, group)) }, fn(_, _, rows) {
    list.try_map(rows, fn(row) {
      use k <- result.try(canonical(table.key, row.0, name))
      use v <- result.map(canonical(table.value, row.1, name))
      #(k, v)
    })
  })
}

/// Pass only this capability to code that must observe a point without
/// receiving a cell it could use to propose a mutation.
pub fn reader(table: Table(k, v)) -> fn(k) -> Read(Option(v)) {
  fn(key) { map(get(table, key), value) }
}

/// Observe a predicate's cardinality. No domain values are decoded or
/// recorded in the journal. Empty groups are observed as zero.
pub fn count(table: Table(k, v)) -> Read(Int) {
  fetch(table, fn(name, group) { Ok(p.Count(name, group)) }, fn(_, _, rows) {
    let fault = error.Corrupt(table.definition.relation.name)
    case rows {
      [#("", n)] -> result.replace_error(int.parse(n), fault)
      _ -> Error(fault)
    }
  })
}

/// Read the entire group or fail without returning partial facts. Both
/// operations run against one snapshot. Size-check before decoding rows.
pub fn at_most(table: Table(k, v), limit: Int) -> Read(List(#(k, v))) {
  use n <- read(count(table))
  case limit >= 0 && n <= limit {
    True -> all(table)
    False ->
      Read(fn(_, _) {
        Error(error.ReadLimit(table.definition.relation.name, limit))
      })
  }
}
