//// The grid operator, an outside service with a memory of its own, and how
//// `contracts` asks it. It knows nothing of our database: an order comes in with
//// an ID, and what it says goes back in the reply or by a webhook, or not at
//// all. Here it is a process instead of a server somewhere else.

import contracts.{type Contracts, type GridOrder}
import contracts/ids.{type Household}
import contracts/switch.{type GridAnswer, GridAccepted, GridAnswered, GridUndone}
import gleam/dict.{type Dict}
import gleam/erlang/process.{type Subject}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/set.{type Set}
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import shire/error.{
  type Declined, type Fault, Busy, Rejected, RetryLater, SchemaChanged, Standby,
  Storage, Uncertain,
}
import shire/port.{type Postgres}
import shire/runtime.{type Store}

// --- the service -----------------------------------------------------------

pub opaque type Grid {
  Grid(requests: Subject(Request))
}

/// How it treats an order that it has not seen.
pub type Manner {
  AtOnce(GridAnswer)
  /// In the reply, and by a webhook as well.
  BothWays(GridAnswer)
  /// It takes the order, and says nothing until somebody there decides it.
  Silent
}

pub type Reply {
  Now(GridAnswer)
  Later
}

/// What a webhook brings. It has the same ID when it is sent again.
pub type Notice {
  Notice(id: String, order: GridOrder, answer: GridAnswer)
}

