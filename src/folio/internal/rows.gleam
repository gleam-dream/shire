//// Tables, reads and writes. A read is a description. Only the store can
//// interpret it against its current transaction. A cell confers write
//// authority for one attempt. The public `storage` and `data` modules
//// expose these types by alias.

import folio/error.{type Fault}
import folio/internal/coding.{type Codec}
import folio/internal/fields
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

pub fn new_space() -> Space {
  Space(reference.new())
}

pub opaque type Definition {
  Definition(relation: p.Relation)
}

/// The kind of a whole table: every row of it.
pub type Whole(shape)

/// A whole table with a unique key and a codec value: `storage.table` and
/// `storage.references`.
pub type Keyed

/// A whole table with a named text key and typed columns: `storage.records`.
pub type Record

/// One group of a grouped table: `data.within`.
pub type Slice

/// A declared table, or one group of one. `kind` says which, so a group
/// cannot be passed where a whole table is required.
pub opaque type Table(kind, k, v) {
  Table(
    definition: Definition,
    group: Result(String, Nil),
    key: Codec(k),
    value: Codec(v),
  )
}

pub opaque type Groups(g, k, v) {
  Groups(base: Table(Slice, k, v), group: Codec(g))
}

fn relation(
  space: Space,
  name: String,
  key: Codec(k),
  value: Codec(v),
  parent: Option(#(String, Reference)),
  group: String,
) -> Table(kind, k, v) {
  let shape =
    coding.pack(group, coding.pack(coding.format(key), coding.format(value)))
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
  fields: fields.Fields(v),
  parent: Option(#(String, Reference)),
) -> Table(kind, String, v) {
  let value = fields.codec(fields, layout)
  let rel =
    p.Relation(
      space.id,
      reference.new(),
      name,
      coding.format(value),
      parent,
      Some(layout),
    )
  Table(Definition(rel), Ok(""), coding.text, value)
}

/// A table with a named text primary key and typed, named columns.
pub fn records(
  space: Space,
  name: String,
  key: String,
  fields: fields.Fields(v),
) -> Table(Whole(Record), String, v) {
  record_table(
    space,
    name,
    p.Layout(None, key, fields.describe(fields)),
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
  parent: Table(Whole(Record), String, t),
  key: String,
  fields: fields.Fields(v),
) -> Groups(String, String, v) {
  let rel = parent.definition.relation
  let layout = p.Layout(Some(group), key, fields.describe(fields))
  Groups(
    record_table(space, name, layout, fields, Some(#(rel.name, rel.token))),
    coding.text,
  )
}

/// A table with a unique key. An absent key can be claimed in the same turn.
pub fn table(
  space: Space,
  name: String,
  key: Codec(k),
  value: Codec(v),
) -> Table(Whole(Keyed), k, v) {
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
    relation(space, name, key, value, None, "group:" <> coding.format(group)),
    group,
  )
}

pub fn within(groups: Groups(g, k, v), group: g) -> Table(Slice, k, v) {
  let base = groups.base
  Table(
    base.definition,
    coding.verified(groups.group, group),
    base.key,
    base.value,
  )
}

/// The value must name a key of the parent table. The parent must be
/// unpartitioned. Its key codec is inherited rather than supplied again.
pub fn references(
  space: Space,
  name: String,
  key: Codec(k),
  parent: Table(Whole(Keyed), v, t),
) -> Table(Whole(Keyed), k, v) {
  let rel = parent.definition.relation
  relation(space, name, key, parent.key, Some(#(rel.name, rel.token)), "single")
}

pub fn define(table: Table(Whole(shape), k, v)) -> Definition {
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

pub type Component {
  ByKey
  ByGroup
}

pub fn by_key(table: Table(Whole(shape), k, v)) -> Guard(k) {
  Guard(table.definition.relation, ByKey, coding.format(table.key))
}

pub fn by_group(groups: Groups(g, k, v)) -> Guard(g) {
  Guard(groups.base.definition.relation, ByGroup, coding.format(groups.group))
}

/// The guarded relation, which component of a row is the root, and that
/// component's codec format.
pub fn guarded(guard: Guard(r)) -> #(p.Relation, Component, String) {
  #(guard.relation, guard.component, guard.format)
}

pub type Rejected {
  ForeignSpace(table: String)
  InvalidParent(table: String)
}

pub fn describe(
  space: Space,
  definitions: List(Definition),
) -> Result(List(p.Relation), Rejected) {
  let relations = list.map(definitions, fn(d) { d.relation })
  use _ <- result.map(
    list.try_each(relations, fn(r) {
      // The parent's kind is checked by its type: a whole records table for
      // children, a whole key-value table for references. Here it must
      // also be a table of this context.
      let parent_ok = case r.parent {
        None -> True
        Some(#(_, token)) ->
          list.any(relations, fn(parent) { parent.token == token })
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
  Write(
    cell.stamp,
    cell.row,
    encode(cell.codec, cell.foreign_key, value),
    option.map(cell.value, coding.encode(cell.codec, _)),
  )
}

fn encode(
  c: Codec(v),
  foreign_key: Bool,
  value: v,
) -> Result(Option(String), Nil) {
  // A child stores its parent key as an indexed value. Apply the same
  // encoded key limit before either backend attempts to write the row.
  use text <- result.try(coding.verified(c, value))
  case foreign_key && !p.bounded(text) {
    True -> Error(Nil)
    False -> Ok(Some(text))
  }
}

pub fn remove(cell: Cell(v)) -> Write {
  Write(cell.stamp, cell.row, Ok(None), None)
}

/// A whole group read with write authority over every key in it, present
/// or absent. The read records the group's predicate, so an absent key can
/// be inserted as safely as through a point cell for it.
pub opaque type Cells(k, v) {
  Cells(
    stamp: Reference,
    table: String,
    group: String,
    key: Codec(k),
    value: Codec(v),
    foreign_key: Bool,
    rows: List(#(k, v)),
    stored: List(#(String, String)),
  )
}

/// The rows read, in canonical key order.
pub fn entries(cells: Cells(k, v)) -> List(#(k, v)) {
  cells.rows
}

fn write_at(cells: Cells(k, v), key: k, value: Option(v)) -> Write {
  let #(item, key_ok) = case coding.verified(cells.key, key) {
    Ok(text) -> #(text, p.bounded(text))
    Error(Nil) -> #(coding.encode(cells.key, key), False)
  }
  let before = case value {
    None -> None
    Some(_) -> option.from_result(list.key_find(cells.stored, item))
  }
  let encoded = case key_ok, value {
    False, _ -> Error(Nil)
    True, None -> Ok(None)
    True, Some(v) -> encode(cells.value, cells.foreign_key, v)
  }
  Write(
    cells.stamp,
    p.Location(cells.table, cells.group, item),
    encoded,
    before,
  )
}

/// Write each row whose value differs from the one read, inserting rows
/// whose key was absent. Rows equal to what was read produce no write. A
/// key listed twice is always written twice, so the turn fails with
/// `DuplicateWrite` instead of choosing one.
pub fn upsert(cells: Cells(k, v), rows: List(#(k, v))) -> List(Write) {
  let writes = list.map(rows, fn(row) { write_at(cells, row.0, Some(row.1)) })
  list.filter(writes, fn(w) {
    let unchanged = option.is_some(w.before) && w.encoded == Ok(w.before)
    !unchanged || list.count(writes, fn(other) { other.row == w.row }) > 1
  })
}

/// Delete the row with this key from the group. An absent key deletes
/// nothing.
pub fn delete(cells: Cells(k, v), key: k) -> Write {
  write_at(cells, key, None)
}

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

pub fn run(
  read: Read(a),
  source: p.Source,
) -> Result(#(a, List(p.Observation)), Fault) {
  use #(a, log) <- result.map(read.run(source, []))
  #(a, list.reverse(log))
}

fn fetch(
  t: Table(kind, k, v),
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
  case coding.decode(c, text) {
    Ok(value) ->
      case coding.encode(c, value) == text {
        True -> Ok(value)
        False -> Error(error.Corrupt(table))
      }
    _ -> Error(error.Corrupt(table))
  }
}

fn point(t: Table(kind, k, v), key: k, protect: Bool) -> Read(Cell(v)) {
  let name = t.definition.relation.name
  let foreign_key =
    t.definition.relation.parent != None && t.definition.relation.layout == None
  fetch(
    t,
    fn(table, group) {
      use item <- result.try(result.replace_error(
        coding.verified(t.key, key),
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

pub fn get(table: Table(kind, k, v), key: k) -> Read(Cell(v)) {
  point(table, key, False)
}

/// Hold this existing fact through commit. An absent row cannot be pinned.
pub fn protect(table: Table(kind, k, v), key: k) -> Read(Cell(v)) {
  point(table, key, True)
}

/// Read the current group in canonical key order. Includes the empty range.
pub fn all(table: Table(kind, k, v)) -> Read(List(#(k, v))) {
  let name = table.definition.relation.name
  fetch(table, fn(table, group) { Ok(p.Range(table, group)) }, fn(_, _, rows) {
    list.try_map(rows, fn(row) {
      use k <- result.try(canonical(table.key, row.0, name))
      use v <- result.map(canonical(table.value, row.1, name))
      #(k, v)
    })
  })
}

/// Read the current group as `Cells`: its rows, and the authority to write
/// any key of the group in this attempt. Includes the empty range.
pub fn cells(table: Table(Slice, k, v)) -> Read(Cells(k, v)) {
  let relation = table.definition.relation
  let name = relation.name
  let foreign_key = relation.parent != None && relation.layout == None
  fetch(
    table,
    fn(table, group) { Ok(p.Range(table, group)) },
    fn(stamp, query, rows) {
      use group <- result.try(case query {
        p.Range(_, group) -> Ok(group)
        _ -> Error(error.Corrupt(name))
      })
      use decoded <- result.map(
        list.try_map(rows, fn(row) {
          use k <- result.try(canonical(table.key, row.0, name))
          use v <- result.map(canonical(table.value, row.1, name))
          #(k, v)
        }),
      )
      Cells(
        stamp,
        name,
        group,
        table.key,
        table.value,
        foreign_key,
        decoded,
        rows,
      )
    },
  )
}

/// Pass only this capability to code that must observe a point without
/// receiving a cell it could use to propose a mutation.
pub fn reader(table: Table(kind, k, v)) -> fn(k) -> Read(Option(v)) {
  fn(key) { map(get(table, key), value) }
}

/// Observe a predicate's cardinality. No domain values are decoded or
/// recorded in the journal. Empty groups are observed as zero.
pub fn count(table: Table(kind, k, v)) -> Read(Int) {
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
pub fn at_most(table: Table(kind, k, v), limit: Int) -> Read(List(#(k, v))) {
  use n <- read(count(table))
  case limit >= 0 && n <= limit {
    True -> all(table)
    False ->
      Read(fn(_, _) {
        Error(error.ReadLimit(table.definition.relation.name, limit))
      })
  }
}

/// How a workflow's state and facts are loaded from rows, and how its
/// evolved state is saved. It hides the type of the rows read; the save
/// continuation captures exactly the bundle read in this attempt.
pub opaque type Mapping(command, state, facts, change) {
  Mapping(load: fn(command) -> Read(Loaded(state, facts, change)))
}

pub type Loaded(s, f, d) {
  Loaded(state: s, facts: f, save: fn(s, d) -> List(Write))
}

pub fn mapping(
  load: fn(c) -> Read(bundle),
  project: fn(bundle) -> #(s, f),
  save: fn(bundle, s, d) -> List(Write),
) -> Mapping(c, s, f, d) {
  Mapping(fn(command) {
    use bundle <- map(load(command))
    let #(state, facts) = project(bundle)
    Loaded(state, facts, fn(next, change) { save(bundle, next, change) })
  })
}

pub fn load(mapping: Mapping(c, s, f, d), command: c) -> Read(Loaded(s, f, d)) {
  mapping.load(command)
}
