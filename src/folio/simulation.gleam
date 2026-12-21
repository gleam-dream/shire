//// Deterministic scheduling over immutable memory stores. Schedules keep
//// typed commands in closures, traces contain ordinary comparable values.

import folio
import folio/error.{type Fault}
import gleam/list
import gleam/result
import gleam/string

pub type State =
  folio.Store(folio.Memory)

pub opaque type Request {
  Request(id: String, run: fn(State, Int) -> Result(#(State, String), Fault))
}

pub fn request(
  id: String,
  endpoint: folio.Endpoint(c, a, r),
  command: c,
) -> Request {
  Request(id, fn(store, now) {
    use #(next, answer) <- result.map(folio.submit(
      store,
      id,
      now,
      endpoint,
      command,
    ))
    #(next, string.inspect(answer))
  })
}

pub type Action {
  Submit(Request)
  Speculate(Request)
  DropReply(Request)
  Advance(Int)
  Deliver(index: Int)
  Duplicate(index: Int)
}

pub type Observation {
  Answer(String, String)
  Tentative(String, String)
  Lost(String)
  Advanced
  /// The delivery and its recorded outcome, as encoded text.
  Delivered(Delivery, folio.Outcome(String, String))
  Failed(Fault)
}

pub type Delivery {
  Delivery(id: String, due: Int, target: String)
}

fn describe(t: folio.Ticket) -> Delivery {
  Delivery(folio.work_id(t), folio.due_at(t), folio.destination(t))
}

pub type Frame {
  Frame(time: Int, observation: Observation, ready: List(Delivery))
}

pub type Run {
  Run(store: State, schedule: List(Action), trace: List(Frame))
}

fn deliver(
  store: State,
  now: Int,
  ticket: folio.Ticket,
) -> Result(#(State, Observation), Fault) {
  use #(next, delivered) <- result.map(folio.deliver(store, ticket, now))
  #(next, Delivered(describe(ticket), delivered.outcome))
}

fn apply(
  store: State,
  now: Int,
  action: Action,
) -> Result(#(State, Observation), Fault) {
  case action {
    Advance(n) if n < 0 -> Error(error.Invalid("clock"))
    Advance(_) -> Ok(#(store, Advanced))
    Deliver(i) | Duplicate(i) if i < 0 -> Error(error.Obsolete)
    Deliver(i) | Duplicate(i) -> {
      use tickets <- result.try(folio.ready(store, now, 1000))
      use t <- result.try(
        list.first(list.drop(tickets, i))
        |> result.replace_error(error.Obsolete),
      )
      case action {
        Duplicate(_) -> {
          use #(next, _) <- result.try(folio.deliver(store, t, now))
          deliver(next, now, t)
        }
        _ -> deliver(store, now, t)
      }
    }
    Submit(r) -> {
      use #(next, answer) <- result.map(r.run(store, now))
      #(next, Answer(r.id, answer))
    }
    DropReply(r) -> {
      use #(next, _) <- result.map(r.run(store, now))
      #(next, Lost(r.id))
    }
    Speculate(r) -> {
      use #(_, answer) <- result.map(r.run(store, now))
      #(store, Tentative(r.id, answer))
    }
  }
}

fn step(
  store: State,
  at: Int,
  action: Action,
) -> Result(#(State, Frame), Fault) {
  let now = case action {
    Advance(n) if n > 0 -> at + n
    _ -> at
  }
  let #(next, observation) = case apply(store, now, action) {
    Ok(pair) -> pair
    Error(e) -> #(store, Failed(e))
  }
  use ready <- result.map(folio.ready(next, now, 1000))
  #(next, Frame(now, observation, list.map(ready, describe)))
}

pub fn run(start: State, schedule: List(Action)) -> Result(Run, Fault) {
  use #(end, _, frames) <- result.map(
    list.try_fold(schedule, #(start, 0, []), fn(acc, action) {
      use #(store, frame) <- result.map(step(acc.0, acc.1, action))
      #(store, frame.time, [frame, ..acc.2])
    }),
  )
  Run(end, schedule, list.reverse(frames))
}

/// Explore at most budget actions, including abandoned branches, lost
/// answers and duplicate submissions. Save the schedule to reproduce a run
/// without relying on a particular version of the generator.
pub fn explore(
  start: State,
  requests: List(Request),
  seed: Int,
  budget: Int,
) -> Result(Run, Fault) {
  explore_loop(start, 0, requests, seed, budget, [], [])
}

fn explore_loop(
  store: State,
  now: Int,
  requests: List(Request),
  seed: Int,
  left: Int,
  actions: List(Action),
  frames: List(Frame),
) -> Result(Run, Fault) {
  let random = { seed * 1_103_515_245 + 12_345 } % 2_147_483_647
  let ready = case frames {
    [frame, ..] -> frame.ready
    [] -> []
  }
  use pending <- result.try(folio.ready(store, 9_223_372_036_854_775_807, 1))
  case left <= 0, requests, pending {
    True, _, _ | _, [], [] ->
      Ok(Run(store, list.reverse(actions), list.reverse(frames)))
    _, _, _ -> {
      let #(action, rest) = case requests, ready, pending, random % 7 {
        [], [], [ticket, ..], _ -> #(Advance(folio.due_at(ticket) - now), [])
        [], _, _, 0 -> #(Duplicate(random % list.length(ready)), [])
        [], _, _, _ -> #(Deliver(random % list.length(ready)), [])
        _, [_, ..], _, 0 -> #(Deliver(random % list.length(ready)), requests)
        _, _, _, 1 -> #(Advance(1), requests)
        [_, ..], _, _, n -> {
          let index = random % list.length(requests)
          let prefix = list.take(requests, index)
          case list.drop(requests, index) {
            [r, ..tail] ->
              case n {
                2 -> #(Speculate(r), requests)
                3 -> #(DropReply(r), requests)
                _ -> #(Submit(r), list.append(prefix, tail))
              }
            [] -> #(Advance(1), requests)
          }
        }
      }
      use #(next, frame) <- result.try(step(store, now, action))
      explore_loop(
        next,
        frame.time,
        rest,
        random,
        left - 1,
        [action, ..actions],
        [frame, ..frames],
      )
    }
  }
}
