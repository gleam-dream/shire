//// Running contexts: a plan of definitions, checked and started on a
//// backend, whose contexts are sent commands and read.
////
//// A plan's fact edges are derived, never declared: a context that hears a
//// topic (`canton.on_fact`) listens to the topic's owner. `edges` shows
//// them all in one place.
////
//// ## Stepping
////
//// What a committed turn owes others (its outbox lines) and its timers are
//// performed step by step: `pending` lists every piece of work that could
//// run now, `perform` runs one, and `settle` performs until nothing is
//// pending. Nothing here spawns a process, sleeps, or reads a wall clock:
//// whether a timer is due and when a try is repeated come from the
//// backend's clock. A piece of work is data (`canton/work`): a caller may
//// perform any element of `pending`, in any order, and the same one more
//// than once; performing what is no longer pending runs nothing.
////
//// A line is offered to a reader only when it is the next line of its
//// partition that the reader has not delivered: order within a partition
//// is kept, and partitions are independent. Each delivery runs as the
//// receiver's command under an id derived from the line and its reader,
//// so a line delivered twice applies once.

import canton.{
  type Answer, type Definition, Applied, Busy, Conflict, Crashed, NotWritten,
  Refused, Unavailable, Undecodable, Unknown,
}
import canton/backend.{
  type Backend, type Due, type Failure, type Head, Facts, Head, Tells,
}
import canton/contract.{type Codec, type Id, type Name, type Partition}
import canton/internal/rules.{type Rules, OnFact}
import canton/internal/turn
import canton/storage.{type LoadError}
import canton/work.{
  type LineId, type TimerId, type Track, type Why, type Work, Deliver, Fire,
  Listener, NoSuchContext, Teller, TimerId, Track,
}
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/set.{type Set}
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}

/// The contexts a system will start with.
pub opaque type Plan {
  /// Its members, the last added first.
  Plan(members: List(Member))
}

/// A context of a plan, with the author's types erased to what a system
/// needs.
type Member {
  Member(
    /// Unique to the `add` that made this member: what a handle names.
    slot: Int,
    name: Name,
    /// The facts it hears, in the order its definition lists them.
    heard: List(Heard),
    /// Run a fact it hears, of the body given, as its command under the
    /// id given. The answer's refusal is as its codec writes it.
    hear: fn(Backend, Id, Heard, String) -> Answer(String),
    /// Run a command told to it, of the body given at the inbox version
    /// given, under the id given.
    take: fn(Backend, Id, Int, String) -> Answer(String),
    /// Fire one of its timers under the id given.
    fire: fn(Backend, TimerId, Id) -> turn.Fired(String),
  )
}

type Heard {
  Heard(owner: Name, kind: String, version: Int)
}

/// A handle on a context added to a plan, to get it once the system starts.
pub opaque type Handle(state, command, refusal) {
  Handle(slot: Int, name: Name, rules: Rules(state, command, refusal))
}

/// A started system: its contexts on one backend.
pub opaque type System {
  System(backend: Backend, members: List(Member), options: Options)
}

/// A started context.
pub opaque type Context(state, command, refusal) {
  Context(rules: Rules(state, command, refusal), backend: Backend)
}

/// How a started system treats work that did not settle.
pub type Options {
  Options(
    /// How many times work that fails the same way on every try (deferred,
    /// crashed, or undecodable) is tried before it is parked. At least 1.
    max_attempts: Int,
    /// How long work waits, by the backend's clock, before it is tried
    /// again the first time. The pause doubles on each try after that.
    pause: Duration,
    /// The longest a pause grows to. At least `pause`.
    longest_pause: Duration,
  )
}

/// The options `start` uses: 5 attempts, pauses from 1 second up to 5
/// minutes.
pub fn defaults() -> Options {
  Options(
    max_attempts: 5,
    pause: duration.seconds(1),
    longest_pause: duration.minutes(5),
  )
}

