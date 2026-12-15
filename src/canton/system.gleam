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
  type Answer, type Definition, type NotWritten, Applied, Busy, Conflict,
  Crashed, NotWritten, Refused, Unavailable, Undecodable, Unknown,
}
import canton/backend.{
  type Backend, type Due, type Failure, type Head, type Reading, Head, Reading,
}
import canton/contract.{
  type Codec, type Id, type Name, type Outside, type Partition, type Reply,
  type Uncertain,
}
import canton/internal/rules.{type Rules, OnAnswer, OnFact, OnResult}
import canton/internal/turn
import canton/storage.{type LoadError}
import canton/work.{
  type LineId, type Root, type TimerId, type Track, type Why, type Work, Deliver,
  Fire, Perform, TimerId, Track,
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

/// The contexts a system will start with, and the codec of the origin
/// every direct command is sent with: the application's own account of
/// who sent a command and why.
pub opaque type Plan(origin) {
  /// Its members, the last added first.
  Plan(
    members: List(Member),
    performers: List(Performer),
    origins: Codec(origin),
  )
}

/// A context of a plan, with the author's types erased to what a system
/// needs: an answer is only whether it applied, and a refusal is as its
/// codec writes it.
type Member {
  Member(
    /// Unique to the `add` that made this member: what a handle names.
    slot: Int,
    name: Name,
    /// The version of its inbox.
    version: Int,
    /// The kind of backend its storage runs on.
    runs_on: String,
    /// The facts it hears, in the order its definition lists them.
    heard: List(Fact),
    /// Run a fact it hears, of the body given, as its command under the
    /// id given, as having come of the root given. The answer's refusal is
    /// as its codec writes it.
    hear: fn(On, Id, Fact, String, Root) -> Answer(Nil, String),
    /// The partition a fact it hears, of the body given, is its command
    /// of, or `None` if it ignores the fact; `Error` if the fact cannot be
    /// read.
    heard_in: fn(Fact, String) -> Result(Option(Partition), Nil),
    /// Run a command told or asked of it, of the body given at the inbox
    /// version given, under the id given, as it arrived.
    take: fn(On, Id, Int, String, turn.Arrival) -> Answer(Nil, String),
    /// Run the answer to an ask of the inbox given (its context and
    /// version) as the command its hearing makes of it, under the id
    /// given: of the partition that asked, what it asked, and what came
    /// back, as written; as having come of the root given.
    answered: fn(
      On,
      Id,
      #(Name, Int),
      Partition,
      String,
      Reply(String, String),
      Root,
    ) -> Answer(Nil, String),
    /// The inboxes, each at its version, whose answers it hears, in the
    /// order its definition lists them.
    answers: List(#(Name, Int)),
    /// The outside systems whose results it hears, in the order its
    /// definition lists them.
    results: List(String),
    /// Run the result of a call of the outside given as the command its
    /// hearing makes of it, under the id given: of the partition that
    /// called, its input, and what came back, as written; as having come
    /// of the root given.
    resulted: fn(
      On,
      Id,
      String,
      Partition,
      String,
      Result(String, Uncertain),
      Root,
    ) -> Answer(Nil, String),
    /// Fire one of its timers under the id given.
    fire: fn(On, TimerId, Id) -> turn.Fired(Nil, String),
  )
}

/// Where a member's turns run: the system's backend, and the inboxes of
/// its contexts, which a turn may tell or ask.
type On {
  On(backend: Backend, directory: turn.Directory)
}

/// Where the system's turns run.
fn on(system: System(origin)) -> On {
  On(backend: system.backend, directory: directory(system.members))
}

/// The inbox of each member, at its version.
fn directory(members: List(Member)) -> turn.Directory {
  list.map(members, fn(member) { #(member.name, member.version) })
}

/// A topic a member hears: `owner`'s facts of `kind` at `version`.
type Fact {
  Fact(owner: Name, kind: String, version: Int)
}

/// A handle on a context added to a plan, to get it once the system starts.
pub opaque type Handle(state, command, answer, refusal) {
  Handle(slot: Int, name: Name, rules: Rules(state, command, answer, refusal))
}

/// A started system: its contexts on one backend, who performs the
/// outside calls they make, and the codec of its commands' origins.
pub opaque type System(origin) {
  System(
    backend: Backend,
    members: List(Member),
    performers: List(Performer),
    origins: Codec(origin),
    options: Options,
    /// What every outside call is performed through: given the outside,
    /// the call's line and the performance, it performs it.
    around: Around,
  )
}

/// A performance of an outside call: the outside's answer as written, or
/// why there is none.
type Performed =
  Result(Result(String, Uncertain), NotWritten)

/// What an outside call is performed through.
type Around =
  fn(String, LineId, fn() -> Performed) -> Performed

/// Who performs the calls of one outside system, with the outside's types
/// erased to the text its codecs write.
type Performer {
  Performer(
    outside: String,
    /// Perform a call, of the input written as given, with the call's id:
    /// its output as written, or the outside's uncertainty; or why there
    /// is no result (the input did not decode, or the performer crashed).
    perform: fn(Id, String) -> Performed,
  )
}

/// Say who performs the calls of `outside`: `with` is given the call's own
/// id, the same on every attempt, for the outside's idempotency, and the
/// call's input. It runs outside any turn, and its result, certain or not,
/// is delivered to the partition that called as the command its context's
/// `on_result` makes of it. A call is performed at least once: if what
/// performs it crashes, or its result's turn does not commit, it is
/// performed again; once its result's turn committed, it is not. Two
/// copies of a system may perform one call at once: the result whose turn
/// commits first applies, and the other is dropped.
pub fn performs(
  plan: Plan(origin),
  outside: Outside(input, output),
  with perform: fn(Id, input) -> Result(output, Uncertain),
) -> Plan(origin) {
  let inputs = contract.outside_input(outside)
  let outputs = contract.outside_output(outside)
  let performer =
    Performer(outside: contract.outside_called(outside), perform: fn(id, body) {
      case rescue(fn() { inputs.decode(body) }) {
        Error(reason) -> Error(Crashed(reason))
        Ok(Error(error)) -> Error(Undecodable(error.reason))
        Ok(Ok(input)) ->
          case rescue(fn() { perform(id, input) }) {
            Error(reason) -> Error(Crashed(reason))
            Ok(Error(uncertain)) -> Ok(Error(uncertain))
            Ok(Ok(output)) ->
              case rescue(fn() { outputs.encode(output) }) {
                Error(reason) -> Error(Crashed(reason))
                Ok(written) -> Ok(Ok(written))
              }
          }
      }
    })
  Plan(..plan, performers: [performer, ..plan.performers])
}

/// A started context, sent commands with origins of the system's type.
pub opaque type Context(state, command, answer, refusal, origin) {
  Context(
    rules: Rules(state, command, answer, refusal),
    backend: Backend,
    directory: turn.Directory,
    origins: Codec(origin),
  )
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
  /// `listener` declares more than one hearing of `heard`, so which of
  /// them a fact, an answer or a result becomes is ambiguous.
  HeardTwice(listener: Name, heard: Heard)
  /// The option `max_attempts` is below 1.
  MaxAttemptsBelowOne(given: Int)
  /// The option `pause` is not longer than zero.
  PauseNotPositive(given: Duration)
  /// The option `longest_pause` is shorter than `pause`.
  LongestPauseBelowPause(pause: Duration, longest: Duration)
  /// `context` hears the results of the outside `outside`, which nobody
  /// performs (`performs`).
  NoPerformer(context: Name, outside: String)
  /// More than one performer was given for the outside `outside`.
  PerformedTwice(outside: String)
  /// The context's tables are not installed at the version the backend
  /// expects (`found` is `None`: not installed at all).
  NotInstalled(context: Name, expected: Int, found: Option(Int))
  /// The backend's store did not answer whether the context's tables are
  /// installed.
  StoreUnavailable(context: Name, reason: String)
  /// The context's storage runs on the kind of backend `runs_on`, and the
  /// system starts on a `started_on` one.
  StorageOfAnotherBackend(context: Name, runs_on: String, started_on: String)
}

/// What a context hears from others, as a start-time check names it.
pub type Heard {
  /// The facts of `owner`'s topic `kind` at `version` (`canton.on_fact`).
  Facts(owner: Name, kind: String, version: Int)
  /// The answers to its asks of `to`'s inbox at `version`
  /// (`canton.on_answer`).
  Answers(to: Name, version: Int)
  /// The results of its calls of the outside `outside`
  /// (`canton.on_result`).
  Results(outside: String)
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

/// A plan with no context yet, whose direct commands are sent with
/// origins written with `origins`.
pub fn system(origins origins: Codec(origin)) -> Plan(origin) {
  Plan(members: [], performers: [], origins:)
}

/// Add a context to a plan. The handle gets the context from any system
/// started from this plan or from a plan grown from it.
pub fn add(
  plan: Plan(origin),
  definition: Definition(state, command, answer, refusal),
) -> #(Plan(origin), Handle(state, command, answer, refusal)) {
  let slot = unique()
  let name = canton.definition_name(definition)
  let heard =
    list.filter_map(canton.definition_hears(definition), fn(hearing) {
      case hearing {
        OnFact(of:, kind:, version:, ..) -> Ok(Fact(of, kind, version))
        _ -> Error(Nil)
      }
    })
  let rules = canton.definition_rules(definition)
  let inbox_version = canton.definition_version(definition)
  let hearings = canton.definition_hears(definition)
  // Run a command as decoded from a line, under `id`, as it arrived.
  let run = fn(
    on: On,
    id,
    decoded: fn() -> Result(command, contract.DecodeError),
    arrival,
  ) {
    case rescue(decoded) {
      Error(reason) -> NotWritten(Crashed(reason))
      Ok(Error(error)) -> NotWritten(Undecodable(error.reason))
      Ok(Ok(command)) ->
        turn.run(on.backend, rules, on.directory, id, command, arrival)
        |> written_with(rules.refusals)
    }
  }
  let member =
    Member(
      slot:,
      name:,
      version: inbox_version,
      runs_on: rules.runs_on,
      heard:,
      hear: fn(on, id, heard, body, root) {
        let found =
          list.find_map(hearings, fn(hearing) {
            case hearing {
              OnFact(of:, kind:, version:, as_command:)
                if Fact(of, kind, version) == heard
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
              // Ignored: settled with no turn.
              Ok(Ok(None)) -> Applied(Nil)
              Ok(Ok(Some(command))) ->
                run(on, id, fn() { Ok(command) }, turn.Delivered(root))
            }
        }
      },
      heard_in: fn(heard, body) {
        list.find_map(hearings, fn(hearing) {
          case hearing {
            OnFact(of:, kind:, version:, as_command:)
              if Fact(of, kind, version) == heard
            -> Ok(as_command)
            _ -> Error(Nil)
          }
        })
        |> result.try(fn(as_command) {
          case
            rescue(fn() {
              as_command(body) |> result.map(option.map(_, rules.key))
            })
          {
            Ok(Ok(partition)) -> Ok(partition)
            _ -> Error(Nil)
          }
        })
      },
      take: fn(on, id, version, body, arrival) {
        case version == inbox_version {
          False ->
            NotWritten(Undecodable(
              "a line at version "
              <> int.to_string(version)
              <> " for an inbox at version "
              <> int.to_string(inbox_version),
            ))
          True -> run(on, id, fn() { rules.commands.decode(body) }, arrival)
        }
      },
      answered: fn(on, id, inbox, partition, asked, came, root) {
        let found =
          list.find_map(hearings, fn(hearing) {
            case hearing {
              OnAnswer(to:, version:, as_command:) if #(to, version) == inbox ->
                Ok(as_command)
              _ -> Error(Nil)
            }
          })
        case found {
          Error(Nil) -> NotWritten(Crashed(no_answer_hearing))
          Ok(as_command) ->
            run(
              on,
              id,
              fn() { as_command(partition, asked, came) },
              turn.Back(partition, root),
            )
        }
      },
      answers: rules.asks,
      results: rules.calls,
      resulted: fn(on, id, outside, partition, input, came, root) {
        let found =
          list.find_map(hearings, fn(hearing) {
            case hearing {
              OnResult(outside: heard, as_command:) if heard == outside ->
                Ok(as_command)
              _ -> Error(Nil)
            }
          })
        case found {
          Error(Nil) -> NotWritten(Crashed(no_result_hearing))
          Ok(as_command) ->
            run(
              on,
              id,
              fn() { as_command(partition, input, came) },
              turn.Back(partition, root),
            )
        }
      },
      fire: fn(on, timer, id) {
        case turn.fire(on.backend, rules, on.directory, timer, id) {
          turn.Moot -> turn.Moot
          turn.Ran(answer) -> turn.Ran(written_with(answer, rules.refusals))
        }
      },
    )
  #(
    Plan(..plan, members: [member, ..plan.members]),
    Handle(slot:, name:, rules:),
  )
}

const no_answer_hearing = "the context has no hearing for this answer"

const no_result_hearing = "the context has no hearing for this result"

const no_performer = "nobody performs this outside"

const no_hearing = "the context has no hearing for this fact"

/// An answer, erased to whether it applied, with its refusal as `codec`
/// writes it.
fn written_with(
  answer: Answer(answer, refusal),
  codec: Codec(refusal),
) -> Answer(Nil, String) {
  case answer {
    Applied(_) -> Applied(Nil)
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
pub fn edges(plan: Plan(origin)) -> List(Edge) {
  list.reverse(plan.members)
  |> list.flat_map(fn(member) {
    list.map(member.heard, fn(heard) {
      Edge(heard.owner, heard.kind, heard.version, member.name)
    })
  })
}

/// Start a plan's contexts on a backend, with the `defaults` options.
pub fn start(
  plan: Plan(origin),
  on backend: Backend,
) -> Result(System(origin), List(Problem)) {
  start_with(plan, on: backend, options: defaults())
}

/// Start a plan's contexts on a backend, after checking the plan and the
/// options. Every problem found is reported together.
pub fn start_with(
  plan: Plan(origin),
  on backend: Backend,
  options options: Options,
) -> Result(System(origin), List(Problem)) {
  let members = list.reverse(plan.members)
  let performers = list.reverse(plan.performers)
  let found =
    list.flatten([
      problems(members),
      performer_problems(members, performers),
      option_problems(options),
      backend_problems(backend, members),
    ])
  case found {
    [] ->
      Ok(
        System(
          backend:,
          members:,
          performers:,
          origins: plan.origins,
          options:,
          around: fn(_, _, perform) { perform() },
        ),
      )
    problems -> Error(problems)
  }
}

/// Each context whose storage runs on another kind of backend, and each
/// whose tables the backend does not find installed.
fn backend_problems(backend: Backend, members: List(Member)) -> List(Problem) {
  list.filter_map(members, fn(member) {
    use <- bool.guard(
      member.runs_on != backend.kind,
      Ok(StorageOfAnotherBackend(member.name, member.runs_on, backend.kind)),
    )
    case backend.installation(member.name) {
      Ok(backend.Installed) -> Error(Nil)
      Ok(backend.NotInstalled(expected:, found:)) ->
        Ok(NotInstalled(member.name, expected:, found:))
      Error(failure) -> Ok(StoreUnavailable(member.name, describe(failure)))
    }
  })
}

/// Each outside a context hears results of and nobody performs, and each
/// outside performed more than once.
fn performer_problems(
  members: List(Member),
  performers: List(Performer),
) -> List(Problem) {
  let performed = list.map(performers, fn(performer) { performer.outside })
  let unperformed =
    list.flat_map(members, fn(member) {
      list.filter_map(member.results, fn(outside) {
        case list.contains(performed, outside) {
          True -> Error(Nil)
          False -> Ok(NoPerformer(context: member.name, outside:))
        }
      })
    })
  let twice =
    list.fold(performed, #([], []), fn(acc, outside) {
      let #(seen, twice) = acc
      case list.contains(seen, outside), list.contains(twice, outside) {
        True, False -> #(seen, [outside, ..twice])
        _, _ -> #([outside, ..seen], twice)
      }
    }).1
    |> list.reverse
    |> list.map(PerformedTwice)
  list.append(unperformed, twice)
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
      list.flatten([
        repeated(member.heard)
          |> list.map(fn(fact) { Facts(fact.owner, fact.kind, fact.version) }),
        repeated(member.answers)
          |> list.map(fn(inbox) { Answers(inbox.0, inbox.1) }),
        repeated(member.results) |> list.map(Results),
      ])
      |> list.map(HeardTwice(member.name, _))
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

/// Each item that appears more than once, once, in the order of its
/// second appearance.
fn repeated(items: List(a)) -> List(a) {
  list.fold(items, #([], []), fn(acc, item) {
    let #(seen, twice) = acc
    case list.contains(seen, item), list.contains(twice, item) {
      True, False -> #(seen, [item, ..twice])
      _, _ -> #([item, ..seen], twice)
    }
  }).1
  |> list.reverse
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
  system: System(origin),
  handle: Handle(state, command, answer, refusal),
) -> Result(Context(state, command, answer, refusal, origin), GetError) {
  case list.any(system.members, fn(member) { member.slot == handle.slot }) {
    True ->
      Ok(Context(
        rules: handle.rules,
        backend: system.backend,
        directory: directory(system.members),
        origins: system.origins,
      ))
    False -> Error(NotOfThisSystem(handle.name))
  }
}

/// One command, sent with its `origin` (who sent it and why), in a turn of
/// its partition. The origin is recorded with the command, in the same
/// commit, and is the origin of everything that comes of it. Sending an id
/// again answers from its record, whatever origin is sent with the
/// repeat: the origin is not part of the command's content.
pub fn send(
  ctx: Context(state, command, answer, refusal, origin),
  id: Id,
  origin: origin,
  command: command,
) -> Answer(answer, refusal) {
  case rescue(fn() { ctx.origins.encode(origin) }) {
    Error(reason) -> NotWritten(Crashed(reason))
    Ok(origin) ->
      turn.run(
        ctx.backend,
        ctx.rules,
        ctx.directory,
        id,
        command,
        turn.Direct(origin),
      )
  }
}

/// A query: the partition's state as committed, outside any turn.
pub fn read(
  ctx: Context(state, command, answer, refusal, origin),
  partition: Partition,
) -> Result(state, LoadError) {
  turn.read(ctx.backend, ctx.rules, partition)
}

/// A timer a partition has armed: the command it will fire, and when it is
/// due by the backend's clock.
pub type Armed(command) {
  Armed(command: command, due: Timestamp)
}

/// The timers a partition has armed, as committed, in the order of their
/// commands as written: what a workflow run waits on, and until when. A
/// timer disarmed, fired or skipped is not armed.
pub fn armed(
  ctx: Context(state, command, answer, refusal, origin),
  partition: Partition,
) -> Result(List(Armed(command)), LoadError) {
  case ctx.backend.contents(ctx.rules.name, Some(partition)) {
    Error(failure) -> Error(storage.LoadFailed(describe(failure)))
    Ok(contents) ->
      list.flat_map(contents, fn(one) { one.timers })
      |> list.filter(fn(timer) { timer.status == backend.Armed })
      |> list.try_map(fn(timer) {
        case rescue(fn() { ctx.rules.commands.decode(timer.command) }) {
          Ok(Ok(command)) -> Ok(Armed(command:, due: timer.due))
          Ok(Error(error)) -> Error(storage.Unreadable(error.reason))
          Error(reason) -> Error(storage.Unreadable(reason))
        }
      })
  }
}

// Roots.

/// Something whose root can be read: the record of a command, an outbox
/// line, or an instance of a timer.
pub type Traced {
  /// The record of the command `id` in `partition` of the context `of`.
  OfRecord(of: Name, partition: Partition, id: Id)
  /// An outbox line.
  OfLine(line: LineId)
  /// An instance of a timer, while it is the timer's last arming.
  OfTimer(timer: TimerId)
}

/// The direct command at the root of something: where it is recorded, and
/// the origin it was sent with, who sent it and why.
pub type Rooted(origin) {
  Rooted(root: Root, origin: origin)
}

/// Why `root` read no root.
pub type RootError {
  /// Nothing is recorded or written there, or the timer was armed again
  /// since that instance.
  NothingThere
  /// The store did not answer.
  RootUnread(error: StoreError)
  /// The root's origin did not decode with the plan's codec.
  OriginUnreadable(reason: String)
}

/// The direct command at the root of a record, a line or a timer: every
/// record of a delivery, a firing or a result, every line and every arming
/// names the direct command it came of, whose record holds the origin it
/// was sent with. A direct command is its own root.
pub fn root(
  system: System(origin),
  of traced: Traced,
) -> Result(Rooted(origin), RootError) {
  let unread = fn(failure) { RootUnread(store_error(failure)) }
  use root <- result.try(case traced {
    OfRecord(of:, partition:, id:) ->
      case system.backend.recorded(of, partition, id) {
        Error(failure) -> Error(unread(failure))
        Ok(None) -> Error(NothingThere)
        Ok(Some(record)) -> Ok(backend.root_of(of, partition, record))
      }
    OfLine(line) ->
      case system.backend.line(line) {
        Error(failure) -> Error(unread(failure))
        Ok(None) -> Error(NothingThere)
        Ok(Some(stored)) -> Ok(stored.root)
      }
    OfTimer(timer) ->
      case system.backend.contents(timer.of, Some(timer.partition)) {
        Error(failure) -> Error(unread(failure))
        Ok(contents) ->
          list.flat_map(contents, fn(one) { one.timers })
          |> list.find(fn(row) {
            row.command == timer.command && row.generation == timer.generation
          })
          |> result.map(fn(row) { row.root })
          |> result.replace_error(NothingThere)
      }
  })
  case system.backend.recorded(root.of, root.partition, root.id) {
    Error(failure) -> Error(unread(failure))
    Ok(Some(backend.Record(source: backend.Direct(origin), ..))) ->
      case rescue(fn() { system.origins.decode(origin) }) {
        Ok(Ok(origin)) -> Ok(Rooted(root:, origin:))
        Ok(Error(error)) -> Error(OriginUnreadable(error.reason))
        Error(reason) -> Error(OriginUnreadable(reason))
      }
    Ok(_) -> Error(NothingThere)
  }
}

// Stepping.

/// What performing a piece of work did.
pub type Done {
  /// It ran and settled: the line moved on, or the timer fired.
  Settled
  /// It ran and did not settle; it is offered again once the backend's
  /// clock reaches `at`.
  Retrying(why: Why(String), at: Timestamp)
  /// It ran and was parked for a person: it is not offered again until
  /// a person retries it.
  Parked(why: Why(String))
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
    Deliver(reader, line) ->
      contract.delivery_id(
        reader:,
        of: line.of,
        partition: line.partition,
        seq: line.seq,
      )
    Perform(call) ->
      contract.call_id(of: call.of, partition: call.partition, seq: call.seq)
    Fire(TimerId(of:, partition:, command:, generation:)) ->
      contract.firing_id(of:, partition:, command:, generation:)
  }
}

/// Every piece of work that could run now: each line that is the next
/// one of its partition a reader has not delivered, and each due timer,
/// except what is parked or waits for the clock.
pub fn pending(system: System(origin)) -> Result(List(Work), StoreError) {
  let now = system.backend.now()
  {
    use lines <- result.try(
      every(system.members, fn(reader) {
        every(system.members, fn(source) {
          system.backend.heads(reading(reader, source.name), None)
          |> result.map(fn(heads) {
            list.filter(heads, fn(head: Head) { offered(head.track, now) })
            |> list.map(fn(head: Head) {
              backend.work_of(reader.name, head.line)
            })
          })
        })
      }),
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
    list.append(lines, timers)
  }
  |> result.map_error(store_error)
}

/// What a member reads of the context `source`: the facts of the kinds it
/// hears and the lines addressed to it.
fn reading(reader: Member, source: Name) -> Reading {
  Reading(reader: reader.name, source:, kinds: kinds(reader, source))
}

/// `each` of every item, in order, until one fails.
fn every(
  items: List(a),
  each: fn(a) -> Result(List(b), e),
) -> Result(List(b), e) {
  list.try_map(items, each) |> result.map(list.flatten)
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
pub fn perform(system: System(origin), work: Work) -> Done {
  let now = system.backend.now()
  case work {
    Deliver(reader, line) -> {
      use member <- found(member(system, reader))
      let heads =
        system.backend.heads(reading(member, line.of), Some(line.partition))
      case heads {
        Error(failure) -> store_failed(failure)
        Ok([Head(line: stored, track:)]) if stored.id == line -> {
          use <- bool.guard(!offered(track, now), Stale)
          let answer = case stored.message {
            backend.Fact(of:, kind:, version:, body:, ..) ->
              Ok(#(
                member.hear(
                  on(system),
                  id_of(work),
                  Fact(of, kind, version),
                  body,
                  stored.root,
                ),
                False,
              ))
            backend.Tell(version:, body:, ..) ->
              Ok(#(
                member.take(
                  on(system),
                  id_of(work),
                  version,
                  body,
                  turn.Delivered(stored.root),
                ),
                False,
              ))
            backend.Ask(version:, body:, ..) ->
              Ok(#(
                member.take(
                  on(system),
                  id_of(work),
                  version,
                  body,
                  turn.Asked(line, stored.root),
                ),
                True,
              ))
            backend.Answer(ask:, came:) ->
              case system.backend.line(ask) {
                Error(failure) -> Error(store_failed(failure))
                Ok(Some(backend.Stored(
                  message: backend.Ask(to:, version:, partition:, body:),
                  ..,
                )))
                  if to == line.of && partition == line.partition
                ->
                  Ok(#(
                    member.answered(
                      on(system),
                      id_of(work),
                      #(to, version),
                      ask.partition,
                      body,
                      came,
                      stored.root,
                    ),
                    False,
                  ))
                Ok(_) -> Error(park(system, work, track, work.NoSuchAsk(ask)))
              }
            backend.Call(..) -> Error(Stale)
          }
          case answer {
            Error(done) -> done
            Ok(#(answer, owed)) ->
              conclude(system, work, track, answer, owed, fn() {
                system.backend.advance(reader, line)
              })
          }
        }
        Ok(_) -> Stale
      }
    }
    Perform(call) -> {
      use member <- found(member(system, call.of))
      let heads =
        system.backend.heads(reading(member, call.of), Some(call.partition))
      case heads {
        Error(failure) -> store_failed(failure)
        Ok([
          Head(
            line: backend.Stored(
              id:,
              root:,
              message: backend.Call(outside:, body:),
              ..,
            ),
            track:,
          ),
        ])
          if id == call
        -> {
          use <- bool.guard(!offered(track, now), Stale)
          let answer =
            call_outside(system, member, work, call, outside, body, root)
          conclude(system, work, track, answer, False, fn() {
            system.backend.advance(call.of, call)
          })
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
          case member.fire(on(system), timer, id_of(work)) {
            turn.Moot -> Stale
            // The turn spent the timer's instance in its own commit:
            // nothing is left to write.
            turn.Ran(answer) ->
              conclude(system, work, track, answer, False, fn() { Ok(Nil) })
          }
        }
      }
    }
  }
}

/// Perform a call and run its result's turn, under the call's id: unless
/// that turn already committed, as when its bookkeeping was lost, in which
/// case the call is not performed again and the turn's recorded answer
/// stands. If another performance's result committed while this one was
/// performed (two copies performed the call at once), this result is
/// dropped and that one's answer stands: the call has one result.
fn call_outside(
  system: System(origin),
  member: Member,
  work: Work,
  call: LineId,
  outside: String,
  input: String,
  root: Root,
) -> Answer(Nil, String) {
  let id = id_of(work)
  let recorded = fn(otherwise) {
    case system.backend.recorded(call.of, call.partition, id) {
      Error(failure) -> answer_of_failure(failure)
      Ok(Some(backend.Record(outcome: backend.WasApplied(_), ..))) ->
        Applied(Nil)
      Ok(Some(backend.Record(outcome: backend.WasRefused(refusal), ..))) ->
        Refused(refusal)
      Ok(None) -> otherwise()
    }
  }
  use <- recorded
  case list.find(system.performers, fn(one) { one.outside == outside }) {
    Error(Nil) -> NotWritten(Crashed(no_performer))
    Ok(performer) ->
      case system.around(outside, call, fn() { performer.perform(id, input) }) {
        Error(why) -> NotWritten(why)
        Ok(came) ->
          case
            member.resulted(
              on(system),
              id,
              outside,
              call.partition,
              input,
              came,
              root,
            )
          {
            // Only a result of this call runs under its id: another
            // result was recorded first.
            Conflict -> recorded(fn() { Conflict })
            answer -> answer
          }
      }
  }
}

/// The answer a turn gives when the store fails it.
fn answer_of_failure(failure: Failure) -> Answer(Nil, String) {
  case failure {
    backend.LockNotTaken -> NotWritten(Busy)
    backend.StoreDown(_) -> NotWritten(Unavailable)
    backend.OutcomeUnknown(reason) -> Unknown(reason)
    backend.TurnCrashed(reason) -> NotWritten(Crashed(reason))
  }
}

fn member(system: System(origin), name: Name) -> Result(Member, Nil) {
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
    backend.OutcomeUnknown(canton.CommitUnanswered(detail)) -> detail
    backend.TurnCrashed(reason) -> reason
  }
}

/// What a relay or a timer does with an answer.
type Disposition {
  /// Done with it: the line moves on, the timer is spent.
  Settle
  /// Try it again later. `counted`: this try counts towards parking.
  Again(why: Why(String), counted: Bool)
  /// Set it aside for a person.
  Park(why: Why(String))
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
/// An answer is owed exactly when the work delivers an ask: its receiver's
/// turn recorded the refusal and wrote it as the answer, so the refusal is
/// an outcome. A Conflict on an ask's delivery means its id was recorded
/// before, by the turn that first answered it. A refusal nobody is owed
/// wrote nothing: parked, it is decided again when a person retries it.
fn disposition(
  answer: Answer(Nil, String),
  owed owed: Bool,
  counted counted: Int,
  max_attempts max_attempts: Int,
) -> Disposition {
  case answer {
    Applied(_) -> Settle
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
  system: System(origin),
  work: Work,
  track: Option(Track),
  answer: Answer(Nil, String),
  owed: Bool,
  settle: fn() -> Result(Nil, Failure),
) -> Done {
  let before = option.unwrap(track, Track(0, 0, None, None, work.Open))
  let disposition =
    disposition(
      answer,
      owed:,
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

fn park(
  system: System(origin),
  work: Work,
  track: Option(Track),
  why: Why(String),
) -> Done {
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
/// A piece of work parked: why, after how many tries, and since when. Its
/// refusal, if it was refused, is as the receiver's codec wrote it
/// (`parked`) or as the receiver's own type (`parked_in`).
pub type ParkedWork(refusal) {
  ParkedWork(work: Work, why: Why(refusal), tries: Int, since: Timestamp)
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
pub fn parked(
  system: System(origin),
) -> Result(List(ParkedWork(String)), StoreError) {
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
pub fn skipped(
  system: System(origin),
) -> Result(List(SkippedWork), StoreError) {
  use set_aside <- result.map(set_aside(system))
  list.filter_map(set_aside, fn(one) {
    case one {
      #(work, Track(status: work.Skipped(by:, because:, at:), ..)) ->
        Ok(SkippedWork(work:, by:, because:, at:))
      _ -> Error(Nil)
    }
  })
}

fn set_aside(
  system: System(origin),
) -> Result(List(#(Work, Track)), StoreError) {
  system.backend.set_aside()
  |> result.map(list.filter(_, fn(one) { is_of(system, one.0) }))
  |> result.map_error(store_error)
}

/// Whether a piece of work belongs to one of this system's contexts.
/// The work parked whose turn runs in the context of `ctx`, in the order it
/// was parked, its refusal read as the context's own type: what a person
/// sees on a screen.
pub fn parked_in(
  ctx: Context(state, command, answer, refusal, origin),
) -> Result(List(ParkedWork(refusal)), LoadError) {
  use set_aside <- result.try(
    ctx.backend.set_aside()
    |> result.map_error(fn(failure) { storage.LoadFailed(describe(failure)) }),
  )
  list.filter(set_aside, fn(one) { runs_in(one.0) == ctx.rules.name })
  |> list.filter_map(fn(one) {
    case one {
      #(work, Track(tries:, status: work.Parked(why:, since:), ..)) ->
        Ok(#(work, why, tries, since))
      _ -> Error(Nil)
    }
  })
  |> list.try_map(fn(one) {
    let #(work, why, tries, since) = one
    use why <- result.map(typed_why(ctx.rules.refusals, why))
    ParkedWork(work:, why:, tries:, since:)
  })
}

/// A reason as kept, its refusal read with `refusals`.
fn typed_why(
  refusals: Codec(refusal),
  why: Why(String),
) -> Result(Why(refusal), LoadError) {
  case why {
    work.Refused(text) ->
      case rescue(fn() { refusals.decode(text) }) {
        Ok(Ok(refusal)) -> Ok(work.Refused(refusal))
        Ok(Error(error)) -> Error(storage.Unreadable(error.reason))
        Error(reason) -> Error(storage.Unreadable(reason))
      }
    work.Conflict -> Ok(work.Conflict)
    work.NotWritten(why) -> Ok(work.NotWritten(why))
    work.Unknown(why) -> Ok(work.Unknown(why))
    work.NoSuchAsk(ask) -> Ok(work.NoSuchAsk(ask))
  }
}

/// The context a piece of work's turn runs in.
fn runs_in(work: Work) -> Name {
  case work {
    Deliver(reader, _) -> reader
    Perform(call) -> call.of
    Fire(timer) -> timer.of
  }
}

fn is_of(system: System(origin), work: Work) -> Bool {
  result.is_ok(member(system, runs_in(work)))
}

/// A person's retry of parked work: its tries are counted afresh and it is
/// offered again at once.
pub fn retry(system: System(origin), work: Work) -> Result(Nil, AsideError) {
  use track <- parked_track(system, work)
  system.backend.keep_track(work, Track(0, 0, None, track.last, work.Open))
  |> result.map_error(fn(failure) { Unrecorded(store_error(failure)) })
}

/// A person's skip of parked work, with who skipped it and why: a line is
/// passed over by its reader, whose place moves past it; a timer is spent
/// and never fires. An ask passed over is answered, so its asker does not
/// wait for ever: its asker hears `PassedOver(by, because)`. The skip, the
/// answer and the record of the skip (`skipped`) are written in one
/// operation: all happen or none.
pub fn skip(
  system: System(origin),
  work: Work,
  by by: String,
  because because: String,
) -> Result(Nil, AsideError) {
  use track <- parked_track(system, work)
  let unrecorded = fn(failure) { Unrecorded(store_error(failure)) }
  use owed <- result.try(case work {
    Deliver(_, line) ->
      case system.backend.line(line) {
        Error(failure) -> Error(unrecorded(failure))
        Ok(Some(backend.Stored(root:, message: backend.Ask(partition:, ..), ..))) ->
          Ok(
            Some(backend.Owed(
              partition:,
              line: backend.Line(
                cause: id_of(work),
                message: backend.Answer(
                  ask: line,
                  came: contract.PassedOver(by:, because:),
                ),
              ),
              root:,
            )),
          )
        Ok(_) -> Ok(None)
      }
    Perform(_) | Fire(_) -> Ok(None)
  })
  let at = system.backend.now()
  system.backend.pass_over(
    work,
    Track(..track, retry_at: None, status: work.Skipped(by:, because:, at:)),
    owed,
  )
  |> result.map_error(unrecorded)
}

fn parked_track(
  system: System(origin),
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

/// An outbox line of this system's contexts that nobody reads. A turn
/// never writes one: a tell or an ask of an inbox the system does not have,
/// at its version, is the sender's `Crashed` in its own turn. A line is
/// unrouted only when the system started again without its reader, or with
/// the reader's inbox at another version.
pub type Unrouted {
  /// A tell addressed to `to`, which is not in the system: no context
  /// reads it, so it holds nothing back.
  TellUnread(line: LineId, to: Name)
  /// An ask of `to`, which is not in the system: no context reads it, so
  /// it holds nothing back, and nobody answers it.
  AskUnread(line: LineId, to: Name)
  /// An answer for `to`, which is not in the system: no context reads it.
  AnswerUnread(line: LineId, to: Name)
}

/// Every line of this system's contexts that nobody reads, by context in
/// the order they were added, then by partition and line. None of them is
/// ever in `pending`.
pub fn unrouted(system: System(origin)) -> Result(List(Unrouted), StoreError) {
  let readers = list.map(system.members, fn(member) { member.name })
  every(system.members, fn(member) {
    system.backend.unread(member.name, readers)
    |> result.map(
      list.filter_map(_, fn(stored) {
        case stored.message {
          backend.Tell(to:, ..) -> Ok(TellUnread(stored.id, to))
          backend.Ask(to:, ..) -> Ok(AskUnread(stored.id, to))
          backend.Answer(ask:, ..) -> Ok(AnswerUnread(stored.id, ask.of))
          backend.Fact(..) | backend.Call(..) -> Error(Nil)
        }
      }),
    )
  })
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
pub fn settle(system: System(origin)) -> Result(Int, StoreError) {
  settle_from(system, set.new(), 0)
}

fn settle_from(
  system: System(origin),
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

// For drivers of a system: the simulation.

/// Internal: the context a command of a started context goes to, and the
/// partition it belongs to, if its key does not crash.
@internal
pub fn address(
  ctx: Context(state, command, answer, refusal, origin),
  command: command,
) -> #(Name, Result(Partition, Nil)) {
  #(
    ctx.rules.name,
    rescue(fn() { ctx.rules.key(command) }) |> result.replace_error(Nil),
  )
}

/// Internal: the system with each of its outside calls performed through
/// `around`, which is given the outside, the call's line and the
/// performance, and answers in its place.
@internal
pub fn around_calls(
  system: System(origin),
  around: fn(
    String,
    LineId,
    fn() -> Result(Result(String, Uncertain), NotWritten),
  ) -> Result(Result(String, Uncertain), NotWritten),
) -> System(origin) {
  let before = system.around
  System(..system, around: fn(outside, call, perform) {
    around(outside, call, fn() { before(outside, call, perform) })
  })
}

/// Internal: when, after now, the earliest work that is not pending now
/// becomes pending by the clock alone: the end of a pause of work tried
/// again, or the due time of an armed timer. Nothing, if no work waits on
/// the clock.
@internal
pub fn wakes(system: System(origin)) -> Result(Option(Timestamp), StoreError) {
  {
    use retries <- result.try(
      every(system.members, fn(reader) {
        every(system.members, fn(source) {
          system.backend.heads(reading(reader, source.name), None)
          |> result.map(
            list.filter_map(_, fn(head: Head) {
              case head.track {
                Some(Track(status: work.Open, retry_at: Some(at), ..)) -> Ok(at)
                _ -> Error(Nil)
              }
            }),
          )
        })
      }),
    )
    use timers <- result.map(
      every(system.members, fn(member) {
        use contents <- result.try(system.backend.contents(member.name, None))
        list.flat_map(contents, fn(one) {
          list.filter_map(one.timers, fn(timer) {
            case timer.status {
              backend.Armed ->
                Ok(#(
                  TimerId(
                    member.name,
                    one.partition,
                    timer.command,
                    timer.generation,
                  ),
                  timer.due,
                ))
              _ -> Error(Nil)
            }
          })
        })
        |> list.try_map(fn(one) {
          let #(timer, due) = one
          use track <- result.map(system.backend.track(Fire(timer)))
          case track {
            Some(Track(status: work.Open, retry_at: Some(at), ..)) -> [at]
            Some(Track(status: work.Open, ..)) | None -> [due]
            Some(_) -> []
          }
        })
        |> result.map(list.flatten)
      }),
    )
    let now = system.backend.now()
    list.append(retries, timers)
    |> list.filter(fn(at) { timestamp.compare(at, now) == order.Gt })
    |> list.sort(timestamp.compare)
    |> list.first
    |> option.from_result
  }
  |> result.map_error(store_error)
}

// The reconciliation.

/// A read of what the partitions of a context hold, for an invariant to
/// check: run each time it is looked at, never kept.
pub opaque type View(a) {
  View(look: fn() -> Result(a, Unseen))
}

/// Why a view could not be read: the context and partition whose read
/// failed, and how. A partition list that cannot be read names no
/// partition of its own: `partition` is then the empty key.
pub type Unseen {
  Unseen(context: Name, partition: Partition, error: LoadError)
}

/// What `read` gives for every partition of a context that a committed
/// turn wrote, in the order of their keys, as they are when the view is
/// looked at: `system.read` for their states, `system.armed` for their
/// timers, or any read of the same shape.
pub fn view(
  of ctx: Context(state, command, answer, refusal, origin),
  by read: fn(Context(state, command, answer, refusal, origin), Partition) ->
    Result(a, LoadError),
) -> View(List(#(Partition, a))) {
  View(look: fn() {
    use contents <- result.try(
      ctx.backend.contents(ctx.rules.name, None)
      |> result.map_error(fn(failure) {
        Unseen(
          ctx.rules.name,
          contract.partition(""),
          storage.LoadFailed(describe(failure)),
        )
      }),
    )
    list.try_map(contents, fn(one) {
      case read(ctx, one.partition) {
        Ok(seen) -> Ok(#(one.partition, seen))
        Error(error) -> Error(Unseen(ctx.rules.name, one.partition, error))
      }
    })
  })
}

/// Two views read together, as one: for an invariant over two contexts,
/// or over the states and the timers of one.
pub fn both(first: View(a), second: View(b)) -> View(#(a, b)) {
  View(look: fn() {
    use a <- result.try(first.look())
    use b <- result.map(second.look())
    #(a, b)
  })
}

/// Read a view now.
pub fn look(view: View(a)) -> Result(a, Unseen) {
  view.look()
}

/// One of a context's own invariants: a name, and a check of what a view
/// reads that says each thing that is wrong, naming where.
pub opaque type Invariant {
  Invariant(name: String, check: fn() -> Result(List(String), Unseen))
}

/// An invariant named `name`: `check` is given what `over` reads and
/// answers what is wrong, one text per thing, naming where (as `"order
/// o1: paid, its hold not used"`); nothing when it holds.
pub fn invariant(
  named name: String,
  over view: View(a),
  check check: fn(a) -> List(String),
) -> Invariant {
  Invariant(name:, check: fn() { view.look() |> result.map(check) })
}

/// Check one invariant now: what it finds wrong, or that a state it reads
/// cannot be read. A store that does not answer is the error.
pub fn check(invariant: Invariant) -> Result(List(Violation), StoreError) {
  case invariant.check() {
    Ok(wrong) -> Ok(list.map(wrong, Broken(invariant.name, _)))
    Error(Unseen(context:, partition:, error: storage.Unreadable(reason))) ->
      Ok([StateUnreadable(context:, partition:, reason:)])
    Error(Unseen(error: storage.LoadFailed(reason), ..)) ->
      Error(StoreError(reason))
  }
}

/// Something that fell through: each names exactly what, and where.
pub type Violation {
  /// `reader` is past `line`, which it reads, and no turn of it recorded
  /// the line's delivery, and no person skipped it: the line is lost.
  LineLost(reader: Name, line: LineId)
  /// The calling context is past its call `call`, and its result's turn is
  /// not recorded, and no person skipped it.
  ResultLost(call: LineId)
  /// The ask `ask` was delivered (its receiver's turn recorded, or a
  /// person passed it over) and no answer line answers it.
  Unanswered(ask: LineId)
  /// More than one answer line, `answers`, answers the ask `ask`.
  AnsweredTwice(ask: LineId, answers: List(LineId))
  /// The answer line `answer` answers no ask its writer took: the line it
  /// names is not an ask of the writer's partition, or the ask was neither
  /// decided nor passed over, or something else than its delivery wrote
  /// it; and no person skipped it where it was parked at its reader.
  AnswerWithoutAsk(answer: LineId)
  /// The timer instance `timer`, due at `due`, is armed past its due time
  /// by more than the grace, and nobody set it aside.
  TimerOverdue(timer: TimerId, due: Timestamp)
  /// The timer instance `timer` is spent, and its firing is not recorded,
  /// and no person skipped it.
  TimerSpent(timer: TimerId)
  /// `work` is recorded as skipped by a person, and it was not passed
  /// over: its line is still its reader's next, or its timer still armed.
  SkipNotPassed(work: Work)
  /// A line nobody can read.
  NobodyReads(line: Unrouted)
  /// A state an invariant reads does not decode.
  StateUnreadable(context: Name, partition: Partition, reason: String)
  /// The invariant `invariant` does not hold: `detail` is what its check
  /// said is wrong.
  Broken(invariant: String, detail: String)
}

/// A piece of work that did not settle and is tried again once the clock
/// reaches `again_at`: after `tries` tries, the last for `why`.
pub type TryingWork {
  TryingWork(
    work: Work,
    why: Option(Why(String)),
    tries: Int,
    again_at: Option(Timestamp),
  )
}

/// What the reconciliation found: what fell through, and apart from it
/// the work with a person (parked or skipped) and the work being tried
/// again, none of which is a violation.
pub type Report {
  Report(
    violations: List(Violation),
    parked: List(ParkedWork(String)),
    skipped: List(SkippedWork),
    trying: List(TryingWork),
  )
}

/// Check, reading only, that nothing fell through: every line a context
/// reads and has passed has its turn recorded or was skipped by a person;
/// every ask delivered has one answer, and every answer an ask; no timer
/// is armed past its due time by more than `grace` unless set aside, and
/// none was spent without its firing; nobody's skip left its work in
/// place; every line has a reader; and every one of `invariants` holds.
/// Work parked, skipped or being tried again is listed apart. A store that
/// does not answer is the error.
pub fn reconcile(
  system: System(origin),
  grace: Duration,
  invariants: List(Invariant),
) -> Result(Report, StoreError) {
  let now = system.backend.now()
  use contents <- result.try(
    list.try_map(system.members, fn(member) {
      system.backend.contents(member.name, None)
      |> result.map(fn(contents) { #(member, contents) })
    })
    |> result.map_error(store_error),
  )
  use lines <- result.try(
    list.try_map(system.members, fn(reader) {
      list.try_map(contents, fn(source) {
        reader_checks(system, reader, source.0, source.1)
      })
      |> result.map(list.flatten)
    })
    |> result.map(list.flatten),
  )
  let violations = list.flat_map(lines, fn(found) { found.0 })
  let trying = list.flat_map(lines, fn(found) { found.1 })
  use asks <- result.try(ask_checks(system, contents))
  use timers <- result.try(
    list.try_map(contents, fn(one) {
      timer_checks(system, one.0, one.1, now, grace)
    })
    |> result.map(list.flatten),
  )
  let timer_violations = list.flat_map(timers, fn(found) { found.0 })
  let timer_trying = list.flat_map(timers, fn(found) { found.1 })
  use unrouted <- result.try(unrouted(system))
  use broken <- result.try(
    list.try_map(invariants, check) |> result.map(list.flatten),
  )
  use parked <- result.try(parked(system))
  use skipped <- result.map(skipped(system))
  Report(
    violations: list.flatten([
      violations,
      asks,
      timer_violations,
      list.map(unrouted, NobodyReads),
      broken,
    ]),
    parked:,
    skipped:,
    trying: list.append(trying, timer_trying),
  )
}

/// What `reader` reads of `source`: each line it passed with no outcome,
/// each skip that left its line in place, and each head being tried again.
fn reader_checks(
  system: System(origin),
  reader: Member,
  source: Member,
  contents: List(backend.Contents),
) -> Result(List(#(List(Violation), List(TryingWork))), StoreError) {
  let reading = reading(reader, source.name)
  use heads <- result.try(
    system.backend.heads(reading, None) |> result.map_error(store_error),
  )
  let at =
    list.map(heads, fn(head: Head) {
      #(head.line.id.partition, head.line.id.seq)
    })
    |> dict.from_list
  let of_heads =
    list.map(heads, fn(head: Head) {
      let work = backend.work_of(reader.name, head.line)
      case head.track {
        Some(Track(status: work.Skipped(..), ..)) -> #(
          [SkipNotPassed(work)],
          [],
        )
        Some(Track(status: work.Open, tries:, last:, retry_at:, ..))
          if tries > 0
        -> #([], [TryingWork(work, last, tries, retry_at)])
        _ -> #([], [])
      }
    })
  use passed <- result.map(
    list.flat_map(contents, fn(one) {
      list.filter(one.lines, fn(line) {
        backend.reads(reading, line.message)
        && case dict.get(at, one.partition) {
          Ok(next) -> line.id.seq < next
          Error(Nil) -> True
        }
      })
    })
    |> list.try_map(fn(line) { outcome(system, reader, line) }),
  )
  [#(list.filter_map(passed, option.to_result(_, Nil)), []), ..of_heads]
}

/// The violation, if any, of a line `reader` passed: none when its
/// delivery's turn is recorded, or a person skipped it.
fn outcome(
  system: System(origin),
  reader: Member,
  line: backend.Stored,
) -> Result(Option(Violation), StoreError) {
  let work = backend.work_of(reader.name, line)
  use track <- result.try(
    system.backend.track(work) |> result.map_error(store_error),
  )
  let lost = case line.message {
    backend.Call(..) -> ResultLost(line.id)
    _ -> LineLost(reader.name, line.id)
  }
  case track {
    Some(Track(status: work.Skipped(..), ..)) -> Ok(None)
    _ -> {
      let partition = case line.message {
        backend.Fact(of:, kind:, version:, body:, ..) ->
          reader.heard_in(Fact(of, kind, version), body)
        backend.Tell(partition:, ..) | backend.Ask(partition:, ..) ->
          Ok(Some(partition))
        backend.Answer(ask:, ..) -> Ok(Some(ask.partition))
        backend.Call(..) -> Ok(Some(line.id.partition))
      }
      case partition {
        Error(Nil) -> Ok(Some(lost))
        // A fact the reader ignores: settled with nothing recorded.
        Ok(None) -> Ok(None)
        Ok(Some(partition)) ->
          case system.backend.recorded(reader.name, partition, id_of(work)) {
            Error(failure) -> Error(store_error(failure))
            Ok(Some(_)) -> Ok(None)
            Ok(None) -> Ok(Some(lost))
          }
      }
    }
  }
}

/// Each ask delivered with no answer or with more than one, and each
/// answer that answers no ask its writer took.
fn ask_checks(
  system: System(origin),
  contents: List(#(Member, List(backend.Contents))),
) -> Result(List(Violation), StoreError) {
  let lines =
    list.flat_map(contents, fn(one) {
      list.flat_map(one.1, fn(partition) { partition.lines })
    })
  let by_id = list.map(lines, fn(line) { #(line.id, line) }) |> dict.from_list
  let answers =
    list.fold(list.reverse(lines), dict.new(), fn(answers, line) {
      case line.message {
        backend.Answer(ask:, ..) ->
          dict.upsert(answers, ask, fn(found) {
            [line.id, ..option.unwrap(found, [])]
          })
        _ -> answers
      }
    })
  let names = list.map(system.members, fn(member) { member.name })
  // Whether a person skipped the work.
  let skipped = fn(work) {
    case system.backend.track(work) {
      Ok(Some(Track(status: work.Skipped(..), ..))) -> Ok(True)
      Ok(_) -> Ok(False)
      Error(failure) -> Error(store_error(failure))
    }
  }
  // An ask is delivered once its receiver decided it, or a person passed
  // it over, which answers it as well.
  let delivered = fn(to: Name, partition: Partition, ask: LineId) {
    case system.backend.recorded(to, partition, id_of(Deliver(to, ask))) {
      Error(failure) -> Error(store_error(failure))
      Ok(Some(_)) -> Ok(True)
      Ok(None) -> skipped(Deliver(to, ask))
    }
  }
  // An answer without its ask that a person skipped where it was parked
  // is settled: nobody will read it again.
  let unless_skipped = fn(answer: LineId, ask: LineId) {
    use was <- result.map(skipped(Deliver(ask.of, answer)))
    case was {
      True -> []
      False -> [AnswerWithoutAsk(answer)]
    }
  }
  list.try_map(lines, fn(line) {
    case line.message {
      backend.Ask(to:, partition:, ..) ->
        case list.contains(names, to) {
          False -> Ok([])
          True -> {
            use was <- result.map(delivered(to, partition, line.id))
            case was, dict.get(answers, line.id) {
              False, _ | True, Ok([_]) -> []
              True, Ok([_, _, ..] as twice) -> [AnsweredTwice(line.id, twice)]
              True, _ -> [Unanswered(line.id)]
            }
          }
        }
      backend.Answer(ask:, ..) -> {
        let writer = line.id.of
        let here = line.id.partition
        case dict.get(by_id, ask) {
          Ok(backend.Stored(message: backend.Ask(to:, partition:, ..), ..))
            if to == writer && partition == here
          -> {
            use was <- result.try(delivered(writer, here, ask))
            case was && line.cause == id_of(Deliver(writer, ask)) {
              True -> Ok([])
              False -> unless_skipped(line.id, ask)
            }
          }
          _ -> unless_skipped(line.id, ask)
        }
      }
      _ -> Ok([])
    }
  })
  |> result.map(list.flatten)
}

/// Each timer of a context's partitions armed past its due time by more
/// than `grace` and not set aside, each spent without its firing, and
/// each due one being tried again.
fn timer_checks(
  system: System(origin),
  member: Member,
  contents: List(backend.Contents),
  now: Timestamp,
  grace: Duration,
) -> Result(List(#(List(Violation), List(TryingWork))), StoreError) {
  list.flat_map(contents, fn(one) {
    list.map(one.timers, fn(timer) {
      #(
        TimerId(member.name, one.partition, timer.command, timer.generation),
        timer,
      )
    })
  })
  |> list.try_map(fn(one) {
    let #(id, timer) = one
    let work = Fire(id)
    let due = timestamp.compare(timer.due, now) != order.Gt
    let late =
      timestamp.compare(timestamp.add(timer.due, grace), now) == order.Lt
    case timer.status {
      backend.Disarmed -> Ok(#([], []))
      backend.Armed if !due -> Ok(#([], []))
      backend.Armed -> {
        use track <- result.map(
          system.backend.track(work) |> result.map_error(store_error),
        )
        let trying = case track {
          Some(Track(status: work.Open, tries:, last:, retry_at:, ..))
            if tries > 0
          -> [TryingWork(work, last, tries, retry_at)]
          _ -> []
        }
        case track {
          Some(Track(status: work.Parked(..), ..)) -> #([], [])
          Some(Track(status: work.Skipped(..), ..)) -> #(
            [SkipNotPassed(work)],
            [],
          )
          _ if late -> #([TimerOverdue(id, timer.due)], trying)
          _ -> #([], trying)
        }
      }
      backend.Fired -> {
        use track <- result.try(
          system.backend.track(work) |> result.map_error(store_error),
        )
        case track {
          Some(Track(status: work.Skipped(..), ..)) -> Ok(#([], []))
          _ ->
            case
              system.backend.recorded(member.name, one.0.partition, id_of(work))
            {
              Error(failure) -> Error(store_error(failure))
              Ok(Some(_)) -> Ok(#([], []))
              Ok(None) -> Ok(#([TimerSpent(id)], []))
            }
        }
      }
    }
  })
}

@external(erlang, "canton_ffi", "unique")
fn unique() -> Int

@external(erlang, "canton_ffi", "rescue")
fn rescue(work: fn() -> a) -> Result(a, String)
