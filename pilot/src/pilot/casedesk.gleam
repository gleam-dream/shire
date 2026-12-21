//// A case review queue. Two workflows share one `cases` record per case:
//// open, extend and resolve are operator commands; `deadline` is the
//// durable SLA timer. Every timer carries the case revision it was armed
//// for, so a stale or duplicated timer is refused instead of escalating.

import folio/codec.{type Codec}
import folio/columns
import folio/context
import folio/data
import folio/storage
import folio/workflow.{type Address}
import gleam/int
import gleam/option.{type Option}
import gleam/result

pub type Status {
  New
  Open
  Escalated
  Resolved
}

pub type Case {
  Case(status: Status, revision: Int, due: Int)
}

pub type Command {
  OpenCase(case_id: String, sla_ms: Int)
  Extend(case_id: String, extra_ms: Int)
  Resolve(case_id: String)
}

pub type Reply {
  Scheduled(Int)
  ClosedCase
}

/// Internal timer command. `revision` is the case revision at arm time.
pub type Deadline {
  Deadline(case_id: String, revision: Int)
}

pub type Rejection {
  UnknownCase
  AlreadyExists
  NotOpen
  InvalidDuration
  StaleTimer
}

pub type Change {
  Opened(case_id: String, due: Int)
  Extended(case_id: String, revision: Int, due: Int)
  Closed(case_id: String)
  Escalate
}

pub type Desk(mode) {
  Desk(
    definition: context.Definition(mode),
    manage: Address(Command, Reply, Rejection),
    deadline: Address(Deadline, Nil, Rejection),
    case_of: fn(String) -> data.Read(Option(Case)),
  )
}

/// Upper bound for any SLA or extension: 30 days in milliseconds.
pub const max_duration_ms = 2_592_000_000

pub fn status_name(status: Status) -> String {
  case status {
    New -> "new"
    Open -> "open"
    Escalated -> "escalated"
    Resolved -> "resolved"
  }
}

fn parse_status(s: String) -> Result(Status, Nil) {
  case s {
    "new" -> Ok(New)
    "open" -> Ok(Open)
    "escalated" -> Ok(Escalated)
    "resolved" -> Ok(Resolved)
    _ -> Error(Nil)
  }
}

pub fn rejection_name(r: Rejection) -> String {
  case r {
    UnknownCase -> "unknown_case"
    AlreadyExists -> "already_exists"
    NotOpen -> "not_open"
    InvalidDuration -> "invalid_duration"
    StaleTimer -> "stale_timer"
  }
}

fn parse_rejection(s: String) -> Result(Rejection, Nil) {
  case s {
    "unknown_case" -> Ok(UnknownCase)
    "already_exists" -> Ok(AlreadyExists)
    "not_open" -> Ok(NotOpen)
    "invalid_duration" -> Ok(InvalidDuration)
    "stale_timer" -> Ok(StaleTimer)
    _ -> Error(Nil)
  }
}

/// Derive a codec with its own durable format name from a base codec.
fn via(
  base: Codec(b),
  format: String,
  into: fn(a) -> b,
  from: fn(b) -> Result(a, Nil),
) -> Codec(a) {
  codec.map(base, format: format, into: into, from: from)
}

fn text_int(
  format: String,
  build: fn(String, Int) -> a,
  split: fn(a) -> #(String, Int),
) {
  via(codec.pair(codec.text, codec.integer), format, split, fn(p) {
    Ok(build(p.0, p.1))
  })
}