type Request {
  Ask(id: String, order: GridOrder, reply: Subject(Result(Reply, Declined)))
  Decide(order: GridOrder, answer: GridAnswer, reply: Subject(Result(Nil, Nil)))
  Has(order: GridOrder, reply: Subject(Bool))
  Notify(Notice)
  CallBack(webhook: fn(Notice) -> Int)
  Switched(reply: Subject(Set(#(Household, Int))))
}

/// Each order with what was decided, the switches that it has carried out and
/// not undone, and where it sends its notices.
type Memory {
  Memory(
    orders: Dict(String, #(GridOrder, Option(GridAnswer))),
    switched: Set(#(Household, Int)),
    webhook: fn(Notice) -> Int,
  )
}

pub fn start(manner: fn(GridOrder) -> Manner) -> Grid {
  let started = process.new_subject()
  process.spawn(fn() {
    let requests = process.new_subject()
    process.send(started, requests)
    serve(Memory(dict.new(), set.new(), fn(_) { 503 }), requests, manner)
  })
  Grid(process.receive_forever(started))
}

/// Where our web server is from now on. `webhook` calls it and gives its HTTP
/// status. After anything but 200 the notice is sent again.
pub fn call_back(grid: Grid, webhook: fn(Notice) -> Int) -> Nil {
  process.send(grid.requests, CallBack(webhook))
}

/// Give it an order. The same ID is the same order, and is carried out once.
/// `RetryLater` is no answer: nobody knows whether it has the order.
pub fn ask(
  grid: Grid,
  id: String,
  order: GridOrder,
) -> Result(Reply, Declined) {
  let reply = process.new_subject()
  process.send(grid.requests, Ask(id, order, reply))
  case process.receive(reply, within: 3000) {
    Ok(answer) -> answer
    Error(Nil) -> Error(RetryLater("no reply in 3 seconds"))
  }
}

/// Somebody there decides an order that it was silent about, and the webhook
/// brings the answer. `Error` if it has no such order.
pub fn decide(
  grid: Grid,
  order: GridOrder,
  answer: GridAnswer,
) -> Result(Nil, Nil) {
  process.call(grid.requests, 3000, Decide(order, answer, _))
}

/// Whether it has an order that nobody there has decided.
pub fn has(grid: Grid, order: GridOrder) -> Bool {
  process.call(grid.requests, 3000, Has(order, _))
}

/// The switches that it has carried out and not undone.
pub fn switched(grid: Grid) -> Set(#(Household, Int)) {
  process.call(grid.requests, 3000, Switched)
}

fn serve(
  memory: Memory,
  requests: Subject(Request),
  manner: fn(GridOrder) -> Manner,
) -> Nil {
  let notify = fn(id, order, answer) {
    process.send(requests, Notify(Notice(id, order, answer)))
  }
  let memory = case process.receive_forever(requests) {
    Ask(id, order, reply) ->
      case dict.get(memory.orders, id) {
        Ok(#(known, _)) if known != order -> {
          process.send(reply, Error(Rejected("this ID is another order's")))
          memory
        }
        Ok(#(_, Some(answer))) -> {
          process.send(reply, Ok(Now(answer)))
          memory
        }
        Ok(#(_, None)) -> {
          process.send(reply, Ok(Later))
          memory
        }
        Error(Nil) ->
          case manner(order) {
            AtOnce(answer) -> {
              process.send(reply, Ok(Now(answer)))
              decided(memory, id, order, answer)
            }
            BothWays(answer) -> {
              notify(id, order, answer)
              process.send(reply, Ok(Now(answer)))
              decided(memory, id, order, answer)
            }
            Silent -> {
              process.send(reply, Ok(Later))
              let orders = dict.insert(memory.orders, id, #(order, None))
              Memory(..memory, orders:)
            }
          }
      }
    Decide(order, answer, reply) ->
      case list.key_find(open(memory), order) {
        Ok(id) -> {
          process.send(reply, Ok(Nil))
          notify(id, order, answer)
          decided(memory, id, order, answer)
        }
        Error(Nil) -> {
          process.send(reply, Error(Nil))
          memory
        }
      }
    Has(order, reply) -> {
      let found = list.key_find(open(memory), order)
      process.send(reply, result.is_ok(found))
      memory
    }
    Notify(notice) -> {
      case memory.webhook(notice) {
        200 -> Nil
        _ -> {
          process.send_after(requests, 100, Notify(notice))
          Nil
        }
      }
      memory
    }
    CallBack(webhook) -> Memory(..memory, webhook:)
    Switched(reply) -> {
      process.send(reply, memory.switched)
      memory
    }
  }
  serve(memory, requests, manner)
}

fn decided(
  memory: Memory,
  id: String,
  order: GridOrder,
  answer: GridAnswer,
) -> Memory {
  let changed = #(order.household, order.switch)
  let switched = case answer {
    GridAccepted -> set.insert(memory.switched, changed)
    GridUndone -> set.delete(memory.switched, changed)
    switch.GridRefused | switch.GridTooLate -> memory.switched
  }
  let orders = dict.insert(memory.orders, id, #(order, Some(answer)))
  Memory(..memory, orders:, switched:)
}

/// The orders that nobody has decided, with their IDs.
fn open(memory: Memory) -> List(#(GridOrder, String)) {
  use #(id, #(order, answer)) <- list.filter_map(dict.to_list(memory.orders))
  case answer {
    None -> Ok(#(order, id))
    Some(_) -> Error(Nil)
  }
}

// --- how `contracts` asks it -----------------------------------------------

/// The orders of one household go one after the other. `order` gives an order to
/// the service. It answers `Ok` only once the service has kept the order, under
/// its ID, because the same order may come again.
pub fn connect(
  store: Store(Postgres),
  app: Contracts(Postgres),
  order: fn(String, GridOrder) -> Result(Reply, Declined),
) -> Result(Store(Postgres), Fault) {
  runtime.connect(
    store,
    app.grid,
    one_at_a_time_by: fn(order) { order.household.id },
    to: receiver(store, app, order),
  )
}

/// Records what the service says before the delivery ends.
pub fn receiver(
  store: Store(Postgres),
  app: Contracts(Postgres),
  ask: fn(String, GridOrder) -> Result(Reply, Declined),
) -> fn(String, GridOrder, Timestamp) -> Result(Nil, Declined) {
  // The whole call has 5 seconds: 3 for the service, and 1.5 for this turn.
  let store = runtime.within(store, duration.milliseconds(1500))
  fn(id, order, _now) {
    case ask(id, order) {
      // Perhaps it has the order. The next call has the same ID.
      Error(declined) -> Error(declined)
      Ok(Later) -> Ok(Nil)
      Ok(Now(answer)) ->
        case
          runtime.submit(store, id <> ":reply", app.switch, said(order, answer))
        {
          // Refused is recorded too: the webhook was first.
          Ok(_) -> Ok(Nil)
          Error(Busy)
          | Error(Uncertain)
          | Error(Standby)
          | Error(SchemaChanged)
          | Error(Storage("53" <> _)) ->
            Error(RetryLater("the answer is not recorded"))
          Error(fault) -> Error(Rejected(string.inspect(fault)))
        }
    }
  }
}

/// What our web server does with a notice, and the HTTP status that it gives.
pub fn webhook(
  store: Store(Postgres),
  app: Contracts(Postgres),
) -> fn(Notice) -> Int {
  fn(notice: Notice) {
    let answered = said(notice.order, notice.answer)
    case runtime.submit(store, "grid:" <> notice.id, app.switch, answered) {
      Ok(_) -> 200
      Error(_) -> 503
    }
  }
}

fn said(order: GridOrder, answer: GridAnswer) -> switch.Command {
  GridAnswered(order.household, order.switch, answer)
}