/// Why a system did not start. A start reports every problem it finds.
pub type Problem {
  /// The fact edges run in a circle through these contexts, listed in the
  /// order they were added. A context that hears itself is a circle of
  /// one.
  Cycle(through: List(Name))
  /// `listener` hears the topic `kind` of `owner`, which is not in the plan.
  UnknownContext(owner: Name, listener: Name, kind: String)
  /// More than one context of the plan has this name.
  DuplicateName(Name)
  /// `listener` hears `owner`'s topic `kind` at `version` more than once,
  /// so which hearing a fact becomes is ambiguous.
  HeardTwice(listener: Name, owner: Name, kind: String, version: Int)
  /// The option `max_attempts` is below 1.
  MaxAttemptsBelowOne(given: Int)
  /// The option `pause` is not longer than zero.
  PauseNotPositive(given: Duration)
  /// The option `longest_pause` is shorter than `pause`.
  LongestPauseBelowPause(pause: Duration, longest: Duration)
  /// The context's tables are not installed at the version its code
  /// expects. Reported by backends that install tables; none does yet.
  NotInstalled(context: Name, expected: Int, found: Option(Int))
}

/// An edge of a plan's graph: `listener` hears `owner`'s facts of the topic
/// `kind` at `version`.
pub type Edge {
  Edge(owner: Name, kind: String, version: Int, listener: Name)
}

/// Why `get` gave no context.
pub type GetError {
  /// The handle came from a plan this system was not started from: the
  /// context it names is not one of this system's.
  NotOfThisSystem(context: Name)
}

/// A plan with no context yet.
pub fn system() -> Plan {
  Plan(members: [])
}

/// Add a context to a plan. The handle gets the context from any system
/// started from this plan or from a plan grown from it.
pub fn add(
  plan: Plan,
  definition: Definition(state, command, refusal),
) -> #(Plan, Handle(state, command, refusal)) {
  let slot = unique()
  let name = canton.definition_name(definition)
  let heard =
    list.filter_map(canton.definition_hears(definition), fn(hearing) {
      case hearing {
        OnFact(of:, kind:, version:, ..) -> Ok(Heard(of, kind, version))
        _ -> Error(Nil)
      }
    })
  let rules = canton.definition_rules(definition)
  let inbox_version = canton.definition_version(definition)
  let hearings = canton.definition_hears(definition)
  let member =
    Member(
      slot:,
      name:,
      heard:,
      hear: fn(backend, id, heard, body) {
        let found =
          list.find_map(hearings, fn(hearing) {
            case hearing {
              OnFact(of:, kind:, version:, as_command:)
                if Heard(of, kind, version) == heard
              -> Ok(as_command)
              _ -> Error(Nil)
            }
          })
        case found {
          Error(Nil) -> NotWritten(Crashed(no_hearing))
          Ok(as_command) ->
            case rescue(fn() { as_command(body) }) {
              Error(reason) -> NotWritten(Crashed(reason))
              Ok(Error(error)) -> NotWritten(Undecodable(error.reason))
              Ok(Ok(command)) ->
                turn.run(backend, rules, id, command)
                |> written_with(rules.refusals)
            }
        }
      },
      take: fn(backend, id, version, body) {
        case version == inbox_version {
          False ->
            NotWritten(Undecodable(
              "a tell at version "
              <> int.to_string(version)
              <> " for an inbox at version "
              <> int.to_string(inbox_version),
            ))
          True ->
            case rescue(fn() { rules.commands.decode(body) }) {
              Error(reason) -> NotWritten(Crashed(reason))
              Ok(Error(error)) -> NotWritten(Undecodable(error.reason))
              Ok(Ok(command)) ->
                turn.run(backend, rules, id, command)
                |> written_with(rules.refusals)
            }
        }
      },
      fire: fn(backend, timer, id) {
        case turn.fire(backend, rules, timer, id) {
          turn.Moot -> turn.Moot
          turn.Ran(answer) -> turn.Ran(written_with(answer, rules.refusals))
        }
      },
    )
  #(Plan(members: [member, ..plan.members]), Handle(slot:, name:, rules:))
}

const no_hearing = "the context has no hearing for this fact"

