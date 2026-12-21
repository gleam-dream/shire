//// The trace of a turn, as exact JSON text, so replay compares it without
//// writing or sending anything.
////
//// V2, a written port's turn, names itself with `v` and holds the revision
//// it ran at. A recorded port adds the state and facts it loaded, a digest
//// of the formats that wrote them, a digest of the state after (null for a
//// refusal) and the outgoing work.
////
//// V1, a mapped turn, has no version key and holds the complete reads,
//// proposed writes and outgoing work. A refused turn's trace adds one key,
//// last, to that format: `rejected`, the proposal the refusal discarded,
//// versioned on its own. Records written before it existed keep their text
//// and decode as before; they simply hold no rejected proposal. Outlet
//// forwards write V1 too. Everything for V1 here is temporary: it leaves
//// with the table mappings (phase D).

import folio/error.{type Fault}
import folio/internal/protocol as p
import gleam/dynamic/decode as d
import gleam/json as j
import gleam/list
import gleam/option.{None, Some}
import gleam/result

fn observation(o: p.Observation) -> j.Json {
  let #(table, group, key, guard) = case o.query {
    p.Point(row, b) -> #(row.table, row.group, Some(row.item), b)
    p.Range(table, group) | p.Count(table, group) -> #(
      table,
      group,
      None,
      False,
    )
  }
  let extra = case o.query {
    p.Count(_, _) -> [#("count", j.bool(True))]
    _ -> []
  }
  j.object([
    #("table", j.string(table)),
    #("group", j.string(group)),
    #("key", j.nullable(key, j.string)),
    #("guard", j.bool(guard)),
    #(
      "rows",
      j.array(o.rows, fn(row) {
        j.preprocessed_array([j.string(row.0), j.string(row.1)])
      }),
    ),
    ..extra
  ])
}

fn edit(e: p.Edit) -> j.Json {
  j.object([
    #("table", j.string(e.row.table)),
    #("group", j.string(e.row.group)),
    #("key", j.string(e.row.item)),
    #("value", j.nullable(e.value, j.string)),
  ])
}

