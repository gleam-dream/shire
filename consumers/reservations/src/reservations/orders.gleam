//// The orders context, rooted on the order id, in its own schema.
////
//// One workflow, `order`, owns an order and its lines. Placing an order
//// publishes one hold request per line through the `hold_commands` outlet.
//// What came of each comes back as a `Reply` command on the same address.
//// When every line is held the order confirms all of them; when any line is
//// refused or has lapsed it releases every line it holds, including lines
//// already confirmed, and releases late grants as they arrive. `PlaceOrder`
//// is owed its answer until the order is complete or has failed. `RemoveOrder`
//// deletes an order in which nothing moves any more, and has inventory remove
//// its holds.

import folio/codec.{type Codec}
import folio/context
import folio/error.{type Fault}
import folio/port.{
  type Db, type Failure, type Memory, type Port, type Postgres, type Step,
  type Writing,
}
import folio/runtime.{type Store}
import folio/workflow.{type Address}
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/timestamp.{type Timestamp}
import reservations/contract.{type HoldCommand, most}
import reservations/orders/sql

pub type OrderStatus {
  Pending
  Confirming
  Complete
  Failed
}

pub type LineStatus {
  Requested
  Held
  Confirmed
  Refused
  Lapsed
  Releasing
  Released
}

pub type Order {
  Order(customer: String, expires_at: Int, status: OrderStatus)
}

pub type Line {
  Line(quantity: Int, status: LineStatus)
}

/// What inventory said about one line's hold.
pub type HoldReply {
  Granted
  Rejected(reason: String)
  ConfirmAccepted
  ConfirmRejected(reason: String)
  CancelDone
}

