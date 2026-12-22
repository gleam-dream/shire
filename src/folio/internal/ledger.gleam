//// The trace of a turn, as exact JSON text, so replay compares it without
//// writing or sending anything.
////
//// It names its version with `v` and holds the revision the turn ran at, the
//// number of its rules unless that is 0, and the deployment's identity if work
//// left the context. A recorded port adds the state and
//// facts it loaded, a digest of the formats that wrote them, a digest of the
//// state after (null for a refusal) and the outgoing work. If the save broke a
//// constraint that the decision named, `broken` is its name, and what was
//// loaded is what the accepted change was decided from. A trace without `v`
//// is of a release before ports. It holds rows of tables that Folio knew then,
//// and replay compares nothing with it.

import folio/error.{type Fault}
import folio/internal/protocol as p
import gleam/dynamic/decode as d
import gleam/json as j
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

const version = 2

/// What a recorded port loaded and decided, as text. `formats` is the digest
/// of the formats that wrote it. `after` is None for a refusal.
pub type Evidence {
  Evidence(formats: String, state: String, facts: String, after: Option(String))
}

/// What a trace keeps for replay.
pub type Kept {
  Kept(
    revision: Int,
    rules: Int,
    origin: String,
    formats: String,
    state: String,
    facts: String,
    broken: Option(String),
  )
}

pub fn trace(
  revision: Int,
  rules: Int,
  origin: String,
  evidence: Option(Evidence),
  actions: List(p.Action),
  broken: Option(String),
) -> String {
  let evidence =
    option.map(evidence, fn(evidence) {
      Evidence(..evidence, after: option.map(evidence.after, digest))
    })
  write(revision, rules, origin, evidence, actions, broken)
}

/// The same with the digest of the state after, and not that state.
fn write(
  revision: Int,
  rules: Int,
  origin: String,
  evidence: Option(Evidence),
  actions: List(p.Action),
  broken: Option(String),
) -> String {
  let kept = case evidence {
    None -> []
    Some(evidence) -> [
      #("formats", j.string(evidence.formats)),
      #("state", j.string(evidence.state)),
      #("facts", j.string(evidence.facts)),
      #("after", j.nullable(evidence.after, j.string)),
      #("effects", j.array(actions, action)),
    ]
  }
  let kept = case broken {
    None -> kept
    Some(name) -> [#("broken", j.string(name)), ..kept]
  }
  let kept = case origin {
    "" -> kept
    _ -> [#("origin", j.string(origin)), ..kept]
  }
  let kept = case rules {
    0 -> kept
    _ -> [#("rules", j.int(rules)), ..kept]
  }
  [#("v", j.int(version)), #("revision", j.int(revision)), ..kept]
  |> j.object
  |> j.to_string
}

fn action(a: p.Action) -> j.Json {
  case a {
    p.Cancel(slot) -> j.object([#("cancel", j.string(slot))])
    p.Settle(reply) -> {
      let #(result, detail) = p.written(reply)
      j.object([#("settle", j.string(result)), #("body", j.string(detail))])
    }
    p.Queue(w) | p.Announce(w) | p.Copy(w) -> {
      let line = case w.line {
        None -> []
        Some(p.Line(id:, place:)) -> [
          #("line", j.string(id)),
          #("place", j.int(place)),
        ]
      }
      j.object([
        #("id", j.string(w.id)),
        #("target", j.string(w.message.target)),
        #("body", j.string(w.message.body)),
        #("due", j.int(w.due)),
        #("slot", j.nullable(w.slot, j.string)),
        ..line
      ])
    }
  }
}

@external(erlang, "folio_ffi", "digest")
pub fn digest(text: String) -> String

/// None if the port was not recorded, or another version wrote the trace.
pub fn kept(trace: String) -> Result(Option(Kept), Fault) {
  let recorded = {
    use revision <- d.field("revision", d.int)
    use rules <- d.optional_field("rules", 0, d.int)
    use origin <- d.optional_field("origin", "", d.string)
    use formats <- d.optional_field("formats", None, d.map(d.string, Some))
    case formats {
      None -> d.success(None)
      Some(formats) -> {
        use state <- d.field("state", d.string)
        use facts <- d.field("facts", d.string)
        use broken <- d.optional_field("broken", None, d.map(d.string, Some))
        d.success(
          Some(Kept(revision, rules, origin, formats, state, facts, broken)),
        )
      }
    }
  }
  let decoder = {
    use found <- d.optional_field("v", 1, d.int)
    case found == version {
      True -> recorded
      False -> d.success(None)
    }
  }
  j.parse(trace, decoder) |> result.replace_error(error.Corrupt("journal"))
}

/// The effects in a trace with evidence, if Folio wrote all of it: read and
/// written again it is the same text. A state after is only a digest.
pub fn effects(trace: String) -> Result(List(p.Action), Fault) {
  let read = {
    use after <- d.field("after", d.optional(d.string))
    use effects <- d.field("effects", d.list(effect()))
    d.success(#(after, effects))
  }
  let corrupt = Error(error.Corrupt("journal"))
  case kept(trace), j.parse(trace, read) {
    Ok(Some(kept)), Ok(#(after, effects)) -> {
      let Kept(revision:, rules:, origin:, formats:, state:, facts:, broken:) =
        kept
      let evidence = Evidence(formats:, state:, facts:, after:)
      let whole =
        option.map(after, string.length) |> option.unwrap(digits) == digits
      let again =
        write(revision, rules, origin, Some(evidence), effects, broken)
      case whole && again == trace {
        True -> Ok(effects)
        False -> corrupt
      }
    }
    _, _ -> corrupt
  }
}

/// Of a digest.
const digits = 64

/// Copies and events were written as other work is.
fn effect() -> d.Decoder(p.Action) {
  let cancel = d.at(["cancel"], d.string) |> d.map(p.Cancel)
  let settle = {
    use result <- d.field("settle", d.string)
    use detail <- d.field("body", d.string)
    case p.read_reply(result, detail) {
      Ok(reply) -> d.success(p.Settle(reply))
      Error(_) -> d.failure(p.Settle(p.Later), "a reply")
    }
  }
  let line = {
    use id <- d.field("line", d.string)
    use place <- d.field("place", d.int)
    d.success(p.Line(id:, place:))
  }
  let work = {
    use id <- d.field("id", d.string)
    use target <- d.field("target", d.string)
    use body <- d.field("body", d.string)
    use due <- d.field("due", d.int)
    use slot <- d.field("slot", d.optional(d.string))
    use line <- d.then(d.one_of(d.map(line, Some), or: [d.success(None)]))
    // How long its chain was is not in the record.
    d.success(p.Queue(p.Work(id, due, p.Envelope(target, body), slot, line, 0)))
  }
  d.one_of(cancel, or: [settle, work])
}

/// The constraint whose violation became this turn's refusal.
pub fn broken(trace: String) -> Option(String) {
  d.optional_field("broken", None, d.map(d.string, Some), d.success)
  |> j.parse(trace, _)
  |> result.unwrap(None)
}
