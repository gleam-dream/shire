//// The engine behind the public modules: declarations, the sealed
//// definition, both stores and the turn. It imports no public module that
//// wraps it, so `context`, `workflow` and `runtime` can define the types
//// callers construct and match, and translate to and from the engine's own.

import gleam/bool
import gleam/dict
import gleam/erlang/process
import gleam/erlang/reference.{type Reference}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import pog
import shire/codec
import shire/error.{type Fault}
import shire/internal/coding.{type Codec}
import shire/internal/ledger
import shire/internal/memory as mem
import shire/internal/meter
import shire/internal/moment
import shire/internal/port.{
  type Memory, type Port, type Postgres, type Step, Step,
}
import shire/internal/postgres as pg
import shire/internal/protocol as p
import shire/internal/queries/sql as queries
import shire/internal/sql
import shire/internal/subscription.{type Subscription}
import shire/telemetry

pub opaque type Root(k) {
  Root(codec: Codec(k))
}

pub opaque type Rootless {
  Rootless
}

/// Declarations register themselves: an address declared on a builder belongs
/// to the builder it returns.
pub opaque type Builder(root, mode) {
  Builder(
    name: String,
    root: root,
    addresses: List(Identity),
    timers: List(Timer),
    members: List(Member(mode)),
    revision: Int,
    rules: Int,
  )
}

pub fn new(name: String) -> Builder(Rootless, mode) {
  Builder(name, Rootless, [], [], [], 0, 0)
}

pub fn rooted(name: String, key: Codec(k)) -> Builder(Root(k), mode) {
  Builder(name, Root(key), [], [], [], 0, 0)
}

pub fn revision(builder: Builder(r, mode), revision: Int) -> Builder(r, mode) {
  Builder(..builder, revision: revision)
}

pub fn rules(builder: Builder(r, mode), rules: Int) -> Builder(r, mode) {
  Builder(..builder, rules: rules)
}

pub fn register(
  builder: Builder(r, mode),
  member: Member(mode),
) -> Builder(r, mode) {
  Builder(..builder, members: [member, ..builder.members])
}

/// What a decision chose, in the engine's own terms.
pub type Choice(answer, change, refusal) {
  Chose(answer, change)
  Deferred(change)
  /// Answer, and settle what the instance owes.
  Discharged(owed: Result(answer, refusal), answer: answer, change: change)
  Declined(refusal)
}

pub opaque type Identity {
  Identity(name: String, token: Reference, shape: String, kind: Kind)
}

/// What the turn of a queued message does.
type Kind {
  /// A workflow's: it decides.
  Decides
  /// An outlet's, a subscriber's or a reply's: a receiver has the message, and
  /// the turn records that.
  Forwards
  /// An event's: it queues a copy for each subscriber.
  Copies
}

pub opaque type Endpoint(c, a, r) {
  Endpoint(
    id: Identity,
    command: Codec(c),
    answer: Codec(a),
    reason: Codec(r),
    key: fn(c) -> Result(String, Nil),
  )
}

pub fn answer(ep: Endpoint(c, a, r), body: String) -> Result(a, Fault) {
  decode(ep.answer, body, "answer", ep.id)
}

pub fn refusal(ep: Endpoint(c, a, r), body: String) -> Result(r, Fault) {
  decode(ep.reason, body, "refusal", ep.id)
}

fn endpoint(
  builder: Builder(root, mode),
  name: String,
  shape: String,
  key: fn(c) -> Result(String, Nil),
  command: Codec(c),
  answer: Codec(a),
  reason: Codec(r),
  kind: Kind,
) -> #(Builder(root, mode), Endpoint(c, a, r)) {
  let signature =
    coding.pack(
      shape,
      coding.pack(
        coding.format(command),
        coding.pack(coding.format(answer), coding.format(reason)),
      ),
    )
  let id = Identity(name, reference.new(), signature, kind)
  #(
    Builder(..builder, addresses: [id, ..builder.addresses]),
    Endpoint(id, command, answer, reason, key),
  )
}

pub fn at(
  builder: Builder(Root(k), mode),
  name: String,
  command: Codec(c),
  key: fn(c) -> k,
  answer: Codec(a),
  reason: Codec(r),
) -> #(Builder(Root(k), mode), Endpoint(c, a, r)) {
  let root = builder.root.codec
  endpoint(
    builder,
    name,
    "at." <> coding.format(root),
    fn(c) { coding.verified(root, key(c)) },
    command,
    answer,
    reason,
    Decides,
  )
}

pub fn under(
  builder: Builder(Root(k), mode),
  name: String,
  part: Codec(i),
  command: Codec(c),
  key: fn(c) -> #(k, i),
  answer: Codec(a),
  reason: Codec(r),
) -> #(Builder(Root(k), mode), Endpoint(c, a, r)) {
  let compound = codec.pair(builder.root.codec, part)
  endpoint(
    builder,
    name,
    "under." <> coding.format(compound),
    fn(c) { coding.verified(compound, key(c)) },
    command,
    answer,
    reason,
    Decides,
  )
}

pub fn apart(
  builder: Builder(root, mode),
  name: String,
  identity: Codec(k),
  command: Codec(c),
  key: fn(c) -> k,
  answer: Codec(a),
  reason: Codec(r),
) -> #(Builder(root, mode), Endpoint(c, a, r)) {
  endpoint(
    builder,
    name,
    "apart." <> coding.format(identity),
    fn(c) { coding.verified(identity, key(c)) },
    command,
    answer,
    reason,
    Decides,
  )
}

/// The deadline `name` of the workflow `by`. Each instance of it has at most one
/// pending, which `to` receives.
type Timer {
  Timer(by: Identity, name: String, to: Identity)
}

pub opaque type Deadline(by, c) {
  Deadline(timer: Timer, encode: fn(c) -> Result(String, Fault))
}

/// Declare a deadline and register it, so that `build` sees two of one name.
pub fn deadline(
  builder: Builder(root, mode),
  name: String,
  by: Endpoint(by, a, r),
  to: Endpoint(c, x, y),
) -> #(Builder(root, mode), Deadline(by, c)) {
  let timer = Timer(by.id, name, to.id)
  #(
    Builder(..builder, timers: [timer, ..builder.timers]),
    Deadline(timer, outgoing(to, _)),
  )
}

fn called(timer: Timer) -> String {
  "deadline " <> timer.name <> " of " <> timer.by.name
}

/// What a workflow whose command is `by` asks for. `kind` says where it may
/// stand: a message is of any kind.
pub opaque type Effect(by, kind) {
  One(Deed)
  InOrder(List(Deed))
}

/// The kind of what `react` returns.
pub type AnyEffect

/// The kind of what `in_order` takes.
pub type OnlyMessages

