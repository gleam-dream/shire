//// Deterministic scheduling over immutable memory stores. Schedules keep
//// typed commands in closures, traces contain ordinary comparable values.

import folio/error.{type Fault}
import folio/internal/engine
import folio/runtime.{type Memory, type Recorded, type Store, type Ticket}
import folio/workflow
import gleam/list
import gleam/option.{None, Some}
import gleam/result

pub opaque type Request {
  Request(
    id: String,
    run: fn(Store(Memory)) -> Result(#(Store(Memory), Recorded), Fault),
  )
}

/// Submit `command` to `address` under `id`. Its observation carries the
/// outcome the store recorded.
pub fn request(
  id: String,
  address: workflow.Address(c, a, r),
  command: c,
) -> Request {
  Request(id, fn(store) {
    use #(next, _) <- result.try(runtime.submit(store, id, address, command))
    use audit <- result.try(runtime.audit(next, id))
    case audit {
      Some(audit) -> Ok(#(next, audit.recorded))
      None -> Error(error.Mismatch(id))
    }
  })
}

pub type Action {
  Submit(Request)
  Speculate(Request)
  DropReply(Request)
  Advance(Int)
  Deliver(index: Int)
  /// Deliver the ready item at `index` twice, as a redelivery after a lost
  /// acknowledgement would.
  Redeliver(index: Int)
}

pub type Observation {
  Answer(String, Recorded)
  Tentative(String, Recorded)
  Lost(String)
  Advanced
  /// The delivery and what it recorded.
  Delivered(Scheduled, Recorded)
  Failed(Fault)
}

/// Scheduled work, as a frame lists it.
pub type Scheduled {
  Scheduled(id: String, due: Int, workflow: String)
}

fn describe(t: Ticket) -> Scheduled {
  Scheduled(runtime.id(t), runtime.due(t), runtime.workflow(t))
}

pub type Frame {
  Frame(time: Int, observation: Observation, ready: List(Scheduled))
}

pub type Run {
  Run(store: Store(Memory), schedule: List(Action), trace: List(Frame))
}

fn deliver(
  store: Store(Memory),
  ticket: Ticket,
) -> Result(#(Store(Memory), Observation), Fault) {
  use #(next, recorded) <- result.map(runtime.deliver(store, ticket))
  #(next, Delivered(describe(ticket), recorded))
}

fn apply(
  store: Store(Memory),
  action: Action,
) -> Result(#(Store(Memory), Observation), Fault) {
  case action {
    Advance(n) if n < 0 -> Error(error.Invalid("clock"))
    Advance(_) -> Ok(#(store, Advanced))
    Deliver(i) | Redeliver(i) if i < 0 -> Error(error.Obsolete)
    Deliver(i) | Redeliver(i) -> {
      use tickets <- result.try(runtime.ready(store, 1000))
      use t <- result.try(
        list.first(list.drop(tickets, i))
        |> result.replace_error(error.Obsolete),
      )
      case action {
        Redeliver(_) -> {
          use #(next, _) <- result.try(runtime.deliver(store, t))
          deliver(next, t)
        }
        _ -> deliver(store, t)
      }
    }
    Submit(r) -> {
      use #(next, answer) <- result.map(r.run(store))
      #(next, Answer(r.id, answer))
    }
    DropReply(r) -> {
      use #(next, _) <- result.map(r.run(store))
      #(next, Lost(r.id))
    }
    Speculate(r) -> {
      use #(_, answer) <- result.map(r.run(store))
      #(store, Tentative(r.id, answer))
    }
  }
}

fn step(
  store: Store(Memory),
  at: Int,
  action: Action,
) -> Result(#(Store(Memory), Frame), Fault) {
  let now = case action {
    Advance(n) if n > 0 -> at + n
    _ -> at
  }
  use store <- result.try(runtime.at(store, now))
  let #(next, observation) = case apply(store, action) {
    Ok(pair) -> pair
    Error(e) -> #(store, Failed(e))
  }
  use ready <- result.map(runtime.ready(next, 1000))
  #(next, Frame(now, observation, list.map(ready, describe)))
}

/// Run a schedule from the store's clock. Each frame sets the clock to its
/// time, so an `Advance` moves it forward and nothing moves it back.
pub fn run(start: Store(Memory), schedule: List(Action)) -> Result(Run, Fault) {
  use clock <- result.try(runtime.now(start))
  use #(end, _, frames) <- result.map(
    list.try_fold(schedule, #(start, clock, []), fn(acc, action) {
      use #(store, frame) <- result.map(step(acc.0, acc.1, action))
      #(store, frame.time, [frame, ..acc.2])
    }),
  )
  Run(end, schedule, list.reverse(frames))
}

/// Explore at most budget actions, including abandoned branches, lost
/// answers and duplicate submissions. Save the schedule to reproduce a run
/// without relying on a particular version of the generator. Exploration
/// starts at the store's clock.
pub fn explore(
  start: Store(Memory),
  requests: List(Request),
  seed: Int,
  budget: Int,
) -> Result(Run, Fault) {
  use clock <- result.try(runtime.now(start))
  explore_loop(start, clock, requests, seed, budget, [], [])
}

fn explore_loop(
  store: Store(Memory),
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
  use pending <- result.try(engine.upcoming(store, 1))
  case left <= 0, requests, pending {
    True, _, _ | _, [], [] ->
      Ok(Run(store, list.reverse(actions), list.reverse(frames)))
    _, _, _ -> {
      let #(action, rest) = case requests, ready, pending, random % 7 {
        [], [], [ticket, ..], _ -> #(Advance(runtime.due(ticket) - now), [])
        [], _, _, 0 -> #(Redeliver(random % list.length(ready)), [])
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