fn action(a: p.Action) -> j.Json {
  case a {
    p.Cancel(slot) -> j.object([#("cancel", j.string(slot))])
    p.Queue(w) ->
      j.object([
        #("id", j.string(w.id)),
        #("target", j.string(w.message.target)),
        #("body", j.string(w.message.body)),
        #("due", j.int(w.due)),
        #("slot", j.nullable(w.slot, j.string)),
      ])
  }
}

/// The version of the `rejected` evidence this release writes and compares.
const rejected_version = 1

pub fn save(e: p.Entry) -> p.Saved {
  let trace = case e.batch.port {
    Some(ported) -> second(ported, e.batch.actions)
    None -> first(e)
  }
  p.Saved(e.id, e.owner, e.message, e.time, e.batch.reply, trace)
}

fn second(ported: p.Ported, actions: List(p.Action)) -> String {
  let kept = case ported.evidence {
    None -> []
    Some(evidence) -> [
      #("formats", j.string(evidence.formats)),
      #("state", j.string(evidence.state)),
      #("facts", j.string(evidence.facts)),
      #(
        "after",
        j.nullable(evidence.after, fn(after) { j.string(digest(after)) }),
      ),
      #("effects", j.array(actions, action)),
    ]
  }
  [#("v", j.int(2)), #("revision", j.int(ported.revision)), ..kept]
  |> j.object
  |> j.to_string
}

/// A digest of the formats that write a recorded port's state and facts.
@external(erlang, "folio_ffi", "digest")
pub fn digest(text: String) -> String

/// What a trace keeps for replay.
pub type Kept {
  /// V1: the reads and the proposal of a mapped turn.
  Observed
  /// A recorded port's state and facts, the digest of the formats that wrote
  /// them, and the revision the turn ran at.
  Loaded(revision: Int, formats: String, state: String, facts: String)
  /// The port was not recorded, or a later release wrote the trace.
  Nothing
}

pub fn kept(trace: String) -> Result(Kept, Fault) {
  let loaded = {
    use revision <- d.field("revision", d.int)
    use formats <- d.optional_field("formats", None, d.map(d.string, Some))
    case formats {
      None -> d.success(Nothing)
      Some(formats) -> {
        use state <- d.field("state", d.string)
        use facts <- d.field("facts", d.string)
        d.success(Loaded(revision, formats, state, facts))
      }
    }
  }
  let decoder = {
    use version <- d.optional_field("v", 1, d.int)
    case version {
      1 -> d.success(Observed)
      2 -> loaded
      _ -> d.success(Nothing)
    }
  }
  j.parse(trace, decoder) |> result.replace_error(error.Corrupt("journal"))
}

fn first(e: p.Entry) -> String {
  // A turn that wrote no guarded row keeps the trace it always had.
  let checks = case e.batch.checks {
    [] -> []
    observed -> [#("invariants", j.array(observed, observation))]
  }
  // Only a refused proposal adds the key: every other turn's trace is
  // unchanged.
  let rejected = case e.batch.rejected {
    None -> []
    Some(proposal) -> [
      #(
        "rejected",
        j.object([
          #("version", j.int(rejected_version)),
          #("answer", j.nullable(proposal.answer, j.string)),
          #("writes", j.array(proposal.writes, edit)),
          #("effects", j.array(proposal.actions, action)),
        ]),
      ),
    ]
  }
  j.object([
    #("reads", j.array(e.batch.reads, observation)),
    #("writes", j.array(e.batch.writes, edit)),
    #("effects", j.array(e.batch.actions, action)),
    ..list.append(checks, rejected)
  ])
  |> j.to_string
}

fn pair() -> d.Decoder(#(String, String)) {
  use a <- d.field(0, d.string)
  use b <- d.field(1, d.string)
  d.success(#(a, b))
}

fn facts() -> d.Decoder(p.Observation) {
  use table <- d.field("table", d.string)
  use group <- d.field("group", d.string)
  use key <- d.field("key", d.optional(d.string))
  use guard <- d.field("guard", d.bool)
  use rows <- d.field("rows", d.list(pair()))
  use count <- d.optional_field("count", False, d.bool)
  let q = case key, count {
    None, True -> p.Count(table, group)
    None, False -> p.Range(table, group)
    Some(k), _ -> p.Point(p.Location(table, group, k), guard)
  }
  d.success(p.Observation(q, rows))
}

pub fn reads(trace: String) -> Result(List(p.Observation), Fault) {
  j.parse(trace, d.at(["reads"], d.list(facts())))
  |> result.replace_error(error.Corrupt("journal"))
}

/// The invariant observations on the post-write image, if any were made.
pub fn checks(trace: String) -> Result(List(p.Observation), Fault) {
  let decoder = {
    use observed <- d.optional_field("invariants", [], d.list(facts()))
    d.success(observed)
  }
  j.parse(trace, decoder)
  |> result.replace_error(error.Corrupt("journal"))
}

/// Whether the trace keeps its refused proposal in a version this release
/// can compare. Records written before refused proposals were kept do not,
/// nor do those a later release wrote in another version. Evidence of this
/// version that does not decode is `Corrupt("journal")`.
pub fn evidence(trace: String) -> Result(Bool, Fault) {
  let kept = {
    use version <- d.field("version", d.int)
    case version == rejected_version {
      False -> d.success(False)
      True -> {
        use _ <- d.field("answer", d.optional(d.string))
        use _ <- d.field("writes", d.list(written()))
        use _ <- d.field("effects", d.list(sent()))
        d.success(True)
      }
    }
  }
  let decoder = {
    use kept <- d.optional_field("rejected", False, kept)
    d.success(kept)
  }
  j.parse(trace, decoder)
  |> result.replace_error(error.Corrupt("journal"))
}

fn written() -> d.Decoder(Nil) {
  use _ <- d.field("table", d.string)
  use _ <- d.field("group", d.string)
  use _ <- d.field("key", d.string)
  use _ <- d.field("value", d.optional(d.string))
  d.success(Nil)
}

fn sent() -> d.Decoder(Nil) {
  let cancel = {
    use _ <- d.field("cancel", d.string)
    d.success(Nil)
  }
  let queue = {
    use _ <- d.field("id", d.string)
    use _ <- d.field("target", d.string)
    use _ <- d.field("body", d.string)
    use _ <- d.field("due", d.int)
    use _ <- d.field("slot", d.optional(d.string))
    d.success(Nil)
  }
  d.one_of(cancel, [queue])
}
