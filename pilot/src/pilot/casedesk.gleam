//// A case review queue. Two workflows share one row of `casedesk.cases` per
//// case: open, extend and resolve are operator commands; `deadline` is the
//// durable SLA timer. Every timer carries the case revision it was armed
//// for, so a stale or duplicated timer is refused instead of escalating.

import folio/codec.{type Codec}
import folio/context
import folio/port.{type Db, type Failure, type Memory, type Port, type Postgres}
import folio/workflow.{type Address, Accept, Refuse}
import gleam/dict.{type Dict}
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/timestamp.{type Timestamp}
import pilot/moment
import pilot/sql

pub type Status {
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

/// How a workflow reaches the case its command names. The state is the case,
/// or `None` before it is opened; a change is the case as it becomes.
pub type CasePort(mode, command) =
  Port(mode, command, Option(Case), Nil, Case)

pub type Ports(mode) {
  Ports(manage: CasePort(mode, Command), deadline: CasePort(mode, Deadline))
}

pub type Desk(mode) {
  Desk(
    definition: context.Definition(mode),
    manage: Address(Command, Reply, Rejection),
    deadline: Address(Deadline, Nil, Rejection),
  )
}

/// Upper bound for any SLA or extension: 30 days in milliseconds.
pub const max_duration_ms = 2_592_000_000

pub fn status_name(status: Status) -> String {
  case status {
    Open -> "open"
    Escalated -> "escalated"
    Resolved -> "resolved"
  }
}

fn parse_status(s: String) -> Result(Status, Nil) {
  case s {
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

fn case_codec() -> Codec(Case) {
  via(
    codec.pair(codec.text, codec.pair(codec.integer, codec.integer)),
    "casedesk.case.v1",
    fn(c: Case) { #(status_name(c.status), #(c.revision, c.due)) },
    fn(p) {
      use status <- result.map(parse_status(p.0))
      Case(status, p.1.0, p.1.1)
    },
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

fn manage_command() -> Codec(Command) {
  codec.initial("casedesk.command", command_codec())
}

fn deadline_command() -> Codec(Deadline) {
  codec.initial(
    "casedesk.deadline",
    text_int("casedesk.deadline.v1", Deadline, fn(c: Deadline) {
      #(c.case_id, c.revision)
    }),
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

/// Build the definition over one backend's ports. Its name is the PostgreSQL
/// schema, and its revision the release of the tables in `priv/migrations`.
/// Both workflows keep evidence for replay.
pub fn app(ports: Ports(mode)) -> Result(Desk(mode), String) {
  let ctx = context.rooted("casedesk", codec.text) |> context.revision(1)
  let refusal = codec.initial("casedesk.rejection", rejection_codec())
  let #(ctx, manage) =
    workflow.at(
      ctx,
      "manage",
      key: fn(c: Command) { c.case_id },
      command: manage_command(),
      answer: codec.initial("casedesk.reply", reply_codec()),
      refusal:,
    )
  let #(ctx, deadline) =
    workflow.at(
      ctx,
      "deadline",
      key: fn(c: Deadline) { c.case_id },
      command: deadline_command(),
      answer: codec.initial("casedesk.deadline.reply", codec.unit),
      refusal:,
    )

  let #(ctx, sla) = workflow.deadline(ctx, "sla", of: manage, to: deadline)
  let managing =
    workflow.define(
      manage,
      evidence(ports.manage),
      decide: fn(found, _, command, now) {
        let now = moment.unix(now)
        case command, found {
          OpenCase(sla_ms: ms, ..), None ->
            case valid(ms) {
              True -> Accept(Scheduled(now + ms), Case(Open, 1, now + ms))
              False -> Refuse(InvalidDuration)
            }
          OpenCase(..), Some(_) -> Refuse(AlreadyExists)
          Extend(extra_ms: ms, ..), Some(Case(Open, revision, due)) ->
            case valid(ms) {
              True ->
                Accept(Scheduled(due + ms), Case(Open, revision + 1, due + ms))
              False -> Refuse(InvalidDuration)
            }
          Extend(..), None | Resolve(_), None -> Refuse(UnknownCase)
          Extend(..), Some(_) | Resolve(_), Some(Case(status: Resolved, ..)) ->
            Refuse(NotOpen)
          Resolve(_), Some(Case(_, revision, due)) ->
            Accept(ClosedCase, Case(Resolved, revision + 1, due))
        }
      },
      evolve: fn(_, next) { Some(next) },
      react: fn(s, _now) {
        let Case(status:, revision:, due:) = s.change
        case status {
          Open -> [
            workflow.arm(
              sla,
              Deadline(s.command.case_id, revision),
              due: moment.timestamp(due),
            ),
          ]
          Resolved -> [workflow.disarm(sla)]
          Escalated -> []
        }
      },
    )
  let expiring =
    workflow.define(
      deadline,
      evidence(ports.deadline),
      decide: fn(found, _, timer: Deadline, now) {
        let now = moment.unix(now)
        case found {
          Some(Case(Open, revision, due))
            if revision == timer.revision && now >= due
          -> Accept(Nil, Case(Escalated, revision + 1, due))
          _ -> Refuse(StaleTimer)
        }
      },
      evolve: fn(_, next) { Some(next) },
      react: fn(_, _) { [] },
    )

  ctx
  |> context.workflow(managing)
  |> context.workflow(expiring)
  |> context.build
  |> result.map(Desk(_, manage, deadline))
  |> result.map_error(fn(problem) {
    "invalid case desk definition: " <> string.inspect(problem)
  })
}

fn evidence(port: CasePort(mode, command)) -> CasePort(mode, command) {
  port.recorded(port, state: codec.option(case_codec()), facts: codec.unit)
}

// --- memory ----------------------------------------------------------------

/// The cases by their ids.
pub type Cases =
  Dict(String, Case)

pub fn memory() -> Ports(Memory(Cases)) {
  Ports(
    manage: in_memory(fn(c: Command) { c.case_id }),
    deadline: in_memory(fn(c: Deadline) { c.case_id }),
  )
}

fn in_memory(
  case_id: fn(command) -> String,
) -> CasePort(Memory(Cases), command) {
  port.memory(
    load: fn(cases, command) {
      #(dict.get(cases, case_id(command)) |> option.from_result, Nil)
    },
    save: fn(cases, s) { dict.insert(cases, case_id(s.command), s.change) },
  )
}

// --- PostgreSQL ------------------------------------------------------------

pub fn postgres() -> Ports(Postgres) {
  Ports(
    manage: in_postgres(fn(c: Command) { c.case_id }),
    deadline: in_postgres(fn(c: Deadline) { c.case_id }),
  )
}

fn in_postgres(case_id: fn(command) -> String) -> CasePort(Postgres, command) {
  port.postgres(
    load: fn(db, command) {
      use found <- result.map(find(db, case_id(command)))
      #(found, Nil)
    },
    save: fn(db, s) {
      let Case(status, revision, due) = s.change
      port.wrote(
        db,
        sql.put_case(_, case_id(s.command), status_name(status), revision, due),
        rows: 1,
      )
    },
  )
}

/// Whether a command concerns this case, for `runtime.erase`.
pub fn about(id: String) -> fn(String, String, Timestamp) -> Result(Bool, Nil) {
  fn(workflow, command, _) {
    case workflow {
      "manage" ->
        codec.decode(manage_command(), command)
        |> result.map(fn(c) { c.case_id == id })
      "deadline" ->
        codec.decode(deadline_command(), command)
        |> result.map(fn(c) { c.case_id == id })
      _ -> Error(Nil)
    }
    |> result.replace_error(Nil)
  }
}

/// The case, inside a turn or outside one.
pub fn find(db: Db(access), id: String) -> Result(Option(Case), Failure) {
  use row <- result.try(port.optional(db, sql.find_case(_, id)))
  case row {
    None -> Ok(None)
    Some(row) ->
      case parse_status(row.status) {
        Ok(status) -> Ok(Some(Case(status, row.revision, row.due_ms)))
        Error(Nil) -> Error(port.unexpected("case status " <> row.status))
      }
  }
}

pub fn describe(c: Case) -> String {
  "status="
  <> status_name(c.status)
  <> " revision="
  <> int.to_string(c.revision)
  <> " due_ms="
  <> int.to_string(c.due)
}