/// An answer, with its refusal as `codec` writes it.
fn written_with(
  answer: Answer(refusal),
  codec: Codec(refusal),
) -> Answer(String) {
  case answer {
    Applied -> Applied
    Conflict -> Conflict
    NotWritten(why) -> NotWritten(why)
    Unknown(reason) -> Unknown(reason)
    Refused(refusal) ->
      case rescue(fn() { codec.encode(refusal) }) {
        Ok(text) -> Refused(text)
        Error(reason) -> NotWritten(Crashed(reason))
      }
  }
}

/// The plan's fact edges, in the order the listeners were added and, for
/// each, the order its hearings are listed.
pub fn edges(plan: Plan) -> List(Edge) {
  list.reverse(plan.members)
  |> list.flat_map(fn(member) {
    list.map(member.heard, fn(heard) {
      Edge(heard.owner, heard.kind, heard.version, member.name)
    })
  })
}

/// Start a plan's contexts on a backend, with the `defaults` options.
pub fn start(plan: Plan, on backend: Backend) -> Result(System, List(Problem)) {
  start_with(plan, on: backend, options: defaults())
}

/// Start a plan's contexts on a backend, after checking the plan and the
/// options. Every problem found is reported together.
pub fn start_with(
  plan: Plan,
  on backend: Backend,
  options options: Options,
) -> Result(System, List(Problem)) {
  let members = list.reverse(plan.members)
  case list.append(problems(members), option_problems(options)) {
    [] -> Ok(System(backend:, members:, options:))
    problems -> Error(problems)
  }
}

fn problems(members: List(Member)) -> List(Problem) {
  let names = list.map(members, fn(member) { member.name })
  let known = set.from_list(names)
  let duplicates =
    list.fold(names, #(set.new(), []), fn(acc, name) {
      let #(seen, duplicates) = acc
      case set.contains(seen, name), list.contains(duplicates, name) {
        True, False -> #(seen, [name, ..duplicates])
        _, _ -> #(set.insert(seen, name), duplicates)
      }
    }).1
    |> list.reverse
    |> list.map(DuplicateName)
  let twice =
    list.flat_map(members, fn(member) {
      list.fold(member.heard, #([], []), fn(acc, heard) {
        let #(seen, twice) = acc
        case list.contains(seen, heard), list.contains(twice, heard) {
          True, False -> #(seen, [heard, ..twice])
          _, _ -> #([heard, ..seen], twice)
        }
      }).1
      |> list.reverse
      |> list.map(fn(heard) {
        HeardTwice(member.name, heard.owner, heard.kind, heard.version)
      })
    })
  let unknown =
    list.flat_map(members, fn(member) {
      list.filter_map(member.heard, fn(heard) {
        case set.contains(known, heard.owner) {
          True -> Error(Nil)
          False -> Ok(UnknownContext(heard.owner, member.name, heard.kind))
        }
      })
    })
  list.flatten([duplicates, twice, unknown, cycles(members)])
}

/// The circles of the fact graph: each strongly connected set of contexts
/// with more than one member, or one that hears itself, once.
fn cycles(members: List(Member)) -> List(Problem) {
  let names = list.unique(list.map(members, fn(member) { member.name }))
  // Who hears each owner.
  let listeners =
    list.fold(members, dict.new(), fn(graph, member) {
      list.fold(member.heard, graph, fn(graph, heard) {
        dict.upsert(graph, heard.owner, fn(listeners) {
          [member.name, ..option.unwrap(listeners, [])]
        })
      })
    })
  let reach =
    list.map(names, fn(name) {
      #(name, reachable(listeners, [name], set.new()))
    })
    |> dict.from_list
  let reaches = fn(from, to) {
    case dict.get(reach, from) {
      Ok(reached) -> set.contains(reached, to)
      Error(Nil) -> False
    }
  }
  list.fold(names, #(set.new(), []), fn(acc, name) {
    let #(placed, cycles) = acc
    use <- bool.guard(set.contains(placed, name), acc)
    let circle =
      list.filter(names, fn(other) {
        other == name || { reaches(name, other) && reaches(other, name) }
      })
    let placed = set.union(placed, set.from_list(circle))
    case circle {
      [_] ->
        case reaches(name, name) {
          True -> #(placed, [Cycle(circle), ..cycles])
          False -> #(placed, cycles)
        }
      _ -> #(placed, [Cycle(circle), ..cycles])
    }
  }).1
  |> list.reverse
}

