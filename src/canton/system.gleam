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
  type Backend, type Due, type Failure, type Reading, Reading,
}
import canton/contract.{
  type Codec, type Envelope, type Id, type Name, type NotDone, type Outside,
  type Partition, type Position, type Reply, type Topic, Envelope,
}
import canton/internal/rules.{type Rules, OnAnswer, OnFact, OnResult}
import canton/internal/turn
import canton/storage.{type LoadError}
import canton/work.{
  type LineId, type Root, type TimerId, type Track, type Why, type Work, Deliver,
  Fire, TimerId, Track,
}
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/set.{type Set}
import gleam/string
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
    /// Whether it has an inbox: a listener has none.
    addressable: Bool,
    /// The kind of backend its storage runs on.
    runs_on: String,
    /// The facts it hears, each with where its edge starts, in the order
    /// its definition lists them.
    heard: List(#(Fact, canton.Start)),
    /// The signals a fact it hears makes, of the line given: each with the
    /// partition it runs in and its turn there, under the id given, as
    /// having come of the root given. `Error`: the fact makes none it can
    /// run, and this is why.
    hear: fn(Fact, backend.Stored) ->
      Result(
        List(#(Partition, fn(On, Id, Root) -> turn.Run(Nil, String))),
        Answer(Nil, String),
      ),
    /// Run a command told or asked of it, of the body given, under the id
    /// given, as it arrived.
    take: fn(On, Id, String, turn.Arrival) -> turn.Run(Nil, String),
    /// Run the answer to an ask, or the result of a call, as the signal
    /// its hearing makes of it, under the id given, in the partition that
    /// asked: of the message asked (the ask or the call), that partition,
    /// and what came back, as written; as having come of the root given.
    answered: fn(
      On,
      Id,
      backend.Message,
      Partition,
      Reply(String, String),
      Root,
    ) -> turn.Run(Nil, String),
    /// The inboxes whose answers it hears, in the order its definition
    /// lists them.
    answers: List(Name),
    /// The outside systems whose results it hears, in the order its
    /// definition lists them.
    results: List(String),
    /// Fire one of its timers under the id given.
    fire: fn(On, TimerId, Id, Int) -> turn.Run(Nil, String),
  )
}

/// Where a member's turns run: the system's backend, the inboxes of its
/// contexts, which a turn may tell or ask, and what must hold for the turn
/// to run.
type On {
  On(
    backend: Backend,
    directory: turn.Directory,
    guard: backend.Guard,
    depth: Int,
  )
}

/// Where the system's turns run, under `guard`, for an input at `depth`.
fn on(system: System(origin), guard: backend.Guard, depth: Int) -> On {
  On(
    backend: system.backend,
    directory: directory(system.members),
    guard:,
    depth:,
  )
}

/// The inbox of each member that has one: a listener has none.
fn directory(members: List(Member)) -> turn.Directory {
  list.filter_map(members, fn(member) {
    case member.addressable {
      True -> Ok(member.name)
      False -> Error(Nil)
    }
  })
}

/// A topic a member hears: `owner`'s facts of `kind`.
type Fact {
  Fact(owner: Name, kind: String)
}

/// A handle on a context added to a plan, to get it once the system starts.
pub opaque type Handle(state, command, signal, answer, refusal) {
  Handle(
    slot: Int,
    name: Name,
    rules: Rules(state, command, signal, answer, refusal),
  )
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
    /// Who this copy is, in the claims it takes: unique to this start.
    holder: String,
    /// The kinds each reader hears of each source, by reader and source,
    /// each with where its edge starts.
    kinds: Dict(#(Name, Name), List(#(String, backend.Mark))),
  )
}

/// What a performer did with a call it was given.
pub type Performed(output, failure) {
  /// Finished it now: its output, or why it did not come to one.
  Finished(Result(output, NotDone(failure)))
  /// Taken, not finished: the outside has it and gives its result later,
  /// through `complete`, within the outside's patience; past it, the
  /// call's result is uncertain.
  Taken
}

/// One performance of an outside call, with the outside's types erased to
/// the text its codecs write.
type Performance =
  Performed(String, String)

/// What an outside call is performed through.
type Around =
  fn(String, LineId, fn() -> Performance) -> Performance

/// Who performs the calls of one outside system, with the outside's types
/// erased to the text its codecs write.
type Performer {
  Performer(
    outside: String,
    /// How long one call may take.
    patience: Duration,
    /// Read a call's input as written: its performance with the call's id,
    /// or why this copy cannot read it. A performance never crashes: a
    /// crash of what performs it, or of the output's codec, is the call's
    /// uncertainty.
    read: fn(String) -> Result(fn(Id) -> Performance, NotWritten),
  )
}

/// Say who performs the calls of `outside`: `with` is given the call's own
/// id, the same for every copy, and the call's input. It runs outside any
/// turn, at most once per call: before it is given a call, the call is
/// begun, a mark written in the store under the call's id, and a call
/// begun is never given to it again. Its result is stored in a commit of
/// its own, as the call's answer, and then delivered to the partition that
/// called, as the command its context's `on_result` makes of it, the way
/// an ask's answer is: a refusal of it parks, and a retry delivers the
/// stored result again. A crash of `with` is the call's result, uncertain,
/// with the reason. A call with no result stored when the outside's
/// patience lapses has an uncertain result, stored by whichever copy takes
/// it then; an answer `with` gives after that is dropped (`Dropped`): the
/// first result stored stands. The library never performs a call again: a
/// context whose call is safe to repeat makes a new call.
pub fn performs(
  plan: Plan(origin),
  outside: Outside(input, output, failure),
  with perform: fn(Id, input) -> Performed(output, failure),
) -> Plan(origin) {
  let inputs = contract.outside_input(outside)
  let outputs = contract.outside_output(outside)
  let failures = contract.outside_failures(outside)
  let crashed = fn(reason) {
    Finished(
      Error(contract.Uncertain("what performs the call crashed: " <> reason)),
    )
  }
  let performer =
    Performer(
      outside: contract.outside_called(outside),
      patience: contract.outside_patience(outside),
      read: fn(body) {
        case rescue(fn() { inputs.decode(body) }) {
          Error(reason) -> Error(Crashed(reason))
          Ok(Error(error)) -> Error(Undecodable(error.reason))
          Ok(Ok(input)) ->
            Ok(fn(id) {
              case rescue(fn() { perform(id, input) }) {
                Error(reason) -> crashed(reason)
                Ok(Finished(Error(contract.Uncertain(reason)))) ->
                  Finished(Error(contract.Uncertain(reason)))
                Ok(Finished(Error(contract.Failed(failure)))) ->
                  case rescue(fn() { failures.encode(failure) }) {
                    Error(reason) -> crashed(reason)
                    Ok(written) -> Finished(Error(contract.Failed(written)))
                  }
                Ok(Finished(Ok(output))) ->
                  case rescue(fn() { outputs.encode(output) }) {
                    Error(reason) -> crashed(reason)
                    Ok(written) -> Finished(Ok(written))
                  }
                Ok(Taken) -> Taken
              }
            })
        }
      },
    )
  Plan(..plan, performers: [performer, ..plan.performers])
}

/// A started context, sent commands with origins of the system's type.
pub opaque type Context(state, command, signal, answer, refusal, origin) {
  Context(
    rules: Rules(state, command, signal, answer, refusal),
    backend: Backend,
    directory: turn.Directory,
    origins: Codec(origin),
    observe: fn(Event) -> Nil,
  )
}

/// How a started system treats work that did not settle.
pub type Options {
  Options(
    /// How many times work that fails the same way on every try (crashed,
    /// or undecodable) is tried before it is parked. At least 1.
    max_attempts: Int,
    /// How long work waits, by the backend's clock, before it is tried
    /// again the first time. The pause doubles on each try after that.
    pause: Duration,
    /// The longest a pause grows to. At least `pause`.
    longest_pause: Duration,
    /// How long work `pending` gives this copy is held for it, by the
    /// backend's clock: no other copy is given it until then. A copy that
    /// stops holds its work this long; one that is slower than this to
    /// perform what it took may see another copy perform it too, which
    /// costs work done twice, never a wrong result. An outside call is
    /// held for its outside's patience instead, once begun, and is never
    /// performed twice. Longer than zero.
    claim: Duration,
    /// The greatest depth of a message: how many turns down from what began
    /// its chain (a direct command, a person's action, or a timer that
    /// waited for the clock) it may be made and still run. A message past
    /// it parks for a person at once, its reason `TooDeep`. At least 1.
    deepest: Int,
    /// Given each `Event` as it happens: for telemetry only. It is given
    /// values, never a handle on the store, after what it reports is over;
    /// a crash in it is dropped, so it cannot change a turn. It runs in the
    /// process that sent the command or performed the work, and must
    /// return at once.
    observe: fn(Event) -> Nil,
  )
}

/// Something that happened in a system, for telemetry. Durations are read
/// on the backend's clock.
pub type Event {
  /// A direct command's turn: where it ran, how long it took, and what it
  /// answered, its refusal as the context's codec writes it.
  Sent(
    context: Name,
    partition: Partition,
    took: Duration,
    answer: Answer(Nil, String),
  )
  /// A piece of work performed: how long it took, and what became of it,
  /// its parking included.
  Performed(work: Work, took: Duration, done: Done)
}

/// The options `start` uses: 5 attempts, pauses from 1 second up to 5
/// minutes, claims of 30 seconds, and nothing observed.
pub fn defaults() -> Options {
  Options(
    max_attempts: 5,
    pause: duration.seconds(1),
    longest_pause: duration.minutes(5),
    claim: duration.seconds(30),
    deepest: 32,
    observe: fn(_) { Nil },
  )
}

/// Why a system did not start. A start reports every problem it finds.
pub type Problem {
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
  /// The option `claim` is not longer than zero.
  ClaimNotPositive(given: Duration)
  /// The option `deepest` is below 1.
  DeepestBelowOne(given: Int)
  /// `context` hears the results of the outside `outside`, which nobody
  /// performs (`performs`).
  NoPerformer(context: Name, outside: String)
  /// More than one performer was given for the outside `outside`.
  PerformedTwice(outside: String)
  /// The outside `outside` has a patience that is not longer than zero.
  PatienceNotPositive(outside: String, given: Duration)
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
  /// The facts of `owner`'s topic `kind` (`canton.on_fact`).
  Facts(owner: Name, kind: String)
  /// The answers to its asks of `to`'s inbox (`canton.on_answer`).
  Answers(to: Name)
  /// The results of its calls of the outside `outside`
  /// (`canton.on_result`).
  Results(outside: String)
}

