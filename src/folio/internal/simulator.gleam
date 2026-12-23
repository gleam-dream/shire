//// Runs and shortens the schedules of `folio/simulation`, which has the
//// public words for it.

import folio/error.{type Fault}
import folio/internal/engine.{type Link}
import folio/internal/moment
import folio/internal/protocol as p
import folio/port.{type Memory}
import folio/schedule.{
  type Action, type Commit, type Failure, type Frame, type Problem, type Run,
  Advance, Broken, Commit, Cut, Deliver, Failure, Faulted, Frame, Raised, Run,
  Settle, Submit, Unsettled,
}
import folio/workflow.{type Address}
import gleam/bool
import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string

type Store(mode) =
  engine.Store(mode)

/// A memory store of any value behind functions that keep it.
pub opaque type Context(w) {
  Context(
    name: String,
    now: Int,
    events: List(String),
    pending: List(engine.Ticket),
    see: fn(w) -> w,
    at: fn(Int) -> Context(w),
    declares: fn(engine.Message) -> Bool,
    departs: fn(Link) -> Bool,
    arrives: fn(Link) -> Bool,
    unlinked: fn(List(Link)) -> List(String),
    accept: fn(String, engine.Message, p.Cause) -> Result(Turn(w), Fault),
    asked: fn(String) -> Result(Option(p.Envelope), Fault),
    recorded: fn(String) -> Bool,
    hears: fn(Link) -> Result(String, Nil),
    keep: fn(Link, String) -> Result(Context(w), Fault),
    may_go: fn(engine.Ticket) -> Result(Nil, Fault),
    deliver: fn(engine.Ticket, p.Handed) -> Result(Turn(w), Fault),
  )
}

type Turn(w) {
  Turn(
    context: Context(w),
    saved: p.Saved,
    // Reading a turn back is most of the cost of a run, so only for a reader.
    words: fn() -> #(String, String),
  )
}