/// The contexts reachable in one or more steps from `from`.
fn reachable(
  listeners: Dict(Name, List(Name)),
  from: List(Name),
  reached: Set(Name),
) -> Set(Name) {
  case from {
    [] -> reached
    [name, ..rest] -> {
      let next =
        dict.get(listeners, name)
        |> option.from_result
        |> option.unwrap([])
        |> list.filter(fn(listener) { !set.contains(reached, listener) })
      reachable(
        listeners,
        list.append(rest, next),
        set.union(reached, set.from_list(next)),
      )
    }
  }
}

fn option_problems(options: Options) -> List(Problem) {
  [
    case options.max_attempts < 1 {
      True -> Ok(MaxAttemptsBelowOne(options.max_attempts))
      False -> Error(Nil)
    },
    case nanoseconds(options.pause) > 0 {
      True -> Error(Nil)
      False -> Ok(PauseNotPositive(options.pause))
    },
    case nanoseconds(options.longest_pause) < nanoseconds(options.pause) {
      True -> Ok(LongestPauseBelowPause(options.pause, options.longest_pause))
      False -> Error(Nil)
    },
  ]
  |> list.filter_map(fn(problem) { problem })
}

/// A duration's signed length. (`duration.compare` compares lengths
/// without their sign.)
fn nanoseconds(duration: Duration) -> Int {
  let #(seconds, nanoseconds) = duration.to_seconds_and_nanoseconds(duration)
  seconds * 1_000_000_000 + nanoseconds
}

/// A started context, by the handle its plan gave. A handle from a plan
/// the system was not started from gets nothing: the system would run a
/// context it never checked.
pub fn get(
  system: System,
  handle: Handle(state, command, refusal),
) -> Result(Context(state, command, refusal), GetError) {
  case list.any(system.members, fn(member) { member.slot == handle.slot }) {
    True -> Ok(Context(rules: handle.rules, backend: system.backend))
    False -> Error(NotOfThisSystem(handle.name))
  }
}

/// One command, in a turn of its partition.
pub fn send(
  ctx: Context(state, command, refusal),
  id: Id,
  command: command,
) -> Answer(refusal) {
  turn.run(ctx.backend, ctx.rules, id, command)
}

/// A query: the partition's state as committed, outside any turn.
pub fn read(
  ctx: Context(state, command, refusal),
  partition: Partition,
) -> Result(state, LoadError) {
  turn.read(ctx.backend, ctx.rules, partition)
}

// Stepping.

/// What performing a piece of work did.
pub type Done {
  /// It ran and settled: the line moved on, or the timer fired.
  Settled
  /// It ran and did not settle; it is offered again once the backend's
  /// clock reaches `at`.
  Retrying(why: Why, at: Timestamp)
  /// It ran and was parked for a person: it is not offered again until
  /// a person retries it.
  Parked(why: Why)
  /// Nothing ran: the work is not pending any more. It was done, or is
  /// parked, or waits for the clock, or names what no longer exists.
  Stale
  /// The store did not answer while the work was read or recorded. The
  /// work is as it was, and is offered again.
  StoreFailed(error: StoreError)
}

/// The store did not answer a read or a write of the system's own
/// bookkeeping: its lines, places, timers or tracks.
pub type StoreError {
  StoreError(reason: String)
}

/// Internal: the id the turn of a piece of work runs under, derived from
/// the work alone, so performing it twice, from any copy, applies it once.
/// No id a caller gives is one of these.
@internal
pub fn id_of(work: Work) -> Id {
  case work {
    Deliver(Listener(name), line) ->
      contract.delivery_id(
        reader: name,
        of: line.of,
        partition: line.partition,
        seq: line.seq,
      )
    // The relay of tells reads as the context it delivers to: not known
    // here, so the relay's own name stands for it until each context reads
    // its own tells.
    Deliver(Teller, line) ->
      contract.delivery_id(
        reader: contract.name(""),
        of: line.of,
        partition: line.partition,
        seq: line.seq,
      )
    Fire(TimerId(of:, partition:, command:, generation:)) ->
      contract.firing_id(of:, partition:, command:, generation:)
  }
}