/// An edge of a plan's graph: `listener` hears `owner`'s facts of the topic
/// `kind`, from where `from` says.
pub type Edge {
  Edge(owner: Name, kind: String, listener: Name, from: canton.Start)
}

/// Why `get` gave no context.
pub type GetError {
  /// The handle came from a plan this system was not started from: the
  /// context it names is not one of this system's.
  NotOfThisSystem(context: Name)
}

/// A plan with no context yet, whose direct commands are sent with
/// origins written with `origins`.
pub fn plan(origins origins: Codec(origin)) -> Plan(origin) {
  Plan(members: [], performers: [], origins:)
}

/// Add a context to a plan. The handle gets the context from any system
/// started from this plan or from a plan grown from it.
pub fn add(
  plan: Plan(origin),
  definition: Definition(state, command, signal, answer, refusal),
) -> #(Plan(origin), Handle(state, command, signal, answer, refusal)) {
  let slot = unique()
  let name = canton.definition_name(definition)
  let heard =
    list.filter_map(canton.definition_hears(definition), fn(hearing) {
      case hearing {
        OnFact(of:, kind:, from_now: True, ..) ->
          Ok(#(Fact(of, kind), canton.FromNow))
        OnFact(of:, kind:, from_now: False, ..) ->
          Ok(#(Fact(of, kind), canton.FromBeginning))
        _ -> Error(Nil)
      }
    })
  let rules = canton.definition_rules(definition)
  let hearings = canton.definition_hears(definition)
  let fact_hearing = fn(heard) {
    list.find_map(hearings, fn(hearing) {
      case hearing {
        OnFact(of:, kind:, as_signals:, ..) if Fact(of, kind) == heard ->
          Ok(as_signals)
        _ -> Error(Nil)
      }
    })
  }
  let member =
    Member(
      slot:,
      name:,
      addressable: rules.addressable,
      runs_on: rules.runs_on,
      heard:,
      hear: fn(heard, line: backend.Stored) {
        use as_signals <- result.try(
          fact_hearing(heard)
          |> result.replace_error(NotWritten(Crashed(no_hearing))),
        )
        let envelope =
          Envelope(
            fact: fact_body(line.message),
            from: line.id.partition,
            at: line.at,
            position: position_of(line),
          )
        case rescue(fn() { as_signals(envelope) }) {
          Error(reason) -> Error(NotWritten(Crashed(reason)))
          Ok(Error(error)) -> Error(NotWritten(Undecodable(error.reason)))
          Ok(Ok(signals)) -> {
            let partitions = list.map(signals, fn(one) { one.0 })
            case repeated(partitions) {
              [twice, ..] ->
                Error(
                  NotWritten(Crashed(
                    "the hearing made two signals for the partition "
                    <> contract.partition_text(twice),
                  )),
                )
              [] ->
                Ok(
                  list.map(signals, fn(one) {
                    let #(partition, signal) = one
                    #(partition, fn(on: On, id, root) {
                      turn.react(
                        on.backend,
                        rules,
                        on.directory,
                        id,
                        signal,
                        partition,
                        root,
                        on.depth,
                        on.guard,
                      )
                    })
                  }),
                )
            }
          }
        }
      },
      take: fn(on, id, body, arrival) {
        case rescue(fn() { rules.commands.decode(body) }) {
          Error(reason) -> unturned(NotWritten(Crashed(reason)))
          Ok(Error(error)) -> unturned(NotWritten(Undecodable(error.reason)))
          Ok(Ok(command)) ->
            case
              turn.run(
                on.backend,
                rules,
                on.directory,
                id,
                command,
                arrival,
                on.guard,
              )
            {
              turn.Moot -> turn.Moot
              turn.TooDeep(depth) -> turn.TooDeep(depth)
              turn.Ran(answer, passed) ->
                turn.Ran(written_with(answer, rules.refusals), passed:)
              turn.Unturned(answer) ->
                turn.Unturned(written_with(answer, rules.refusals))
            }
        }
      },
      answered: fn(on: On, id, asked, partition, came, root) {
        let found =
          list.find_map(hearings, fn(hearing) {
            case hearing, asked {
              OnAnswer(to:, as_signal:), backend.Ask(to: inbox, body:, ..)
                if to == inbox
              -> Ok(fn() { as_signal(partition, body, came) })
              OnResult(outside:, as_signal:),
                backend.Call(outside: called, body:)
                if outside == called
              -> Ok(fn() { as_signal(partition, body, came) })
              _, _ -> Error(Nil)
            }
          })
        case found {
          Error(Nil) -> unturned(NotWritten(Crashed(no_answer_hearing)))
          Ok(read) ->
            case rescue(read) {
              Error(reason) -> unturned(NotWritten(Crashed(reason)))
              Ok(Error(error)) ->
                unturned(NotWritten(Undecodable(error.reason)))
              Ok(Ok(signal)) ->
                turn.react(
                  on.backend,
                  rules,
                  on.directory,
                  id,
                  signal,
                  partition,
                  root,
                  on.depth,
                  on.guard,
                )
            }
        }
      },
      answers: rules.asks,
      results: rules.calls,
      fire: fn(on, timer, id, deepest) {
        turn.fire(on.backend, rules, on.directory, timer, id, deepest)
      },
    )
  #(
    Plan(..plan, members: [member, ..plan.members]),
    Handle(slot:, name:, rules:),
  )
}

/// The body of a fact's line, as its topic's codec wrote it.
fn fact_body(message: backend.Message) -> String {
  case message {
    backend.Fact(body:, ..) -> body
    _ -> ""
  }
}

/// Where a line stands in its context's lines.
fn position_of(line: backend.Stored) -> Position {
  position_at(backend.mark_of(line))
}

/// An answer reached with no turn.
fn unturned(answer: Answer(Nil, String)) -> turn.Run(Nil, String) {
  turn.Unturned(answer)
}

const no_answer_hearing = "the context has no hearing for this answer"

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
    canton.Owed -> canton.Owed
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
      let #(fact, from) = heard
      Edge(owner: fact.owner, kind: fact.kind, listener: member.name, from:)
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
  // A store client that crashes (pog on an error it has no clause for)
  // is a store that does not answer, never a crash of the caller.
  let backend = rescued(backend)
  let found =
    list.flatten([
      problems(members),
      performer_problems(members, performers),
      option_problems(options),
      backend_problems(backend, members),
    ])
  case found {
    [] -> {
      use kinds <- result.map(edge_starts(backend, members))
      System(
        backend:,
        members:,
        performers:,
        origins: plan.origins,
        options:,
        around: fn(_, _, perform) { perform() },
        holder: holder(),
        kinds:,
      )
    }
    problems -> Error(problems)
  }
}

