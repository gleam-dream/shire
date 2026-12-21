import folio/error.{type Fault}
import gleam/erlang/reference.{type Reference}
import gleam/list
import gleam/option.{type Option}
import gleam/string

pub type Kind {
  Text
  Bigint
  Boolean
}

pub type Column {
  Column(name: String, kind: Kind)
}

pub type Layout {
  Layout(group: Option(String), key: String, columns: List(Column))
}

pub fn sql_type(kind: Kind) -> String {
  case kind {
    Text -> "text"
    Bigint -> "bigint"
    Boolean -> "boolean"
  }
}

pub fn signature(layout: Layout) -> String {
  let fields =
    list.map(layout.columns, fn(c) { c.name <> ":" <> sql_type(c.kind) })
  string.join([option.unwrap(layout.group, ""), layout.key, ..fields], ",")
}

pub type Relation {
  Relation(
    space: Reference,
    token: Reference,
    name: String,
    shape: String,
    parent: Option(#(String, Reference)),
    layout: Option(Layout),
  )
}

pub type Location {
  Location(table: String, group: String, item: String)
}

pub type Query {
  Point(row: Location, protect: Bool)
  Range(table: String, group: String)
  Count(table: String, group: String)
}

pub type Rows =
  List(#(String, String))

pub type Source {
  Source(
    attempt: Reference,
    relations: List(Relation),
    read: fn(Query) -> Result(Rows, Fault),
  )
}

pub type Observation {
  Observation(query: Query, rows: Rows)
}

pub type Edit {
  Edit(row: Location, value: Option(String), before: Option(String))
}

pub type Envelope {
  Envelope(target: String, body: String)
}

pub type Dispatch {
  Dispatch(
    id: String,
    owner: String,
    command: Envelope,
    now: Int,
    source: Option(Work),
  )
}

pub type Work {
  Work(id: String, due: Int, message: Envelope, slot: Option(String))
}

pub type Action {
  Queue(Work)
  Cancel(String)
}

pub type Reply {
  Yes(String)
  Later
  No(String)
  BrokenReference(String)
}

pub type Batch {
  Batch(
    reply: Reply,
    reads: List(Observation),
    writes: List(Edit),
    actions: List(Action),
  )
}

pub type Entry {
  Entry(id: String, owner: String, message: Envelope, time: Int, batch: Batch)
}

pub type Session {
  Session(
    receipt: fn(String) -> Result(Option(Saved), Fault),
    take: fn(Work) -> Result(Nil, Fault),
    lookup: fn(Query) -> Result(Rows, Fault),
  )
}

pub type Attempt(extra) {
  Replay(Saved)
  Commit(Entry, extra)
}

pub type Schema {
  Schema(
    name: String,
    relations: List(Relation),
    contracts: List(#(String, String)),
  )
}

pub type Run(extra) =
  fn(Session) -> Result(Attempt(extra), Fault)

pub fn valid(s: String) -> Bool {
  !string.contains(s, "\u{0000}")
}

pub fn bounded(s: String) -> Bool {
  valid(s) && string.code_unit_size(s) <= 512
}

pub fn time_ok(t: Int) -> Bool {
  t >= 0 && t <= 9_223_372_036_854_775_807
}

pub fn known(relations: List(Relation), relation: Relation) -> Bool {
  list.any(relations, fn(r) { r.token == relation.token })
}

pub fn blocked(e: Entry, table: String) -> Entry {
  Entry(..e, batch: Batch(BrokenReference(table), e.batch.reads, [], []))
}

pub type Saved {
  Saved(
    id: String,
    owner: String,
    message: Envelope,
    time: Int,
    reply: Reply,
    trace: String,
  )
}