fn fields() {
  columns.pair(
    columns.text("status"),
    columns.pair(columns.integer("revision"), columns.integer("due_ms")),
  )
  |> columns.map(
    fn(p) {
      use status <- result.try(parse_status(p.0))
      case status != New && p.1.0 > 0 {
        True -> Ok(Case(status, p.1.0, p.1.1))
        False -> Error(Nil)
      }
    },
    fn(c: Case) { #(status_name(c.status), #(c.revision, c.due)) },
  )
}

fn command_codec() -> Codec(Command) {
  via(
    codec.pair(codec.text, codec.pair(codec.text, codec.integer)),
    "casedesk.command.v1",
    fn(cmd) {
      case cmd {
        OpenCase(id, ms) -> #("open", #(id, ms))
        Extend(id, ms) -> #("extend", #(id, ms))
        Resolve(id) -> #("resolve", #(id, 0))
      }
    },
    fn(p) {
      case p {
        #("open", #(id, ms)) -> Ok(OpenCase(id, ms))
        #("extend", #(id, ms)) -> Ok(Extend(id, ms))
        #("resolve", #(id, 0)) -> Ok(Resolve(id))
        _ -> Error(Nil)
      }
    },
  )
}

fn reply_codec() -> Codec(Reply) {
  via(
    codec.pair(codec.text, codec.integer),
    "casedesk.reply.v1",
    fn(reply) {
      case reply {
        Scheduled(due) -> #("scheduled", due)
        ClosedCase -> #("closed", 0)
      }
    },
    fn(p) {
      case p {
        #("scheduled", due) -> Ok(Scheduled(due))
        #("closed", 0) -> Ok(ClosedCase)
        _ -> Error(Nil)
      }
    },
  )
}

fn rejection_codec() -> Codec(Rejection) {
  via(codec.text, "casedesk.rejection.v1", rejection_name, parse_rejection)
}

fn valid(ms: Int) -> Bool {
  ms >= 1 && ms <= max_duration_ms
}

pub const absent = Case(New, 0, 0)

/// Build the sealed definition. `name` is the context (PostgreSQL schema).
pub fn app(name: String) -> Result(Desk(mode), String) {
  let ctx = context.rooted(name, codec.text)
  let #(ctx, cases) =
    storage.records(ctx, "cases", key_column: "case_id", fields: fields())
  let reason = rejection_codec()
  let key = fn(c: Command) { c.case_id }
  let #(ctx, manage) =
    workflow.at(
      ctx,
      "manage",
      key: key,
      command: command_codec(),
      answer: reply_codec(),
      refusal: reason,
    )
  let #(ctx, deadline) =
    workflow.at(
      ctx,
      "deadline",
      key: fn(c: Deadline) { c.case_id },
      command: text_int("casedesk.deadline.v1", Deadline, fn(c: Deadline) {
        #(c.case_id, c.revision)
      }),
      answer: codec.unit,
      refusal: reason,
    )

  let evolve = fn(s: Case, change: Change) -> Case {
    case change {
      Opened(_, due) -> Case(Open, 1, due)
      Extended(_, revision, due) -> Case(Open, revision, due)
      Closed(_) -> Case(..s, status: Resolved, revision: s.revision + 1)
      Escalate -> Case(..s, status: Escalated, revision: s.revision + 1)
    }
  }
  let react = fn(next: Case, change: Change, _now: Int) {
    case change {
      Opened(id, due) | Extended(id, _, due) -> [
        workflow.arm(
          deadline,
          Deadline(id, next.revision),
          slot: "sla",
          due: due,
        ),
      ]
      Closed(_) -> [workflow.disarm("sla")]
      Escalate -> []
    }
  }

  let managing =
    workflow.define(
      manage,
      storage.value(cases, key, absent),
      decide: fn(s: Case, _, cmd, now) {
        case cmd {
          OpenCase(id, ms) ->
            case s.status, valid(ms) {
              New, True ->
                workflow.Accept(Scheduled(now + ms), Opened(id, now + ms))
              New, False -> workflow.Refuse(InvalidDuration)
              _, _ -> workflow.Refuse(AlreadyExists)
            }
          Extend(id, ms) ->
            case s.status, valid(ms) {
              New, _ -> workflow.Refuse(UnknownCase)
              Open, True ->
                workflow.Accept(
                  Scheduled(s.due + ms),
                  Extended(id, s.revision + 1, s.due + ms),
                )
              Open, False -> workflow.Refuse(InvalidDuration)
              _, _ -> workflow.Refuse(NotOpen)
            }
          Resolve(id) ->
            case s.status {
              New -> workflow.Refuse(UnknownCase)
              Resolved -> workflow.Refuse(NotOpen)
              Open | Escalated -> workflow.Accept(ClosedCase, Closed(id))
            }
        }
      },
      evolve: evolve,
      react: react,
    )
  let expiring =
    workflow.define(
      deadline,
      storage.value(cases, fn(c: Deadline) { c.case_id }, absent),
      decide: fn(s: Case, _, c: Deadline, now) {
        case s.status == Open && s.revision == c.revision && now >= s.due {
          True -> workflow.Accept(Nil, Escalate)
          False -> workflow.Refuse(StaleTimer)
        }
      },
      evolve: evolve,
      react: react,
    )

  use definition <- result.map(
    ctx
    |> context.workflow(managing)
    |> context.workflow(expiring)
    |> context.build
    |> result.replace_error("invalid case desk definition or PILOT_SCHEMA"),
  )
  Desk(definition, manage, deadline, data.reader(cases))
}

pub fn describe(c: Case) -> String {
  "status="
  <> status_name(c.status)
  <> " revision="
  <> int.to_string(c.revision)
  <> " due_ms="
  <> int.to_string(c.due)
}