/// Where each edge starts: an edge from the beginning, before every line;
/// an edge from now, where its listener's store keeps its start, kept
/// there by the first start that met the edge, at its source's frontier.
fn edge_starts(
  backend: Backend,
  members: List(Member),
) -> Result(Dict(#(Name, Name), List(#(String, backend.Mark))), List(Problem)) {
  list.try_map(members, fn(reader) {
    let from_now =
      list.filter_map(reader.heard, fn(heard) {
        case heard {
          #(fact, canton.FromNow) -> Ok(fact)
          #(_, canton.FromBeginning) -> Error(Nil)
        }
      })
    use kept <- result.map(case from_now {
      [] -> Ok([])
      _ ->
        list.try_map(from_now, fn(fact) {
          backend.frontier(fact.owner)
          |> result.map(fn(frontier) { #(fact.owner, fact.kind, frontier) })
        })
        |> result.try(backend.starts(reader.name, _))
        |> result.map_error(fn(failure) {
          [StoreUnavailable(reader.name, describe(failure))]
        })
    })
    list.map(reader.heard, fn(heard) {
      let #(fact, from) = heard
      let start = case from {
        canton.FromBeginning -> backend.start
        canton.FromNow ->
          list.find_map(kept, fn(one) {
            case one.0 == fact.owner && one.1 == fact.kind {
              True -> Ok(one.2)
              False -> Error(Nil)
            }
          })
          |> result.unwrap(backend.start)
      }
      #(#(reader.name, fact.owner), #(fact.kind, start))
    })
  })
  |> result.map(fn(all) {
    list.flatten(all)
    |> list.group(fn(one) { one.0 })
    |> dict.map_values(fn(_, group) {
      list.reverse(list.map(group, fn(one) { one.1 }))
    })
  })
}

/// The backend with every call that crashes answering as a store that
/// does not answer; a turn that crashes outside its work, as one whose
/// commit may or may not have been written.
fn rescued(inner: Backend) -> Backend {
  backend.Backend(
    ..inner,
    installation: fn(a) { down(fn() { inner.installation(a) }) },
    turn: fn(name, partition, entry, work) {
      case rescue(fn() { inner.turn(name, partition, entry, work) }) {
        Ok(turned) -> turned
        Error(reason) ->
          Error(
            backend.OutcomeUnknown(canton.CommitUnanswered(
              "the store crashed: " <> reason,
            )),
          )
      }
    },
    query: fn(a, b, c) { down(fn() { inner.query(a, b, c) }) },
    recorded: fn(a, b, c) { down(fn() { inner.recorded(a, b, c) }) },
    survey: fn(a, b, c, d) { down(fn() { inner.survey(a, b, c, d) }) },
    walk: fn(a, b, c) { down(fn() { inner.walk(a, b, c) }) },
    frontier: fn(a) { down(fn() { inner.frontier(a) }) },
    starts: fn(a, b) { down(fn() { inner.starts(a, b) }) },
    note: fn(a, b, c) { down(fn() { inner.note(a, b, c) }) },
    heads: fn(a, b) { down(fn() { inner.heads(a, b) }) },
    claim: fn(a, b, c, d, e) { down(fn() { inner.claim(a, b, c, d, e) }) },
    advance: fn(a, b) { down(fn() { inner.advance(a, b) }) },
    offered: fn(a, b, c) { down(fn() { inner.offered(a, b, c) }) },
    begin_call: fn(a, b, c) { down(fn() { inner.begin_call(a, b, c) }) },
    release: fn(a, b) { down(fn() { inner.release(a, b) }) },
    places: fn(a, b) { down(fn() { inner.places(a, b) }) },
    line: fn(a) { down(fn() { inner.line(a) }) },
    next_wake: fn(a, b) { down(fn() { inner.next_wake(a, b) }) },
    watched: fn(a) { down(fn() { inner.watched(a) }) },
    first_after: fn(a, b) { down(fn() { inner.first_after(a, b) }) },
    track: fn(a) { down(fn() { inner.track(a) }) },
    keep_track: fn(a, b) { down(fn() { inner.keep_track(a, b) }) },
    pass_over: fn(a, b, c) { down(fn() { inner.pass_over(a, b, c) }) },
    set_aside: fn() { down(fn() { inner.set_aside() }) },
    unread: fn(a, b) { down(fn() { inner.unread(a, b) }) },
    contents: fn(a, b) { down(fn() { inner.contents(a, b) }) },
  )
}

/// A store call's answer, or, if it crashed, a store that does not answer.
fn down(
  call: fn() -> Result(a, backend.Failure),
) -> Result(a, backend.Failure) {
  case rescue(call) {
    Ok(answer) -> answer
    Error(reason) -> Error(backend.StoreDown("the store crashed: " <> reason))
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

/// Each outside a context hears results of and nobody performs, each
/// outside performed more than once, and each with no patience.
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
  let impatient =
    list.filter_map(performers, fn(performer) {
      case nanoseconds(performer.patience) > 0 {
        True -> Error(Nil)
        False -> Ok(PatienceNotPositive(performer.outside, performer.patience))
      }
    })
  list.flatten([unperformed, twice, impatient])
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
        repeated(list.map(member.heard, fn(heard) { heard.0 }))
          |> list.map(fn(fact) { Facts(fact.owner, fact.kind) }),
        repeated(member.answers) |> list.map(Answers),
        repeated(member.results) |> list.map(Results),
      ])
      |> list.map(HeardTwice(member.name, _))
    })
  let unknown =
    list.flat_map(members, fn(member) {
      list.filter_map(member.heard, fn(heard) {
        let #(fact, _) = heard
        case set.contains(known, fact.owner) {
          True -> Error(Nil)
          False -> Ok(UnknownContext(fact.owner, member.name, fact.kind))
        }
      })
    })
  list.flatten([duplicates, twice, unknown])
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
    case nanoseconds(options.claim) > 0 {
      True -> Error(Nil)
      False -> Ok(ClaimNotPositive(options.claim))
    },
    case options.deepest < 1 {
      True -> Ok(DeepestBelowOne(options.deepest))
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
  handle: Handle(state, command, signal, answer, refusal),
) -> Result(Context(state, command, signal, answer, refusal, origin), GetError) {
  case list.any(system.members, fn(member) { member.slot == handle.slot }) {
    True ->
      Ok(Context(
        rules: handle.rules,
        backend: system.backend,
        directory: directory(system.members),
        origins: system.origins,
        observe: system.options.observe,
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
  ctx: Context(state, command, signal, answer, refusal, origin),
  id: Id,
  origin: origin,
  command: command,
) -> Answer(answer, refusal) {
  let began = ctx.backend.now()
  let answer = case rescue(fn() { ctx.origins.encode(origin) }) {
    Error(reason) -> NotWritten(Crashed(reason))
    Ok(origin) ->
      case
        turn.run(
          ctx.backend,
          ctx.rules,
          ctx.directory,
          id,
          command,
          turn.Direct(origin),
          backend.Unguarded,
        )
      {
        turn.Ran(answer, ..) | turn.Unturned(answer) -> answer
        // An unguarded turn is always offered, and a direct command is at
        // depth zero.
        turn.Moot | turn.TooDeep(_) -> NotWritten(Busy)
      }
  }
  observed(ctx.observe, fn() {
    Sent(
      context: ctx.rules.name,
      partition: ctx.rules.key(command),
      took: timestamp.difference(began, ctx.backend.now()),
      answer: written_with(answer, ctx.rules.refusals),
    )
  })
  answer
}

/// Tell `observe` of the event `event` makes, if it is made: whatever
/// crashes in either is dropped.
fn observed(observe: fn(Event) -> Nil, event: fn() -> Event) -> Nil {
  let _ = rescue(fn() { observe(event()) })
  Nil
}

/// A partition as committed, read in one moment: its state, the timers
/// that will fire in it, and how many turns committed in it, so that of
/// two reads the one with more turns is the newer, and its state and its
/// timers never disagree. A partition no turn wrote reads as its storage's
/// initial state, with nothing armed and no turns.
pub fn read(
  ctx: Context(state, command, signal, answer, refusal, origin),
  partition: Partition,
) -> Result(Snapshot(state, signal), LoadError) {
  use #(state, standing) <- result.try(turn.read(
    ctx.backend,
    ctx.rules,
    partition,
  ))
  use armed <- result.map(
    list.try_map(standing.armed, fn(timer) {
      case rescue(fn() { ctx.rules.signals.decode(timer.signal) }) {
        Ok(Ok(signal)) -> Ok(Armed(signal:, due: timer.due))
        Ok(Error(error)) -> Error(storage.Unreadable(error.reason))
        Error(reason) -> Error(storage.Unreadable(reason))
      }
    }),
  )
  let now = ctx.backend.now()
  Snapshot(
    state:,
    armed:,
    turns: standing.turns,
    owed: list.map(standing.owed, owed_answer(ctx.rules.name, partition, _, now)),
  )
}

/// A partition as one read found it (`read`).
pub type Snapshot(state, signal) {
  Snapshot(
    state: state,
    /// The timers that will fire, in the order of their signals as written:
    /// what a workflow run waits on, and until when. A timer disarmed,
    /// fired or skipped is not armed.
    armed: List(Armed(signal)),
    /// How many turns committed in the partition.
    turns: Int,
    /// The answers the partition owes, in the order owed, each with its
    /// age at the time of the read.
    owed: List(OwedAnswer),
  )
}

/// An answer a partition owes: to the direct caller of `id` (`asked` is
/// `None`), or to the ask `asked`, whose delivery `id` is; owed since
/// `since`, for `age`.
pub type OwedAnswer {
  OwedAnswer(
    context: Name,
    partition: Partition,
    id: Id,
    asked: Option(LineId),
    since: Timestamp,
    age: Duration,
  )
}

fn owed_answer(
  context: Name,
  partition: Partition,
  owing: backend.Owing,
  now: Timestamp,
) -> OwedAnswer {
  OwedAnswer(
    context:,
    partition:,
    id: owing.id,
    asked: option.map(owing.asked, fn(asked) { asked.ask }),
    since: owing.since,
    age: timestamp.difference(owing.since, now),
  )
}

/// Every answer the system's contexts owe, with its age by the backend's
/// clock: in the order the contexts were added, then of the partitions'
/// keys, then as owed. Read from the rows still owed, never a scan of what
/// was settled. An answer owed is not work: the owing context settles it;
/// one owed past every deadline and patience its context declares is one
/// it will not settle by itself.
pub fn owed(system: System(origin)) -> Result(List(OwedAnswer), StoreError) {
  let now = system.backend.now()
  list.reverse(system.members)
  |> list.try_map(fn(member) {
    system.backend.owed(member.name)
    |> result.map(
      list.map(_, fn(one) { owed_answer(member.name, one.0, one.1, now) }),
    )
  })
  |> result.map(list.flatten)
  |> result.map_error(store_error)
}

/// A timer a partition has armed: the signal it will fire, and when it is
/// due by the backend's clock.
pub type Armed(signal) {
  Armed(signal: signal, due: Timestamp)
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

/// The facts of a topic past a position, each in its envelope, in the
/// order its owner's lines were committed: at most `at_most` of them, and
/// the position the next read resumes from. This is the read the system's
/// own delivery makes of the owner's lines, so it reads a line only once
/// no line can be committed before it; `next` is past every line this read
/// passed, of the topic or not, so a reader kept at `next` misses nothing
/// and reads nothing twice. A page with no fact is caught up: nothing past
/// `next` is yet to read.
pub fn facts(
  system: System(origin),
  topic: Topic(fact),
  after after: Position,
  at_most at_most: Int,
) -> Result(Page(fact), FactsError) {
  let owner = contract.topic_name(topic)
  let kind = contract.topic_kind(topic)
  use <- bool.guard(
    !list.any(system.members, fn(member) { member.name == owner }),
    Error(OwnerNotInSystem(owner)),
  )
  let #(tx, partition, seq) = contract.position_parts(after)
  let reading =
    Reading(reader: owner, source: owner, kinds: [#(kind, backend.start)])
  case at_most < 1 {
    True -> Ok(Page(facts: [], next: after))
    False ->
      facts_page(
        system,
        topic,
        reading,
        backend.Mark(tx:, partition:, seq:),
        at_most,
        [],
      )
  }
}

/// A page of a topic's facts, and the position the next read resumes
/// from.
pub type Page(fact) {
  Page(facts: List(Envelope(fact)), next: Position)
}

/// Why `facts` read no page.
pub type FactsError {
  /// The topic's owner is not a context of this system.
  OwnerNotInSystem(owner: Name)
  /// The store did not answer.
  FactsUnread(StoreError)
  /// The fact at `position` did not decode with the topic's codec.
  FactUndecodable(position: Position, reason: String)
}

fn facts_page(
  system: System(origin),
  topic: Topic(fact),
  reading: Reading,
  mark: backend.Mark,
  at_most: Int,
  found: List(Envelope(fact)),
) -> Result(Page(fact), FactsError) {
  use walked <- result.try(
    system.backend.walk(reading.source, [#(reading, mark)], at_most)
    |> result.map_error(fn(failure) { FactsUnread(store_error(failure)) }),
  )
  use walk <- result.try(case walked {
    [walk] -> Ok(walk)
    _ -> Error(FactsUnread(StoreError("the walk gave no lines")))
  })
  use read <- result.try(
    list.filter(walk.lines, fn(line) {
      case line.message {
        backend.Fact(..) -> True
        _ -> False
      }
    })
    |> list.try_map(fn(line) {
      let position = position_of(line)
      let body = fact_body(line.message)
      case rescue(fn() { contract.topic_codec(topic).decode(body) }) {
        Ok(Ok(fact)) ->
          Ok(Envelope(fact:, from: line.id.partition, at: line.at, position:))
        Ok(Error(error)) -> Error(FactUndecodable(position, error.reason))
        Error(reason) -> Error(FactUndecodable(position, reason))
      }
    }),
  )
  let found = list.append(found, read)
  case list.length(found) >= at_most, walk.more {
    True, _ -> {
      let page = list.take(found, at_most)
      let next =
        list.last(page)
        |> result.map(fn(last) { last.position })
        |> result.unwrap(position_at(walk.mark))
      Ok(Page(facts: page, next:))
    }
    False, True -> facts_page(system, topic, reading, walk.mark, at_most, found)
    False, False -> Ok(Page(facts: found, next: position_at(walk.mark)))
  }
}

/// A mark as a position.
fn position_at(mark: backend.Mark) -> Position {
  contract.position(tx: mark.tx, partition: mark.partition, seq: mark.seq)
}

/// The direct command at the root of a record, a line or a timer: every
/// record of a delivery or a firing, every line and every arming names the
/// direct command it came of, whose record holds the origin it was sent
/// with. A direct command is its own root.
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
            row.signal == timer.signal && row.generation == timer.generation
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
  /// work is as it was, and is offered again; of an outside call begun,
  /// once its patience lapsed, when its result is uncertain.
  StoreFailed(error: StoreError)
  /// An outside call was performed, and its answer (`came`, as its codec
  /// wrote it) was dropped: another result of the call was stored first,
  /// as uncertain once its patience lapsed, or by a person's skip. The
  /// context hears the result stored; what the outside did stands.
  Dropped(came: Result(String, NotDone(String)))
  /// An outside call was begun and its performer took it: its result comes
  /// later, through `complete`, or is uncertain once its patience lapses.
  CallTaken
}

/// What completing a taken call did (`complete`).
pub type Completion {
  /// This result is the call's: stored now, or before by the same.
  Completed
  /// Another result was stored first: this one is dropped.
  Superseded
  /// No call of the outside under this id was begun.
  NoSuchCall
  /// Certain: nothing was stored. Complete again later.
  NotStored(why: NotWritten)
  /// Not known whether it was stored. Complete again with the same.
  Unsure(why: canton.Unknown)
}

/// Complete, from outside any turn, a call its performer took: its result
/// stored as the call's answer, in a turn of the partition that called
/// guarded by the call's row, unless another result was stored first.
/// Safe to repeat: completing again with an equal result is `Completed`
/// again; with another, or after another was stored, `Superseded`. It never
/// invokes the performer.
pub fn complete(
  system: System(origin),
  outside: Outside(input, output, failure),
  call id: Id,
  came came: Result(output, NotDone(failure)),
) -> Completion {
  let written = case came {
    Ok(output) -> Ok(contract.outside_output(outside).encode(output))
    Error(contract.Failed(failure)) ->
      Error(contract.Failed(contract.outside_failures(outside).encode(failure)))
    Error(contract.Uncertain(reason)) -> Error(contract.Uncertain(reason))
  }
  complete_written(system, contract.outside_called(outside), id, written)
}

/// Internal: the names of a system's contexts, in the order added.
@internal
pub fn names(system: System(origin)) -> List(Name) {
  list.map(system.members, fn(member) { member.name })
}

/// Internal: `complete`, with the result as the outside's codecs wrote it.
@internal
pub fn complete_written(
  system: System(origin),
  outside: String,
  id: Id,
  written: Result(String, NotDone(String)),
) -> Completion {
  let unavailable = fn(_) { NotStored(Unavailable) }
  case contract.call_of(id) {
    Error(Nil) -> NoSuchCall
    Ok(#(of, partition, seq)) -> {
      let call = work.LineId(of:, partition:, seq:)
      let reply = reply_of(written)
      case
        system.backend.line(call),
        system.backend.contents(of, Some(partition))
      {
        Error(failure), _ | _, Error(failure) -> unavailable(failure)
        Ok(Some(stored)), Ok(contents) ->
          case stored.message {
            backend.Call(outside: called, body:) if called == outside -> {
              let row =
                list.flat_map(contents, fn(one) { one.calls })
                |> list.find(fn(row) { row.seq == seq })
              case row {
                Ok(backend.CallRow(begun: Some(_), done: False, ..)) ->
                  case
                    turn.store(
                      system.backend,
                      call,
                      id,
                      body,
                      stored.root,
                      stored.depth,
                      reply,
                    )
                  {
                    turn.Ran(Applied(_), _) -> Completed
                    turn.Moot -> stored_as(system, call, reply)
                    turn.Ran(NotWritten(why), _)
                    | turn.Unturned(NotWritten(why)) -> NotStored(why)
                    turn.Ran(Unknown(why), _) | turn.Unturned(Unknown(why)) ->
                      Unsure(why)
                    _ -> NotStored(Unavailable)
                  }
                Ok(backend.CallRow(done: True, ..)) ->
                  stored_as(system, call, reply)
                _ -> NoSuchCall
              }
            }
            _ -> NoSuchCall
          }
        Ok(None), _ -> NoSuchCall
      }
    }
  }
}

/// Whether the result stored for a call is `reply`: `Completed` if so,
/// `Dropped` if another was stored.
fn stored_as(
  system: System(origin),
  call: LineId,
  reply: Reply(String, String),
) -> Completion {
  case system.backend.contents(call.of, Some(call.partition)) {
    Error(_) -> NotStored(Unavailable)
    Ok(contents) -> {
      let answers =
        list.flat_map(contents, fn(one) { one.lines })
        |> list.filter_map(fn(line) {
          case line.message {
            backend.Answer(ask:, came:) if ask == call -> Ok(came)
            _ -> Error(Nil)
          }
        })
      case answers {
        [came, ..] if came == reply -> Completed
        _ -> Superseded
      }
    }
  }
}

/// The store did not answer a read or a write of the system's own
/// bookkeeping: its lines, places, timers or tracks.
pub type StoreError {
  StoreError(reason: String)
}

/// The id the turn of a delivery runs under, derived from the line, its
/// reader and the reader's partition the turn runs in, so performing it
/// twice, from any copy, applies it once. No id a caller gives is one of
/// these.
fn delivery_id(reader: Name, line: LineId, into: Partition) -> Id {
  contract.delivery_id(
    reader:,
    of: line.of,
    partition: line.partition,
    seq: line.seq,
    into:,
  )
}

/// The id the turn of a firing runs under, derived from the timer's
/// instance alone.
fn firing_id(timer: TimerId) -> Id {
  let TimerId(of:, partition:, signal:, generation:) = timer
  contract.firing_id(of:, partition:, signal:, generation:)
}

/// How many lines past its mark a reader walks of one source in one
/// `pending`: what bounds the work of catching up a reader far behind.
const walk_limit = 512

/// At most `at_most` pieces of the work that could run now, claimed for
/// this copy (see `Options.claim`): lines that are the next of their
/// partition a reader has not delivered, and due timers; never work that
/// is parked, waits for the clock, or is claimed by another copy.
///
/// The work is shared fairly: each reader of each source, and each
/// context's timers, is offered its first piece before any is offered a
/// second, the one waiting longest first; so a reader far behind does not
/// hold back the others. What finding the work costs grows with the work
/// found, not with what the store holds: a system that is caught up costs
/// one read of each store per `pending`.
pub fn pending(
  system: System(origin),
  at_most at_most: Int,
) -> Result(List(Work), StoreError) {
  let now = system.backend.now()
  let claim =
    backend.Claim(
      holder: system.holder,
      now:,
      until: timestamp.add(now, system.options.claim),
    )
  let names = list.map(system.members, fn(member) { member.name })
  let at_most = int.max(at_most, 0)
  {
    // What each reader's store holds: its marks, the places behind, the
    // timers due.
    use surveys <- result.try(
      list.try_map(system.members, fn(reader) {
        system.backend.survey(reader.name, names, at_most, claim)
        |> result.map(fn(survey) { #(reader, survey) })
      }),
    )
    // What each source wrote past its readers' marks.
    use walked <- result.try(
      list.try_map(system.members, fn(source) {
        let readings =
          list.map(surveys, fn(one) {
            let #(reader, survey) = one
            #(
              reading(system, reader, source.name),
              list.key_find(survey.marks, source.name)
                |> result.unwrap(backend.start),
            )
          })
        walk_all(system, source.name, readings, [])
      })
      |> result.map(list.flatten),
    )
    // Noted on the readers' places, with the marks moved: only where a
    // mark moved.
    use noted <- result.try(
      list.try_map(surveys, fn(one) {
        let #(reader, survey) = one
        let moved =
          list.filter(walked, fn(walk: backend.Walked) {
            walk.reading.reader == reader.name
            && Ok(walk.mark) != list.key_find(survey.marks, walk.reading.source)
            && walk.mark != backend.start
          })
        case moved {
          [] -> Ok(#(reader, survey.places))
          _ ->
            system.backend.note(reader.name, moved, claim)
            |> result.map(fn(noted) {
              #(reader, merge_candidates(survey.places, noted))
            })
        }
      }),
    )
    let picked =
      fair(
        list.flat_map(noted, fn(one) {
          let #(reader, places) = one
          list.group(places, fn(place: backend.Candidate) { place.source })
          |> dict.to_list
          |> list.map(fn(group) {
            list.sort(group.1, fn(a, b) { timestamp.compare(a.since, b.since) })
            |> list.map(fn(place) { #(place.since, PickedPlace(reader, place)) })
          })
        })
          |> list.append(
            list.map(surveys, fn(one) {
              list.map({ one.1 }.timers, fn(due: Due) {
                #(due.due, PickedTimer(due.timer))
              })
            }),
          )
          |> list.append(
            list.map(surveys, fn(one) {
              list.map({ one.1 }.calls, fn(waiting: backend.Waiting) {
                #(waiting.since, PickedCall(waiting.call))
              })
            }),
          ),
        at_most,
      )
    // The head of each place picked, from its source's store.
    let places =
      list.filter_map(picked, fn(one) {
        case one {
          PickedPlace(reader, place) -> Ok(#(reader, place))
          PickedTimer(_) | PickedCall(_) -> Error(Nil)
        }
      })
    use heads <- result.try(
      list.group(places, fn(one) { { one.1 }.source })
      |> dict.to_list
      |> list.try_map(fn(group) {
        system.backend.heads(
          group.0,
          list.map(group.1, fn(one) {
            #(reading(system, one.0, group.0), one.1)
          }),
        )
      })
      |> result.map(list.flatten),
    )
    let heads =
      list.map(heads, fn(head) {
        #(#(head.0, { head.1 }.of, { head.1 }.partition), { head.1 }.seq)
      })
      |> dict.from_list
    let head_of = fn(reader: Member, place: backend.Candidate) {
      dict.get(heads, #(reader.name, place.source, place.partition))
    }
    // Claimed in each reader's store.
    use claimed <- result.map(
      list.try_map(system.members, fn(reader) {
        let places =
          list.filter_map(places, fn(one) {
            case { one.0 }.name == reader.name {
              False -> Error(Nil)
              True ->
                head_of(reader, one.1)
                |> result.map(fn(head) { #(one.1, head) })
            }
          })
        let timers =
          list.filter_map(picked, fn(one) {
            case one {
              PickedTimer(timer) if timer.of == reader.name -> Ok(timer)
              _ -> Error(Nil)
            }
          })
        let calls =
          list.filter_map(picked, fn(one) {
            case one {
              PickedCall(call) if call.of == reader.name -> Ok(call)
              _ -> Error(Nil)
            }
          })
        case places, timers, calls {
          [], [], [] -> Ok([])
          _, _, _ ->
            system.backend.claim(reader.name, places, timers, calls, claim)
            |> result.map(fn(claimed) {
              list.flatten([
                list.map(claimed.lines, Deliver(reader.name, _)),
                list.map(claimed.timers, Fire),
                list.map(claimed.calls, work.Call),
              ])
            })
        }
      })
      |> result.map(list.flatten),
    )
    // In one order whatever the backend, so that a run reads the same on
    // each: the order the picks were made in depends on when lines were
    // committed, by the backend's clock.
    let claimed = set.from_list(claimed)
    list.filter_map(picked, fn(one) {
      let work = case one {
        PickedPlace(reader, place) ->
          head_of(reader, place)
          |> result.map(fn(seq) {
            Deliver(
              reader.name,
              work.LineId(of: place.source, partition: place.partition, seq:),
            )
          })
        PickedTimer(timer) -> Ok(Fire(timer))
        PickedCall(call) -> Ok(work.Call(call))
      }
      case work {
        Ok(work) ->
          case set.contains(claimed, work) {
            True -> Ok(work)
            False -> Error(Nil)
          }
        Error(Nil) -> Error(Nil)
      }
    })
    |> list.sort(fn(a, b) { string.compare(order_key(a), order_key(b)) })
  }
  |> result.map_error(store_error)
}

/// A key that puts work in one order: by context, partition, and position.
fn order_key(work: Work) -> String {
  let padded = fn(n: Int) { string.pad_start(int.to_string(n), 20, "0") }
  let line = fn(kind: String, reader: Name, line: LineId) {
    string.join(
      [
        kind,
        contract.name_text(line.of),
        contract.partition_text(line.partition),
        contract.name_text(reader),
        padded(line.seq),
      ],
      "\u{0}",
    )
  }
  case work {
    Deliver(reader, of) -> line("d", reader, of)
    work.Call(call) -> line("c", call.of, call)
    Fire(timer) ->
      string.join(
        [
          "f",
          contract.name_text(timer.of),
          contract.partition_text(timer.partition),
          timer.signal,
          padded(timer.generation),
        ],
        "\u{0}",
      )
  }
}

/// What to watch of a running system, read from indexes: never a scan of
/// the store, only of what is behind, waiting or parked.
pub type Watch {
  Watch(
    /// Each reader behind on a source.
    lag: List(Lag),
    /// Work being tried again after a pause.
    retrying: Int,
    /// Work parked for a person.
    parked: Int,
  )
}

/// How far a reader is behind on a source.
pub type Lag {
  Lag(
    reader: Name,
    source: Name,
    /// The lines noted behind on the reader's places, as the last take
    /// from `pending` walked them: in each partition behind, from the
    /// line it reads next to the last it reads, lines between it does not
    /// read included; and, in a context read by itself, its calls not
    /// done.
    lines: Int,
    /// How long, by the backend's clock, the oldest line it has not
    /// passed has waited: the longest behind of its places, or the first
    /// line past its mark that no take has walked yet (read or not).
    oldest: Option(Duration),
  )
}

/// What to watch of the system: lag per reader and source, and the
/// counts of work tried again and parked.
pub fn watch(system: System(origin)) -> Result(Watch, StoreError) {
  let names = list.map(system.members, fn(member) { member.name })
  // Lines carry the time of their turn by the backend's clock: their age
  // is by it too.
  let now = system.backend.now()
  {
    use watched <- result.try(
      list.try_map(names, fn(reader) {
        system.backend.watched(reader)
        |> result.map(fn(watched) { #(reader, watched) })
      }),
    )
    use firsts <- result.map(
      list.try_map(names, fn(source) {
        let marks =
          list.map(watched, fn(one) {
            list.key_find({ one.1 }.marks, source)
            |> result.unwrap(backend.start)
          })
        system.backend.first_after(source, marks)
        |> result.map(fn(firsts) {
          list.zip(list.map(watched, fn(one) { one.0 }), firsts)
          |> list.map(fn(one) {
            #(#(one.0, source), option.map(one.1, timestamp.difference(_, now)))
          })
        })
      })
      |> result.map(fn(all) { dict.from_list(list.flatten(all)) }),
    )
    let lag =
      list.flat_map(watched, fn(one) {
        let #(reader, watched) = one
        list.filter_map(names, fn(source) {
          let #(lines, since) =
            list.find(watched.behind, fn(behind) { behind.0 == source })
            |> result.map(fn(behind) { #(behind.1, behind.2) })
            |> result.unwrap(#(0, None))
          let first = dict.get(firsts, #(reader, source)) |> result.unwrap(None)
          let since = option.map(since, timestamp.difference(_, now))
          let oldest =
            [since, first]
            |> option.values
            |> list.sort(duration.compare)
            |> list.last
            |> option.from_result
          case lines, oldest {
            0, None -> Error(Nil)
            _, _ -> Ok(Lag(reader:, source:, lines:, oldest:))
          }
        })
      })
    Watch(
      lag:,
      retrying: list.fold(watched, 0, fn(sum, one) { sum + { one.1 }.retrying }),
      parked: list.fold(watched, 0, fn(sum, one) { sum + { one.1 }.parked }),
    )
  }
  |> result.map_error(store_error)
}

/// Walk the lines of `source` past each reading's mark: again for a
/// reading whose walk stopped at its limit having found nothing it reads,
/// so that lines nobody here reads never hide work behind them. Each line
/// is walked once per reader, unless a copy finds the reader's mark held
/// by another and leaves it behind: then it is walked again, at no harm.
fn walk_all(
  system: System(origin),
  source: Name,
  readings: List(#(Reading, backend.Mark)),
  walked: List(backend.Walked),
) -> Result(List(backend.Walked), Failure) {
  case readings {
    [] -> Ok(walked)
    _ -> {
      use found <- result.try(system.backend.walk(source, readings, walk_limit))
      let #(again, done) =
        list.partition(found, fn(walk: backend.Walked) {
          walk.more && walk.lines == []
        })
      walk_all(
        system,
        source,
        list.map(again, fn(walk) { #(walk.reading, walk.mark) }),
        list.append(walked, done),
      )
    }
  }
}

/// A piece of work picked from what the stores hold.
type Picked {
  PickedPlace(reader: Member, place: backend.Candidate)
  PickedTimer(timer: TimerId)
  PickedCall(call: LineId)
}

/// The places noted, and the ones surveyed that were not noted again.
fn merge_candidates(
  surveyed: List(backend.Candidate),
  noted: List(backend.Candidate),
) -> List(backend.Candidate) {
  let key = fn(place: backend.Candidate) { #(place.source, place.partition) }
  let seen = set.from_list(list.map(noted, key))
  list.append(
    noted,
    list.filter(surveyed, fn(place) { !set.contains(seen, key(place)) }),
  )
}

/// At most `at_most` items of `units`, each a list of items waiting since
/// a time, the longest waiting first: every unit's first item before any
/// unit's second, and so on; within a round, the longest waiting first.
fn fair(units: List(List(#(Timestamp, a))), at_most: Int) -> List(a) {
  list.flat_map(units, fn(unit) {
    list.index_map(unit, fn(item, round) { #(round, item.0, item.1) })
  })
  |> list.sort(fn(a, b) {
    int.compare(a.0, b.0) |> order.break_tie(timestamp.compare(a.1, b.1))
  })
  |> list.take(at_most)
  |> list.map(fn(item) { item.2 })
}

/// What a member reads of the context `source`: the facts of the kinds it
/// hears, each past where its edge starts, and the lines addressed to it.
fn reading(system: System(origin), reader: Member, source: Name) -> Reading {
  Reading(
    reader: reader.name,
    source:,
    kinds: dict.get(system.kinds, #(reader.name, source)) |> result.unwrap([]),
  )
}

/// `each` of every item, in order, until one fails.
fn every(
  items: List(a),
  each: fn(a) -> Result(List(b), e),
) -> Result(List(b), e) {
  list.try_map(items, each) |> result.map(list.flatten)
}

/// Perform one piece of work, if it is still pending: a piece that is not
/// (done, parked, waiting for the clock, or not the next of its partition
/// for its reader) runs nothing and is `Stale`. Whether it is pending is
/// read under the lock its turn takes, so two copies that perform one
/// piece at once never both run it.
pub fn perform(system: System(origin), work: Work) -> Done {
  let began = system.backend.now()
  let done = performed(system, work)
  observed(system.options.observe, fn() {
    Performed(
      work:,
      took: timestamp.difference(began, system.backend.now()),
      done:,
    )
  })
  done
}

fn performed(system: System(origin), work: Work) -> Done {
  let now = system.backend.now()
  case work {
    Deliver(reader, line) -> {
      use member <- found(member(system, reader))
      use stored <- read_line(system, line)
      use <- too_deep(system, work, stored, now)
      let on =
        on(system, backend.Delivering(line:, now:, passes: True), stored.depth)
      let id = delivery_id(reader, line, _)
      let ran = case stored.message {
        backend.Fact(of:, kind:, ..) ->
          Ok(#(hear(system, member, stored, Fact(of, kind), now), OwnSignal))
        backend.Tell(to:, body:, partition:) if to == reader ->
          Ok(#(
            member.take(
              on,
              id(partition),
              body,
              turn.Delivered(stored.root, stored.depth),
            ),
            ToldCommand,
          ))
        backend.Ask(to:, body:, partition:) if to == reader ->
          Ok(#(
            member.take(
              on,
              id(partition),
              body,
              turn.Asked(line, stored.root, stored.depth),
            ),
            AskedCommand,
          ))
        // The answer to an ask, or the result of a call, written by
        // whoever the ask or the call addressed.
        backend.Answer(ask:, came:) if ask.of == reader -> {
          let writer = #(line.of, line.partition)
          case
            system.backend.line(ask)
            |> result.map(
              option.map(_, fn(asked) { #(asked, receiver(asked)) }),
            )
          {
            Error(failure) -> Error(store_failed(failure))
            Ok(Some(#(asked, Ok(by)))) if by == writer ->
              Ok(#(
                member.answered(
                  on,
                  id(ask.partition),
                  asked.message,
                  ask.partition,
                  came,
                  stored.root,
                ),
                OwnSignal,
              ))
            Ok(_) ->
              case system.backend.offered(reader, line, now) {
                Error(failure) -> Error(store_failed(failure))
                Ok(False) -> Error(Stale)
                Ok(True) -> Error(park(system, work, work.NoSuchAsk(ask)))
              }
          }
        }
        _ -> Error(Stale)
      }
      case ran {
        Error(done) -> done
        Ok(#(turn.Moot, _)) -> Stale
        // Checked before any turn: not reached.
        Ok(#(turn.TooDeep(depth), _)) -> park(system, work, work.TooDeep(depth))
        Ok(#(turn.Ran(answer, passed), input)) ->
          conclude(system, work, answer, input, passed)
        // No turn read whether the line is still offered: read it now.
        Ok(#(turn.Unturned(answer), input)) ->
          case system.backend.offered(reader, line, now) {
            Error(failure) -> store_failed(failure)
            Ok(False) -> Stale
            Ok(True) -> conclude(system, work, answer, input, False)
          }
      }
    }
    // A call, performed by the context that made it: begun, performed
    // outside any turn, then its result stored.
    work.Call(call) -> {
      use _member <- found(member(system, call.of))
      use stored <- read_line(system, call)
      use <- too_deep(system, work, stored, now)
      let ran = case stored.message {
        backend.Call(outside:, body:) ->
          call_outside(
            system,
            delivery_id(call.of, call, call.partition),
            call,
            outside,
            body,
            stored.root,
            stored.depth,
            now,
          )
        _ -> Error(Stale)
      }
      case ran {
        Error(done) -> done
        Ok(#(turn.Moot, _)) -> Stale
        Ok(#(turn.TooDeep(depth), _)) -> park(system, work, work.TooDeep(depth))
        Ok(#(turn.Ran(answer, passed), input)) ->
          conclude(system, work, answer, input, passed)
        Ok(#(turn.Unturned(answer), input)) ->
          case system.backend.offered(call.of, call, now) {
            Error(failure) -> store_failed(failure)
            Ok(False) -> Stale
            Ok(True) -> conclude(system, work, answer, input, False)
          }
      }
    }
    Fire(timer) -> {
      use member <- found(member(system, timer.of))
      case
        member.fire(
          on(system, backend.Unguarded, 0),
          timer,
          firing_id(timer),
          system.options.deepest,
        )
      {
        turn.Moot -> Stale
        turn.TooDeep(depth) -> park(system, work, work.TooDeep(depth))
        // The turn spent the timer's instance in its own commit: nothing
        // is left to write.
        turn.Ran(answer, _) | turn.Unturned(answer) ->
          conclude(system, work, answer, OwnSignal, True)
      }
    }
  }
}

/// Deliver a fact to a member that hears it: each signal it makes runs in
/// a turn of its own partition, in the order made, each under its own id;
/// only the last turn's commit passes the reader's place, so a delivery cut
/// short is delivered again, its turns that committed found recorded and
/// run no more. A fact that makes no signal runs no turn.
fn hear(
  system: System(origin),
  member: Member,
  line: backend.Stored,
  fact: Fact,
  now: Timestamp,
) -> turn.Run(Nil, String) {
  case member.hear(fact, line) {
    Error(answer) -> unturned(answer)
    Ok([]) -> unturned(Applied(Nil))
    Ok(signals) -> {
      let last = list.length(signals) - 1
      list.index_fold(signals, unturned(Applied(Nil)), fn(ran, one, index) {
        case ran {
          turn.Unturned(Applied(_)) | turn.Ran(Applied(_), _) -> {
            let #(partition, run) = one
            let guard =
              backend.Delivering(line: line.id, now:, passes: index == last)
            run(
              on(system, guard, line.depth),
              delivery_id(member.name, line.id, partition),
              line.root,
            )
          }
          // A turn that did not apply ends the delivery: it is tried
          // again from its first signal.
          _ -> ran
        }
      })
    }
  }
}

/// Park at once, its reason its depth, a line past the system's deepest
/// that is still its reader's next: nothing runs for it.
fn too_deep(
  system: System(origin),
  work: Work,
  stored: backend.Stored,
  now: Timestamp,
  otherwise: fn() -> Done,
) -> Done {
  use <- bool.lazy_guard(stored.depth <= system.options.deepest, otherwise)
  case system.backend.offered(reader_of(work), stored.id, now) {
    Error(failure) -> store_failed(failure)
    Ok(False) -> Stale
    Ok(True) -> park(system, work, work.TooDeep(stored.depth))
  }
}

/// The line a piece of work delivers, if it delivers one.
fn line_of(work: Work) -> LineId {
  case work {
    Deliver(_, line) | work.Call(line) -> line
    Fire(timer) -> work.LineId(of: timer.of, partition: timer.partition, seq: 0)
  }
}

/// Read a line to deliver: lines never change once written, so what was
/// read is what the turn delivers.
fn read_line(
  system: System(origin),
  line: LineId,
  then: fn(backend.Stored) -> Done,
) -> Done {
  case system.backend.line(line) {
    Error(failure) -> store_failed(failure)
    Ok(None) -> Stale
    Ok(Some(stored)) -> then(stored)
  }
}

/// Perform a call at most once, under its own id, and store its result as
/// the call's answer, in the partition that called, in a commit that moves
/// the calling context's place past the call.
///
/// The input is read first: a copy that cannot read it begins nothing,
/// and the work goes by the one rule as any unreadable work does. Then the
/// call is begun, in a write of its own that must be known written before
/// it is performed: a store that does not answer, or whose answer was
/// lost, leaves it unperformed (`StoreFailed`), begun or not. A call begun
/// is performed only by the performance that began it; one found begun
/// with its patience lapsed has its result stored as uncertain, without
/// performing it. The first result stored stands: a performance whose
/// result finds another stored is `Dropped`. A result that could not be
/// stored is lost (`StoreFailed`), and the call's result is uncertain once
/// its patience lapses. Nothing here is tried again or parked.
fn call_outside(
  system: System(origin),
  id: Id,
  call: LineId,
  outside: String,
  input: String,
  root: Root,
  depth: Int,
  now: Timestamp,
) -> Result(#(turn.Run(Nil, String), Input), Done) {
  let store = fn(came) {
    turn.store(system.backend, call, id, input, root, depth, came)
  }
  case list.find(system.performers, fn(one) { one.outside == outside }) {
    Error(Nil) -> Ok(#(unturned(NotWritten(Crashed(no_performer))), OwnSignal))
    Ok(performer) ->
      case performer.read(input) {
        Error(why) -> Ok(#(unturned(NotWritten(why)), OwnSignal))
        Ok(performance) -> {
          let claim =
            backend.Claim(
              holder: system.holder,
              now:,
              until: timestamp.add(now, performer.patience),
            )
          case system.backend.begin_call(call.of, call, claim) {
            Error(failure) -> Error(store_failed(failure))
            Ok(backend.NotBegun) -> Error(Stale)
            Ok(backend.Lapsed) ->
              Error(stored(
                store(reply_of(Error(contract.Uncertain(lapsed)))),
                None,
              ))
            Ok(backend.Began) -> {
              let came = case
                rescue(fn() {
                  system.around(outside, call, fn() { performance(id) })
                })
              {
                Ok(Finished(came)) -> Ok(came)
                Ok(Taken) -> Error(Nil)
                Error(reason) ->
                  Ok(
                    Error(contract.Uncertain(
                      "what performs the call crashed: " <> reason,
                    )),
                  )
              }
              case came {
                Ok(came) -> Error(stored(store(reply_of(came)), Some(came)))
                Error(Nil) -> Error(CallTaken)
              }
            }
          }
        }
      }
  }
}

/// A call's result as its answer line keeps it: the output answered, or
/// why it did not come to one refused.
fn reply_of(came: Result(String, NotDone(String))) -> Reply(String, String) {
  case came {
    Ok(output) -> contract.Answered(output)
    Error(not_done) -> contract.Refused(contract.not_done_text(not_done))
  }
}

/// The uncertainty of a call whose patience lapsed with no result stored.
const lapsed = "the call's patience lapsed with no result stored"

/// What storing a call's result did: settled, or, when another result was
/// stored first, the performance's own answer dropped (`came`, if this
/// copy performed it), or the store failed and nothing was stored.
fn stored(
  ran: turn.Run(Nil, String),
  came: Option(Result(String, NotDone(String))),
) -> Done {
  case ran, came {
    turn.Ran(Applied(_), _), _ -> Settled
    turn.Moot, Some(came) -> Dropped(came)
    turn.Moot, None -> Stale
    // Storing a result checks no depth: not reached.
    turn.TooDeep(_), _ -> Stale
    turn.Ran(answer, _), _ | turn.Unturned(answer), _ ->
      StoreFailed(StoreError(unstored(answer)))
  }
}

/// Why a call's result was not stored.
fn unstored(answer: Answer(Nil, String)) -> String {
  case answer {
    NotWritten(Busy) -> "the lock was not taken"
    NotWritten(Unavailable) -> "the store did not answer"
    NotWritten(Crashed(reason)) | NotWritten(Undecodable(reason)) -> reason
    Unknown(canton.CommitUnanswered(detail)) -> detail
    Applied(_) | canton.Owed | Refused(_) | Conflict ->
      "the result was not stored"
  }
}

/// Where a line owed an answer is answered: an ask's receiver and the
/// partition it addressed; a call's, the partition that called, which
/// stores the world's result.
fn receiver(line: backend.Stored) -> Result(#(Name, Partition), Nil) {
  case line.message {
    backend.Ask(to:, partition:, ..) -> Ok(#(to, partition))
    backend.Call(..) -> Ok(#(line.id.of, line.id.partition))
    _ -> Error(Nil)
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
    backend.NotOffered -> "the work is no longer offered"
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

/// What a piece of work brings its receiver.
type Input {
  /// An asked command: its asker is owed the answer.
  AskedCommand
  /// A told command: nobody is owed a refusal of it.
  ToldCommand
  /// A signal of the receiver's own: a fact heard, an answer, a call's
  /// result, a timer. Nobody is owed a refusal of it: not taken, it was
  /// set aside.
  OwnSignal
}

/// The one rule, for deliveries and timers alike, from the receiver's
/// answer, what the work brought it, and the counted tries before this
/// one:
///
/// | answer                                      | input         | then                          |
/// | ------------------------------------------- | ------------- | ----------------------------- |
/// | `Applied`                                   | any           | settled                       |
/// | `Refused`, `Conflict`                       | asked command | settled: the answer carries it |
/// | `Refused`                                   | told command  | parked at once, as refused    |
/// | `Refused`                                   | signal        | parked at once, as set aside  |
/// | `Conflict`                                  | told, signal  | parked at once                |
/// | `NotWritten(Busy)`, `NotWritten(Unavailable)`, `Unknown` | any | tried again later, never parked |
/// | `NotWritten(Crashed)`, `NotWritten(Undecodable)` | any | counted; parked when the counted tries reach `max_attempts`, else tried again later |
///
/// An answer is owed exactly when the work delivers an ask: its receiver's
/// turn recorded the refusal and wrote it as the answer, so the refusal is
/// an outcome. A Conflict on an ask's delivery means its id was recorded
/// before, by the turn that first answered it. A refusal nobody is owed,
/// or a signal set aside, wrote nothing: parked, it is decided again when
/// a person retries it.
fn disposition(
  answer: Answer(Nil, String),
  input input: Input,
  counted counted: Int,
  max_attempts max_attempts: Int,
) -> Disposition {
  case answer, input {
    // An answer owed is the owing context's to write: the work is done.
    Applied(_), _ | canton.Owed, _ -> Settle
    Refused(_), AskedCommand | Conflict, AskedCommand -> Settle
    Refused(refusal), ToldCommand -> Park(work.Refused(refusal))
    Refused(because), OwnSignal -> Park(work.SetAside(because))
    Conflict, _ -> Park(work.Conflict)
    NotWritten(Busy as why), _ | NotWritten(Unavailable as why), _ ->
      Again(work.NotWritten(why), counted: False)
    Unknown(reason), _ -> Again(work.Unknown(reason), counted: False)
    NotWritten(why), _ ->
      case counted + 1 >= max_attempts {
        True -> Park(work.NotWritten(why))
        False -> Again(work.NotWritten(why), counted: True)
      }
  }
}

/// Act on an answer to a piece of work: settle it, or record that it is
/// to be tried again or parked. `passed`: its turn's commit already
/// settled it (a delivery's place moved, a timer's instance spent); a line
/// settled with no turn of its own, as a fact its reader ignores, moves its
/// reader's place here.
fn conclude(
  system: System(origin),
  work: Work,
  answer: Answer(Nil, String),
  input: Input,
  passed: Bool,
) -> Done {
  // Only work that does not settle reads what was recorded of its tries.
  let tried = fn(then: fn(Track) -> Done) {
    case system.backend.track(work) {
      Error(failure) -> store_failed(failure)
      Ok(track) ->
        then(option.unwrap(track, Track(0, 0, None, None, work.Open)))
    }
  }
  let disposition = fn(counted) {
    disposition(
      answer,
      input:,
      counted:,
      max_attempts: system.options.max_attempts,
    )
  }
  case disposition(0), passed {
    Settle, True -> Settled
    Settle, False ->
      case system.backend.advance(reader_of(work), line_of(work)) {
        Ok(True) -> Settled
        Ok(False) -> Stale
        Error(failure) -> store_failed(failure)
      }
    _, _ -> {
      use before <- tried
      case disposition(before.counted) {
        Settle -> Settled
        Again(why, counted) -> {
          let tries = before.tries + 1
          let at =
            timestamp.add(system.backend.now(), pause(system.options, tries))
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
        Park(why) -> park_after(system, work, before, why)
      }
    }
  }
}

/// The context whose place or timer a piece of work moves.
fn reader_of(work: Work) -> Name {
  case work {
    Deliver(reader, _) -> reader
    work.Call(call) -> call.of
    Fire(timer) -> timer.of
  }
}

fn park(system: System(origin), work: Work, why: Why(String)) -> Done {
  case system.backend.track(work) {
    Error(failure) -> store_failed(failure)
    Ok(track) ->
      park_after(
        system,
        work,
        option.unwrap(track, Track(0, 0, None, None, work.Open)),
        why,
      )
  }
}

fn park_after(
  system: System(origin),
  work: Work,
  before: Track,
  why: Why(String),
) -> Done {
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
  ctx: Context(state, command, signal, answer, refusal, origin),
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
    work.SetAside(because) -> Ok(work.SetAside(because))
    work.Conflict -> Ok(work.Conflict)
    work.NotWritten(why) -> Ok(work.NotWritten(why))
    work.Unknown(why) -> Ok(work.Unknown(why))
    work.NoSuchAsk(ask) -> Ok(work.NoSuchAsk(ask))
    work.TooDeep(depth) -> Ok(work.TooDeep(depth))
  }
}

/// The context a piece of work's turn runs in.
fn runs_in(work: Work) -> Name {
  case work {
    Deliver(reader, _) -> reader
    work.Call(call) -> call.of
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
/// and never fires. An ask or a call passed over is answered, so whoever
/// asked or called does not wait for ever: it hears `PassedOver(by,
/// because)`. The skip, the answer and the record of the skip (`skipped`)
/// are written in one operation: all happen or none.
pub fn skip(
  system: System(origin),
  work: Work,
  by by: String,
  because because: String,
) -> Result(Nil, AsideError) {
  use track <- parked_track(system, work)
  let unrecorded = fn(failure) { Unrecorded(store_error(failure)) }
  use owed <- result.try(case work {
    Deliver(_, line) | work.Call(line) ->
      case system.backend.line(line) {
        Error(failure) -> Error(unrecorded(failure))
        Ok(Some(stored)) ->
          case receiver(stored) {
            Ok(#(_, partition)) ->
              Ok(
                Some(backend.Owed(
                  partition:,
                  line: backend.Line(
                    cause: delivery_id(reader_of(work), line, partition),
                    message: backend.Answer(
                      ask: line,
                      came: contract.PassedOver(by:, because:),
                    ),
                    // A person's skip begins a new chain.
                    depth: 0,
                  ),
                  root: stored.root,
                  at: system.backend.now(),
                )),
              )
            Error(Nil) -> Ok(None)
          }
        Ok(None) -> Ok(None)
      }
    Fire(_) -> Ok(None)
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
/// never writes one: a tell or an ask of an inbox the system does not have
/// is the sender's `Crashed` in its own turn. A line is unrouted only when
/// the system started again without its reader.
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
  use pending <- result.try(pending(system, at_most: settle_batch))
  case list.filter(pending, fn(work) { !set.contains(performed, work) }) {
    [] -> Ok(count)
    fresh -> {
      list.each(fresh, fn(work) { perform(system, work) })
      settle_from(
        system,
        list.fold(fresh, performed, set.insert),
        count + list.length(fresh),
      )
    }
  }
}

/// How much work `settle` takes at once.
const settle_batch = 100

// For drivers of a system: the simulation.

/// Internal: the context a command of a started context goes to, and the
/// partition it belongs to, if its key does not crash.
@internal
pub fn address(
  ctx: Context(state, command, signal, answer, refusal, origin),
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
  around: fn(String, LineId, fn() -> Performed(String, String)) ->
    Performed(String, String),
) -> System(origin) {
  let before = system.around
  System(..system, around: fn(outside, call, perform) {
    around(outside, call, fn() { before(outside, call, perform) })
  })
}

/// When, after now by the backend's clock, the earliest work that is not
/// pending now becomes pending by the clock alone: the end of a pause of
/// work tried again, the due time of an armed timer, or the end of
/// another copy's claim, or one lease past the end of this copy's own
/// claim it let lapse. Nothing, if no work waits on the clock. A read of
/// indexes: what it costs does not grow with what the store holds.
pub fn next_wake(
  system: System(origin),
) -> Result(Option(Timestamp), StoreError) {
  let now = system.backend.now()
  system.backend.next_wake(
    list.map(system.members, fn(member) { member.name }),
    backend.Claim(
      holder: system.holder,
      now:,
      until: timestamp.add(now, system.options.claim),
    ),
  )
  |> result.map_error(store_error)
}

/// The time now by the backend's clock: the one clock every instant the
/// system compares comes from.
pub fn now(system: System(origin)) -> Timestamp {
  system.backend.now()
}

/// Let go of every claim this copy holds, so that the work it took and
/// did not do is offered to the other copies at once, not a claim later:
/// for a copy that stops. An outside call it began is not let go: it stays
/// held for its outside's patience, and is never performed twice. Taking
/// work after this claims it again. If the store does not answer, the
/// claims lapse as any claim does.
pub fn release(system: System(origin)) -> Result(Nil, StoreError) {
  list.try_each(system.members, fn(member) {
    system.backend.release(member.name, system.holder)
  })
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
/// looked at: `read` for their snapshots, or any read of the same shape.
pub fn view(
  of ctx: Context(state, command, signal, answer, refusal, origin),
  by read: fn(
    Context(state, command, signal, answer, refusal, origin),
    Partition,
  ) -> Result(a, LoadError),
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
  /// The ask `ask` was delivered (its receiver's turn recorded, or a
  /// person passed it over) and no answer line answers it. A call is an
  /// ask whose receiver is the partition that called: delivered once its
  /// result was stored, or a person passed it over.
  Unanswered(ask: LineId)
  /// More than one answer line, `answers`, answers the ask `ask`.
  AnsweredTwice(ask: LineId, answers: List(LineId))
  /// The ask `ask` is owed its answer, and the answer lines `answers`
  /// answer it already.
  AnsweredWhileOwed(ask: LineId, answers: List(LineId))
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
    /// Every answer owed, with its age (`owed`): not a violation, the one
    /// failure a decision that owes can make, so it is never hidden.
    owed: List(OwedAnswer),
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
  use calls <- result.try(
    list.try_map(contents, fn(one) { call_checks(system, one.0, one.1) })
    |> result.map(list.flatten),
  )
  let lines = list.append(lines, calls)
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
  use skipped <- result.try(skipped(system))
  use owed <- result.map(owed(system))
  Report(
    owed:,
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
  let reading = reading(system, reader, source.name)
  use places <- result.try(
    system.backend.places(reader.name, source.name)
    |> result.map_error(store_error),
  )
  let at = dict.from_list(places)
  let read =
    list.map(contents, fn(one) {
      let next = dict.get(at, one.partition) |> result.unwrap(1)
      let lines = list.filter(one.lines, backend.reads(reading, _))
      #(
        list.filter(lines, fn(line) { line.id.seq < next }),
        list.find(lines, fn(line) { line.id.seq >= next }),
      )
    })
  use of_heads <- result.try(
    list.filter_map(read, fn(one) { one.1 })
    |> list.try_map(fn(head) {
      let work = Deliver(reader.name, head.id)
      use track <- result.map(
        system.backend.track(work) |> result.map_error(store_error),
      )
      case track {
        Some(Track(status: work.Skipped(..), ..)) -> #(
          [SkipNotPassed(work)],
          [],
        )
        Some(Track(status: work.Open, tries:, last:, retry_at:, ..))
          if tries > 0
        -> #([], [TryingWork(work, last, tries, retry_at)])
        _ -> #([], [])
      }
    }),
  )
  use passed <- result.map(
    list.flat_map(read, fn(one) { one.0 })
    |> list.try_map(fn(line) { outcome(system, reader, line) }),
  )
  [#(list.filter_map(passed, option.to_result(_, Nil)), []), ..of_heads]
}

/// What each call a context made says: a call with no row, or done with
/// neither its result stored nor a person's skip, is lost; a call a person
/// skipped that is not done is a skip not passed; one being tried again is
/// reported so.
fn call_checks(
  system: System(origin),
  member: Member,
  contents: List(backend.Contents),
) -> Result(List(#(List(Violation), List(TryingWork))), StoreError) {
  list.flat_map(contents, fn(one) {
    list.filter_map(one.lines, fn(line) {
      case line.message {
        backend.Call(..) ->
          Ok(#(line, list.find(one.calls, fn(row) { row.seq == line.id.seq })))
        _ -> Error(Nil)
      }
    })
  })
  |> list.try_map(fn(found) {
    let #(line, row) = found
    let work = work.Call(line.id)
    let lost = LineLost(member.name, line.id)
    use track <- result.try(
      system.backend.track(work) |> result.map_error(store_error),
    )
    case row, track {
      Error(Nil), _ -> Ok(#([lost], []))
      Ok(backend.CallRow(done: True, ..)),
        Some(Track(status: work.Skipped(..), ..))
      -> Ok(#([], []))
      Ok(backend.CallRow(done: True, ..)), _ ->
        case
          system.backend.recorded(
            member.name,
            line.id.partition,
            delivery_id(member.name, line.id, line.id.partition),
          )
        {
          Error(failure) -> Error(store_error(failure))
          Ok(Some(_)) -> Ok(#([], []))
          Ok(None) -> Ok(#([lost], []))
        }
      Ok(_), Some(Track(status: work.Skipped(..), ..)) ->
        Ok(#([SkipNotPassed(work)], []))
      Ok(_), Some(Track(status: work.Open, tries:, last:, retry_at:, ..))
        if tries > 0
      -> Ok(#([], [TryingWork(work, last, tries, retry_at)]))
      Ok(_), _ -> Ok(#([], []))
    }
  })
}

/// The violation, if any, of a line `reader` passed: none when its
/// delivery's turn is recorded, or a person skipped it.
fn outcome(
  system: System(origin),
  reader: Member,
  line: backend.Stored,
) -> Result(Option(Violation), StoreError) {
  let work = Deliver(reader.name, line.id)
  use track <- result.try(
    system.backend.track(work) |> result.map_error(store_error),
  )
  let lost = LineLost(reader.name, line.id)
  case track {
    Some(Track(status: work.Skipped(..), ..)) -> Ok(None)
    _ ->
      case targets(reader, line) {
        Error(Nil) -> Ok(Some(lost))
        // Every turn the line makes is recorded; a fact the reader
        // ignores makes none, and is settled with nothing recorded.
        Ok(partitions) ->
          list.try_fold(partitions, None, fn(found, partition) {
            case found {
              Some(_) -> Ok(found)
              None ->
                case
                  system.backend.recorded(
                    reader.name,
                    partition,
                    delivery_id(reader.name, line.id, partition),
                  )
                {
                  Error(failure) -> Error(store_error(failure))
                  Ok(Some(_)) -> Ok(None)
                  Ok(None) -> Ok(Some(lost))
                }
            }
          })
      }
  }
}

/// The partitions of a reader whose turns a line it reads makes: those of
/// the signals a fact makes, or the one a tell, an ask, an answer or a
/// call runs in. `Error`: the fact cannot be read.
fn targets(
  reader: Member,
  line: backend.Stored,
) -> Result(List(Partition), Nil) {
  case line.message {
    backend.Fact(of:, kind:, ..) ->
      reader.hear(Fact(of, kind), line)
      |> result.map(list.map(_, fn(one) { one.0 }))
      |> result.replace_error(Nil)
    backend.Tell(partition:, ..) | backend.Ask(partition:, ..) ->
      Ok([partition])
    backend.Answer(ask:, ..) -> Ok([ask.partition])
    // Not read: a call is work of its own.
    backend.Call(..) -> Error(Nil)
  }
}

/// Where an ask stands at its receiver.
type AskStands {
  /// Neither decided nor passed over.
  NotDelivered
  /// Decided, its answer owed: it has no answer yet.
  Owing
  /// Decided and answered, or passed over by a person.
  Delivered
}

/// Each ask or call delivered with no answer or with more than one, each
/// ask owed that has an answer already, and each answer that answers no ask
/// or call its writer took. An ask has exactly one answer line, whatever
/// turn wrote it: none while it is owed.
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
  // An ask is delivered once its receiver decided it, a call once its
  // result was stored, or a person passed either over, which answers it as
  // well; and, decided, its answer may be owed.
  let delivered = fn(to: Name, partition: Partition, ask: LineId) {
    case
      system.backend.recorded(to, partition, delivery_id(to, ask, partition))
    {
      Error(failure) -> Error(store_error(failure))
      Ok(Some(backend.Record(outcome: backend.WasOwed, ..))) -> Ok(Owing)
      Ok(Some(_)) -> Ok(Delivered)
      Ok(None) ->
        case dict.get(by_id, ask) {
          Ok(backend.Stored(message: backend.Call(..), ..)) ->
            skipped(work.Call(ask))
          _ -> skipped(Deliver(to, ask))
        }
        |> result.map(fn(was) {
          case was {
            True -> Delivered
            False -> NotDelivered
          }
        })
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
    case line.message, receiver(line) {
      backend.Answer(ask:, ..), _ -> {
        let writer = line.id.of
        let here = line.id.partition
        case dict.get(by_id, ask) |> result.try(receiver) {
          Ok(by) if by == #(writer, here) -> {
            use was <- result.try(delivered(writer, here, ask))
            case
              was != NotDelivered
              && line.cause == delivery_id(writer, ask, here)
            {
              True -> Ok([])
              False -> unless_skipped(line.id, ask)
            }
          }
          _ -> unless_skipped(line.id, ask)
        }
      }
      _, Ok(#(to, partition)) ->
        case list.contains(names, to) {
          False -> Ok([])
          True -> {
            use was <- result.map(delivered(to, partition, line.id))
            case was, dict.get(answers, line.id) {
              NotDelivered, _ | Owing, Error(Nil) | Delivered, Ok([_]) -> []
              Owing, Ok(early) -> [AnsweredWhileOwed(line.id, early)]
              Delivered, Ok([_, _, ..] as twice) -> [
                AnsweredTwice(line.id, twice),
              ]
              Delivered, _ -> [Unanswered(line.id)]
            }
          }
        }
      _, Error(Nil) -> Ok([])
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
        TimerId(member.name, one.partition, timer.signal, timer.generation),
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
              system.backend.recorded(
                member.name,
                one.0.partition,
                firing_id(id),
              )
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

@external(erlang, "canton_ffi", "holder")
fn holder() -> String

@external(erlang, "canton_ffi", "rescue")
fn rescue(work: fn() -> a) -> Result(a, String)

/// Another copy of a started system: the same members, on `backend`, under
/// a holder of its own, as a second start of the same plan would be. For
/// the simulation, which holds the started system and not its plan.
@internal
pub fn copy_on(system: System(origin), backend: Backend) -> System(origin) {
  System(..system, backend:, holder: holder())
}

/// How long a claim of this copy lasts. For the simulation.
@internal
pub fn claim_of(system: System(origin)) -> Duration {
  system.options.claim
}