/// Every piece of work that could run now: each line that is the next
/// one of its partition a reader has not delivered, and each due timer,
/// except what is parked or waits for the clock.
pub fn pending(system: System) -> Result(List(Work), StoreError) {
  let now = system.backend.now()
  let heads = fn(reader, source, filter) {
    system.backend.heads(reader, source, None, filter)
    |> result.map(fn(heads) {
      list.filter(heads, fn(head: Head) { offered(head.track, now) })
      |> list.map(fn(head: Head) { Deliver(reader, head.line.id) })
    })
  }
  {
    use facts <- result.try(
      every(system.members, fn(member) {
        every(owners(member), fn(owner) {
          heads(Listener(member.name), owner, Facts(kinds(member, owner)))
        })
      }),
    )
    use tells <- result.try(
      every(system.members, fn(member) { heads(Teller, member.name, Tells) }),
    )
    use timers <- result.map(
      every(system.members, fn(member) {
        system.backend.due(member.name, now)
        |> result.map(fn(due) {
          list.filter(due, fn(due: Due) { offered(due.track, now) })
          |> list.map(fn(due: Due) { Fire(due.timer) })
        })
      }),
    )
    list.flatten([facts, tells, timers])
  }
  |> result.map_error(store_error)
}

/// `each` of every item, in order, until one fails.
fn every(
  items: List(a),
  each: fn(a) -> Result(List(b), e),
) -> Result(List(b), e) {
  list.try_map(items, each) |> result.map(list.flatten)
}

/// The owners a member hears facts of, each once.
fn owners(member: Member) -> List(Name) {
  list.map(member.heard, fn(heard) { heard.owner }) |> list.unique
}

