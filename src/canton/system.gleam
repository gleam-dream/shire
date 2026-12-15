//// Running contexts: a plan of definitions, checked and started on a
//// backend, whose contexts are sent commands and read.
////
//// A plan's fact edges are derived, never declared: a context that hears a
//// topic (`canton.on_fact`) listens to the topic's owner. `edges` shows
//// them all in one place.

import canton.{type Answer, type Definition}
import canton/backend.{type Backend}
import canton/contract.{type Id, type Name, type Partition}
import canton/internal/rules.{type Rules, OnFact}
import canton/internal/turn
import canton/storage.{type LoadError}
import gleam/bool
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option}
import gleam/set.{type Set}
import gleam/time/duration.{type Duration}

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
    /// The context the definition's inbox belongs to.
    inbox_of: Name,
    /// The facts it hears, in the order its definition lists them.
    heard: List(Heard),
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
  /// `context` accepts commands through an inbox of the context `inbox_of`.
  ForeignInbox(context: Name, inbox_of: Name)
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
  let member =
    Member(
      slot:,
      name:,
      inbox_of: contract.inbox_name(canton.definition_accepts(definition)),
      heard:,
    )
  #(
    Plan(members: [member, ..plan.members]),
    Handle(slot:, name:, rules: canton.definition_rules(definition)),
  )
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
  let foreign =
    list.filter_map(members, fn(member) {
      case member.inbox_of == member.name {
        True -> Error(Nil)
        False -> Ok(ForeignInbox(member.name, member.inbox_of))
      }
    })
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
  list.flatten([duplicates, foreign, twice, unknown, cycles(members)])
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

@external(erlang, "canton_ffi", "unique")
fn unique() -> Int
