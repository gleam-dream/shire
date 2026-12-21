//// The orders context, rooted on the order id, in its own schema.
////
//// One workflow, `order`, owns an order and its lines. Placing an order
//// publishes one hold request per line through the `hold_commands` outlet.
//// Replies come back as `Reply` commands on the same address: from the
//// outlet's receiver (the answer to each command) and from inventory's
//// `hold_events` outlet (a hold lapsed). When every line is held the order
//// confirms all of them; when any line is refused or lapses it releases
//// every line it holds, including lines already confirmed, and releases
//// late grants as they arrive.

import folio
import folio/codec.{type Codec}
import folio/columns.{type Fields}
import folio/context
import folio/data
import folio/mapping
import folio/storage
import folio/workflow.{type Address}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import reservations/contract.{type HoldCommand}
import reservations/wire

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
  Expired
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
}

pub type OrderRefusal {
  OrderExists
  UnknownOrder
  EmptyOrder
  InvalidLine(sku: String)
  DuplicateLine(sku: String)
  /// A reply that no longer changes anything: a duplicate, or one that
  /// arrived after a later fact about the same line.
  Stale(sku: String)
}

pub type Orders {
  Orders(
    definition: context.Definition,
    order: Address(OrderCommand, OrderStatus, OrderRefusal),
    commands: folio.Outlet(HoldCommand),
    read: fn(String) -> data.Read(Option(Order)),
    lines: fn(String) -> data.Read(List(#(String, Line))),
  )
}

pub type View {
  View(order: Option(Order), lines: List(#(String, Line)))
}

/// The order row, the lines that changed, and the commands to publish.
pub type Change {
  Change(order: Order, lines: List(#(String, Line)), send: List(HoldCommand))
}

type Bundle {
  Bundle(order: data.Cell(Order), lines: List(#(String, data.Cell(Line))))
}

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

fn order_fields() -> Fields(Order) {
  columns.pair(
    columns.text("customer"),
    columns.pair(
      columns.integer("expires_at"),
      columns.enum("status", order_statuses),
    ),
  )
  |> columns.map(fn(p) { Ok(Order(p.0, p.1.0, p.1.1)) }, fn(o: Order) {
    #(o.customer, #(o.expires_at, o.status))
  })
}

fn line_fields() -> Fields(Line) {
  columns.pair(
    columns.integer("quantity"),
    columns.enum("status", line_statuses),
  )
  |> columns.map(fn(p) { Ok(Line(p.0, p.1)) }, fn(l: Line) {
    #(l.quantity, l.status)
  })
}

/// Cells for a list of keys known only at load time. Folio has no
/// traversal for reads, so it is written by hand.
fn cells(
  table: data.Table(String, v),
  keys: List(String),
) -> data.Read(List(#(String, data.Cell(v)))) {
  case keys {
    [] -> data.yield([])
    [key, ..rest] -> {
      use cell <- data.read(data.get(table, key))
      use others <- data.read(cells(table, rest))
      data.yield([#(key, cell), ..others])
    }
  }
}

pub fn new(name: String) -> Result(Orders, folio.Problem) {
  let ctx = context.rooted(name, codec.text)
  let orders = storage.records(ctx, "orders", "order_id", order_fields())
  let lines =
    storage.children(ctx, "lines", "order_id", orders, "sku", line_fields())
  let commands = workflow.outlet(ctx, "hold_commands", contract.hold_command())
  let order =
    workflow.at(
      ctx,
      "order",
      fn(c: OrderCommand) { c.order },
      order_command(),
      codec.enum(order_statuses),
      order_refusal(),
    )

  let ordering =
    workflow.define(
      order,
      mapping.rows(
        load: fn(c: OrderCommand) {
          use order_cell <- data.read(data.get(orders, c.order))
          let group = data.within(lines, c.order)
          use keys <- data.read(case c {
            PlaceOrder(lines:, ..) ->
              data.yield(list.unique(list.map(lines, fn(l) { l.0 })))
            Reply(..) -> {
              use rows <- data.map(data.all(group))
              list.map(rows, fn(row) { row.0 })
            }
          })
          use line_cells <- data.map(cells(group, keys))
          Bundle(order_cell, line_cells)
        },
        project: fn(b: Bundle) {
          let present =
            list.filter_map(b.lines, fn(pair) {
              option.to_result(data.value(pair.1), Nil)
              |> result.map(fn(line) { #(pair.0, line) })
            })
          #(View(data.value(b.order), present), Nil)
        },
        save: fn(b: Bundle, _, change: Change) {
          let line_writes =
            list.map(change.lines, fn(pair) {
              case list.key_find(b.lines, pair.0) {
                Ok(cell) -> data.put(cell, pair.1)
                // Every changed line was loaded; the types cannot say so.
                Error(Nil) -> panic as "changed line was not loaded"
              }
            })
          [data.put(b.order, change.order), ..line_writes]
        },
      ),
      decide: fn(view: View, _, command, now) { decide(view, command, now) },
      evolve: fn(view: View, change: Change) {
        View(Some(change.order), merge(view.lines, change.lines))
      },
      react: fn(_, change: Change, _) {
        list.map(change.send, workflow.publish(commands, _))
      },
    )

  let builder =
    ctx
    |> context.storage([storage.define(orders), storage.grouped(lines)])
    |> context.workflow(ordering)
    |> context.outlet(commands)
  case context.build(builder) {
    Ok(definition) ->
      Ok(
        Orders(
          definition:,
          order:,
          commands:,
          read: storage.read(orders),
          lines: fn(id) { data.all(data.within(lines, id)) },
        ),
      )
    Error(problem) -> Error(problem)
  }
}

fn merge(
  lines: List(#(String, Line)),
  changed: List(#(String, Line)),
) -> List(#(String, Line)) {
  list.map(lines, fn(pair) {
    case list.key_find(changed, pair.0) {
      Ok(line) -> #(pair.0, line)
      Error(Nil) -> pair
    }
  })
}

/// The order's decision, pure. Exported for the memory transport.
pub fn decide(
  view: View,
  command: OrderCommand,
  _now: Int,
) -> folio.Decision(Change, OrderStatus, OrderRefusal) {
  case command, view.order {
    PlaceOrder(..), Some(_) -> folio.Refuse(OrderExists)
    PlaceOrder(lines: [], ..), None -> folio.Refuse(EmptyOrder)
    PlaceOrder(order, customer, lines, expires_at), None ->
      case validate(lines, []) {
        Error(refusal) -> folio.Refuse(refusal)
        Ok(Nil) ->
          folio.Accept(
            Pending,
            Change(
              Order(customer, expires_at, Pending),
              list.map(lines, fn(l) { #(l.0, Line(l.1, Requested)) }),
              list.map(lines, fn(l) {
                contract.Place(l.0, order, order, l.1, expires_at)
              }),
            ),
          )
      }
    Reply(..), None -> folio.Refuse(UnknownOrder)
    Reply(order, sku, reply), Some(current) ->
      case list.key_find(view.lines, sku) {
        Error(Nil) -> folio.Refuse(Stale(sku))
        Ok(line) ->
          case answer(order, current, view.lines, sku, line, reply) {
            Ok(change) -> folio.Accept(change.order.status, change)
            Error(Nil) -> folio.Refuse(Stale(sku))
          }
      }
  }
}

fn validate(
  lines: List(#(String, Int)),
  seen: List(String),
) -> Result(Nil, OrderRefusal) {
  case lines {
    [] -> Ok(Nil)
    [#(sku, quantity), ..] if quantity <= 0 || sku == "" ->
      Error(InvalidLine(sku))
    [#(sku, _), ..rest] ->
      case list.contains(seen, sku) {
        True -> Error(DuplicateLine(sku))
        False -> validate(rest, [sku, ..seen])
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
    Expired, Requested, Failed | Expired, Held, Failed ->
      Ok(Change(order, [set(Lapsed)], []))
    Expired, Requested, _ | Expired, Held, _ ->
      Ok(fail(id, order, lines, set(Lapsed)))
    // We asked for a release and the hold expired first: it is free.
    Expired, Releasing, _ -> Ok(Change(order, [set(Released)], []))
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

fn reply_parts(reply: HoldReply) -> List(String) {
  case reply {
    Granted -> ["granted", ""]
    Rejected(reason) -> ["rejected", reason]
    Expired -> ["expired", ""]
    ConfirmAccepted -> ["confirmed", ""]
    ConfirmRejected(reason) -> ["confirm_rejected", reason]
    CancelDone -> ["released", ""]
  }
}

fn reply_from(tag: String, reason: String) -> Result(HoldReply, Nil) {
  case tag, reason {
    "granted", "" -> Ok(Granted)
    "rejected", reason -> Ok(Rejected(reason))
    "expired", "" -> Ok(Expired)
    "confirmed", "" -> Ok(ConfirmAccepted)
    "confirm_rejected", reason -> Ok(ConfirmRejected(reason))
    "released", "" -> Ok(CancelDone)
    _, _ -> Error(Nil)
  }
}

fn line_codec() -> Codec(#(String, Int)) {
  codec.pair(codec.text, codec.integer)
}

pub fn order_command() -> Codec(OrderCommand) {
  let lines = wire.list(line_codec())
  wire.fields(
    "orders.order.v1",
    fn(c) {
      case c {
        PlaceOrder(order, customer, items, expires_at) -> [
          "place",
          order,
          customer,
          lines.encode(items),
          int.to_string(expires_at),
        ]
        Reply(order, sku, reply) -> ["reply", order, sku, ..reply_parts(reply)]
      }
    },
    fn(parts) {
      case parts {
        ["place", order, customer, items, expires_at] -> {
          use items <- result.try(lines.decode(items))
          use expires_at <- result.map(wire.int(expires_at))
          PlaceOrder(order, customer, items, expires_at)
        }
        ["reply", order, sku, tag, reason] -> {
          use reply <- result.map(reply_from(tag, reason))
          Reply(order, sku, reply)
        }
        _ -> Error(Nil)
      }
    },
  )
}

pub fn order_refusal() -> Codec(OrderRefusal) {
  wire.fields(
    "orders.refusal.v1",
    fn(r) {
      case r {
        OrderExists -> ["exists", ""]
        UnknownOrder -> ["unknown", ""]
        EmptyOrder -> ["empty", ""]
        InvalidLine(sku) -> ["invalid_line", sku]
        DuplicateLine(sku) -> ["duplicate_line", sku]
        Stale(sku) -> ["stale", sku]
      }
    },
    fn(parts) {
      case parts {
        ["exists", ""] -> Ok(OrderExists)
        ["unknown", ""] -> Ok(UnknownOrder)
        ["empty", ""] -> Ok(EmptyOrder)
        ["invalid_line", sku] -> Ok(InvalidLine(sku))
        ["duplicate_line", sku] -> Ok(DuplicateLine(sku))
        ["stale", sku] -> Ok(Stale(sku))
        _ -> Error(Nil)
      }
    },
  )
}