/// The kinds and versions of `owner`'s facts a member hears.
fn kinds(member: Member, owner: Name) -> List(#(String, Int)) {
  list.filter_map(member.heard, fn(heard) {
    case heard.owner == owner {
      True -> Ok(#(heard.kind, heard.version))
      False -> Error(Nil)
    }
  })
}

/// Whether work with this track is offered at `now`.
fn offered(track: Option(Track), now: Timestamp) -> Bool {
  case track {
    None -> True
    Some(Track(status: work.Open, retry_at: None, ..)) -> True
    Some(Track(status: work.Open, retry_at: Some(at), ..)) ->
      timestamp.compare(at, now) != order.Gt
    Some(_) -> False
  }
}

/// Perform one piece of work, if it is still pending.
pub fn perform(system: System, work: Work) -> Done {
  let now = system.backend.now()
  case work {
    Deliver(Listener(name) as reader, line) -> {
      use member <- found(member(system, name))
      let kinds = kinds(member, line.of)
      use <- bool.guard(kinds == [], Stale)
      let heads =
        system.backend.heads(
          reader,
          line.of,
          Some(line.partition),
          Facts(kinds),
        )
      case heads {
        Error(failure) -> store_failed(failure)
        Ok([Head(line: stored, track:)]) if stored.id == line -> {
          use <- bool.guard(!offered(track, now), Stale)
          case stored.message {
            backend.Fact(of:, kind:, version:, body:, ..) -> {
              let answer =
                member.hear(
                  system.backend,
                  id_of(work),
                  Heard(of, kind, version),
                  body,
                )
              conclude(system, work, track, answer, fn() {
                system.backend.advance(reader, line)
              })
            }
            _ -> Stale
          }
        }
        Ok(_) -> Stale
      }
    }
    Deliver(Teller, line) -> {
      use _source <- found(member(system, line.of))
      let heads =
        system.backend.heads(Teller, line.of, Some(line.partition), Tells)
      case heads {
        Error(failure) -> store_failed(failure)
        Ok([Head(line: stored, track:)]) if stored.id == line -> {
          use <- bool.guard(!offered(track, now), Stale)
          case stored.message {
            backend.Tell(to:, version:, body:, ..) ->
              case member(system, to) {
                Error(Nil) -> park(system, work, track, NoSuchContext(to))
                Ok(target) -> {
                  let answer =
                    target.take(system.backend, id_of(work), version, body)
                  conclude(system, work, track, answer, fn() {
                    system.backend.advance(Teller, line)
                  })
                }
              }
            _ -> Stale
          }
        }
        Ok(_) -> Stale
      }
    }
    Fire(timer) -> {
      use member <- found(member(system, timer.of))
      case system.backend.track(work) {
        Error(failure) -> store_failed(failure)
        Ok(track) -> {
          use <- bool.guard(!offered(track, now), Stale)
          case member.fire(system.backend, timer, id_of(work)) {
            turn.Moot -> Stale
            turn.Ran(answer) ->
              conclude(system, work, track, answer, fn() {
                system.backend.spend(timer)
              })
          }
        }
      }
    }
  }
}

fn member(system: System, name: Name) -> Result(Member, Nil) {
  list.find(system.members, fn(member) { member.name == name })
}

fn found(member: Result(Member, Nil), then: fn(Member) -> Done) -> Done {
  case member {
    Ok(member) -> then(member)
    Error(Nil) -> Stale
  }
}

fn store_failed(failure: Failure) -> Done {
  StoreFailed(store_error(failure))
}

fn store_error(failure: Failure) -> StoreError {
  StoreError(describe(failure))
}

fn describe(failure: Failure) -> String {
  case failure {
    backend.LockNotTaken -> "the lock was not taken"
    backend.StoreDown(reason) -> reason
    backend.OutcomeUnknown(reason) -> reason
    backend.TurnCrashed(reason) -> reason
  }
}

/// What a relay or a timer does with an answer.
type Disposition {
  /// Done with it: the line moves on, the timer is spent.
  Settle
  /// Try it again later. `counted`: this try counts towards parking.
  Again(why: Why, counted: Bool)
  /// Set it aside for a person.
  Park(why: Why)
}

/// The one rule, for deliveries and timers alike, from the receiver's
/// answer, whether an answer is owed to whoever sent the work, and the
/// counted tries before this one:
///
/// | answer                                      | owed  | then                          |
/// | ------------------------------------------- | ----- | ----------------------------- |
/// | `Applied`                                   | any   | settled                       |
/// | `Refused`, `Conflict`                       | yes   | settled: the answer carries it |
/// | `Refused`, `Conflict`                       | no    | parked at once                |
/// | `NotWritten(Busy)`, `NotWritten(Unavailable)`, `Unknown` | any | tried again later, never parked |
/// | `NotWritten(Deferred)`, `NotWritten(Crashed)`, `NotWritten(Undecodable)` | any | counted; parked when the counted tries reach `max_attempts`, else tried again later |
///
/// No answer is owed in this slice: asks are not routed yet.
fn disposition(
  answer: Answer(String),
  owed owed: Bool,
  counted counted: Int,
  max_attempts max_attempts: Int,
) -> Disposition {
  case answer {
    Applied -> Settle
    Refused(_) | Conflict if owed -> Settle
    Refused(refusal) -> Park(work.Refused(refusal))
    Conflict -> Park(work.Conflict)
    NotWritten(Busy as why) | NotWritten(Unavailable as why) ->
      Again(work.NotWritten(why), counted: False)
    Unknown(reason) -> Again(work.Unknown(reason), counted: False)
    NotWritten(why) ->
      case counted + 1 >= max_attempts {
        True -> Park(work.NotWritten(why))
        False -> Again(work.NotWritten(why), counted: True)
      }
  }
}

/// Act on an answer to a piece of work: settle it with `settle`, or
/// record that it is to be tried again or parked.
fn conclude(
  system: System,
  work: Work,
  track: Option(Track),
  answer: Answer(String),
  settle: fn() -> Result(Nil, Failure),
) -> Done {
  let before = option.unwrap(track, Track(0, 0, None, None, work.Open))
  let disposition =
    disposition(
      answer,
      owed: False,
      counted: before.counted,
      max_attempts: system.options.max_attempts,
    )
  case disposition {
    Settle ->
      case settle() {
        Ok(Nil) -> Settled
        Error(failure) -> store_failed(failure)
      }
    Again(why, counted) -> {
      let tries = before.tries + 1
      let at = timestamp.add(system.backend.now(), pause(system.options, tries))
      let counted = case counted {
        True -> before.counted + 1
        False -> before.counted
      }
      let track = Track(tries, counted, Some(at), Some(why), work.Open)
      case system.backend.keep_track(work, track) {
        Ok(Nil) -> Retrying(why, at)
        Error(failure) -> store_failed(failure)
      }
    }
    Park(why) -> park(system, work, track, why)
  }
}

fn park(system: System, work: Work, track: Option(Track), why: Why) -> Done {
  let before = option.unwrap(track, Track(0, 0, None, None, work.Open))
  let since = system.backend.now()
  let counted = case why {
    work.NotWritten(Busy) | work.NotWritten(Unavailable) | work.Unknown(_) ->
      before.counted
    _ -> before.counted + 1
  }
  let track =
    Track(before.tries + 1, counted, None, Some(why), work.Parked(why, since))
  case system.backend.keep_track(work, track) {
    Ok(Nil) -> Parked(why)
    Error(failure) -> store_failed(failure)
  }
}

/// The pause before the try after `tries` tries: `pause`, doubled for
/// each try after the first, never longer than `longest_pause`.
fn pause(options: Options, tries: Int) -> Duration {
  let longest = nanoseconds(options.longest_pause)
  let grown =
    list.fold(
      list.repeat(Nil, int.max(tries - 1, 0)),
      nanoseconds(options.pause),
      fn(pause, _) { int.min(pause * 2, longest) },
    )
  duration.nanoseconds(int.min(grown, longest))
}

// Parked work, for a person.

/// A piece of work set aside for a person: what and where (the work names
/// its context, partition and line or timer), why, after how many tries,
/// and since when.
pub type ParkedWork {
  ParkedWork(work: Work, why: Why, tries: Int, since: Timestamp)
}

/// A piece of work a person passed over: who, why, and when.
pub type SkippedWork {
  SkippedWork(work: Work, by: String, because: String, at: Timestamp)
}

/// Why a person's retry or skip did nothing.
pub type AsideError {
  /// The work is not parked, or not of this system's contexts.
  NotParked(work: Work)
  /// The store did not answer; nothing was recorded.
  Unrecorded(error: StoreError)
}

/// The work of this system's contexts that is parked, in the order it was
/// parked. A parked line holds the later lines of its partition for its
/// reader only.
pub fn parked(system: System) -> Result(List(ParkedWork), StoreError) {
  use set_aside <- result.map(set_aside(system))
  list.filter_map(set_aside, fn(one) {
    case one {
      #(work, Track(tries:, status: work.Parked(why:, since:), ..)) ->
        Ok(ParkedWork(work:, why:, tries:, since:))
      _ -> Error(Nil)
    }
  })
}

/// The work of this system's contexts that a person skipped, in the order
/// it was skipped.
pub fn skipped(system: System) -> Result(List(SkippedWork), StoreError) {
  use set_aside <- result.map(set_aside(system))
  list.filter_map(set_aside, fn(one) {
    case one {
      #(work, Track(status: work.Skipped(by:, because:, at:), ..)) ->
        Ok(SkippedWork(work:, by:, because:, at:))
      _ -> Error(Nil)
    }
  })
}

fn set_aside(system: System) -> Result(List(#(Work, Track)), StoreError) {
  system.backend.set_aside()
  |> result.map(list.filter(_, fn(one) { is_of(system, one.0) }))
  |> result.map_error(store_error)
}

/// Whether a piece of work belongs to one of this system's contexts.
fn is_of(system: System, work: Work) -> Bool {
  let name = case work {
    Deliver(Listener(name), _) -> name
    Deliver(Teller, line) -> line.of
    Fire(timer) -> timer.of
  }
  result.is_ok(member(system, name))
}

/// A person's retry of parked work: its tries are counted afresh and it is
/// offered again at once.
pub fn retry(system: System, work: Work) -> Result(Nil, AsideError) {
  use track <- parked_track(system, work)
  system.backend.keep_track(work, Track(0, 0, None, track.last, work.Open))
  |> result.map_error(fn(failure) { Unrecorded(store_error(failure)) })
}

/// A person's skip of parked work, with who skipped it and why: a line is
/// passed over by its reader, whose place moves past it; a timer is spent
/// and never fires. The skip is recorded (`skipped`).
pub fn skip(
  system: System,
  work: Work,
  by by: String,
  because because: String,
) -> Result(Nil, AsideError) {
  use track <- parked_track(system, work)
  let passed = case work {
    Deliver(reader, line) -> system.backend.advance(reader, line)
    Fire(timer) -> system.backend.spend(timer)
  }
  // Passed over first, recorded second, in two transactions: a crash
  // between them leaves it listed as parked though passed over, which a
  // retry or skip then settles. The other order would leave a line held
  // by a skip, and never offered again.
  use Nil <- result.try(
    passed |> result.map_error(fn(failure) { Unrecorded(store_error(failure)) }),
  )
  let at = system.backend.now()
  system.backend.keep_track(
    work,
    Track(..track, retry_at: None, status: work.Skipped(by:, because:, at:)),
  )
  |> result.map_error(fn(failure) { Unrecorded(store_error(failure)) })
}

fn parked_track(
  system: System,
  work: Work,
  then: fn(Track) -> Result(Nil, AsideError),
) -> Result(Nil, AsideError) {
  use <- bool.guard(!is_of(system, work), Error(NotParked(work)))
  case system.backend.track(work) {
    Error(failure) -> Error(Unrecorded(store_error(failure)))
    Ok(Some(Track(status: work.Parked(..), ..) as track)) -> then(track)
    Ok(_) -> Error(NotParked(work))
  }
}

/// An outbox line this system writes but does not deliver yet: asks,
/// their answers and outside calls are not routed.
pub type Unrouted {
  /// An ask of the context `to`.
  AskNotRouted(line: LineId, to: Name)
  /// An answer for the context `to`.
  AnswerNotRouted(line: LineId, to: Name)
  /// A call of the outside system `outside`.
  CallNotMade(line: LineId, outside: String)
}

/// Every line of this system's contexts that waits for routing that does
/// not exist yet, by context in the order they were added, then by
/// partition and line. None of them is ever in `pending`.
pub fn unrouted(system: System) -> Result(List(Unrouted), StoreError) {
  list.try_map(system.members, fn(member) {
    system.backend.scan(member.name, backend.Unrouted)
    |> result.map(
      list.filter_map(_, fn(stored) {
        case stored.message {
          backend.Ask(to:, ..) -> Ok(AskNotRouted(stored.id, to))
          backend.Answer(to:, ..) -> Ok(AnswerNotRouted(stored.id, to))
          backend.Call(outside:, ..) -> Ok(CallNotMade(stored.id, outside))
          _ -> Error(Nil)
        }
      }),
    )
  })
  |> result.map(list.flatten)
  |> result.map_error(store_error)
}

/// Perform pending work until nothing is pending, and say how many pieces
/// were performed. Each piece is performed at most once per call: work
/// that is tried again later waits for the backend's clock, which does not
/// move inside a call unless something else moves it. So `settle` ends
/// once the work the rules cause is finite: a cycle of facts is refused at
/// start, but rules that tell each other forever are not detected.
///
/// If the store does not answer which work is pending, `settle` stops and
/// says so; the work performed before stays performed.
pub fn settle(system: System) -> Result(Int, StoreError) {
  settle_from(system, set.new(), 0)
}

fn settle_from(
  system: System,
  performed: Set(Work),
  count: Int,
) -> Result(Int, StoreError) {
  use pending <- result.try(pending(system))
  case list.find(pending, fn(work) { !set.contains(performed, work) }) {
    Error(Nil) -> Ok(count)
    Ok(work) -> {
      let _ = perform(system, work)
      settle_from(system, set.insert(performed, work), count + 1)
    }
  }
}

@external(erlang, "canton_ffi", "unique")
fn unique() -> Int

@external(erlang, "canton_ffi", "rescue")
fn rescue(work: fn() -> a) -> Result(a, String)