pub fn context(
  store: Store(Memory(db)),
  see: fn(w, Store(Memory(db))) -> w,
) -> Context(w) {
  let assert Ok(now) = engine.now(store)
  let turned = fn(done: Result(#(Store(Memory(db)), p.Saved), Fault)) {
    use #(store, saved) <- result.map(done)
    Turn(context(store, see), saved, fn() { engine.described(store, saved) })
  }
  Context(
    name: engine.name(store),
    now:,
    events: engine.events(store),
    pending: engine.pending(store),
    see: see(_, store),
    at: fn(now) {
      result.map(engine.set_time(store, now), context(_, see))
      |> result.lazy_unwrap(fn() { context(store, see) })
    },
    declares: fn(m: engine.Message) { engine.declares(store, m.to) },
    departs: engine.departs(store, _),
    arrives: engine.arrives(store, _),
    unlinked: engine.unlinked(store, _),
    accept: fn(id, message, cause) {
      turned(engine.accept(store, id, message, cause))
    },
    asked: engine.asked(store, _),
    recorded: engine.recorded(store, _),
    hears: engine.hears(store, _),
    keep: fn(link, address) {
      engine.keep_in_memory(store, link, address) |> result.map(context(_, see))
    },
    may_go: engine.may_go(store, _),
    deliver: fn(ticket, handed) {
      turned(engine.consume(store, ticket, handed))
    },
  )
}

pub opaque type Call {
  Call(id: String, message: Result(engine.Message, Fault))
}

pub fn call(id: String, address: Address(c, a, r), command: c) -> Call {
  Call(id, engine.message(address, command))
}

type Rule(w) =
  fn(w) -> Result(Nil, String)

pub opaque type Simulation(w) {
  Simulation(
    start: State(w),
    links: List(Link),
    calls: List(Made),
    always: Rule(w),
    idle: Rule(w),
    settled: Rule(w),
  )
}

/// A call, with the context that takes it.
type Made {
  Made(id: String, context: String, message: engine.Message)
}

type Item(w) {
  Item(name: String, context: String, ticket: engine.Ticket, taker: Taker(w))
}

type State(w) {
  State(
    contexts: List(Context(w)),
    world: w,
    // By `key`. No two items have the same.
    names: Dict(#(String, String), String),
  )
}

pub fn new(
  world world: w,
  contexts contexts: List(Context(w)),
  links links: List(Link),
  calls calls: List(Call),
  always always: Rule(w),
  idle idle: Rule(w),
  settled settled: Rule(w),
) -> Result(Simulation(w), Fault) {
  let names = list.map(contexts, fn(c) { c.name })
  use <- unique(names, "context")
  use <- unique(list.map(calls, fn(c) { c.id }), "call")
  use _ <- result.try(
    list.try_each(contexts, fn(c) {
      case c.unlinked(links) {
        [] -> Ok(Nil)
        [outlet, ..] -> Error(error.Unbound(outlet))
      }
    }),
  )
  use _ <- result.try(
    list.try_each(links, fn(link) {
      case
        list.count(contexts, fn(c) { c.departs(link) }),
        list.any(contexts, fn(c) { c.arrives(link) })
      {
        1, True -> Ok(Nil)
        _, _ -> Error(error.Mismatch("link"))
      }
    }),
  )
  use <- unique(list.map(links, engine.end_of), "link")
  // Every link to an event is a subscription from the start, and that of an outlet
  // is the one that its store has had.
  use contexts <- result.try(
    list.try_fold(links, contexts, fn(all, link) {
      case list.find_map(all, fn(c) { c.hears(link) }) {
        Error(Nil) -> Ok(all)
        Ok(address) -> list.try_map(all, fn(c) { c.keep(link, address) })
      }
    }),
  )
  use calls <- result.map(
    list.try_map(calls, fn(call) {
      use message <- result.try(call.message)
      list.find(contexts, fn(c) { c.declares(message) })
      |> result.map(fn(c) { Made(call.id, c.name, message) })
      |> result.replace_error(error.Mismatch(call.id))
    }),
  )
  let world = list.fold(contexts, world, fn(w, c) { c.see(w) })
  // Work already pending in a store given with a past.
  let names =
    list.flat_map(contexts, fn(c) {
      list.index_map(c.pending, fn(t, i) {
        #(key(c, engine.work_id(t)), c.name <> "." <> int.to_string(i))
      })
    })
    |> dict.from_list
  Simulation(
    State(contexts, world, names),
    links,
    calls,
    always:,
    idle:,
    settled:,
  )
}

fn unique(
  names: List(a),
  what: String,
  next: fn() -> Result(b, Fault),
) -> Result(b, Fault) {
  case list.unique(names) == names {
    True -> next()
    False -> Error(error.Invalid(what))
  }
}

// --- steps -----------------------------------------------------------------

type Stop {
  Stop(problem: Problem, commits: List(Entry))
}

/// A commit whose words are not read yet.
type Entry =
  fn() -> Commit

type Trace =
  List(#(Action, List(Entry)))

fn told(trace: Trace) -> List(Frame) {
  use frames, #(action, commits) <- list.fold(trace, [])
  let commits = list.fold(commits, [], fn(all, commit) { [commit(), ..all] })
  [Frame(action, commits), ..frames]
}

type Step(w) =
  Result(#(State(w), List(Entry)), Stop)

fn find(
  state: State(w),
  test_: fn(Context(w)) -> Bool,
) -> Result(Context(w), Nil) {
  list.find(state.contexts, test_)
}

fn replace(state: State(w), next: Context(w)) -> State(w) {
  let contexts =
    list.map(state.contexts, fn(c) {
      case c.name == next.name {
        True -> next
        False -> c
      }
    })
  State(..state, contexts:)
}

/// Take what one transaction did, and check the rule on it.
fn commit(
  sim: Simulation(w),
  state: State(w),
  turn: String,
  commits: List(Entry),
  done: Result(Turn(w), Fault),
  next: fn(State(w), p.Saved, List(Entry)) -> Step(w),
) -> Step(w) {
  case done {
    Error(fault) -> Error(Stop(Faulted(fault), commits))
    Ok(Turn(context, saved, words)) -> {
      // A name is only for people: a call may have the name of a delivery.
      let again =
        list.any(state.contexts, fn(before) {
          before.name == context.name && before.recorded(saved.id)
        })
      let names =
        list.fold(context.pending, state.names, fn(names, ticket) {
          let id = key(context, engine.work_id(ticket))
          use <- bool.guard(dict.has_key(names, id), names)
          let name = case p.target(engine.destination(ticket)) {
            // `one.order_placed` is copied to `one.order_placed/billing`.
            p.Copies(_, subscriber) -> turn <> "/" <> subscriber
            _ -> turn <> "." <> child(context.events, saved.id, ticket)
          }
          dict.insert(names, id, free(names, name))
        })
      let world = context.see(state.world)
      let state = State(..replace(state, context), world:, names:)
      let entry = fn() {
        let #(command, outcome) = words()
        Commit(
          context: context.name,
          turn:,
          workflow: saved.message.target,
          command:,
          outcome:,
          time: moment.timestamp(saved.time),
          again:,
        )
      }
      let commits = [entry, ..commits]
      case sim.always(world) {
        Error(rule) -> Error(Stop(Broken(rule), commits))
        Ok(Nil) -> next(state, saved, commits)
      }
    }
  }
}

/// Two contexts may have an item of one ID.
fn key(context: Context(w), work: String) -> #(String, String) {
  #(context.name, work)
}

/// This name, or the first after it that no item has.
fn free(names: Dict(#(String, String), String), name: String) -> String {
  case list.contains(dict.values(names), name) {
    True -> free(names, name <> "'")
    False -> name
  }
}

/// The place of an item among the effects of its turn, or the event's name: an
/// event has its ID from its key.
fn child(
  events: List(String),
  parent: String,
  ticket: engine.Ticket,
) -> String {
  let target = engine.destination(ticket)
  case list.contains(events, target) {
    True -> target
    False -> int.to_string(index(engine.work(ticket), parent, 0))
  }
}

fn index(work: p.Work, parent: String, from: Int) -> Int {
  let origin = case
    p.target(work.message.target),
    p.read_late(work.message.body)
  {
    p.Replies, Ok(late) -> late.owed
    _, _ -> ""
  }
  case p.child_id(origin, parent, from) == work.id {
    True -> from
    False -> index(work, parent, from + 1)
  }
}

fn finish(state: State(w), _: p.Saved, commits: List(Entry)) -> Step(w) {
  Ok(#(state, commits))
}

/// Who takes an item, as on PostgreSQL.
type Taker(w) {
  /// A workflow of the context, or an event that is copied.
  Itself
  /// The link of the item's outlet or subscriber.
  Over(Link)
  /// The link whose request a queued reply answers, and the context that asked.
  Asker(Link, Context(w))
  /// The other context is not here, so the item waits for it.
  Nobody
}

fn items(sim: Simulation(w), state: State(w)) -> List(Item(w)) {
  use c <- list.flat_map(state.contexts)
  use ticket <- list.filter_map(c.pending)
  let assert Ok(name) = dict.get(state.names, key(c, engine.work_id(ticket)))
  case taker(sim, state, c, engine.destination(ticket)) {
    Nobody -> Error(Nil)
    taker -> Ok(Item(name, c.name, ticket, taker))
  }
}

fn due(sim: Simulation(w), state: State(w)) -> List(Item(w)) {
  use item <- list.filter(items(sim, state))
  let assert Ok(c) = find(state, fn(c) { c.name == item.context })
  engine.due(item.ticket) <= c.now
  && c.may_go(item.ticket) != Error(error.TooEarly)
}

fn taker(
  sim: Simulation(w),
  state: State(w),
  from: Context(w),
  queue: String,
) -> Taker(w) {
  let over =
    // Another context may have an outlet of that name.
    list.find(sim.links, fn(link) {
      engine.serves(link, queue) && from.departs(link)
    })
  case p.target(queue), over {
    p.Replies, _ ->
      list.find_map(sim.links, fn(link) {
        use c <- result.try(find(state, fn(c) { c.departs(link) }))
        case engine.asker(link, c.name, "") == Some(queue) {
          True -> Ok(Asker(link, c))
          False -> Error(Nil)
        }
      })
      |> result.unwrap(Nobody)
    _, Ok(link) -> Over(link)
    p.Copies(..), Error(Nil) -> Nobody
    // `new` refuses an outlet without a link.
    p.Declared(_), Error(Nil) -> Itself
  }
}

fn deliver(
  sim: Simulation(w),
  state: State(w),
  item: Item(w),
  budget: Int,
) -> Step(w) {
  let assert Ok(source) = find(state, fn(c) { c.name == item.context })
  use <- bool.lazy_guard(source.may_go(item.ticket) != Ok(Nil), fn() {
    Error(Stop(Faulted(error.LongChain), []))
  })
  let depth = engine.work(item.ticket).depth
  case item.taker {
    Nobody -> Ok(#(state, []))
    Itself -> {
      let done = source.deliver(item.ticket, p.Taken)
      commit(sim, state, item.name, [], done, finish)
    }
    Asker(link, asking) -> {
      let body = engine.work(item.ticket).message.body
      let found = {
        use answered <- result.try(engine.answered_item(asking.name, body))
        use turn <- result.map(engine.late_leg(
          link,
          asking.name,
          body,
          asking.asked,
        ))
        #(answered, turn)
      }
      case found {
        Error(fault) -> Error(Stop(Faulted(fault), []))
        Ok(#(answered, turn)) -> {
          // A store that was given with a past may have delivered the request
          // before. The reply then has only its own name.
          let name =
            dict.get(state.names, key(asking, answered))
            |> result.unwrap(item.name)
          use state, saved, commits <- commit(
            sim,
            state,
            name <> ":reply",
            [],
            crossed(asking, turn, depth, None),
          )
          use <- bool.guard(budget <= 1, Ok(#(state, commits)))
          // The reply's turn may have changed this context too.
          let assert Ok(source) = find(state, fn(c) { c.name == item.context })
          let done = source.deliver(item.ticket, engine.handed(saved))
          commit(sim, state, item.name, commits, done, finish)
        }
      }
    }
    Over(link) -> {
      let work = engine.work(item.ticket)
      let id = engine.outward(source.name, work.id)
      let body = work.message.body
      travel(
        sim,
        state,
        item,
        link,
        id,
        body,
        engine.first_leg(link, id, body),
        p.Taken,
        budget,
        [],
      )
    }
  }
}

/// A turn that a link makes in this context.
fn crossed(
  context: Context(w),
  turn: engine.Crossing,
  depth: Int,
  asker: Option(String),
) -> Result(Turn(w), Fault) {
  context.accept(turn.id, turn.message, engine.cause(turn, depth, asker))
}

/// The steps of `engine.link`, over stores that change.
fn travel(
  sim: Simulation(w),
  state: State(w),
  item: Item(w),
  link: Link,
  id: String,
  body: String,
  leg: Result(engine.Leg, Fault),
  handed: p.Handed,
  budget: Int,
  commits: List(Entry),
) -> Step(w) {
  let assert Ok(source) = find(state, fn(c) { c.name == item.context })
  let depth = engine.work(item.ticket).depth
  let on = fn(turn, leg, done, handed: fn(p.Saved) -> p.Handed) {
    use state, saved, commits <- commit(sim, state, turn, commits, done)
    // Whoever stops after this commit does not read its reply.
    use <- bool.guard(budget <= 1, Ok(#(state, commits)))
    let next = engine.next_leg(link, id, body, leg, saved)
    let handed = handed(saved)
    travel(sim, state, item, link, id, body, next, handed, budget - 1, commits)
  }
  case leg {
    Error(fault) -> Error(Stop(Faulted(fault), commits))
    Ok(engine.There(turn) as leg) -> {
      let assert Ok(target) = find(state, fn(c) { c.declares(turn.message) })
      let asker = engine.asker(link, source.name, "")
      let done = crossed(target, turn, depth, asker)
      on(item.name, leg, done, engine.handed)
    }
    Ok(engine.Back(turn) as leg) -> {
      let done = crossed(source, turn, depth + 1, None)
      on(item.name <> ":reply", leg, done, fn(_) { handed })
    }
    Ok(engine.Consume) ->
      commit(
        sim,
        state,
        item.name,
        commits,
        source.deliver(item.ticket, handed),
        finish,
      )
  }
}

fn act(sim: Simulation(w), state: State(w), action: Action) -> Step(w) {
  let nothing = Ok(#(state, []))
  let ready = fn(name) {
    list.find(due(sim, state), fn(item) { item.name == name })
  }
  case action {
    Submit(id) ->
      case list.find(sim.calls, fn(call) { call.id == id }) {
        Error(Nil) -> nothing
        Ok(call) -> {
          let assert Ok(c) = find(state, fn(c) { c.name == call.context })
          commit(
            sim,
            state,
            id,
            [],
            c.accept(id, call.message, p.Asked(0, None)),
            finish,
          )
        }
      }
    Deliver(name) ->
      case ready(name) {
        Ok(item) -> deliver(sim, state, item, 9)
        Error(Nil) -> nothing
      }
    Cut(name, after) ->
      case ready(name) {
        Ok(Item(taker: Over(_), ..) as item)
          | Ok(Item(taker: Asker(..), ..) as item)
          if after > 0
        -> deliver(sim, state, item, after)
        _ -> nothing
      }
    Advance(name, to) -> {
      let to = moment.unix(to)
      case find(state, fn(c) { c.name == name }) {
        Ok(c) if to > c.now -> {
          let c = c.at(to)
          Ok(#(State(..replace(state, c), world: c.see(state.world)), []))
        }
        _ -> nothing
      }
    }
    Settle -> nothing
  }
}

fn follows(rule: Rule(w), state: State(w), commits: List(Entry)) -> Step(w) {
  case rule(state.world) {
    Ok(Nil) -> Ok(#(state, commits))
    Error(words) -> Error(Stop(Broken(words), commits))
  }
}

/// How much work a `Settle` does before it gives up.
const patience = 2000

/// The next step of a `Settle`: the oldest due item, or the clock that has the
/// least to go to a deadline.
fn next_step(sim: Simulation(w), state: State(w)) -> Option(Action) {
  let by_due = fn(a: Item(w), b: Item(w)) {
    int.compare(engine.due(a.ticket), engine.due(b.ticket))
    |> order.break_tie(string.compare(a.name, b.name))
  }
  case list.sort(due(sim, state), by_due), items(sim, state) {
    [item, ..], _ -> Some(Deliver(item.name))
    [], [] -> None
    [], later ->
      later
      |> list.map(fn(item) {
        let assert Ok(c) = find(state, fn(c) { c.name == item.context })
        #(engine.due(item.ticket) - c.now, c.name, engine.due(item.ticket))
      })
      |> list.sort(fn(a, b) {
        int.compare(a.0, b.0) |> order.break_tie(string.compare(a.1, b.1))
      })
      |> list.first
      |> result.map(fn(next) { Advance(next.1, moment.timestamp(next.2)) })
      |> option.from_result
  }
}

type Guard(w) =
  fn(fn() -> Step(w)) -> Step(w)

@external(erlang, "folio_poller", "protect")
fn protect(work: fn() -> a) -> Result(a, Nil)

fn guarded(work: fn() -> Step(w)) -> Step(w) {
  protect(work) |> result.unwrap(Error(Stop(Raised, [])))
}

fn plain(work: fn() -> Step(w)) -> Step(w) {
  work()
}

/// One action of a schedule, with the frames it adds to a reversed trace.
fn perform(
  sim: Simulation(w),
  state: State(w),
  action: Action,
  trace: Trace,
  guard: Guard(w),
) -> Result(#(State(w), Trace), #(Problem, Trace)) {
  let step = case action {
    Settle -> Ok(#(state, []))
    _ ->
      guard(fn() {
        use #(state, commits) <- result.try(act(sim, state, action))
        // Only a clock can go on from here.
        use <- bool.guard(due(sim, state) != [], Ok(#(state, commits)))
        follows(sim.idle, state, commits)
      })
  }
  case step {
    Error(Stop(problem, commits)) ->
      Error(#(problem, [#(action, commits), ..trace]))
    Ok(#(state, commits)) -> {
      let trace = [#(action, commits), ..trace]
      case action {
        Settle -> settle(sim, state, trace, guard, patience)
        _ -> Ok(#(state, trace))
      }
    }
  }
}

fn settle(
  sim: Simulation(w),
  state: State(w),
  trace: Trace,
  guard: Guard(w),
  left: Int,
) -> Result(#(State(w), Trace), #(Problem, Trace)) {
  case next_step(sim, state) {
    None ->
      guard(fn() { follows(sim.settled, state, []) })
      |> result.replace(#(state, trace))
      |> result.map_error(fn(stop: Stop) { #(stop.problem, trace) })
    Some(_) if left <= 0 -> Error(#(Unsettled, trace))
    Some(action) -> {
      use #(state, trace) <- result.try(perform(
        sim,
        state,
        action,
        trace,
        guard,
      ))
      settle(sim, state, trace, guard, left - 1)
    }
  }
}

/// How a run ended, with what it played and its trace, both reversed.
type Ended(w) {
  Ended(problem: Option(Problem), world: w, played: List(Action), trace: Trace)
}

fn report(ended: Ended(w)) -> Result(Run(w), Failure) {
  let schedule = list.reverse(ended.played)
  let trace = told(ended.trace)
  case ended.problem {
    None -> Ok(Run(ended.world, schedule, trace))
    Some(problem) -> Error(Failure(problem, schedule, trace))
  }
}

pub fn run(
  sim: Simulation(w),
  schedule: List(Action),
) -> Result(Run(w), Failure) {
  report(play(sim, schedule, plain))
}

fn play(
  sim: Simulation(w),
  schedule: List(Action),
  guard: Guard(w),
) -> Ended(w) {
  play_loop(sim, sim.start, schedule, [], [], guard)
}

fn play_loop(
  sim: Simulation(w),
  state: State(w),
  schedule: List(Action),
  played: List(Action),
  trace: Trace,
  guard: Guard(w),
) -> Ended(w) {
  case schedule {
    [] -> Ended(None, state.world, played, trace)
    [action, ..rest] -> {
      let played = [action, ..played]
      case perform(sim, state, action, trace, guard) {
        Ok(#(state, trace)) -> play_loop(sim, state, rest, played, trace, guard)
        Error(#(problem, trace)) ->
          Ended(Some(problem), state.world, played, trace)
      }
    }
  }
}

// --- exploration -----------------------------------------------------------

pub fn explore(
  sim: Simulation(w),
  seed: Int,
  steps: Int,
) -> Result(Run(w), Failure) {
  walk(sim, sim.start, int.absolute_value(seed) * 7919 + 1, steps, [], [])
  |> shorten(sim, _)
  |> report
}

pub fn draw(random: Int) -> Int {
  random * 48_271 % 2_147_483_647
}

fn walk(
  sim: Simulation(w),
  state: State(w),
  random: Int,
  left: Int,
  played: List(Action),
  trace: Trace,
) -> Ended(w) {
  let first = draw(draw(random))
  let second = draw(first)
  let action = case left <= 0, choices(sim, state) {
    True, _ | _, [] -> Settle
    _, kinds -> {
      let kind = pick(kinds, first)
      pick(kind, second)
    }
  }
  let played = [action, ..played]
  case perform(sim, state, action, trace, guarded), action {
    Error(#(problem, trace)), _ ->
      Ended(Some(problem), state.world, played, trace)
    Ok(#(state, trace)), Settle -> Ended(None, state.world, played, trace)
    Ok(#(state, trace)), _ -> walk(sim, state, second, left - 1, played, trace)
  }
}

pub fn pick(from: List(a), random: Int) -> a {
  let assert [chosen, ..] = list.drop(from, random % list.length(from))
  chosen
}

/// What can happen next, by kind. A kind listed twice is chosen twice as often.
/// Nothing is left when all calls are made and no work is pending.
fn choices(sim: Simulation(w), state: State(w)) -> List(List(Action)) {
  let ready = due(sim, state)
  let pending = items(sim, state)
  let #(made, unmade) =
    list.partition(sim.calls, fn(call) {
      list.any(state.contexts, fn(c) {
        c.name == call.context && c.recorded("input:" <> call.id)
      })
    })
  let submits = list.map(unmade, fn(call) { Submit(call.id) })
  let delivers = list.map(ready, fn(item) { Deliver(item.name) })
  let cuts =
    list.flat_map(ready, fn(item) {
      let commits = case item.taker {
        Asker(..) -> 2
        Over(link) -> engine.commits(link)
        Itself | Nobody -> 1
      }
      case commits {
        3 -> [Cut(item.name, 1), Cut(item.name, 2)]
        2 -> [Cut(item.name, 1)]
        _ -> []
      }
    })
  let clocks =
    list.flat_map(pending, fn(item) {
      let assert Ok(c) = find(state, fn(c) { c.name == item.context })
      let due = engine.due(item.ticket)
      case due - c.now {
        wait if wait > 1 -> [
          Advance(c.name, moment.timestamp(due)),
          Advance(c.name, moment.timestamp(due - 1)),
        ]
        1 -> [Advance(c.name, moment.timestamp(due))]
        _ -> []
      }
    })
  // With nothing else left, repeating calls would go on for ever.
  let again = case unmade, pending {
    [], [] -> []
    _, _ -> list.map(made, fn(call) { Submit(call.id) })
  }
  [submits, submits, delivers, delivers, delivers, cuts, clocks, again]
  |> list.filter(fn(kind) { kind != [] })
}

/// Leave out one step at a time while the schedule still fails in the same way.
/// Any part of a schedule is a schedule, so what is left is a real failure.
fn shorten(sim: Simulation(w), ended: Ended(w)) -> Ended(w) {
  use <- bool.guard(ended.problem == None, ended)
  let shorter = without_each(sim, ended, 0)
  case list.length(shorter.played) < list.length(ended.played) {
    True -> shorten(sim, shorter)
    False -> ended
  }
}

fn without_each(sim: Simulation(w), ended: Ended(w), index: Int) -> Ended(w) {
  let #(before, after) = list.split(list.reverse(ended.played), index)
  let fails = fn(schedule) {
    let shorter = play(sim, schedule, guarded)
    case shorter.problem == ended.problem {
      True -> Ok(shorter)
      False -> Error(Nil)
    }
  }
  case after {
    [] -> ended
    [_, ..rest] -> {
      // `Settle` may do as well as all that is left.
      let settled = case rest {
        [_, _, ..] -> fails(list.append(before, [Settle]))
        _ -> Error(Nil)
      }
      case result.lazy_or(settled, fn() { fails(list.append(before, rest)) }) {
        Ok(shorter) -> without_each(sim, shorter, index)
        Error(Nil) -> without_each(sim, ended, index + 1)
      }
    }
  }
}
