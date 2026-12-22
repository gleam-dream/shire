//// Measures one call and hands the event to the store's observer.

import folio/error.{type Fault}
import folio/telemetry.{type Conflicts, type Event, type Spent}
import gleam/erlang/process.{type Name}
import gleam/option.{type Option, None, Some}

pub type Meter

pub type Stage {
  Instance
  Place
  Connection
  Running
  Commit
  Receiver
  Rest
}

pub type Count {
  Attempt
  Serialization
  Deadlock
  Lock
  Overtaken
  Lost
}

type Drops

pub opaque type Observer {
  Observer(name: Name(telemetry.Message), drops: Drops)
}

pub fn observer(name: Name(telemetry.Message)) -> Observer {
  Observer(name, new_drops())
}

@external(erlang, "folio_meter", "new_drops")
fn new_drops() -> Drops

@external(erlang, "folio_meter", "new")
pub fn new(on: Bool) -> Meter

@external(erlang, "folio_meter", "stage")
pub fn stage(meter: Meter, next: Stage) -> Nil

@external(erlang, "folio_meter", "count")
pub fn count(meter: Meter, what: Count) -> Nil

@external(erlang, "folio_meter", "stamp")
pub fn stamp(meter: Meter, now: Int) -> Nil

@external(erlang, "folio_meter", "repeated")
pub fn repeated(meter: Meter) -> Nil

@external(erlang, "folio_meter", "read")
fn read(meter: Meter) -> #(Spent, Int, Conflicts, Option(Int), Bool)

@external(erlang, "folio_meter", "measured")
fn measured(work: fn() -> a, report: fn(Result(a, Nil)) -> Nil) -> a

@external(erlang, "folio_meter", "emit")
fn emit(name: Name(telemetry.Message), drops: Drops, event: Event) -> Nil

/// Hand over an event that is not a call.
pub fn report(observer: Option(Observer), event: Event) -> Nil {
  case observer {
    None -> Nil
    Some(Observer(name, drops)) -> emit(name, drops, event)
  }
}

/// Run `work` with a meter and report it. `call` is given the database's time
/// as the latest transaction read it, and `ending` what came of a success.
pub fn run(
  observer: Option(Observer),
  context: String,
  call: fn(Option(Int)) -> telemetry.Call,
  ending: fn(a) -> telemetry.Ending,
  work: fn(Meter) -> Result(a, Fault),
) -> Result(a, Fault) {
  case observer {
    None -> work(new(False))
    Some(_) -> {
      let meter = new(True)
      use ended <- measured(fn() { work(meter) })
      stage(meter, Rest)
      let #(spent, attempts, conflicts, now, repeated) = read(meter)
      let ending = case ended {
        Ok(Ok(_)) if repeated -> telemetry.Repeated
        Ok(Ok(value)) -> ending(value)
        Ok(Error(fault)) -> failed(fault)
        Error(Nil) -> telemetry.Failed("raised")
      }
      report(
        observer,
        telemetry.Called(
          context:,
          call: call(now),
          ending:,
          attempts:,
          conflicts:,
          spent:,
        ),
      )
    }
  }
}

/// How a call ended that answered with this fault.
fn failed(fault: Fault) -> telemetry.Ending {
  case fault {
    error.Busy -> telemetry.Busy
    error.Uncertain -> telemetry.Uncertain
    error.SchemaChanged -> telemetry.SchemaChanged
    _ -> telemetry.Failed(label(fault))
  }
}

/// A constraint's name is in the event only if it looks like one: a trigger can
/// raise any text as such a name, and a decision can name that text.
pub fn refused_by(constraint: String) -> telemetry.Ending {
  telemetry.RefusedBy(case identifier(constraint) {
    True -> constraint
    False -> ""
  })
}

/// A fault's name, without the text that a port, a codec or a receiver put
/// in it. Every fault is written out, so that a new one with a text needs a
/// decision here.
pub fn label(fault: Fault) -> String {
  case fault {
    error.Busy -> "busy"
    error.Uncertain -> "uncertain"
    error.Standby -> "standby"
    error.SchemaChanged -> "schema changed"
    error.Storage(code) -> named("storage", code, sqlstate(code))
    error.Constraint(name) -> named("constraint", name, identifier(name))
    error.Unbound(_) -> "unbound"
    error.TraceExpired -> "trace expired"
    error.CallbackFailed -> "raised"
    error.Internal(_) -> "internal"
    error.Port(_) -> "port"
    error.Corrupt(_) -> "corrupt"
    error.Invalid(_) -> "invalid"
    error.Mismatch(_) -> "mismatch"
    error.DuplicateDeadline(_) -> "duplicate deadline"
    error.ReusedId -> "reused id"
    error.Erased -> "erased"
    error.Obsolete -> "obsolete"
    error.TooEarly -> "too early"
    error.Unacknowledged(error.RetryLater(_)) -> "retry later"
    error.Unacknowledged(error.Rejected(_)) -> "rejected"
  }
}

/// A port may put any text into these two, and a trigger into its `RAISE`. So
/// only what looks like a code or a constraint's name is one.
fn named(kind: String, name: String, shaped: Bool) -> String {
  case shaped {
    True -> kind <> " " <> name
    False -> kind
  }
}

@external(erlang, "folio_meter", "sqlstate")
fn sqlstate(text: String) -> Bool

@external(erlang, "folio_meter", "identifier")
fn identifier(text: String) -> Bool
