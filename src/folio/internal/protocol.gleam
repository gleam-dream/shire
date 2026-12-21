import folio/error.{type Fault}
import gleam/erlang/reference.{type Reference}
import gleam/list
import gleam/option.{type Option, None, Some}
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
  Dispatch(id: String, owner: String, command: Envelope, source: Option(Work))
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
  /// A context invariant, by name, failed on the turn's post-write image.
  Breached(String)
}

/// `checks` are the observations of context invariants on the post-write
/// image. They are kept apart from `reads`, which see the image before the
/// turn's own writes, so replay can answer each from the right snapshot.
/// `rejected` is the proposal of a turn refused by a broken reference or a
/// breached invariant, kept as evidence only: its writes are never applied
/// and its effects never queued. `port` is what a written port's turn keeps
/// for replay. A mapped turn has None there and keeps its reads and writes.
///
/// Temporary, with every row type above: `reads`, `writes`, `checks`,
/// `rejected` and the mapped None leave with the table mappings (phase D).
pub type Batch {
  Batch(
    reply: Reply,
    reads: List(Observation),
    writes: List(Edit),
    actions: List(Action),
    checks: List(Observation),
    rejected: Option(Proposal),
    port: Option(Ported),
  )
}

/// The turn of a written port. `evidence` is kept only for a workflow whose
/// port is `recorded`.
pub type Ported {
  Ported(revision: Int, evidence: Option(Evidence))
}

/// What a recorded port loaded and decided, as text. `formats` is the digest
/// of the formats that wrote it. `after` is None for a refusal.
pub type Evidence {
  Evidence(formats: String, state: String, facts: String, after: Option(String))
}

/// What a decision proposed: its answer (`None` when it owed one), its
/// writes and its effects, in the order the turn would apply them. A
/// refused proposal always writes: a turn without writes breaks no
/// reference and runs no invariant.
pub type Proposal {
  Proposal(answer: Option(String), writes: List(Edit), actions: List(Action))
}

pub type Entry {
  Entry(id: String, owner: String, message: Envelope, time: Int, batch: Batch)
}

/// `receipt` gives the turn already recorded for this dispatch, or claims the
/// instance for a new one. `data` is what a written port is given: the turn's own connection, or the
/// application's value in memory. `now` is the turn's time as the backend's
/// clock gives it: PostgreSQL stamps it in the transaction; memory uses the
/// store's explicit clock.
pub type Session(mode) {
  Session(
    data: mode,
    receipt: fn() -> Result(Option(Saved), Fault),
    take: fn(Work) -> Result(Nil, Fault),
    lookup: fn(Query) -> Result(Rows, Fault),
    now: Int,
  )
}

pub type Attempt(mode) {
  Replay(Saved)
  /// `data` is the session's data after the port's save.
  /// `check` is None when the turn writes no guarded row: the backend then
  /// runs no invariant read and needs no savepoint for one.
  Commit(entry: Entry, check: Option(Check), data: mode)
}

/// The invariants a turn's writes can break, evaluated by the backend after
/// those writes are applied and referential checks have passed.
pub type Check =
  fn(fn(Query) -> Result(Rows, Fault)) -> Result(Verdict, Fault)

/// Every invariant observation, and the first invariant that failed.
pub type Verdict {
  Verdict(observations: List(Observation), breach: Option(String))
}

pub type Schema {
  Schema(
    name: String,
    relations: List(Relation),
    contracts: List(#(String, String)),
    revision: Int,
  )
}

pub type Run(mode) =
  fn(Session(mode)) -> Result(Attempt(mode), Fault)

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

/// A broken reference discards domain edits and effects, and keeps them
/// as the rejected proposal.
pub fn blocked(e: Entry, table: String) -> Entry {
  let batch =
    Batch(
      ..e.batch,
      reply: BrokenReference(table),
      writes: [],
      actions: [],
      rejected: Some(proposal(e)),
    )
  Entry(..e, batch: batch)
}

/// Record the invariant observations. A breach discards domain edits and
/// effects, exactly like a broken reference.
pub fn conclude(e: Entry, verdict: Verdict) -> Entry {
  let batch = case verdict.breach {
    None -> Batch(..e.batch, checks: verdict.observations)
    Some(name) ->
      Batch(
        ..e.batch,
        reply: Breached(name),
        writes: [],
        actions: [],
        checks: verdict.observations,
        rejected: Some(proposal(e)),
      )
  }
  Entry(..e, batch: batch)
}

fn proposal(e: Entry) -> Proposal {
  let answer = case e.batch.reply {
    Yes(body) -> Some(body)
    _ -> None
  }
  Proposal(answer, e.batch.writes, e.batch.actions)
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