pub type OrderCommand {
  PlaceOrder(
    order: String,
    customer: String,
    lines: List(#(String, Int)),
    expires_at: Int,
  )
  Reply(order: String, sku: String, reply: HoldReply)
  RemoveOrder(order: String)
}

pub type OrderRefusal {
  OrderExists
  UnknownOrder
  EmptyOrder
  /// A line that inventory could not hold. It has no SKU, or its quantity is
  /// not positive or past `contract.most`, or the expiry, which every line has
  /// from the order, is negative or past it.
  InvalidLine(sku: String)
  DuplicateLine(sku: String)
  /// The order failed, because inventory would not hold this line.
  Unavailable(sku: String)
  /// A reply that no longer changes anything: a duplicate, or one that
  /// arrived after a later fact about the same line.
  Stale(sku: String)
  /// Inventory still owes a reply about a line.
  Unfinished
}

pub type Orders(mode) {
  Orders(
    definition: context.Definition(mode),
    order: Address(OrderCommand, OrderStatus, OrderRefusal),
    commands: workflow.Outlet(HoldCommand),
  )
}

/// An order with its lines, sorted by SKU.
pub type View {
  View(order: Option(Order), lines: List(#(String, Line)))
}

/// The order row, the lines that changed, and the commands to publish.
pub type Change {
  Change(order: Order, lines: List(#(String, Line)), send: List(HoldCommand))
}

/// What a turn does to an order.
pub type Write {
  Put(Change)
  Delete(send: List(HoldCommand))
}

/// The state is the whole order; there are no facts.
pub type OrderPort(mode) =
  Port(mode, OrderCommand, View, Nil, Write)

const order_statuses = [
  #("pending", Pending),
  #("confirming", Confirming),
  #("complete", Complete),
  #("failed", Failed),
]

const line_statuses = [
  #("requested", Requested),
  #("held", Held),
  #("confirmed", Confirmed),
  #("refused", Refused),
  #("lapsed", Lapsed),
  #("releasing", Releasing),
  #("released", Released),
]

fn order_tag(status: OrderStatus) -> String {
  case status {
    Pending -> "pending"
    Confirming -> "confirming"
    Complete -> "complete"
    Failed -> "failed"
  }
}

fn line_tag(status: LineStatus) -> String {
  case status {
    Requested -> "requested"
    Held -> "held"
    Confirmed -> "confirmed"
    Refused -> "refused"
    Lapsed -> "lapsed"
    Releasing -> "releasing"
    Released -> "released"
  }
}

/// The context's name is its schema's, which the queries spell out.
pub fn new(port: OrderPort(mode)) -> Result(Orders(mode), context.Problem) {
  deciding(port, decide)
}

/// The context with another decision, for a test that needs a wrong one.
pub fn deciding(
  port: OrderPort(mode),
  decide: fn(View, OrderCommand, Timestamp) ->
    workflow.Decision(OrderStatus, Write, OrderRefusal),
) -> Result(Orders(mode), context.Problem) {
  let ctx = context.rooted("orders", codec.text) |> context.revision(1)
  let #(ctx, commands) =
    workflow.outlet(ctx, "hold_commands", contract.hold_command())
  let #(ctx, order) =
    workflow.at(
      ctx,
      "order",
      key: fn(c: OrderCommand) { c.order },
      command: order_command(),
      answer: codec.initial("order answer", codec.enum(order_statuses)),
      refusal: order_refusal(),
    )

  let ordering =
    workflow.define(
      order,
      port |> port.recorded(state: view_state(), facts: codec.unit),
      decide: fn(view: View, _, command, now) { decide(view, command, now) },
      evolve: fn(view: View, write: Write) {
        case write {
          Put(change) ->
            View(Some(change.order), merge(view.lines, change.lines))
          Delete(_) -> View(None, [])
        }
      },
      react: fn(s, _) {
        case s.change {
          Put(change) -> change.send
          Delete(send) -> send
        }
        |> list.map(workflow.publish(commands, _))
      },
    )

  use definition <- result.map(
    ctx |> context.workflow(ordering) |> context.build,
  )
  Orders(definition:, order:, commands:)
}

/// The lines with the changed ones replaced or added, sorted by SKU as the
/// query `lines` returns them.
fn merge(
  lines: List(#(String, Line)),
  changed: List(#(String, Line)),
) -> List(#(String, Line)) {
  list.fold(changed, lines, fn(all, line) { list.key_set(all, line.0, line.1) })
  |> by_sku
}

fn by_sku(lines: List(#(String, Line))) -> List(#(String, Line)) {
  list.sort(lines, fn(a, b) { string.compare(a.0, b.0) })
}

/// The order's decision, pure. Exported for the memory transport.
pub fn decide(
  view: View,
  command: OrderCommand,
  _now: Timestamp,
) -> workflow.Decision(OrderStatus, Write, OrderRefusal) {
  case command, view.order {
    PlaceOrder(..), Some(_) -> workflow.Refuse(OrderExists)
    PlaceOrder(lines: [], ..), None -> workflow.Refuse(EmptyOrder)
    PlaceOrder(order, customer, lines, expires_at), None ->
      case validate(lines, expires_at, []) {
        Error(refusal) -> workflow.Refuse(refusal)
        Ok(Nil) ->
          workflow.Owe(
            Put(Change(
              Order(customer, expires_at, Pending),
              list.map(lines, fn(l) { #(l.0, Line(l.1, Requested)) }),
              list.map(lines, fn(l) {
                contract.Place(l.0, order, l.1, expires_at)
              }),
            )),
          )
      }
    Reply(..), None | RemoveOrder(_), None -> workflow.Refuse(UnknownOrder)
    RemoveOrder(id), Some(current) ->
      case removal(id, view.lines) {
        Ok(send) -> workflow.Accept(current.status, Delete(send))
        Error(Nil) -> workflow.Refuse(Unfinished)
      }
    Reply(order, sku, reply), Some(current) ->
      case list.key_find(view.lines, sku) {
        Error(Nil) -> workflow.Refuse(Stale(sku))
        Ok(line) ->
          case answer(order, current, view.lines, sku, line, reply) {
            Ok(change) -> {
              let status = change.order.status
              case status {
                Complete -> workflow.Settle(Ok(status), status, Put(change))
                Failed if current.status != Failed ->
                  workflow.Settle(Error(Unavailable(sku)), status, Put(change))
                Pending | Confirming | Failed ->
                  workflow.Accept(status, Put(change))
              }
            }
            Error(Nil) -> workflow.Refuse(Stale(sku))
          }
      }
  }
}

/// The holds that inventory has of an order's lines, to be removed.
/// `Error(Nil)` while a reply is still to come.
fn removal(
  id: String,
  lines: List(#(String, Line)),
) -> Result(List(HoldCommand), Nil) {
  list.try_map(lines, fn(pair) {
    case { pair.1 }.status {
      Confirmed | Lapsed | Released -> Ok([contract.Remove(pair.0, id)])
      Refused -> Ok([])
      Requested | Held | Releasing -> Error(Nil)
    }
  })
  |> result.map(list.flatten)
}

fn validate(
  lines: List(#(String, Int)),
  expires_at: Int,
  seen: List(String),
) -> Result(Nil, OrderRefusal) {
  case lines {
    [] -> Ok(Nil)
    [#(sku, quantity), ..]
      if quantity <= 0
      || quantity > most
      || expires_at < 0
      || expires_at > most
      || sku == ""
    -> Error(InvalidLine(sku))
    [#(sku, _), ..rest] ->
      case list.contains(seen, sku) {
        True -> Error(DuplicateLine(sku))
        False -> validate(rest, expires_at, [sku, ..seen])
      }
  }
}

/// One reply for one line. `Error(Nil)` means the reply is stale.
fn answer(
  id: String,
  order: Order,
  lines: List(#(String, Line)),
  sku: String,
  line: Line,
  reply: HoldReply,
) -> Result(Change, Nil) {
  let set = fn(status) { #(sku, Line(..line, status:)) }
  case reply, line.status, order.status {
    Granted, Requested, Pending -> {
      let after = merge(lines, [set(Held)])
      case list.all(after, fn(pair) { { pair.1 }.status == Held }) {
        False -> Ok(Change(order, [set(Held)], []))
        True ->
          Ok(Change(
            Order(..order, status: Confirming),
            [set(Held)],
            list.map(after, fn(pair) { contract.Confirm(pair.0, id) }),
          ))
      }
    }
    // A grant for an order that already failed: release it at once.
    Granted, Requested, Failed ->
      Ok(Change(order, [set(Releasing)], [contract.Cancel(sku, id)]))
    Rejected(_), Requested, Failed -> Ok(Change(order, [set(Refused)], []))
    Rejected(_), Requested, _ -> Ok(fail(id, order, lines, set(Refused)))
    ConfirmAccepted, Held, Confirming -> {
      let after = merge(lines, [set(Confirmed)])
      let status = case
        list.all(after, fn(pair) { { pair.1 }.status == Confirmed })
      {
        True -> Complete
        False -> Confirming
      }
      Ok(Change(Order(..order, status:), [set(Confirmed)], []))
    }
    ConfirmRejected(_), Held, Confirming ->
      Ok(fail(id, order, lines, set(Lapsed)))
    CancelDone, Releasing, _ -> Ok(Change(order, [set(Released)], []))
    _, _, _ -> Error(Nil)
  }
}

/// The compensation: the order fails, and every other line that holds
/// stock (held or already confirmed) is released.
fn fail(
  id: String,
  order: Order,
  lines: List(#(String, Line)),
  failed: #(String, Line),
) -> Change {
  let releases =
    list.filter_map(lines, fn(pair) {
      let #(sku, line) = pair
      case
        sku != failed.0 && { line.status == Held || line.status == Confirmed }
      {
        True ->
          Ok(#(
            #(sku, Line(..line, status: Releasing)),
            contract.Cancel(sku, id),
          ))
        False -> Error(Nil)
      }
    })
  Change(
    Order(..order, status: Failed),
    [failed, ..list.map(releases, fn(r) { r.0 })],
    list.map(releases, fn(r) { r.1 }),
  )
}

fn hold_reply() -> Codec(HoldReply) {
  let granted = codec.constant("granted", Granted)
  let rejected = codec.variant("rejected", codec.text, Rejected)
  let confirmed = codec.constant("confirmed", ConfirmAccepted)
  let unconfirmed =
    codec.variant("confirm_rejected", codec.text, ConfirmRejected)
  let released = codec.constant("released", CancelDone)
  codec.variants(
    [
      codec.case_of(granted),
      codec.case_of(rejected),
      codec.case_of(confirmed),
      codec.case_of(unconfirmed),
      codec.case_of(released),
    ],
    fn(r) {
      case r {
        Granted -> codec.tag(granted, Nil)
        Rejected(reason) -> codec.tag(rejected, reason)
        ConfirmAccepted -> codec.tag(confirmed, Nil)
        ConfirmRejected(reason) -> codec.tag(unconfirmed, reason)
        CancelDone -> codec.tag(released, Nil)
      }
    },
  )
}

pub fn order_command() -> Codec(OrderCommand) {
  let place =
    codec.variant(
      "place",
      codec.pair(
        codec.pair(codec.text, codec.text),
        codec.pair(
          codec.list(codec.pair(codec.text, codec.integer)),
          codec.integer,
        ),
      ),
      fn(p) { PlaceOrder(p.0.0, p.0.1, p.1.0, p.1.1) },
    )
  let reply =
    codec.variant(
      "reply",
      codec.pair(codec.pair(codec.text, codec.text), hold_reply()),
      fn(p) { Reply(p.0.0, p.0.1, p.1) },
    )
  let remove = codec.variant("remove", codec.text, RemoveOrder)
  codec.initial(
    "order",
    codec.variants(
      [codec.case_of(place), codec.case_of(reply), codec.case_of(remove)],
      fn(c) {
        case c {
          PlaceOrder(order, customer, items, expires_at) ->
            codec.tag(place, #(#(order, customer), #(items, expires_at)))
          Reply(order, sku, answer) ->
            codec.tag(reply, #(#(order, sku), answer))
          RemoveOrder(order) -> codec.tag(remove, order)
        }
      },
    ),
  )
}

pub fn order_refusal() -> Codec(OrderRefusal) {
  let exists = codec.constant("exists", OrderExists)
  let unknown = codec.constant("unknown", UnknownOrder)
  let empty = codec.constant("empty", EmptyOrder)
  let invalid = codec.variant("invalid_line", codec.text, InvalidLine)
  let duplicate = codec.variant("duplicate_line", codec.text, DuplicateLine)
  let unavailable = codec.variant("unavailable", codec.text, Unavailable)
  let stale = codec.variant("stale", codec.text, Stale)
  let unfinished = codec.constant("unfinished", Unfinished)
  codec.initial(
    "order refusal",
    codec.variants(
      [
        codec.case_of(exists),
        codec.case_of(unknown),
        codec.case_of(empty),
        codec.case_of(invalid),
        codec.case_of(duplicate),
        codec.case_of(unavailable),
        codec.case_of(stale),
        codec.case_of(unfinished),
      ],
      fn(r) {
        case r {
          OrderExists -> codec.tag(exists, Nil)
          UnknownOrder -> codec.tag(unknown, Nil)
          EmptyOrder -> codec.tag(empty, Nil)
          InvalidLine(sku) -> codec.tag(invalid, sku)
          DuplicateLine(sku) -> codec.tag(duplicate, sku)
          Unavailable(sku) -> codec.tag(unavailable, sku)
          Stale(sku) -> codec.tag(stale, sku)
          Unfinished -> codec.tag(unfinished, Nil)
        }
      },
    ),
  )
}

// --- evidence for replay ---------------------------------------------------

fn view_state() -> Codec(View) {
  let order =
    codec.pair(
      codec.text,
      codec.pair(codec.integer, codec.enum(order_statuses)),
    )
  let line =
    codec.pair(codec.text, codec.pair(codec.integer, codec.enum(line_statuses)))
  codec.pair(codec.option(order), codec.list(line))
  |> codec.map(
    format: "order state",
    into: fn(view: View) {
      #(
        option.map(view.order, fn(o) {
          #(o.customer, #(o.expires_at, o.status))
        }),
        list.map(view.lines, fn(l) {
          #(l.0, #({ l.1 }.quantity, { l.1 }.status))
        }),
      )
    },
    from: fn(p) {
      Ok(View(
        option.map(p.0, fn(o) { Order(o.0, o.1.0, o.1.1) }),
        list.map(p.1, fn(l) { #(l.0, Line(l.1.0, l.1.1)) }),
      ))
    },
  )
}

// --- memory ----------------------------------------------------------------

/// The orders by id.
pub fn memory() -> OrderPort(Memory(Dict(String, View))) {
  port.memory(
    load: fn(orders, c: OrderCommand) {
      #(dict.get(orders, c.order) |> result.unwrap(View(None, [])), Nil)
    },
    save: fn(orders, s) {
      case s.change {
        Put(_) -> dict.insert(orders, s.command.order, s.after)
        Delete(_) -> dict.delete(orders, s.command.order)
      }
    },
  )
}

// --- PostgreSQL ------------------------------------------------------------

pub fn postgres() -> OrderPort(Postgres) {
  port.postgres(
    load: fn(db, c: OrderCommand) {
      use view <- result.map(read(db, c.order))
      #(view, Nil)
    },
    save:,
  )
}

/// One order as the tables hold it, outside any turn.
pub fn stored(store: Store(Postgres), id: String) -> Result(View, Fault) {
  runtime.read(store, read(_, id))
}

/// What a customer ordered: the IDs, which inventory also has.
pub fn of_customer(
  store: Store(Postgres),
  customer: String,
) -> Result(List(String), Fault) {
  use db <- runtime.read(store)
  use rows <- result.map(port.rows(db, sql.of_customer(_, customer)))
  list.map(rows, fn(row) { row.order_id })
}

/// Whether a command concerns this customer or one of their orders, for
/// `runtime.erase`.
pub fn about(
  customer: String,
  orders: List(String),
) -> fn(String, String, Timestamp) -> Result(Bool, Nil) {
  let theirs = list.contains(orders, _)
  fn(workflow, command, _) {
    case workflow {
      "order" -> {
        use command <- result.map(codec.decode(order_command(), command))
        case command {
          PlaceOrder(customer: name, ..) if name == customer -> True
          _ -> theirs(command.order)
        }
      }
      "hold_commands" ->
        codec.decode(contract.hold_command(), command)
        |> result.map(fn(c) { theirs(c.hold) })
      _ -> Error(Nil)
    }
  }
}

fn read(db: Db(access), id: String) -> Result(View, Failure) {
  use order <- result.try(port.optional(db, sql.order(_, id)))
  use lines <- result.try(port.rows(db, sql.lines(_, id)))
  use order <- result.try(case order {
    Some(row) ->
      status(order_statuses, row.status)
      |> result.map(fn(s) { Some(Order(row.customer, row.expires_at, s)) })
    None -> Ok(None)
  })
  use lines <- result.map(
    list.try_map(lines, fn(row) {
      use status <- result.map(status(line_statuses, row.status))
      #(row.sku, Line(row.quantity, status))
    }),
  )
  View(order, lines)
}

fn status(statuses: List(#(String, a)), tag: String) -> Result(a, Failure) {
  list.key_find(statuses, tag)
  |> result.replace_error(port.unexpected("status " <> tag))
}

/// The order first and then its lines by SKU, so every turn writes in one
/// order.
fn save(
  db: Db(Writing),
  s: Step(OrderCommand, View, Write),
) -> Result(Nil, Failure) {
  let id = s.command.order
  case s.change {
    Put(change) -> put(db, id, change)
    Delete(_) -> port.wrote(db, sql.remove(_, id), rows: 1)
  }
}

fn put(db: Db(Writing), id: String, change: Change) -> Result(Nil, Failure) {
  let Change(order:, lines:, ..) = change
  use _ <- result.try(port.wrote(
    db,
    sql.put_order(
      _,
      id,
      order.customer,
      order.expires_at,
      order_tag(order.status),
    ),
    rows: 1,
  ))
  port.each(db, lines, key: fn(line) { line.0 }, query: fn(db, line) {
    let #(sku, Line(quantity:, status:)) = line
    sql.put_line(db, id, sku, quantity, line_tag(status))
  })
}