type Deed {
  Post(target: Identity, encoded: Result(String, Fault))
  /// With the event's key beside its text.
  Tell(event: Identity, encoded: Result(#(String, String), Fault))
  Arm(timer: Timer, encoded: Result(String, Fault), due: Timestamp)
  Disarm(timer: Timer)
}

fn outgoing(to: Endpoint(c, a, r), command: c) -> Result(String, Fault) {
  use encoded <- result.try(checked(to.command, command, "command", to.id))
  use _ <- result.map(owner(to, encoded))
  encoded
}

pub fn send(to: Endpoint(c, a, r), command: c) -> Effect(by, kind) {
  One(Post(to.id, outgoing(to, command)))
}

pub fn in_order(
  messages: List(Effect(by, OnlyMessages)),
) -> Effect(by, AnyEffect) {
  InOrder(list.flat_map(messages, deeds))
}

fn deeds(effect: Effect(by, kind)) -> List(Deed) {
  case effect {
    One(deed) -> [deed]
    InOrder(deeds) -> deeds
  }
}

pub fn arm(
  deadline: Deadline(by, c),
  command: c,
  due: Timestamp,
) -> Effect(by, AnyEffect) {
  One(Arm(deadline.timer, deadline.encode(command), due))
}

pub fn disarm(deadline: Deadline(by, c)) -> Effect(by, AnyEffect) {
  One(Disarm(deadline.timer))
}

/// `known` are the addresses effects may name and `timers` the deadlines, and
/// `revision` and `rules` the definition's.
type Input {
  Input(
    id: String,
    owner: String,
    now: Int,
    body: String,
    known: List(Identity),
    timers: List(Timer),
    revision: Int,
    rules: Int,
    origin: String,
    /// Of an event: the subscribers that this process has linked.
    linked: List(String),
    /// Of an item whose receiver is at the end of a link: whether it refused.
    refused: Bool,
    depth: Int,
  )
}

/// `run` loads, decides and saves, and returns the data after the save; its
/// last argument is `checked`. `rerun` decides again from the evidence a trace
/// kept, or gives None when this port is not recorded in those formats.
pub opaque type Member(mode) {
  Member(
    id: Identity,
    owner: fn(String) -> Result(String, Fault),
    run: fn(p.Session(mode), Input, Bool) -> Result(#(Turn, mode), Fault),
    rerun: fn(Input, ledger.Kept) -> Result(Option(Turn), Fault),
    describe: fn(p.Saved) -> #(String, String),
    /// Whether the workflow's formats can read a recorded reply.
    reads: fn(p.Reply) -> Result(Nil, Fault),
    /// Of an event: the turn that a copy for this subscriber ends in.
    copy: Option(fn(String) -> Member(mode)),
  )
}

/// What a turn records and sends.
type Turn {
  Turn(
    reply: p.Reply,
    trace: String,
    actions: List(p.Action),
    /// As in `p.Commit`.
    locked: Option(Int),
  )
}

/// `what` is what the value is to the workflow, outlet or event `of`.
fn checked(
  c: Codec(t),
  value: t,
  what: String,
  of: Identity,
) -> Result(String, Fault) {
  use _ <- result.map_error(coding.verified(c, value))
  error.Invalid(part(what, of))
}

/// Decode stored text, requiring the codec to write it back byte for byte.
fn decode(
  c: Codec(t),
  body: String,
  what: String,
  of: Identity,
) -> Result(t, Fault) {
  case coding.decode(c, body) {
    Ok(value) ->
      case coding.encode(c, value).text == body {
        True -> Ok(value)
        False -> Error(error.Corrupt(part(what, of)))
      }
    Error(Nil) -> Error(error.Corrupt(part(what, of)))
  }
}

/// As a person reads it, such as "refusal of order".
fn part(what: String, of: Identity) -> String {
  what <> " of " <> of.name
}

fn owner(ep: Endpoint(c, a, r), body: String) -> Result(String, Fault) {
  use c <- result.try(decode(ep.command, body, "command", ep.id))
  case ep.key(c) |> result.map(fn(key) { #(key, p.bounded(key)) }) {
    Ok(#(key, True)) -> Ok(ep.id.name <> ":" <> key)
    Ok(#(_, False)) | Error(Nil) -> Error(error.Invalid(part("key", ep.id)))
  }
}

/// What the ID of work for `target` is made with besides the turn.
fn origin(input: Input, target: Identity) -> String {
  case target.kind {
    Forwards -> input.origin
    Decides | Copies -> ""
  }
}

/// The deployment, if it is part of an ID among these, for the trace.
fn sender(input: Input, actions: List(p.Action)) -> String {
  let leaves = fn(action) {
    case action {
      p.Queue(work) ->
        list.any(input.known, fn(id) {
          id.kind == Forwards && id.name == work.message.target
        })
      p.Announce(_) -> True
      p.Copy(_) | p.Cancel(_) | p.Settle(_) -> False
    }
  }
  case list.any(actions, leaves) {
    True -> input.origin
    False -> ""
  }
}

/// The effects of the workflow `by`, for its instance `input.owner`.
fn compile_effects(
  by: Identity,
  input: Input,
  effects: List(Effect(c, AnyEffect)),
) -> Result(List(p.Action), Fault) {
  let slot = fn(timer: Timer) { coding.pack(input.owner, timer.name) }
  let id = fn(target: Identity, i) {
    p.child_id(origin(input, target), input.id, i)
  }
  let next = input.depth + 1
  let queue = fn(target: Identity, encoded, i, due, slot, line, depth) {
    use body <- result.map(encoded)
    let message = p.Envelope(target.name, body)
    p.Queue(p.Work(id(target, i), due, message, slot, line, depth))
  }
  let known = fn(target: Identity, next) {
    case list.contains(input.known, target) {
      True -> next()
      False -> Error(error.Mismatch(target.name))
    }
  }
  // Two workflows may take the same type of command, so the compiler does not
  // find every deadline of another one.
  let owned = fn(timer: Timer, next) {
    case timer.by == by && list.contains(input.timers, timer) {
      True -> next()
      False -> Error(error.Mismatch(called(timer)))
    }
  }
  let timers =
    list.filter_map(list.flat_map(effects, deeds), fn(deed) {
      case deed {
        Arm(timer:, ..) | Disarm(timer:) -> Ok(timer.name)
        Post(..) | Tell(..) -> Error(Nil)
      }
    })
  use _ <- result.try(
    list.try_fold(timers, [], fn(seen, name) {
      case list.contains(seen, name) {
        True -> Error(error.DuplicateDeadline(name))
        False -> Ok([name, ..seen])
      }
    }),
  )
  // Each keeps the place that it has in one list of all.
  let #(all, _) =
    list.fold(effects, #([], 0), fn(seen, effect) {
      let #(all, first) = seen
      let deeds = deeds(effect)
      // The first gives the line its name. One alone needs none.
      let line = case effect, deeds {
        InOrder(_), [Post(target:, ..), _, ..] -> Some(id(target, first))
        _, _ -> None
      }
      let placed = {
        use deed, place <- list.index_map(deeds)
        #(deed, first + place, option.map(line, p.Line(_, place)))
      }
      #([placed, ..all], first + list.length(deeds))
    })
  list.reverse(all)
  |> list.flatten
  |> list.try_map(fn(placed) {
    let #(deed, i, line) = placed
    case deed {
      Post(target, encoded) -> {
        use <- known(target)
        queue(target, encoded, i, input.now, None, line, next)
      }
      Tell(event, told) -> {
        use <- known(event)
        use #(body, key) <- result.map(told)
        let id = p.announced(input.origin, event.name, key)
        let message = p.Envelope(event.name, body)
        p.Announce(p.Work(id, input.now, message, None, None, next))
      }
      Arm(timer, encoded, due) -> {
        use <- owned(timer)
        let due = moment.unix(due)
        use <- bool.guard(
          !p.time_ok(due),
          Error(error.Invalid("due time of " <> called(timer))),
        )
        // One that waits for the clock ends the chain that led here.
        let depth = case due > input.now {
          True -> 0
          False -> next
        }
        queue(timer.to, encoded, i, due, Some(slot(timer)), None, depth)
      }
      Disarm(timer) -> {
        use <- owned(timer)
        Ok(p.Cancel(slot(timer)))
      }
    }
  })
  |> result.try(once)
}

/// What a decision announced twice under one key is one event, unless it says two
/// things. The IDs of the others follow from their places, so this comes last.
fn once(actions: List(p.Action)) -> Result(List(p.Action), Fault) {
  use #(kept, _) <- result.map(
    list.try_fold(actions, #([], dict.new()), fn(seen, action) {
      let #(kept, announced) = seen
      case action {
        p.Announce(work) ->
          case dict.get(announced, work.id) {
            Error(Nil) -> {
              let announced = dict.insert(announced, work.id, work.message)
              Ok(#([action, ..kept], announced))
            }
            Ok(message) if message == work.message -> Ok(seen)
            Ok(_) -> Error(error.ReusedId)
          }
        _ -> Ok(#([action, ..kept], announced))
      }
    }),
  )
  list.reverse(kept)
}

/// What a decision came to: the reply, and unless it was refused, the step to
/// save and the outgoing work.
type Plan(c, s, d, r) {
  Plan(
    reply: p.Reply,
    step: Option(Step(c, s, d)),
    actions: List(p.Action),
    /// The refusal for each constraint that the decision named.
    unless: List(#(String, r)),
    /// The one of them that the save broke.
    broken: Option(String),
  )
}

/// Run a rule, and in a checked turn once more: it has to give the same.
fn same(
  check: Bool,
  rule: String,
  of: Identity,
  run: fn() -> a,
  next: fn(a) -> Result(b, Fault),
) -> Result(b, Fault) {
  let first = run()
  case check && run() != first {
    True -> changed(rule, of)
    False -> next(first)
  }
}

fn changed(rule: String, of: Identity) -> Result(a, Fault) {
  Error(error.Port(part(rule, of) <> " gave something else the second time"))
}

/// Bind pure decide, evolve and react functions to a port. A refusal never
/// saves.
pub fn define(
  ep: Endpoint(c, a, r),
  over: Port(mode, c, s, f, d),
  decide: fn(s, f, c, Timestamp) -> #(Choice(a, d, r), List(#(String, r))),
  evolve: fn(s, d) -> s,
  react: fn(Step(c, s, d), Timestamp) -> List(Effect(c, AnyEffect)),
) -> Member(mode) {
  let refusal = fn(reason, broken) {
    use body <- result.map(checked(ep.reason, reason, "refusal", ep.id))
    Plan(p.No(body), None, [], [], broken)
  }
  let plan = fn(state, facts, command, input: Input, check) {
    let now = moment.timestamp(input.now)
    use #(choice, unless) <- same(check, "decide", ep.id, fn() {
      decide(state, facts, command, now)
    })
    let apply = fn(answer, change) {
      use reply <- result.try(case answer {
        Some(a) -> result.map(checked(ep.answer, a, "answer", ep.id), p.Yes)
        None -> Ok(p.Later)
      })
      use after <- same(check, "evolve", ep.id, fn() { evolve(state, change) })
      let step = Step(command, state, change, after)
      use effects <- same(check, "react", ep.id, fn() { react(step, now) })
      use actions <- result.map(compile_effects(ep.id, input, effects))
      Plan(reply, Some(step), actions, unless, None)
    }
    case choice {
      Declined(reason) -> refusal(reason, None)
      Chose(answer, change) -> apply(Some(answer), change)
      Deferred(change) -> apply(None, change)
      Discharged(owed, answer, change) -> {
        use settled <- result.try(case owed {
          Ok(answer) ->
            result.map(checked(ep.answer, answer, "answer", ep.id), p.Yes)
          Error(reason) ->
            result.map(checked(ep.reason, reason, "refusal", ep.id), p.No)
        })
        use plan <- result.map(apply(Some(answer), change))
        Plan(..plan, actions: [p.Settle(settled), ..plan.actions])
      }
    }
  }
  // The plan in place of one whose save broke this constraint.
  let instead = fn(plan: Plan(c, s, d, r), constraint) {
    use reason <- result.map(list.key_find(plan.unless, constraint))
    refusal(reason, Some(constraint))
  }
  let recorded = port.codecs(over)
  let turn = fn(state, facts, plan: Plan(c, s, d, r), input: Input, locked) {
    use evidence <- result.map(case recorded {
      None -> Ok(None)
      Some(codecs) -> {
        let next = option.map(plan.step, fn(step) { step.after })
        result.map(evidence(ep.id, codecs, state, facts, next), Some)
      }
    })
    let trace =
      ledger.trace(
        input.revision,
        input.rules,
        sender(input, plan.actions),
        evidence,
        plan.actions,
        plan.broken,
      )
    let locked = case plan.step, plan.broken {
      None, None -> locked
      _, _ -> None
    }
    Turn(plan.reply, trace, plan.actions, locked)
  }
  // Carry the plan out. What was done is the plan, or the refusal of a
  // constraint that its save broke.
  let save = fn(session: p.Session(mode), plan: Plan(c, s, d, r), locked) {
    case plan.step {
      None -> Ok(#(plan, session.data))
      Some(step) -> {
        use _ <- result.try(case plan.unless {
          [] -> Ok(Nil)
          _ -> session.mark(locked)
        })
        case port.save(over, session.data, step) {
          Ok(data) -> Ok(#(plan, data))
          Error(error.Constraint(name) as fault) -> {
            let refused = instead(plan, name) |> result.unwrap(Error(fault))
            use plan <- result.try(refused)
            use _ <- result.map(session.undo())
            #(plan, session.data)
          }
          Error(fault) -> Error(fault)
        }
      }
    }
  }
  // A load on a store that is checked, which may not write a row.
  let loaded = fn(session: p.Session(mode), data, command) {
    use before <- result.try(session.written())
    use loaded <- result.try(port.load(over, data, command))
    use after <- result.try(session.written())
    case after == before {
      True -> Ok(loaded)
      False -> Error(p.load_wrote)
    }
  }
  let run = fn(session: p.Session(mode), input: Input, check) {
    use command <- result.try(decode(ep.command, input.body, "command", ep.id))
    let moved = check && owner(ep, input.body) != Ok(input.owner)
    use _ <- result.try(case moved {
      True -> changed("key", ep.id)
      False -> Ok(Nil)
    })
    use #(#(state, facts), locked) <- result.try(case check {
      True -> loaded(session, session.data, command)
      False -> port.load(over, session.data, command)
    })
    use locked <- result.try(case check {
      True -> session.unwritten(locked) |> result.replace(None)
      False -> Ok(Some(locked))
    })
    use plan <- result.try(plan(state, facts, command, input, check))
    use #(plan, data) <- result.try(save(session, plan, locked))
    use _ <- result.try(case plan.step {
      Some(step) if check -> {
        use <- session.trial
        use #(#(again, _), _) <- result.try(loaded(session, data, command))
        case again == step.after {
          True -> Ok(Nil)
          False ->
            Error(error.Port(
              "the state loaded after the save is not the evolved state",
            ))
        }
      }
      _ -> Ok(Nil)
    })
    use turn <- result.map(turn(state, facts, plan, input, locked))
    #(turn, data)
  }
  let rerun = fn(input: Input, kept: ledger.Kept) {
    case recorded {
      Some(codecs) -> {
        use <- bool.guard(formats(codecs) != kept.formats, Ok(None))
        use command <- result.try(decode(
          ep.command,
          input.body,
          "command",
          ep.id,
        ))
        use state <- result.try(decode(codecs.0, kept.state, "state", ep.id))
        use facts <- result.try(decode(codecs.1, kept.facts, "facts", ep.id))
        use plan <- result.try(plan(state, facts, command, input, False))
        // Nothing is saved here, so the record says what broke. Rules that do
        // not name it any more accept the change, which differs from the record.
        use plan <- result.try(
          option.to_result(kept.broken, Nil)
          |> result.try(instead(plan, _))
          |> result.unwrap(Ok(plan)),
        )
        result.map(turn(state, facts, plan, input, None), Some)
      }
      None -> Ok(None)
    }
  }
  let reads = fn(reply) {
    case reply {
      p.Yes(body) ->
        decode(ep.answer, body, "answer", ep.id) |> result.replace(Nil)
      p.No(body) ->
        decode(ep.reason, body, "refusal", ep.id) |> result.replace(Nil)
      p.Later -> Ok(Nil)
    }
  }
  Member(ep.id, owner(ep, _), run, rerun, describe(ep, _), reads, None)
}

fn shown(c: Codec(t), body: String, what: String, of: Identity) -> String {
  decode(c, body, what, of)
  |> result.map(string.inspect)
  |> result.unwrap(body)
}

/// A turn's command and outcome as a person reads them, for a trace.
fn describe(ep: Endpoint(c, a, r), saved: p.Saved) -> #(String, String) {
  let outcome = case p.reply(saved) {
    Ok(p.Yes(body)) -> "accepted " <> shown(ep.answer, body, "answer", ep.id)
    Ok(p.No(body)) -> "refused " <> shown(ep.reason, body, "refusal", ep.id)
    Ok(p.Later) -> "owed"
    Error(_) -> saved.result
  }
  #(shown(ep.command, saved.message.body, "command", ep.id), outcome)
}

fn formats(codecs: #(Codec(s), Codec(f))) -> String {
  ledger.digest(coding.pack(coding.format(codecs.0), coding.format(codecs.1)))
}

fn evidence(
  of: Identity,
  codecs: #(Codec(s), Codec(f)),
  state: s,
  facts: f,
  next: Option(s),
) -> Result(ledger.Evidence, Fault) {
  use state <- result.try(checked(codecs.0, state, "state", of))
  use facts <- result.try(checked(codecs.1, facts, "facts", of))
  use after <- result.map(case next {
    None -> Ok(None)
    Some(next) -> result.map(checked(codecs.0, next, "state", of), Some)
  })
  ledger.Evidence(formats(codecs), state, facts, after)
}

/// Why `build` refused a declaration, in the engine's own terms.
pub type Rejection {
  Duplicate(String)
  InvalidName(String)
  ForeignDeclaration(String)
  Empty
  Undefined(String)
}

pub opaque type Program(mode) {
  Program(
    schema: p.Schema,
    members: List(Member(mode)),
    timers: List(Timer),
    rules: Int,
  )
}

fn valid_name(s: String) -> Bool {
  let chars = string.to_graphemes(s)
  let letters = string.to_graphemes("abcdefghijklmnopqrstuvwxyz")
  let others = string.to_graphemes("0123456789_")
  case chars {
    [h, ..rest] ->
      string.code_unit_size(s) <= 40
      && list.contains(letters, h)
      && !string.starts_with(s, "pg_")
      && !string.starts_with(s, "shire_")
      && s != "public"
      && s != "information_schema"
      && list.all(rest, fn(c) {
        list.contains(letters, c) || list.contains(others, c)
      })
    [] -> False
  }
}

fn names(items: List(String)) -> Result(Nil, Rejection) {
  use _ <- result.map(
    list.try_fold(items, [], fn(seen, name) {
      case valid_name(name), list.contains(seen, name) {
        False, _ -> Error(InvalidName(name))
        _, True -> Error(Duplicate(name))
        _, _ -> Ok([name, ..seen])
      }
    }),
  )
  Nil
}

/// A name is a part of the slot of each pending deadline, so only what no slot
/// can hold is refused.
fn deadlines(
  timers: List(Timer),
  addresses: List(Identity),
) -> Result(Nil, Rejection) {
  use _ <- result.map(
    list.try_fold(timers, [], fn(seen, timer: Timer) {
      let key = #(timer.by, timer.name)
      use <- bool.guard(
        timer.name == "" || !p.bounded(timer.name),
        Error(InvalidName(called(timer))),
      )
      use <- bool.guard(
        !list.contains(addresses, timer.by)
          || !list.contains(addresses, timer.to),
        Error(ForeignDeclaration(called(timer))),
      )
      case list.contains(seen, key) {
        True -> Error(Duplicate(called(timer)))
        False -> Ok([key, ..seen])
      }
    }),
  )
  Nil
}

pub fn build(builder: Builder(root, mode)) -> Result(Program(mode), Rejection) {
  let members = list.reverse(builder.members)
  let addresses = list.reverse(builder.addresses)
  use _ <- result.try(names([builder.name]))
  use _ <- result.try(names(list.map(addresses, fn(a) { a.name })))
  use _ <- result.try(names(list.map(members, fn(m) { m.id.name })))
  // A workflow over an address declared elsewhere: another context, or a
  // builder this one was not derived from.
  let foreign = list.find(members, fn(m) { !list.contains(addresses, m.id) })
  let undefined =
    list.find(addresses, fn(a) { !list.any(members, fn(m) { m.id == a }) })
  use _ <- result.try(deadlines(list.reverse(builder.timers), addresses))
  case members, foreign, undefined {
    [], _, Error(Nil) -> Error(Empty)
    _, Ok(m), _ -> Error(ForeignDeclaration(m.id.name))
    _, _, Ok(a) -> Error(Undefined(a.name))
    _, _, _ -> {
      let contracts = list.map(members, fn(m) { #(m.id.name, m.id.shape) })
      let schema = p.Schema(builder.name, contracts, builder.revision)
      Ok(Program(schema, members, builder.timers, builder.rules))
    }
  }
}

// A memory store carries its own clock and the application's data;
// PostgreSQL stamps each turn, and `data` wraps its connection for a port.
type Database(mode) {
  Snapshot(mem.State, clock: Int, data: mode)
  Pool(pog.Connection, data: fn(pog.Connection) -> mode)
}

pub opaque type Store(mode) {
  Store(
    program: Program(mode),
    db: Database(mode),
    lineage: Reference,
    sinks: dict.Dict(String, Sink(mode)),
    /// The other contexts of request links, each as a store that takes only
    /// the replies they owe this one.
    returns: List(Store(mode)),
    /// The queues that this store takes work from, if not all that it serves.
    only: Option(List(String)),
    checked: Bool,
    pace: sql.Pace,
    places: Int,
    observer: Option(meter.Observer),
    /// What a store that was not opened checks at its first call.
    first: Option(First),
  )
}

/// `done` is raised once the whole of `schema` was found in order.
type First {
  First(done: Flag, schema: p.Schema)
}

type Flag

@external(erlang, "shire_ffi", "flag")
fn flag() -> Flag

@external(erlang, "shire_ffi", "raise_flag")
fn raise_flag(flag: Flag) -> Nil

@external(erlang, "shire_ffi", "raised")
fn raised(flag: Flag) -> Bool

/// Check what `open` checks, unless it was done, within the call that needs
/// it. One caller looks and the others wait for it: after a failure the next
/// one looks again.
fn opened(store: Store(mode), call: sql.Call) -> Result(Nil, Fault) {
  case store.first {
    None -> Ok(Nil)
    Some(First(done:, schema:)) -> {
      use <- bool.guard(raised(done), Ok(Nil))
      // No instance has this name.
      use <- sql.instance(call, "")
      use <- bool.guard(raised(done), Ok(Nil))
      sql.verify(sql.Call(..call, schema:))
      |> result.map(fn(_) { raise_flag(done) })
    }
  }
}

/// Twice what one attempt may take, so a turn that is too slow by itself is
/// told apart from one that waited.
const usual = sql.Pace(10_000, 0, None)

pub fn within(store: Store(Postgres), ms: Int) -> Store(Postgres) {
  Store(..store, pace: sql.within(ms))
}

/// Admission takes 256 callers of a context, so more places would stay empty.
pub fn places(store: Store(Postgres), most: Int) -> Store(Postgres) {
  Store(..store, places: int.clamp(most, min: 1, max: 256))
}

/// The same store for a worker, whatever its owner's callers accept.
pub fn working(store: Store(Postgres)) -> Store(Postgres) {
  Store(..store, pace: sql.worker)
}

pub fn observed(
  store: Store(Postgres),
  name: process.Name(telemetry.Message),
) -> Store(Postgres) {
  Store(..store, observer: Some(meter.observer(name)))
}

/// Tell the observer of something that is not a call.
pub fn report(store: Store(mode), event: fn(String) -> telemetry.Event) -> Nil {
  meter.report(store.observer, event(store.program.schema.name))
}

/// One call on PostgreSQL: its time starts here, and its event is sent when
/// it ends.
fn call(
  store: Store(mode),
  pool: pog.Connection,
  what: fn(Option(Int)) -> telemetry.Call,
  ending: fn(a) -> telemetry.Ending,
  run: fn(sql.Call) -> Result(a, Fault),
) -> Result(a, Fault) {
  let schema = store.program.schema
  use spent <- meter.run(store.observer, schema.name, what, ending)
  let call =
    sql.Call(..sql.call(pool, schema, store.pace, spent), places: store.places)
  use _ <- result.try(opened(store, call))
  run(call)
}

fn upkeep(
  store: Store(mode),
  pool: pog.Connection,
  run: fn(sql.Call) -> Result(a, Fault),
) -> Result(a, Fault) {
  call(store, pool, fn(_) { telemetry.Upkeep }, fn(_) { telemetry.Done }, run)
}

/// A call before there is a store to report it.
fn unreported(pool: pog.Connection, schema: p.Schema) -> sql.Call {
  sql.call(pool, schema, usual, meter.new(False))
}

/// Where a submission or a delivery runs its turn.
type Place(mode) {
  InMemory(mem.State, clock: Int, data: mode)
  On(sql.Call, data: fn(pog.Connection) -> mode)
}

/// Everything that a submission or a delivery does. On PostgreSQL it is one
/// call, also if it fails before its first transaction.
fn turn(
  store: Store(mode),
  what: fn(Option(Int)) -> telemetry.Call,
  run: fn(Place(mode)) -> Result(#(Store(mode), p.Saved), Fault),
) -> Result(#(Store(mode), p.Saved), Fault) {
  case store.db {
    Snapshot(state, clock, data) -> run(InMemory(state, clock, data))
    Pool(pool, data) -> {
      use call <- call(store, pool, what, ended)
      run(On(call, data))
    }
  }
}

fn ended(turned: #(Store(mode), p.Saved)) -> telemetry.Ending {
  case p.reply({ turned.1 }) {
    Ok(p.Yes(_)) -> telemetry.Accepted
    Ok(p.Later) -> telemetry.Owed
    Ok(p.No(_)) ->
      case ledger.broken({ turned.1 }.trace) {
        None -> telemetry.Refused
        Some(constraint) -> meter.refused_by(constraint)
      }
    Error(_) -> telemetry.Failed("corrupt")
  }
}

/// A memory store starts at time 0. Move its clock with `set_time`.
pub fn memory(program: Program(Memory(db)), db: db) -> Store(Memory(db)) {
  let start = Snapshot(mem.empty(), 0, port.Memory(db))
  Store(
    program,
    start,
    reference.new(),
    dict.new(),
    [],
    None,
    False,
    usual,
    sql.usual_places,
    None,
    None,
  )
}

/// The application's value after the turns so far.
pub fn data(store: Store(Memory(db))) -> db {
  // Only `memory` makes a store of this type.
  let assert Snapshot(_, _, port.Memory(db)) = store.db
  db
}

/// Load again after each save.
pub fn check_saves(store: Store(mode)) -> Store(mode) {
  Store(..store, checked: True)
}

/// Set a memory store's clock. Time never runs backwards: an earlier time
/// than the store's clock, or one outside 0..2^63-1, is `Invalid("time")`.
/// A PostgreSQL store has no settable clock; the database stamps each turn.
pub fn set_time(
  store: Store(Memory(db)),
  now: Int,
) -> Result(Store(Memory(db)), Fault) {
  case store.db {
    Snapshot(state, clock, data) if now >= clock ->
      case p.time_ok(now) {
        True -> Ok(Store(..store, db: Snapshot(state, now, data)))
        False -> Error(error.Invalid("time"))
      }
    _ -> Error(error.Invalid("time"))
  }
}

/// The store's time: a memory store's clock, or the database clock in Unix
/// milliseconds.
pub fn now(store: Store(mode)) -> Result(Int, Fault) {
  case store.db {
    Snapshot(_, clock, _) -> Ok(clock)
    Pool(pool, _) -> {
      use call <- upkeep(store, pool)
      sql.stamped(call, fn(_, now) { Ok(now) })
    }
  }
}

pub opaque type Ticket {
  Ticket(context: String, lineage: Reference, work: p.Work)
}

pub fn due(ticket: Ticket) -> Int {
  ticket.work.due
}

pub fn destination(ticket: Ticket) -> String {
  ticket.work.message.target
}

pub fn work_id(ticket: Ticket) -> String {
  ticket.work.id
}

/// Which of two items `poll` gives first.
pub fn in_queue(one: Ticket, other: Ticket) -> order.Order {
  int.compare(one.work.due, other.work.due)
  |> order.break_tie(string.compare(one.work.id, other.work.id))
}

/// What a ticket's delivery may wait for: the workflow instance it is addressed
/// to, or the one that the other context of a link would serve. An error when
/// its destination or payload cannot be read. Runs the command's decoder, a
/// link's mapping and the key function, which can raise.
pub fn lane_of(store: Store(mode), ticket: Ticket) -> Result(String, Nil) {
  let p.Envelope(target, body) = ticket.work.message
  let owner = {
    use member <- result.try(resolve(store.program, target))
    member.owner(body)
  }
  case dict.get(store.sinks, target) {
    Error(Nil) -> owner
    Ok(sink) -> {
      use owner <- result.try(owner)
      sink.lane(ticket.work) |> result.map(coding.pack(owner, _))
    }
  }
  |> result.replace_error(Nil)
}

/// Return a bounded page, oldest due time first. A ticket is tied to
/// this open store. Fetch again after reopening a persistent store.
pub fn ready(store: Store(mode), limit: Int) -> Result(List(Ticket), Fault) {
  case limit > 0 && limit <= 1000 {
    False -> Error(error.Invalid("ready"))
    True -> {
      use rows <- result.map(case store.db {
        Snapshot(state, clock, _) -> Ok(mem.due(state, clock, limit))
        Pool(pool, _) -> {
          use call <- upkeep(store, pool)
          use tx, now <- sql.stamped(call)
          pg.due(tx, machines(store), now, limit, False)
        }
      })
      list.map(rows, Ticket(store.program.schema.name, store.lineage, _))
    }
  }
}

/// Pending work due at any time, oldest first: what a schedule can reach by
/// advancing a memory store's clock, or what a test can try to deliver
/// early, also what follows another item. Paused PostgreSQL work is left out.
pub fn upcoming(store: Store(mode), limit: Int) -> Result(List(Ticket), Fault) {
  let end = 9_223_372_036_854_775_807
  use rows <- result.map(case store.db {
    Snapshot(state, _, _) -> Ok(list.take(mem.pending(state), limit))
    Pool(pool, _) -> {
      use call <- upkeep(store, pool)
      use tx <- sql.serial(call)
      pg.due(tx, machines(store), end, limit, True)
    }
  })
  list.map(rows, Ticket(store.program.schema.name, store.lineage, _))
}

/// All pending work of a memory store, due at any time.
pub fn pending(store: Store(Memory(db))) -> List(Ticket) {
  let assert Snapshot(state, ..) = store.db
  mem.pending(state)
  |> list.map(Ticket(store.program.schema.name, store.lineage, _))
}

/// Whom a store serves, and the names of their queues.
pub type Served {
  Workflows(queues: List(String))
  AnOutlet(queue: String)
  AnEvent(queue: String)
  /// A subscriber that this process has a link for.
  ASubscriber(event: String, name: String, queue: String)
}

/// Do to the queue of a memory store what an operator did to PostgreSQL's: give
/// what becomes of each item, or an error for one that is deleted.
pub fn requeue(
  store: Store(Memory(db)),
  with: fn(p.Work) -> Result(p.Work, Nil),
) -> Store(Memory(db)) {
  let assert Snapshot(state, clock, data) = store.db
  Store(..store, db: Snapshot(mem.requeue(state, with), clock, data))
}

/// Everything that a store serves. What is polled, what has a loop of its own
/// and what an operator is told all follow from this list.
pub fn served(store: Store(mode)) -> List(Served) {
  let of = fn(kind) {
    list.filter(store.program.members, fn(m) { m.id.kind == kind })
    |> list.map(fn(m) { m.id.name })
  }
  let subscribers = {
    use queue <- list.filter_map(dict.keys(store.sinks))
    case p.target(queue) {
      p.Copies(event, name) -> Ok(ASubscriber(event, name, queue))
      p.Declared(_) | p.Replies -> Error(Nil)
    }
  }
  [
    [Workflows(of(Decides))],
    list.map(of(Forwards), AnOutlet),
    list.map(of(Copies), AnEvent),
    subscribers,
  ]
  |> list.flatten
}

fn machines(store: Store(mode)) -> List(String) {
  use <- option.lazy_unwrap(store.only)
  list.flat_map(served(store), queues_of)
}

pub fn queues_of(served: Served) -> List(String) {
  case served {
    Workflows(queues) -> queues
    AnOutlet(queue) | AnEvent(queue) | ASubscriber(queue:, ..) -> [queue]
  }
}

fn resolve(
  program: Program(mode),
  name: String,
) -> Result(Member(mode), Fault) {
  let found = fn(name) {
    list.find(program.members, fn(m) { m.id.name == name })
  }
  case p.target(name) {
    p.Replies -> Ok(answering(name))
    p.Declared(name) -> found(name)
    // Any subscriber's, also one that this process has no link for.
    p.Copies(event, subscriber) -> {
      use member <- result.try(found(event))
      use copy <- result.map(option.to_result(member.copy, Nil))
      copy(subscriber)
    }
  }
  |> result.replace_error(error.Mismatch(name))
}

/// The subscribers of an event that this process has linked.
fn linked(store: Store(mode), event: Identity) -> List(String) {
  use <- bool.guard(event.kind != Copies, [])
  use queue <- list.filter_map(dict.keys(store.sinks))
  case p.target(queue) {
    p.Copies(name, subscriber) if name == event.name -> Ok(subscriber)
    _ -> Error(Nil)
  }
}

fn attempt(
  store: Store(mode),
  member: Member(mode),
  dispatch: p.Dispatch,
  session: p.Session(mode),
) -> Result(p.Attempt(mode), Fault) {
  use previous <- result.try(session.receipt())
  case previous {
    Some(e) -> {
      use <- bool.guard(!p.repeats(dispatch, e), Error(error.ReusedId))
      // An item can be queued again after its turn: its sender was forgotten and
      // ran again. The turn that is known stands for it, so the item goes.
      case option.map(p.source(dispatch.cause), session.take) {
        None
        | Some(Ok(Nil))
        | Some(Error(error.Obsolete))
        | Some(Error(error.TooEarly)) -> Ok(p.Replay(e))
        Some(Error(fault)) -> Error(fault)
      }
    }
    None -> {
      use refused <- result.try(case dispatch.cause {
        p.Asked(..) -> Ok(False)
        // The receipt was erased and forgotten since. The next delivery calls.
        p.Item(_, p.Known) -> Error(error.Busy)
        p.Item(work, handed) ->
          session.take(work) |> result.replace(handed == p.Refused)
      })
      let input =
        Input(
          ..input(
            store.program,
            dispatch.id,
            dispatch.owner,
            session.now,
            dispatch.command,
            session.origin,
          ),
          linked: linked(store, member.id),
          refused:,
          depth: p.depth(dispatch.cause),
        )
      use #(turn, data) <- result.map(member.run(session, input, store.checked))
      let receipt =
        p.receipt(
          dispatch.id,
          dispatch.owner,
          dispatch.command,
          session.now,
          turn.reply,
          turn.trace,
        )
      let sent = option.map(p.over(dispatch.cause), fn(over) { over.sent })
      p.Commit(p.Saved(..receipt, sent:), turn.actions, data, turn.locked)
    }
  }
}

fn input(
  program: Program(mode),
  id: String,
  owner: String,
  now: Int,
  message: p.Envelope,
  origin: String,
) -> Input {
  let known = list.map(program.members, fn(m) { m.id })
  Input(
    id,
    owner,
    now,
    message.body,
    known,
    program.timers,
    program.schema.revision,
    program.rules,
    origin,
    [],
    False,
    0,
  )
}

fn execute(
  store: Store(mode),
  on: Place(mode),
  member: Member(mode),
  id: String,
  message: p.Envelope,
  cause: p.Cause,
) -> Result(#(Store(mode), p.Saved), Fault) {
  use owner <- result.try(member.owner(message.body))
  let dispatch = p.Dispatch(id, owner, message, cause)
  let run = attempt(store, member, dispatch, _)
  case on {
    On(call, data) -> {
      use e <- result.map(pg.transact(call, dispatch, data, run))
      #(store, e)
    }
    InMemory(state, clock, data) -> {
      use #(state, data, entry) <- result.map(mem.transact(
        state,
        data,
        dispatch,
        clock,
        run,
      ))
      #(Store(..store, db: Snapshot(state, clock, data)), entry)
    }
  }
}

/// Idempotency is scoped to the whole context. The same ID with a different
/// command or destination fails even if the two endpoints share a key.
/// Returns the recorded turn, which holds the answer or refusal as the
/// endpoint's encoded text.
pub fn submit(
  store: Store(mode),
  id: String,
  ep: Endpoint(c, a, r),
  command: c,
) -> Result(#(Store(mode), p.Saved), Fault) {
  use on <- turn(store, fn(_) { telemetry.Submit(ep.id.name) })
  use m <- result.try(resolve(store.program, ep.id.name))
  case m.id == ep.id, id != "" && p.bounded(id) {
    False, _ -> Error(error.Mismatch(ep.id.name))
    _, False -> Error(error.Invalid("message id"))
    True, True -> {
      use body <- result.try(checked(ep.command, command, "command", ep.id))
      let message = p.Envelope(ep.id.name, body)
      execute(store, on, m, "input:" <> id, message, p.Asked(0, None))
    }
  }
}

/// `submit` for a command that is text already, with what it comes from.
pub fn accept(
  store: Store(mode),
  id: String,
  message: Message,
  cause: p.Cause,
) -> Result(#(Store(mode), p.Saved), Fault) {
  let name = message.to.name
  use on <- turn(store, fn(_) { telemetry.Submit(name) })
  use m <- result.try(resolve(store.program, name))
  case m.id == message.to, id != "" && p.bounded(id) {
    False, _ -> Error(error.Mismatch(name))
    _, False -> Error(error.Invalid("message id"))
    True, True -> {
      let message = p.Envelope(name, message.body)
      execute(store, on, m, "input:" <> id, message, cause)
    }
  }
}

/// Consuming a queued message is part of its receiver's turn. Redelivery
/// of an already committed ticket reuses its receipt and returns the
/// turn recorded first.
pub fn deliver(
  store: Store(mode),
  ticket: Ticket,
) -> Result(#(Store(mode), p.Saved), Fault) {
  let work = ticket.work
  use on <- turn(store, fn(now) {
    let late = {
      use now <- option.map(now)
      duration.milliseconds(now - work.due)
    }
    telemetry.Deliver(p.label(work.message.target), work.id, late)
  })
  // PostgreSQL refuses early work against the stamped time in the turn.
  let early = case on {
    InMemory(_, clock, _) -> clock < work.due
    On(..) -> False
  }
  case ticket.lineage == store.lineage, early {
    False, _ -> Error(error.Mismatch(ticket.context))
    _, True -> Error(error.TooEarly)
    True, False -> {
      use _ <- result.try(its_turn(on, work))
      use m <- result.try(resolve(store.program, work.message.target))
      use #(on, handed) <- result.try(case m.id.kind, on {
        Decides, _ | Copies, _ -> Ok(#(on, p.Taken))
        Forwards, On(call, data) -> {
          use #(call, handed) <- result.map(forward(store, call, work))
          #(On(call, data), handed)
        }
        // A memory store has no receivers.
        Forwards, InMemory(..) -> Error(error.Unbound(m.id.name))
      })
      use #(store, saved) <- result.map(execute(
        store,
        on,
        m,
        work.id,
        work.message,
        p.Item(work, handed),
      ))
      case m.id.kind == Copies && saved.detail == unheard {
        True ->
          report(store, telemetry.Unheard(_, event: m.id.name, work: work.id))
        False -> Nil
      }
      #(store, saved)
    }
  }
}

/// Whether an item may go: no chain without a wait led to it that is too long,
/// and nothing that it follows is in the queue.
///
/// PostgreSQL is asked in a transaction before the turn's. What was gone then
/// stays gone, because all of a line is queued by one turn. And a turn that
/// asked for itself would have a tracked read of a part of the queue that other
/// turns write.
fn its_turn(on: Place(mode), work: p.Work) -> Result(Nil, Fault) {
  use <- bool.guard(work.depth > p.longest_chain, Error(error.LongChain))
  use <- bool.guard(!p.follows(work), Ok(Nil))
  use waits <- result.try(case on {
    InMemory(state, ..) -> Ok(mem.waits(state, work))
    On(call, _) -> sql.aside(call, pg.waits(_, work))
  })
  case waits {
    True -> Error(error.TooEarly)
    False -> Ok(Nil)
  }
}

/// How a recorded turn compares with the current rules.
pub type Replayed {
  Same
  Different
  /// The record does not hold what a comparison needs: the port was not
  /// recorded, or the turn ran at another revision, under other rules or with
  /// other formats.
  InsufficientEvidence
  Missing
}

fn find_record(
  store: Store(mode),
  id: String,
) -> Result(Option(p.Saved), Fault) {
  case store.db {
    Snapshot(s, _, _) -> Ok(mem.entry(s, id))
    Pool(pool, _) -> upkeep(store, pool, pg.receipt(_, id))
  }
}

/// What a submission's turn owed, by its message ID.
pub fn obligation(
  store: Store(mode),
  id: String,
) -> Result(Option(p.Obligation), Fault) {
  owing(store, "input:" <> id)
}

/// The same by the turn's receipt.
pub fn owing(
  store: Store(mode),
  id: String,
) -> Result(Option(p.Obligation), Fault) {
  case store.db {
    Snapshot(s, _, _) -> Ok(mem.obligation(s, id))
    Pool(pool, _) -> {
      use found <- result.try({
        use call <- upkeep(store, pool)
        sql.serial(call, pg.obligation(_, id))
      })
      case found {
        // Never owed, or erased, and only the receipt says which.
        None -> result.replace(find_record(store, id), None)
        found -> Ok(found)
      }
    }
  }
}

pub fn owes(ep: Endpoint(c, a, r), obligation: p.Obligation) -> Bool {
  string.starts_with(obligation.owner, ep.id.name <> ":")
}

/// Refuse an address of another definition.
pub fn owned(
  store: Store(mode),
  ep: Endpoint(c, a, r),
  next: fn() -> Result(b, Fault),
) -> Result(b, Fault) {
  case declares(store, ep.id) {
    True -> next()
    False -> Error(error.Mismatch(ep.id.name))
  }
}

/// The recorded turn of a submission, by its message ID.
pub fn audit(store: Store(mode), id: String) -> Result(Option(p.Saved), Fault) {
  find_record(store, "input:" <> id)
}

/// The recorded turn that consumed a work item, by its work ID.
pub fn audit_delivery(
  store: Store(mode),
  id: String,
) -> Result(Option(p.Saved), Fault) {
  case string.starts_with(id, "work:") {
    False -> Ok(None)
    True -> find_record(store, id)
  }
}

/// Erase the receipts that `about` picks by workflow and command, page by page.
/// Gives how many, what is not finished, and the workflows that `about` could
/// not read. Pending work is looked at first: what leaves it afterwards is a
/// receipt that the second half finds.
pub fn erase(
  store: Store(Postgres),
  about: fn(String, String, Int) -> Result(Bool, Nil),
) -> Result(#(Int, List(String), List(String)), Fault) {
  case store.db {
    Snapshot(..) -> Error(error.Mismatch("postgres"))
    Pool(pool, _) -> {
      // The application's function: one that raises could not read it.
      let picked = fn(workflow, command, time) {
        protect(fn() { about(workflow, command, time) }) |> result.flatten
      }
      // One that has read the person would bring them back after this.
      use _ <- result.try(case events(store) {
        [] -> Ok(Nil)
        _ -> upkeep(store, pool, sql.after_imports)
      })
      use seen <- result.try(erase_pending(store, pool, picked, "", #([], [])))
      use #(erased, #(waiting, unread)) <- result.map(
        erase_recorded(store, pool, picked, #(0, ""), #(0, seen), []),
      )
      #(erased, list.reverse(waiting), list.reverse(unread))
    }
  }
}

/// Whether this process has a receiver for what is in this queue.
pub fn has_link(store: Store(mode), queue: String) -> Bool {
  dict.has_key(store.sinks, queue)
}

/// The names of the events that the definition declares.
pub fn events(store: Store(mode)) -> List(String) {
  use one <- list.filter_map(served(store))
  case one {
    AnEvent(name) -> Ok(name)
    Workflows(_) | AnOutlet(_) | ASubscriber(..) -> Error(Nil)
  }
}

/// The name that `about` is asked with. A copy has that of its event, so that
/// another subscriber asks for nothing new.
fn asked_as(queue: String) -> String {
  case p.target(queue) {
    p.Copies(event, _) -> event
    p.Declared(_) | p.Replies -> queue
  }
}

fn noted(unread: List(String), workflow: String) -> List(String) {
  case list.contains(unread, workflow) {
    True -> unread
    False -> [workflow, ..unread]
  }
}

fn erase_pending(
  store: Store(Postgres),
  pool: pog.Connection,
  about: fn(String, String, Int) -> Result(Bool, Nil),
  after: String,
  seen: #(List(String), List(String)),
) -> Result(#(List(String), List(String)), Fault) {
  use page <- result.try(upkeep(store, pool, sql.waiting(_, after)))
  let seen =
    list.fold(page, seen, fn(seen, item) {
      let #(id, workflow, command, due) = item
      // A reply waits for its request, which the receipts name.
      use <- bool.guard(p.target(workflow) == p.Replies, seen)
      let workflow = asked_as(workflow)
      case about(workflow, command, due) {
        Ok(False) -> seen
        Ok(True) -> #([id, ..seen.0], seen.1)
        Error(Nil) -> #(seen.0, noted(seen.1, workflow))
      }
    })
  case list.last(page) {
    Ok(#(id, _, _, _)) -> erase_pending(store, pool, about, id, seen)
    Error(Nil) -> Ok(seen)
  }
}

/// `refused` is what was chosen from this page the last time, if some of it was
/// left over.
fn erase_recorded(
  store: Store(Postgres),
  pool: pog.Connection,
  about: fn(String, String, Int) -> Result(Bool, Nil),
  after: #(Int, String),
  seen: #(Int, #(List(String), List(String))),
  refused: List(queries.RecordedRow),
) -> Result(#(Int, #(List(String), List(String))), Fault) {
  use page <- result.try({
    use call <- upkeep(store, pool)
    use tx <- sql.aside(call)
    sql.rows(tx, queries.recorded(_, after.0, after.1, outward_from(store)))
  })
  let #(chosen, waiting, unread) =
    list.fold(page, #([], seen.1.0, seen.1.1), fn(seen, row) {
      let #(chosen, waiting, unread) = seen
      let workflow = asked_as(row.machine)
      case about(workflow, row.command, row.moment), row.waiting {
        Ok(False), _ -> seen
        Ok(True), Some(id) -> #(chosen, [id, ..waiting], unread)
        Ok(True), None -> #([row, ..chosen], waiting, unread)
        Error(Nil), _ -> #(chosen, waiting, noted(unread, workflow))
      }
    })
  use erased <- result.try(case chosen {
    [] -> Ok([])
    _ -> {
      use call <- upkeep(store, pool)
      use tx <- sql.aside(call)
      sql.rows(tx, queries.erase(
        _,
        list.map(chosen, fn(row) { row.id }),
        list.map(chosen, fn(row) { row.machine }),
        list.map(chosen, fn(row) { row.command }),
        list.map(chosen, fn(row) { row.moment }),
        outward_from(store),
      ))
    }
  })
  let total = seen.0 + list.length(erased)
  // Since the page was read another receipt can have come under an ID, or one
  // that waits. `about` has not judged it, so it hears of the page again.
  let changed = list.count(erased, fn(row) { row.chosen }) < list.length(chosen)
  case list.last(page) {
    // Nothing changed, and it was left over again: it never ends.
    _ if changed && chosen == refused ->
      Error(error.Internal("a receipt that waits for nothing was not erased"))
    _ if changed ->
      erase_recorded(store, pool, about, after, #(total, seen.1), chosen)
    Ok(row) -> {
      let seen = #(total, #(waiting, unread))
      erase_recorded(store, pool, about, #(row.shard, row.id), seen, [])
    }
    Error(Nil) -> Ok(seen)
  }
}

/// Compare the current rules with the recorded turn. No live row is read,
/// and no effects are delivered.
pub fn replay(store: Store(mode), id: String) -> Result(Replayed, Fault) {
  check_record(store, "input:" <> id)
}

pub fn replay_delivery(
  store: Store(mode),
  id: String,
) -> Result(Replayed, Fault) {
  case string.starts_with(id, "work:") {
    True -> check_record(store, id)
    False -> Ok(Missing)
  }
}

fn check_record(store: Store(mode), id: String) -> Result(Replayed, Fault) {
  use stored <- result.try(find_record(store, id))
  case stored {
    None -> Ok(Missing)
    Some(e) if e.trace == "null" -> Error(error.TraceExpired)
    Some(e) -> reproduce(store.program, e)
  }
}

fn reproduce(program: Program(mode), e: p.Saved) -> Result(Replayed, Fault) {
  case decide_again(program, e) {
    // The current definition lacks the workflow, or something it named.
    Error(error.Mismatch(_)) -> Ok(Different)
    replayed -> replayed
  }
}

fn decide_again(program: Program(mode), e: p.Saved) -> Result(Replayed, Fault) {
  use kept <- result.try(ledger.kept(e.trace))
  case kept {
    // Another revision or number of the rules may rightly decide differently,
    // and another revision may lack the workflow or read its command in
    // another format.
    Some(kept)
      if kept.revision == program.schema.revision && kept.rules == program.rules
    -> {
      use member <- result.try(resolve(program, e.message.target))
      use owner <- result.try(member.owner(e.message.body))
      let input = input(program, e.id, owner, e.time, e.message, kept.origin)
      use turn <- result.try(member.rerun(input, kept))
      let same = fn(turn: Turn) {
        let again =
          p.receipt(e.id, owner, e.message, e.time, turn.reply, turn.trace)
        p.Saved(..again, sent: e.sent) == e
      }
      case option.map(turn, same) {
        None -> Ok(InsufficientEvidence)
        Some(True) -> Ok(Same)
        // The rules differ from a record only if there is one.
        Some(False) -> legible(program, member, e) |> result.replace(Different)
      }
    }
    _ -> Ok(InsufficientEvidence)
  }
}

/// Whether everything that this turn came to can still be read: its reply, and
/// its state after and effects.
fn legible(
  program: Program(mode),
  member: Member(mode),
  e: p.Saved,
) -> Result(Nil, Fault) {
  use reply <- result.try(p.reply(e))
  use <- bool.guard(
    p.written(reply) != #(e.result, e.detail),
    Error(error.Corrupt("receipt")),
  )
  use _ <- result.try(member.reads(reply))
  use effects <- result.try(ledger.effects(e.trace))
  use effect <- list.try_each(effects)
  case effect {
    p.Settle(reply) -> member.reads(reply)
    p.Cancel(_) -> Ok(Nil)
    p.Queue(work) | p.Announce(work) | p.Copy(work) ->
      case resolve(program, work.message.target) {
        // A key that is refused now, or a workflow that is gone, is a change of
        // the definition.
        Ok(to) ->
          case to.owner(work.message.body) {
            Error(error.Corrupt(_) as fault) -> Error(fault)
            _ -> Ok(Nil)
          }
        Error(_) -> Ok(Nil)
      }
  }
}

pub fn open(
  program: Program(Postgres),
  name: process.Name(pog.Message),
) -> Result(Store(Postgres), Fault) {
  let pool = pog.named_connection(name)
  use _ <- result.map(sql.verify(unreported(pool, program.schema)))
  let db = Pool(pool, port.Postgres)
  Store(..opening(program, db), first: None)
}

/// A store that is opened by its first call.
pub fn unopened(
  program: Program(Postgres),
  name: process.Name(pog.Message),
) -> Store(Postgres) {
  let db = Pool(pog.named_connection(name), port.Postgres)
  Store(..opening(program, db), first: Some(First(flag(), program.schema)))
}

fn opening(
  program: Program(Postgres),
  db: Database(Postgres),
) -> Store(Postgres) {
  let lineage = reference.new()
  Store(
    program,
    db,
    lineage,
    dict.new(),
    [],
    None,
    False,
    usual,
    sql.usual_places,
    None,
    None,
  )
}

/// Open the store now, if that was left to its first call.
pub fn prepared(store: Store(Postgres)) -> Result(Nil, Fault) {
  case store.db, store.first {
    Pool(pool, _), Some(_) -> upkeep(store, pool, fn(_) { Ok(Nil) })
    _, _ -> Ok(Nil)
  }
}

/// What differs between a definition and the database it is asked about.
pub type Difference {
  Tables
  Revision(database: Int)
  Formats(workflow: String)
  Unread(id: String, workflow: String)
  Decided(id: String, workflow: String, replayed: Replayed)
}

/// The differences, and how many of the latest `turns` receipts this
/// definition decided again.
pub fn compare(
  program: Program(Postgres),
  name: process.Name(pog.Message),
  turns: Int,
) -> Result(#(List(Difference), Int), Fault) {
  use <- bool.guard(turns < 1 || turns > 1000, Error(error.Invalid("turns")))
  let pool = pog.named_connection(name)
  let own = program.schema.revision
  use #(installed, receipts) <- result.try(
    sql.survey(unreported(pool, program.schema), pg.latest(_, turns)),
  )
  let unread = fn() {
    use items <- result.map(unreadable(program, name))
    list.map(items, fn(item) { Unread(item.0, item.1) })
  }
  case installed {
    sql.Absent -> Ok(#([Tables], 0))
    sql.Altered ->
      // What was altered may be the pending work's own table or column.
      case unread() {
        Error(error.SchemaChanged) | Error(error.Storage("42703")) ->
          Ok(#([Tables], 0))
        found -> result.map(found, fn(unread) { #([Tables, ..unread], 0) })
      }
    sql.Installed(revision:, ..) if revision != own -> {
      use unread <- result.map(unread())
      #([Revision(revision), ..unread], 0)
    }
    sql.Installed(revision:, formats:) -> {
      use unread <- result.map(unread())
      let changed =
        list.filter_map(program.schema.contracts, fn(contract) {
          case list.key_find(formats, contract.0) {
            Ok(#(at, shape)) if at == revision && shape != contract.1 ->
              Ok(Formats(contract.0))
            _ -> Error(Nil)
          }
        })
      let #(differ, decided) = decide_all(program, receipts)
      #(list.flatten([changed, unread, differ]), decided)
    }
  }
}

/// Decide receipts again: the latest of each workflow that differs, because
/// one changed rule changes many, and how many were decided.
fn decide_all(
  program: Program(mode),
  receipts: List(p.Saved),
) -> #(List(Difference), Int) {
  let #(differ, decided) =
    list.fold(receipts, #([], 0), fn(seen, e) {
      let #(differ, decided) = seen
      let workflow = e.message.target
      let add = fn(replayed) {
        case list.key_find(differ, workflow) {
          Ok(_) -> differ
          Error(Nil) -> [
            #(workflow, Decided(e.id, workflow, replayed)),
            ..differ
          ]
        }
      }
      case again(program, e) {
        None -> seen
        Some(Same) -> #(differ, decided + 1)
        Some(Different) -> #(add(Different), decided + 1)
        Some(replayed) -> #(add(replayed), decided)
      }
    })
  #(list.reverse(differ) |> list.map(fn(pair) { pair.1 }), decided)
}

/// Decide a receipt again, or None if it says nothing about this definition:
/// it kept no evidence, ran at another revision or under other rules, or is of
/// a workflow that is gone.
fn again(program: Program(mode), e: p.Saved) -> Option(Replayed) {
  case ledger.kept(e.trace), resolve(program, e.message.target) {
    Error(_), _ -> Some(InsufficientEvidence)
    Ok(Some(kept)), Ok(_)
      if kept.revision == program.schema.revision && kept.rules == program.rules
    ->
      // This runs the application's codecs and rules, which can raise.
      case protect(fn() { reproduce(program, e) }) {
        Ok(Ok(replayed)) -> Some(replayed)
        Ok(Error(error.Corrupt(_))) -> Some(InsufficientEvidence)
        Ok(Error(_)) | Error(Nil) -> Some(Different)
      }
    _, _ -> None
  }
}

/// The pending items, of any workflow, that this definition could not take.
fn unreadable(
  program: Program(Postgres),
  name: process.Name(pog.Message),
) -> Result(List(#(String, String)), Fault) {
  unreadable_after(program, pog.named_connection(name), "", [])
}

fn unreadable_after(
  program: Program(Postgres),
  pool: pog.Connection,
  after: String,
  found: List(#(String, String)),
) -> Result(List(#(String, String)), Fault) {
  use page <- result.try(sql.waiting(unreported(pool, program.schema), after))
  let found =
    list.fold(page, found, fn(found, item) {
      let #(id, workflow, command, _) = item
      // Reading a command runs the application's codec and key function. One
      // that raises cannot read the item, as in a delivery.
      // A reply that waits here is for another context to read.
      use <- bool.guard(p.target(workflow) == p.Replies, found)
      let read =
        protect(fn() {
          use member <- result.try(resolve(program, workflow))
          member.owner(command)
        })
      case read {
        Ok(Ok(_)) -> found
        Ok(Error(_)) | Error(Nil) -> [#(id, workflow), ..found]
      }
    })
  case list.last(page) {
    Ok(#(id, _, _, _)) -> unreadable_after(program, pool, id, found)
    Error(Nil) -> Ok(list.reverse(found))
  }
}

@external(erlang, "shire_poller", "protect")
fn protect(work: fn() -> a) -> Result(a, Nil)

pub fn database(
  store: Store(Postgres),
  run: fn(sql.Tx) -> Result(a, Fault),
) -> Result(a, Fault) {
  case store.db {
    Pool(pool, _) -> upkeep(store, pool, sql.serial(_, run))
    Snapshot(_, _, _) -> Error(error.Mismatch("postgres"))
  }
}

/// Like `database`, for a look at or a repair of the whole queue: PostgreSQL
/// does not track what it reads, so no turn has to run again for it.
pub fn aside(
  store: Store(Postgres),
  run: fn(sql.Tx) -> Result(a, Fault),
) -> Result(a, Fault) {
  case store.db {
    Pool(pool, _) -> upkeep(store, pool, sql.aside(_, run))
    Snapshot(_, _, _) -> Error(error.Mismatch("postgres"))
  }
}

pub fn read(
  store: Store(Postgres),
  query: fn(port.Db(port.Reading)) -> Result(a, port.Failure),
) -> Result(a, Fault) {
  case store.db {
    Pool(pool, _) -> {
      use call <- call(store, pool, fn(_) { telemetry.Read }, fn(_) {
        telemetry.Done
      })
      use tx <- sql.snapshot(call)
      port.reading(sql.connection(tx), query)
    }
    Snapshot(_, _, _) -> Error(error.Mismatch("postgres"))
  }
}

pub opaque type Outlet(c) {
  Outlet(ep: Endpoint(c, Nil, Nil))
}

/// A message for a receiver under its ID. The call is ended at `end`.
type Offer {
  Offer(id: String, body: String, now: Int, end: Int, depth: Int)
}

type Sink(mode) {
  Sink(
    /// Make an offer from the store that delivers, and say whether the receiver
    /// took the message or refused it.
    send: fn(Store(mode), Offer) -> Result(p.Handed, Fault),
    /// What an item's delivery may wait for.
    lane: fn(p.Work) -> Result(String, Fault),
  )
}

/// The turn that consumes a reply in the context that owed it. It is no
/// workflow of the application's definition.
fn answering(name: String) -> Member(mode) {
  let #(_, ep) =
    endpoint(
      new(name),
      name,
      "reply",
      fn(_) { Ok("") },
      coding.text,
      coding.unit,
      coding.unit,
      Forwards,
    )
  route(Outlet(ep))
}

/// Declare an outlet and register the turn that forwards to it.
pub fn outlet(
  builder: Builder(r, mode),
  name: String,
  command: Codec(c),
) -> #(Builder(r, mode), Outlet(c)) {
  let #(builder, ep) =
    endpoint(
      builder,
      name,
      "outlet",
      fn(_) { Ok("") },
      command,
      coding.unit,
      coding.unit,
      Forwards,
    )
  let outlet = Outlet(ep)
  #(register(builder, route(outlet)), outlet)
}

pub fn publish(outlet: Outlet(c), command: c) -> Effect(by, kind) {
  send(outlet.ep, command)
}

/// A forwarded item's turn keeps no data. Its receipt says that the receiver
/// acknowledged it, or that the workflow at the end of the link refused it, and
/// not why: that is the other context's to keep. The trace says which it was, so
/// a replay gives the same.
fn route(outlet: Outlet(c)) -> Member(mode) {
  let ep = outlet.ep
  let formats = formats(#(coding.unit, coding.unit))
  let turn = fn(input: Input) {
    let #(reply, evidence) = case input.refused {
      True -> #(p.No(""), ledger.Evidence(formats, "", refused, None))
      False -> #(p.Yes(""), ledger.Evidence(formats, "", "", Some("")))
    }
    let Input(revision:, rules:, ..) = input
    let trace = ledger.trace(revision, rules, "", Some(evidence), [], None)
    Turn(reply, trace, [], Some(0))
  }
  let run = fn(session: p.Session(mode), input: Input, _) {
    use _ <- result.map(decode(ep.command, input.body, "command", ep.id))
    #(turn(input), session.data)
  }
  let rerun = fn(input: Input, kept: ledger.Kept) {
    use <- bool.guard(kept.formats != formats, Ok(None))
    use _ <- result.try(decode(ep.command, input.body, "command", ep.id))
    case kept.state, kept.facts {
      "", "" -> Ok(Some(turn(input)))
      "", facts if facts == refused ->
        Ok(Some(turn(Input(..input, refused: True))))
      _, _ -> Error(error.Corrupt("journal"))
    }
  }
  let reads = fn(reply) {
    case reply {
      p.Yes("") | p.No("") -> Ok(Nil)
      _ -> Error(error.Corrupt("receipt"))
    }
  }
  Member(ep.id, owner(ep, _), run, rerun, describe(ep, _), reads, None)
}

const refused = "refused"

/// The deployment's identity.
pub fn deployment(store: Store(Postgres)) -> Result(String, Fault) {
  use tx <- database(store)
  sql.deployment(tx)
}

/// A memory store that stands for the deployment of `other`, with its
/// subscriptions.
pub fn alike(
  store: Store(Memory(db)),
  other: Store(Postgres),
) -> Result(Store(Memory(db)), Fault) {
  let assert Snapshot(state, clock, data) = store.db
  let events = events(other)
  use origin <- result.try(deployment(other))
  use subscriptions <- result.map(aside(other, pg.subscriptions(_, events)))
  let state = mem.alike(state, origin, subscriptions)
  Store(..store, db: Snapshot(state, clock, data))
}

/// The same store, which also lists the copies that wait for subscribers it has
/// no link for.
pub fn with_copies(store: Store(Postgres)) -> Result(Store(Postgres), Fault) {
  use all <- result.map(aside(store, pg.subscriptions(_, events(store))))
  let queues = list.append(machines(store), list.map(all, subscription.queue))
  Store(..store, only: Some(list.unique(queues)))
}

/// Make a copied database a deployment of its own, once for each name.
pub fn detach(store: Store(Postgres), name: String) -> Result(Nil, Fault) {
  use <- bool.guard(
    name == "" || !p.bounded(name),
    Error(error.Invalid("name of the copy")),
  )
  use <- bool.guard(
    !dict.is_empty(store.sinks),
    Error(error.Invalid("detach before link and connect")),
  )
  let own =
    // The original copies an event that waits, under the same IDs.
    list.filter(store.program.members, fn(m) { m.id.kind == Decides })
    |> list.map(fn(m) { m.id.name })
  use tx <- database(store)
  pg.detach(tx, name, own)
}

pub fn connect(
  store: Store(Postgres),
  outlet: Outlet(c),
  name: fn(c) -> String,
  receiver: fn(String, c, Timestamp) -> Result(Nil, error.Declined),
) -> Result(Store(Postgres), Fault) {
  let ep = outlet.ep
  use member <- result.try(resolve(store.program, ep.id.name))
  case member.id == ep.id && !dict.has_key(store.sinks, ep.id.name) {
    False -> Error(error.Mismatch(ep.id.name))
    True -> {
      let command = decode(ep.command, _, "command", ep.id)
      let forward = fn(_, offer) {
        let Offer(id:, body:, now:, ..) = offer
        use command <- result.try(command(body))
        // An item whose name raises has a lane of its own, so its receiver
        // must not be called.
        let _ = name(command)
        // The receiver's answer stays its own: the worker never reads it
        // as a fault of this context.
        receiver(id, command, moment.timestamp(now))
        |> result.replace(p.Taken)
        |> result.map_error(error.Unacknowledged)
      }
      let lane = fn(work: p.Work) {
        command(work.message.body) |> result.map(name)
      }
      let sink = Sink(forward, lane)
      Ok(Store(..store, sinks: dict.insert(store.sinks, ep.id.name, sink)))
    }
  }
}

pub fn connected(store: Store(Postgres)) -> Bool {
  list.all(store.program.members, fn(m) {
    m.id.kind != Forwards || dict.has_key(store.sinks, m.id.name)
  })
}

/// How long a receiver may take, if the delivery has that left. A call still
/// running then is killed, and the delivery is `Unanswered`: a late answer is
/// never read, and the item is postponed and offered again under the same ID.
const receiver_ms = 5000

@external(erlang, "shire_poller", "call_within")
fn call_within(
  work: fn() -> Result(a, Fault),
  ms: Int,
) -> Result(Result(a, Fault), Nil)

@external(erlang, "shire_ffi", "clock")
fn clock() -> Int

@external(erlang, "shire_ffi", "left")
fn left(until: Int) -> Int

fn sink(store: Store(mode), name: String) -> Result(Sink(mode), Fault) {
  dict.get(store.sinks, name) |> result.replace_error(error.Unbound(name))
}

/// Call an outlet's receiver with a message, by its work ID.
fn offer(
  store: Store(mode),
  call: sql.Call,
  sink: Sink(mode),
  work: String,
  body: String,
  now: Int,
  depth: Int,
) -> Result(p.Handed, Fault) {
  let id = outward(call.schema.name, work)
  let ms = int.min(receiver_ms, left(call.until))
  let end = clock() + ms
  meter.stage(call.spent, meter.Receiver)
  let offer = Offer(id:, body:, now:, end:, depth:)
  let answer = call_within(fn() { sink.send(store, offer) }, ms)
  meter.stage(call.spent, meter.Rest)
  // Without an answer the call may have acted: the next attempt uses the same
  // ID.
  result.unwrap(answer, Error(error.Unanswered))
}

/// The first half of a delivery to an outlet: offer the message, unless its
/// receipt is there. Returns what is left of the call for the second half, and
/// what became of the message.
fn forward(
  store: Store(mode),
  call: sql.Call,
  work: p.Work,
) -> Result(#(sql.Call, p.Handed), Fault) {
  use sink <- result.try(sink(store, work.message.target))
  use #(now, found) <- result.try(pg.outgoing(call, work))
  case found, now < work.due {
    _, True -> Error(error.TooEarly)
    // Delivered before. The second half gives that receipt, or refuses an item
    // that has its ID and another message.
    pg.Delivered, False -> Ok(#(call, p.Known))
    pg.Waiting, False -> {
      let body = work.message.body
      use handed <- result.map(offer(
        store,
        call,
        sink,
        work.id,
        body,
        now,
        work.depth,
      ))
      #(sql.acknowledged(call), handed)
    }
    _, False -> Error(error.Obsolete)
  }
}

/// Offer a delivered message of an outlet again, by its receipt here.
pub fn send_again(store: Store(Postgres), id: String) -> Result(Nil, Fault) {
  use <- bool.guard(!p.bounded(id), Error(error.Invalid("message id")))
  case store.db {
    Snapshot(..) -> Error(error.Mismatch("postgres"))
    Pool(pool, _) -> {
      use call <- upkeep(store, pool)
      use #(now, found) <- result.try(pg.dated_receipt(call, id))
      case found {
        None -> Error(error.Obsolete)
        Some(saved) -> {
          let name = saved.message.target
          use member <- result.try(resolve(store.program, name))
          use <- bool.guard(member.id.kind != Forwards, Error(error.Obsolete))
          use sink <- result.try(sink(store, name))
          offer(store, call, sink, id, saved.message.body, now, 0)
          |> result.replace(Nil)
        }
      }
    }
  }
}

/// The requests of an outlet that have no answer here, by the IDs of their
/// receipts. It reads the receipts by the numbers in their key, a part in each
/// transaction.
pub fn unanswered(
  store: Store(Postgres),
  outlet: Outlet(c),
) -> Result(List(String), Fault) {
  let id = outlet.ep.id
  use <- bool.guard(!declares(store, id), Error(error.Mismatch(id.name)))
  list.repeat(Nil, 256 / numbers)
  |> list.index_map(fn(_, i) { i * numbers })
  |> list.try_map(fn(from) {
    use tx <- aside(store)
    let to = from + numbers - 1
    sql.rows(tx, queries.unanswered(_, id.name, from, to, outward_from(store)))
  })
  |> result.map(fn(parts) {
    use row <- list.map(list.flatten(parts))
    row.id
  })
}

/// How many of the 256 numbers `unanswered` reads at once.
const numbers = 16

/// What stands before the ID of an outlet's item in that of its answer's turn.
fn outward_from(store: Store(mode)) -> String {
  "input:" <> outward(store.program.schema.name, "")
}

pub fn poll(
  store: Store(Postgres),
  limit: Int,
  cursor: Option(Ticket),
) -> Result(List(#(Int, Ticket)), Fault) {
  let #(after, id) = case cursor {
    None -> #(-1, "")
    Some(t) -> #(t.work.due, t.work.id)
  }
  use tx <- database(store)
  use rows <- result.map(pg.poll(tx, machines(store), limit, after, id))
  list.map(rows, fn(pair) {
    #(pair.0, Ticket(store.program.schema.name, store.lineage, pair.1))
  })
}

// --- links -----------------------------------------------------------------

/// A command as text, and the address it is for.
pub type Message {
  Message(to: Identity, body: String)
}

pub fn message(to: Endpoint(c, a, r), command: c) -> Result(Message, Fault) {
  use body <- result.map(checked(to.command, command, "command", to.id))
  Message(to.id, body)
}

/// Where an outlet's commands go when the receiver is another context: pure
/// mappings over the text that the stores keep, so one list holds the links
/// of any contexts, and both backends run the same one.
pub opaque type Link {
  /// With `heard`, `outlet` is an event, and its copies for a subscriber go here.
  Link(outlet: Identity, heard: Option(Heard), route: Option(Route))
}

/// The subscriber's name, and those that its listener is known to have besides.
type Heard {
  Heard(name: String, beside: List(String))
}

type Route {
  Route(
    to: Identity,
    carry: fn(String) -> Result(Message, Fault),
    reply: Option(Reply),
  )
}

type Reply {
  /// `answer` takes the command as the outlet published it, and what came of
  /// it. Nothing comes of it while the answer is owed.
  Reply(
    to: Identity,
    answer: fn(String, p.Reply) -> Result(Option(Message), Fault),
  )
}

pub fn onward(
  outlet: Outlet(c),
  to: Endpoint(d, a, r),
  command: fn(c) -> d,
) -> Link {
  Link(outlet.ep.id, None, Some(route_to(outlet, to, command, None)))
}

pub fn request(
  outlet: Outlet(c),
  to: Endpoint(d, a, r),
  command: fn(c) -> d,
  reply: Endpoint(e, x, y),
  with: fn(c, Result(a, r)) -> e,
) -> Link {
  let answer = fn(body, outcome) {
    use sent <- result.try(decode(
      outlet.ep.command,
      body,
      "command",
      outlet.ep.id,
    ))
    let answered = fn(outcome) {
      message(reply, with(sent, outcome)) |> result.map(Some)
    }
    case outcome {
      p.Yes(body) ->
        result.try(decode(to.answer, body, "answer", to.id), fn(a) {
          answered(Ok(a))
        })
      p.No(body) ->
        result.try(decode(to.reason, body, "refusal", to.id), fn(r) {
          answered(Error(r))
        })
      p.Later -> Ok(None)
    }
  }
  let back = Some(Reply(reply.id, answer))
  Link(outlet.ep.id, None, Some(route_to(outlet, to, command, back)))
}

/// An outlet whose receiver is outside and always accepts.
pub fn outside(outlet: Outlet(c)) -> Link {
  Link(outlet.ep.id, None, None)
}

fn route_to(
  outlet: Outlet(c),
  to: Endpoint(d, a, r),
  command: fn(c) -> d,
  reply: Option(Reply),
) -> Route {
  let carry = fn(body) {
    use sent <- result.try(decode(
      outlet.ep.command,
      body,
      "command",
      outlet.ep.id,
    ))
    message(to, command(sent))
  }
  Route(to.id, carry, reply)
}

/// The next transaction of a delivery over a link. Each `There` and `Back` is
/// one commit; after `Consume` the source records the delivery, a commit too.
/// Whoever runs the steps may stop after any of them and start again.
pub type Leg {
  There(Crossing)
  Back(Crossing)
  Consume
}

/// The turn that a leg makes in the other context, or in the one that asked.
/// `sent` is the digest that its receipt keeps.
pub type Crossing {
  Crossing(id: String, message: Message, sent: String)
}

pub fn cause(of: Crossing, depth: Int, asker: Option(String)) -> p.Cause {
  p.Asked(depth, Some(p.Over(of.sent, asker)))
}

pub fn first_leg(link: Link, id: String, body: String) -> Result(Leg, Fault) {
  case link.route {
    None -> Ok(Consume)
    Some(route) -> {
      use message <- result.map(route.carry(body))
      There(Crossing(id, message, p.sent(p.Envelope(queue(link), body))))
    }
  }
}

/// The queue of the messages that go over this link.
fn queue(link: Link) -> String {
  case link.heard {
    None -> link.outlet.name
    Some(heard) -> p.copies(link.outlet.name, heard.name)
  }
}

/// `saved` is what the leg just done recorded. For a request whose answer was
/// owed and is settled, `accept` gives the settlement.
pub fn next_leg(
  link: Link,
  id: String,
  body: String,
  done: Leg,
  saved: p.Saved,
) -> Result(Leg, Fault) {
  case done, link.route {
    There(asked), Some(Route(reply: Some(reply), ..)) -> {
      use outcome <- result.try(p.reply(saved))
      use message <- result.map(reply.answer(body, outcome))
      case message {
        Some(message) ->
          Back(Crossing(
            id <> ":reply",
            message,
            p.answered(asked.sent, outcome),
          ))
        // The request is accepted. The reply comes with the settlement.
        None -> Consume
      }
    }
    _, _ -> Ok(Consume)
  }
}

/// Who asks over this link, if it wants a reply: the queue's name for it.
pub fn asker(link: Link, context: String, origin: String) -> Option(String) {
  case asks(link) {
    True -> Some(p.asker(context, origin, link.outlet.name))
    False -> None
  }
}

/// The turn that a queued reply is for, in the context that asked: the same
/// as for a reply at once. `asked` finds the message of an outlet's item by the
/// item's ID.
///
/// A restored context can have given the ID to another request. The reply is not
/// for that one, however alike they are: only its text tells.
pub fn late_leg(
  link: Link,
  context: String,
  body: String,
  asked: fn(String) -> Result(Option(p.Envelope), Fault),
) -> Result(Crossing, Fault) {
  use late <- result.try(p.read_late(body))
  let work = item_of(context, late.owed)
  use request <- result.try(asked(work))
  case link.route, request {
    Some(Route(reply: Some(reply), ..)), Some(request) -> {
      use <- bool.guard(
        p.sent(request) != late.sent,
        Error(error.Internal(
          "the request here with this ID is not the one that this reply answers",
        )),
      )
      use message <- result.try(reply.answer(request.body, late.reply))
      let id = outward(context, work) <> ":reply"
      option.map(message, Crossing(id, _, p.answered(late.sent, late.reply)))
      |> option.to_result(error.Corrupt("reply"))
    }
    // This context has lost the request: it was restored to a time before.
    _, _ -> Error(error.Internal("nothing here asked for this reply"))
  }
}

/// The item of the outlet that a queued reply answers.
pub fn answered_item(context: String, body: String) -> Result(String, Fault) {
  use late <- result.map(p.read_late(body))
  item_of(context, late.owed)
}

fn item_of(context: String, receipt: String) -> String {
  string.drop_start(receipt, string.length("input:" <> outward(context, "")))
}

/// The message of an outlet's item, by the item's ID.
pub fn asked(
  store: Store(mode),
  work: String,
) -> Result(Option(p.Envelope), Fault) {
  case store.db {
    Snapshot(state, _, _) ->
      Ok(case mem.entry(state, work) {
        Some(saved) -> Some(saved.message)
        None ->
          list.find(mem.pending(state), fn(w) { w.id == work })
          |> result.map(fn(w) { w.message })
          |> option.from_result
      })
    Pool(pool, _) -> {
      use call <- upkeep(store, pool)
      sql.serial(call, pg.asked(_, work))
    }
  }
}

/// Whether a memory store has this receipt.
pub fn recorded(store: Store(Memory(db)), id: String) -> Bool {
  case store.db {
    Snapshot(state, _, _) -> mem.entry(state, id) != None
    Pool(..) -> False
  }
}

/// The commits of a whole delivery.
pub fn commits(link: Link) -> Int {
  case link.route {
    None -> 1
    Some(Route(reply: None, ..)) -> 2
    Some(Route(reply: Some(_), ..)) -> 3
  }
}

/// The message ID that a receiver is given for a work item of a context.
pub fn outward(context: String, work: String) -> String {
  "shire:" <> context <> ":" <> work
}

pub fn declares(store: Store(mode), id: Identity) -> Bool {
  list.any(store.program.members, fn(m) { m.id == id })
}

/// The outlets that no link of `links` serves.
pub fn unlinked(store: Store(mode), links: List(Link)) -> List(String) {
  use m <- list.filter_map(store.program.members)
  let served = list.any(links, fn(l) { l.outlet == m.id })
  case m.id.kind == Forwards && !served {
    True -> Ok(m.id.name)
    False -> Error(Nil)
  }
}

/// Whether the link's outlet, and its reply address if it has one, are this
/// store's.
pub fn departs(store: Store(mode), link: Link) -> Bool {
  declares(store, link.outlet)
  && case link.route {
    Some(Route(reply: Some(reply), ..)) -> declares(store, reply.to)
    _ -> True
  }
}

pub fn arrives(store: Store(mode), link: Link) -> Bool {
  case link.route {
    Some(route) -> declares(store, route.to)
    None -> True
  }
}

/// What no two links of a store may share: the outlet, or the event with the
/// subscriber's name.
pub fn end_of(link: Link) -> #(Identity, Option(String)) {
  #(link.outlet, option.map(link.heard, fn(heard) { heard.name }))
}

pub fn serves(link: Link, name: String) -> Bool {
  queue(link) == name
}

pub fn name(store: Store(mode)) -> String {
  store.program.schema.name
}

pub fn work(ticket: Ticket) -> p.Work {
  ticket.work
}

pub fn described(store: Store(mode), saved: p.Saved) -> #(String, String) {
  case resolve(store.program, saved.message.target) {
    Ok(m) -> m.describe(saved)
    Error(_) -> #(saved.message.body, saved.result)
  }
}

/// Record a delivery whose receiver has done its part, in memory.
pub fn consume(
  store: Store(Memory(db)),
  ticket: Ticket,
  handed: p.Handed,
) -> Result(#(Store(Memory(db)), p.Saved), Fault) {
  let work = ticket.work
  use on <- turn(store, fn(_) { telemetry.Upkeep })
  use m <- result.try(resolve(store.program, work.message.target))
  execute(store, on, m, work.id, work.message, p.Item(work, handed))
}

/// Whether this item of a memory store may go now, as `deliver` asks.
pub fn may_go(store: Store(Memory(db)), ticket: Ticket) -> Result(Nil, Fault) {
  let assert Snapshot(state, clock, data) = store.db
  its_turn(InMemory(state, clock, data), ticket.work)
}

/// Serve an outlet of `store` by a link to the context in `to`.
pub fn link(
  store: Store(Postgres),
  link: Link,
  to: Store(Postgres),
) -> Result(Store(Postgres), Fault) {
  case departs(store, link), hears(to, link) {
    True, Ok(address) -> {
      let name = queue(link)
      use <- bool.guard(
        dict.has_key(store.sinks, name),
        Error(error.Mismatch(name)),
      )
      use origin <- result.try(deployment(store))
      use _ <- result.try(keep(store, link, address))
      let to = alone(to)
      let asker = asker(link, store.program.schema.name, origin)
      // Runs as a receiver does, outside any transaction of `store`.
      let forward = fn(from, offer: Offer) {
        use leg <- result.try(first_leg(link, offer.id, offer.body))
        travel(link, from, to, asker, offer, leg, p.Taken)
      }
      // One lane for each instance that the other context would serve.
      let lane = fn(work: p.Work) {
        case first_leg(link, "", work.message.body) {
          Ok(There(Crossing(message:, ..))) -> {
            use member <- result.try(resolve(to.program, message.to.name))
            member.owner(message.body)
          }
          Ok(_) -> Ok("")
          Error(fault) -> Error(fault)
        }
      }
      let returns = case asker {
        None -> store.returns
        Some(asker) ->
          together(store.returns, returning(link, alone(store), to, asker))
      }
      let sinks = dict.insert(store.sinks, name, Sink(forward, lane))
      Ok(Store(..store, sinks:, returns:))
    }
    _, _ -> Error(error.Mismatch(link.outlet.name))
  }
}

/// What a link keeps of a store: enough for a turn, which delivers nothing. With
/// its links the store would hold those that were made before it, and each of
/// them those before, so its size would double with every link.
fn alone(store: Store(mode)) -> Store(mode) {
  Store(..store, sinks: dict.new(), returns: [])
}

/// The other context's store, serving only the replies it owes `asker`.
fn returning(
  link: Link,
  store: Store(Postgres),
  to: Store(Postgres),
  asker: String,
) -> Store(Postgres) {
  let send = fn(from: Store(Postgres), offer: Offer) {
    // Now `store` is the other side, and its faults are answers.
    let within = fn() {
      Store(..store, pace: rest(from.pace, store.pace.begin, offer.end))
    }
    let done = {
      let context = store.program.schema.name
      use turn <- result.try(
        late_leg(link, context, offer.body, asked(within(), _)),
      )
      let cause = cause(turn, offer.depth, None)
      accept(within(), turn.id, turn.message, cause)
    }
    case done {
      // Taken before, and erased since. A request is erased only once it has
      // its answer, so an erased one has had it too.
      Error(error.Erased) -> Ok(p.Taken)
      Error(fault) -> Error(answered(fault))
      Ok(done) -> Ok(handed(done.1))
    }
  }
  // Each reply is for an instance of its own, or meets the others there.
  let sink = Sink(send, fn(work) { Ok(work.id) })
  Store(
    ..to,
    program: Program(..to.program, members: []),
    sinks: dict.from_list([#(asker, sink)]),
    returns: [],
    only: Some([asker]),
  )
}

/// One poll for each other context, whatever the number of links to it.
fn together(
  returns: List(Store(Postgres)),
  new: Store(Postgres),
) -> List(Store(Postgres)) {
  case returns {
    [] -> [new]
    [one, ..rest]
      if one.db == new.db && one.program.schema.name == new.program.schema.name
    -> {
      let only = Some(list.append(machines(new), machines(one)))
      [Store(..new, only:, sinks: dict.merge(one.sinks, new.sinks)), ..rest]
    }
    [one, ..rest] -> [one, ..together(rest, new)]
  }
}

/// The loops of a worker, each as a store that takes only its part of the
/// pending work: the context's own with the events to copy, that of each outlet
/// and of each subscriber, and beside those, for each other context the replies
/// that it owes this one.
pub fn loops(
  store: Store(Postgres),
) -> #(List(Store(Postgres)), List(Store(Postgres))) {
  let #(own, others) =
    list.partition(served(store), fn(one) {
      case one {
        Workflows(_) | AnEvent(_) -> True
        AnOutlet(_) | ASubscriber(..) -> False
      }
    })
  let taking = fn(part) {
    Store(..store, only: Some(list.flat_map(part, queues_of)))
  }
  #(
    [taking(own), ..list.map(others, fn(one) { taking([one]) })],
    list.map(store.returns, working),
  )
}

fn travel(
  link: Link,
  from: Store(Postgres),
  to: Store(Postgres),
  asker: Option(String),
  offer: Offer,
  leg: Leg,
  came_to: p.Handed,
) -> Result(p.Handed, Fault) {
  let Offer(id: item, body:, end:, depth:, ..) = offer
  let on = fn(done, came_to: fn(p.Saved) -> p.Handed) {
    use #(_, saved) <- result.try(done)
    use next <- result.try(next_leg(link, item, body, leg, saved))
    travel(link, from, to, asker, offer, next, came_to(saved))
  }
  case leg {
    There(turn) -> {
      let to = Store(..to, pace: rest(from.pace, to.pace.begin, end))
      let done = accept(to, turn.id, turn.message, cause(turn, depth, asker))
      case done, link.route {
        // Taken there, and erased since: there is nothing left to do.
        Error(error.Erased), Some(Route(reply: None, ..)) -> Ok(p.Taken)
        _, _ -> on(result.map_error(done, answered), handed)
      }
    }
    // This context's own turn, so its faults are its own. Its receipt says what
    // it came to, and the item's what the other context said.
    Back(turn) -> {
      let from = Store(..from, pace: rest(from.pace, from.pace.begin, end))
      let cause = cause(turn, depth + 1, None)
      case accept(from, turn.id, turn.message, cause) {
        Error(error.Erased) -> Ok(came_to)
        done -> on(done, fn(_) { came_to })
      }
    }
    Consume -> Ok(came_to)
  }
}

/// What the turn of a receiver came to, for the one that sent to it.
pub fn handed(saved: p.Saved) -> p.Handed {
  case p.reply(saved) {
    Ok(p.No(_)) -> p.Refused
    _ -> p.Taken
  }
}

/// How long a turn over a link tries: the attempts of the delivery that it is
/// part of, for no longer than its own store allows, and for what is left of
/// the delivery. It gives up a little before `end`, where the delivery ends
/// it: `Busy` from the turn is certain, and being ended is not.
fn rest(delivery: sql.Pace, own: Int, end: Int) -> sql.Pace {
  let left = left(end)
  let left = left - int.min(left / 10, 100)
  sql.Pace(..delivery, begin: int.min(own, left), finish: 0)
}

/// A fault of the other context, as its answer to the sender. What the worker
/// postpones in its own context it postpones here, and the rest is counted,
/// because it stays until somebody repairs it.
///
/// `SchemaChanged` is the exception. In its own context it stops the worker and
/// counts nothing. Here it says that the other context is being released, or
/// that this node still has the old code for it. New code at the next start
/// clears it, so the item waits, and quarantine would only add a `resume`.
fn answered(fault: Fault) -> Fault {
  let reason = meter.reason(fault)
  error.Unacknowledged(case fault {
    error.Busy | error.Uncertain | error.Standby | error.SchemaChanged ->
      error.RetryLater(reason)
    error.Storage(code) ->
      case transient(code) {
        True -> error.RetryLater(reason)
        False -> error.Rejected(reason)
      }
    _ -> error.Rejected(reason)
  })
}

/// Storage errors that a later attempt can clear: lost connections (08),
/// exhausted resources (53), shutdowns (57P), and conflicts that escaped the
/// call's limit (40, 55P03). Anything else, such as a missing privilege or a
/// statement timeout, repeats, so it is counted towards quarantine.
pub fn transient(code: String) -> Bool {
  string.starts_with(code, "08")
  || string.starts_with(code, "53")
  || string.starts_with(code, "57P")
  || string.starts_with(code, "40")
  || code == "55P03"
}

// --- events ----------------------------------------------------------------

/// What a context announces, without knowing who listens. An event is queued
/// once. Its delivery is a turn of this context that reads the subscriptions
/// from the database and queues a copy for each. A copy is delivered over the
/// subscriber's link, as an outlet's item is.
pub opaque type Event(c) {
  Event(ep: Endpoint(c, Nil, Nil))
}

pub fn event(
  builder: Builder(r, mode),
  name: String,
  command: Codec(c),
  key: fn(c) -> String,
) -> #(Builder(r, mode), Event(c)) {
  let #(builder, ep) =
    endpoint(
      builder,
      name,
      "event",
      fn(c) { Ok(key(c)) },
      command,
      coding.unit,
      coding.unit,
      Copies,
    )
  #(register(builder, copying(ep)), Event(ep))
}

pub fn announce(event: Event(c), command: c) -> Effect(by, AnyEffect) {
  One(Tell(event.ep.id, keyed(event.ep, command)))
}

/// The text of an event, and its key.
fn keyed(
  ep: Endpoint(c, a, r),
  command: c,
) -> Result(#(String, String), Fault) {
  use body <- result.try(outgoing(ep, command))
  ep.key(command)
  |> result.map(fn(key) { #(body, key) })
  |> result.replace_error(error.Invalid(part("key", ep.id)))
}

const unheard = "unheard"

/// The turn that copies an event. Its answer names who got a copy, and its
/// trace keeps that too, so a replay copies for the same ones.
fn copying(ep: Endpoint(c, Nil, Nil)) -> Member(mode) {
  let names = codec.list(codec.text)
  let turn = fn(input: Input, heard: List(String)) {
    use known <- result.map(checked(names, heard, "subscribers", ep.id))
    let actions = {
      use one <- list.map(heard)
      let message = p.Envelope(p.copies(ep.id.name, one), input.body)
      let id = p.copied(input.id, one)
      p.Copy(p.Work(id, input.now, message, None, None, input.depth + 1))
    }
    let evidence = Some(ledger.Evidence(coding.format(names), known, "", None))
    let trace =
      ledger.trace(input.revision, input.rules, "", evidence, actions, None)
    let told = case heard {
      [] -> unheard
      _ -> "heard by " <> string.join(heard, ", ")
    }
    Turn(p.Yes(told), trace, actions, Some(0))
  }
  let run = fn(session: p.Session(mode), input: Input, _) {
    use _ <- result.try(decode(ep.command, input.body, "command", ep.id))
    use all <- result.try(session.subscribers(ep.id.name))
    // A link writes its subscriber, and nothing deletes one. So this is another
    // database than the one that was linked, and may lack others too.
    use _ <- result.try(
      list.try_each(input.linked, fn(name) {
        list.key_find(all, name)
        |> result.replace_error(error.Unlinked(p.copies(ep.id.name, name)))
      }),
    )
    let heard =
      list.filter_map(all, fn(one) {
        case one.1 {
          True -> Ok(one.0)
          False -> Error(Nil)
        }
      })
    use turn <- result.map(turn(input, heard))
    #(turn, session.data)
  }
  let rerun = fn(input: Input, kept: ledger.Kept) {
    use <- bool.guard(kept.formats != coding.format(names), Ok(None))
    use heard <- result.try(decode(names, kept.state, "subscribers", ep.id))
    turn(input, heard)
    |> result.map(Some)
  }
  let describe = fn(saved: p.Saved) { #(describe(ep, saved).0, saved.detail) }
  let copy = fn(subscriber) {
    let name = p.copies(ep.id.name, subscriber)
    let id = Identity(..ep.id, name:, kind: Forwards)
    route(Outlet(Endpoint(..ep, id:, key: fn(_) { Ok("") })))
  }
  // Its answer is words for a person.
  let reads = fn(_) { Ok(Nil) }
  Member(ep.id, owner(ep, _), run, rerun, describe, reads, Some(copy))
}

/// Send a subscriber's copies of an event to an address of its context.
pub fn listening(
  event: Event(c),
  subscriber: String,
  beside: List(String),
  to: Endpoint(d, a, r),
  command: fn(c) -> d,
) -> Link {
  let route = route_to(Outlet(event.ep), to, command, None)
  Link(event.ep.id, Some(Heard(subscriber, beside)), Some(route))
}

fn listener(to: Store(mode), route: Route) -> String {
  to.program.schema.name <> "." <> route.to.name
}

fn wished(
  event: String,
  heard: Heard,
  listener: String,
) -> Result(subscription.Wish, Fault) {
  let Heard(name:, beside:) = heard
  use _ <- result.map(subscriber_name(name))
  subscription.Wish(event:, name:, listener:, beside:)
}

fn subscriber_name(name: String) -> Result(Nil, Fault) {
  case valid_name(name) {
    True -> Ok(Nil)
    False -> Error(error.Invalid("subscriber \"" <> name <> "\""))
  }
}

/// Hold a link to what the sender's database has of it, or write that: the
/// subscription that it is for, or where its outlet goes. Only the first start
/// that names it writes: a turn that copies an event reads the table.
fn keep(
  store: Store(Postgres),
  link: Link,
  address: String,
) -> Result(Nil, Fault) {
  let name = link.outlet.name
  case link.heard {
    None -> {
      let to = subscription.Fixed(address, asks(link))
      use tx, now <- dated(store)
      use before <- result.try(pg.outlet(tx, name))
      use new <- result.try(subscription.fix(name, before, to))
      case new {
        True -> pg.fix_outlet(tx, name, to, now)
        False -> Ok(Nil)
      }
    }
    Some(heard) -> {
      use wish <- result.try(wished(name, heard, address))
      use tx, now <- dated(store)
      use all <- result.try(pg.subscriptions(tx, [name]))
      use #(one, new) <- result.try(subscription.begin(all, wish, now))
      case new {
        True -> pg.subscribe(tx, one)
        False -> Ok(Nil)
      }
    }
  }
}

/// The same in memory, for a link that departs from this store.
pub fn keep_in_memory(
  store: Store(Memory(db)),
  link: Link,
  address: String,
) -> Result(Store(Memory(db)), Fault) {
  let assert Snapshot(state, clock, data) = store.db
  let name = link.outlet.name
  use <- bool.guard(!departs(store, link), Ok(store))
  use state <- result.map(case link.heard {
    None -> {
      let to = subscription.Fixed(address, asks(link))
      use new <- result.map(subscription.fix(name, mem.outlet(state, name), to))
      case new {
        True -> mem.fix_outlet(state, name, to)
        False -> state
      }
    }
    Some(heard) -> {
      use wish <- result.try(wished(name, heard, address))
      let all = mem.subscriptions(state, name)
      use #(one, new) <- result.map(subscription.begin(all, wish, clock))
      case new {
        True -> mem.subscribe(state, one)
        False -> state
      }
    }
  })
  Store(..store, db: Snapshot(state, clock, data))
}

/// Send a subscription's copies to the address of this link from now on.
pub fn retarget(
  store: Store(Postgres),
  link: Link,
  to: Store(Postgres),
) -> Result(Nil, Fault) {
  let event = link.outlet.name
  case link.heard, link.route, departs(store, link) && arrives(to, link) {
    Some(heard), Some(route), True -> {
      use wish <- result.try(wished(event, heard, listener(to, route)))
      use tx, _ <- dated(store)
      use all <- result.try(pg.subscriptions(tx, [event]))
      use one <- result.try(subscription.retarget(all, wish))
      pg.resubscribe(tx, one)
    }
    _, _, _ -> Error(error.Mismatch(event))
  }
}

/// The address at the end of a link, if it is this store's.
pub fn hears(store: Store(mode), link: Link) -> Result(String, Nil) {
  case link.route {
    Some(route) ->
      case declares(store, route.to) {
        True -> Ok(listener(store, route))
        False -> Error(Nil)
      }
    None -> Error(Nil)
  }
}

/// Whether what comes of a message goes back to the sender.
fn asks(link: Link) -> Bool {
  case link.route {
    Some(Route(reply: Some(_), ..)) -> True
    _ -> False
  }
}

fn dated(
  store: Store(Postgres),
  run: fn(sql.Tx, Int) -> Result(a, Fault),
) -> Result(a, Fault) {
  case store.db {
    Pool(pool, _) -> upkeep(store, pool, sql.stamped(_, run))
    Snapshot(..) -> Error(error.Mismatch("postgres"))
  }
}

/// Look at an event's subscriptions, or change one, in a transaction that has
/// this time.
pub fn subscribed(
  store: Store(Postgres),
  event: Event(c),
  run: fn(sql.Tx, Int, List(Subscription)) -> Result(a, Fault),
) -> Result(a, Fault) {
  let Identity(name:, ..) = event.ep.id
  use <- bool.guard(!declares(store, event.ep.id), Error(error.Mismatch(name)))
  use tx, now <- dated(store)
  use all <- result.try(pg.subscriptions(tx, [name]))
  run(tx, now, all)
}

/// Delete a page of the copies that wait for a subscriber, after the one with this
/// ID, as long as its subscription has the ending that is meant. Gives how many,
/// and the last of them.
pub fn discard_page(
  store: Store(Postgres),
  one: Subscription,
  ending: Int,
  after: String,
) -> Result(#(Int, Option(String)), Fault) {
  use tx <- aside(store)
  use found <- result.try(pg.ending(tx, one))
  use <- bool.guard(found != Some(ending), Error(error.Obsolete))
  pg.discard(tx, subscription.queue(one), after)
}

/// Queue past events for one subscriber: a page that the application reads from
/// its own tables, in the transaction that queues it. Gives the last event of
/// the page, how many it had, and how many were new.
///
/// The subscription is older than the snapshot. So what was copied without it
/// is in the application's tables, and what is copied later is copied for it.
pub fn import_page(
  store: Store(Postgres),
  event: Event(c),
  subscriber: String,
  page: fn(port.Db(port.Reading)) -> Result(List(c), port.Failure),
) -> Result(#(Option(c), Int, Int), Fault) {
  let ep = event.ep
  let name = ep.id.name
  use <- bool.guard(!declares(store, ep.id), Error(error.Mismatch(name)))
  use tx, now <- importing(store)
  use all <- result.try(pg.subscriptions(tx, [name]))
  use one <- result.try(subscription.find(all, subscriber))
  use <- bool.guard(one.ended != None, Error(error.Obsolete))
  use origin <- result.try(sql.deployment(tx))
  use past <- result.try(port.reading(sql.connection(tx), page))
  let found = list.length(past)
  use <- bool.guard(found > 1000, Error(error.Invalid("page")))
  use copies <- result.try({
    use command <- list.try_map(past)
    use #(body, key) <- result.map(keyed(ep, command))
    let event = p.announced(origin, name, key)
    let message = p.Envelope(subscription.queue(one), body)
    let id = p.copied(event, one.subscriber)
    #(p.Work(id, now, message, None, None, 0), event)
  })
  use new <- result.map(pg.copy(tx, copies, now))
  #(option.from_result(list.last(past)), found, new)
}

fn importing(
  store: Store(Postgres),
  run: fn(sql.Tx, Int) -> Result(a, Fault),
) -> Result(a, Fault) {
  case store.db {
    Pool(pool, _) -> upkeep(store, pool, sql.importing(_, run))
    Snapshot(..) -> Error(error.Mismatch("postgres"))
  }
}
