//// V1. Preserve the exact JSON text so replay can compare the complete
//// proposed write set and outgoing work without executing either.
////
//// A refused turn's trace adds one key, last, to that format: `rejected`,
//// the proposal the refusal discarded, versioned on its own. Records
//// written before it existed keep their text and decode as before; they
//// simply hold no rejected proposal.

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
          #("writes", j.array(proposal.writes, edit)),
          #("effects", j.array(proposal.actions, action)),
        ]),
      ),
    ]
  }
  let trace =
    j.object([
      #("reads", j.array(e.batch.reads, observation)),
      #("writes", j.array(e.batch.writes, edit)),
      #("effects", j.array(e.batch.actions, action)),
      ..list.append(checks, rejected)
    ])
    |> j.to_string
  p.Saved(e.id, e.owner, e.message, e.time, e.batch.reply, trace)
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
/// can compare. Records written before refused proposals were kept do not.
pub fn kept_rejected(trace: String) -> Result(Bool, Fault) {
  let decoder = {
    use version <- d.optional_field(
      "rejected",
      None,
      d.optional(d.at(["version"], d.int)),
    )
    d.success(version == Some(rejected_version))
  }
  j.parse(trace, decoder)
  |> result.replace_error(error.Corrupt("journal"))
}
