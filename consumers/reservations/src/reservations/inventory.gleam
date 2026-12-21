//// The inventory context, rooted on the SKU.
////
//// - `stock` (keyed by SKU) restocks and sets the stock level;
//// - `hold` (keyed by SKU and hold id) places, confirms, cancels and
////   expires one hold. A placed hold arms its own `expiry` deadline at the
////   same address, so confirm and cancel can disarm it and a confirm racing
////   the expiry is decided by one serializable turn on one instance.
////
//// The rule "stock never falls below confirmed plus held" is `admit`,
//// written once and applied by both writers over one shared read,
//// `capacity`. Each writer still has to remember to call it.

import folio/codec
import folio/columns.{type Fields}
import folio/context
import folio/data
import folio/storage
import folio/workflow.{type Address}
import gleam/list
import gleam/option.{type Option, None, Some}
import reservations/contract.{
  type HoldAnswer, type HoldCommand, type HoldEvent, type HoldRefusal,
  type HoldStatus, type StockCommand, type StockRefusal, Cancel, Confirm,
  Confirmed, Expire, Expired, Held, Place, Released, Restock, SetStock,
}

pub type Sku {
  Sku(stock: Int)
}

pub type Hold {
  Hold(reference: String, quantity: Int, expires_at: Int, status: HoldStatus)
}

/// Quantities that count against stock. A hold counts while its status is
/// `Held`, even past its expiry time, until the expiry turn has run: the
/// rule then depends only on stored state, never on a caller's clock.
pub type Usage {
  Usage(confirmed: Int, held: Int)
}

pub fn usage(holds: List(Hold)) -> Usage {
  list.fold(holds, Usage(0, 0), fn(u, h) {
    case h.status {
      Held -> Usage(..u, held: u.held + h.quantity)
      Confirmed -> Usage(..u, confirmed: u.confirmed + h.quantity)
      Released | Expired -> u
    }
  })
}

/// The one rule: after adding `extra`, confirmed plus held stays within
/// stock. Returns what remains available, or what was available.
pub fn admit(stock: Int, usage: Usage, extra: Int) -> Result(Int, Int) {
  let available = stock - usage.confirmed - usage.held
  case extra <= available {
    True -> Ok(available - extra)
    False -> Error(available)
  }
}

pub type Inventory(mode) {
  Inventory(
    definition: context.Definition(mode),
    stock: Address(StockCommand, Int, StockRefusal),
    hold: Address(HoldCommand, HoldAnswer, HoldRefusal),
    events: workflow.Outlet(HoldEvent),
    sku: fn(String) -> data.Read(Option(Sku)),
    holds: fn(String) -> data.Read(List(#(String, Hold))),
  )
}

/// What a hold turn knows about its SKU's capacity.
pub type Capacity {
  /// Confirm, cancel and expire touch only the hold's own row.
  Unread
  Known(stock: Option(Int), usage: Usage)
}

pub type HoldChange {
  HoldChange(sku: String, hold: String, value: Hold)
}

/// The shared read: the SKU row and the usage over every hold of the SKU,
/// observed as one predicate so concurrent writers serialize on it.
fn capacity(
  skus: storage.Table(storage.Whole(storage.Record), String, Sku),
  holds: storage.Groups(String, String, Hold),
  sku: String,
) -> data.Read(#(data.Cell(Sku), Usage)) {
  use cell <- data.read(data.get(skus, sku))
  use rows <- data.read(data.all(data.within(holds, sku)))
  data.yield(#(cell, usage(list.map(rows, fn(row) { row.1 }))))
}

fn sku_fields() -> Fields(Sku) {
  columns.integer("stock")
  |> columns.map(fn(n) { Ok(Sku(n)) }, fn(s: Sku) { s.stock })
}

fn hold_fields() -> Fields(Hold) {
  columns.pair(
    columns.pair(columns.text("reference"), columns.integer("quantity")),
    columns.pair(
      columns.integer("expires_at"),
      columns.enum("status", contract.hold_statuses),
    ),
  )
  |> columns.map(
    fn(p) {
      let #(#(reference, quantity), #(expires_at, status)) = p
      Ok(Hold(reference, quantity, expires_at, status))
    },
    fn(h: Hold) { #(#(h.reference, h.quantity), #(h.expires_at, h.status)) },
  )
}

pub fn new(name: String) -> Result(Inventory(mode), context.Problem) {
  let ctx = context.rooted(name, codec.text)
  let #(ctx, skus) =
    storage.records(ctx, "skus", key_column: "sku", fields: sku_fields())
  let #(ctx, holds) =
    storage.children(
      ctx,
      "holds",
      parent: skus,
      group_column: "sku",
      key_column: "hold_id",
      fields: hold_fields(),
    )
  let #(ctx, events) =
    workflow.outlet(ctx, "hold_events", contract.hold_event())

  let #(ctx, stock) =
    workflow.at(
      ctx,
      "stock",
      key: fn(c: StockCommand) { c.sku },
      command: contract.stock_command(),
      answer: codec.integer,
      refusal: contract.stock_refusal(),
    )
  let #(ctx, hold) =
    workflow.under(
      ctx,
      "hold",
      part: codec.text,
      key: fn(c: HoldCommand) { #(c.sku, c.hold) },
      command: contract.hold_command(),
      answer: contract.hold_answer(),
      refusal: contract.hold_refusal(),
    )

  let stocking =
    workflow.define(
      stock,
      storage.rows(
        load: fn(c: StockCommand) { capacity(skus, holds, c.sku) },
        project: fn(rows) { #(data.value(rows.0), rows.1) },
        save: fn(rows, _, sku: Sku) { [data.put(rows.0, sku)] },
      ),
      decide: decide_stock,
      evolve: fn(_, sku) { Some(sku) },
      react: fn(_, _, _) { [] },
    )

  let holding =
    workflow.define(
      hold,
      storage.rows(
        load: fn(c: HoldCommand) {
          use cell <- data.read(data.get(data.within(holds, c.sku), c.hold))
          case c {
            Place(..) -> {
              use #(sku, used) <- data.read(capacity(skus, holds, c.sku))
              let stock = option.map(data.value(sku), fn(s: Sku) { s.stock })
              data.yield(#(cell, Known(stock, used)))
            }
            Confirm(..) | Cancel(..) | Expire(..) -> data.yield(#(cell, Unread))
          }
        },
        project: fn(rows) { #(data.value(rows.0), rows.1) },
        save: fn(rows, _, change: HoldChange) {
          [data.put(rows.0, change.value)]
        },
      ),
      decide: decide_hold,
      evolve: fn(_, change: HoldChange) { Some(change.value) },
      react: fn(_, change: HoldChange, _) {
        case change.value.status {
          Held -> [
            workflow.arm(
              hold,
              Expire(change.sku, change.hold),
              slot: "expiry",
              due: change.value.expires_at,
            ),
          ]
          Confirmed | Released -> [workflow.disarm("expiry")]
          Expired ->
            case change.value.reference {
              "" -> []
              reference -> [
                workflow.publish(
                  events,
                  contract.HoldLapsed(change.sku, change.hold, reference),
                ),
              ]
            }
        }
      },
    )

  let builder =
    ctx
    |> context.workflow(stocking)
    |> context.workflow(holding)
  case context.build(builder) {
    Ok(definition) ->
      Ok(
        Inventory(
          definition:,
          stock:,
          hold:,
          events:,
          sku: data.reader(skus),
          holds: fn(sku) { data.all(data.within(holds, sku)) },
        ),
      )
    Error(problem) -> Error(problem)
  }
}

fn decide_stock(
  current: Option(Sku),
  used: Usage,
  command: StockCommand,
  _now: Int,
) -> workflow.Decision(Int, Sku, StockRefusal) {
  case command, current {
    Restock(quantity:, ..), _ if quantity <= 0 ->
      workflow.Refuse(contract.InvalidStock)
    Restock(quantity:, ..), None -> workflow.Accept(quantity, Sku(quantity))
    Restock(quantity:, ..), Some(sku) ->
      workflow.Accept(sku.stock + quantity, Sku(sku.stock + quantity))
    SetStock(stock:, ..), _ if stock < 0 ->
      workflow.Refuse(contract.InvalidStock)
    SetStock(stock:, ..), _ if stock < used.confirmed ->
      workflow.Refuse(contract.BelowConfirmed(used.confirmed))
    SetStock(stock:, ..), _ ->
      case admit(stock, used, 0) {
        Ok(_) -> workflow.Accept(stock, Sku(stock))
        Error(_) ->
          workflow.Refuse(contract.BelowCommitted(used.confirmed + used.held))
      }
  }
}

fn decide_hold(
  current: Option(Hold),
  capacity: Capacity,
  command: HoldCommand,
  now: Int,
) -> workflow.Decision(HoldAnswer, HoldChange, HoldRefusal) {
  let change = fn(value) { HoldChange(command.sku, command.hold, value) }
  case command, current, capacity {
    Place(quantity:, ..), _, _ if quantity <= 0 ->
      workflow.Refuse(contract.InvalidQuantity)
    Place(expires_at:, ..), _, _ if expires_at <= now ->
      workflow.Refuse(contract.AlreadyExpired)
    Place(..), Some(_), _ -> workflow.Refuse(contract.HoldExists)
    Place(..), None, Known(None, _) -> workflow.Refuse(contract.UnknownSku)
    Place(_, _, reference, quantity, expires_at), None, Known(Some(stock), used)
    ->
      case admit(stock, used, quantity) {
        Ok(left) ->
          workflow.Accept(
            contract.Placed(left),
            change(Hold(reference, quantity, expires_at, Held)),
          )
        Error(available) ->
          workflow.Refuse(contract.Oversubscribed(quantity, available))
      }
    // The loader reads capacity for every Place; the facts type cannot say so.
    Place(..), None, Unread -> panic as "place without capacity"
    _, None, _ -> workflow.Refuse(contract.UnknownHold)
    Confirm(..), Some(h), _ if h.status != Held ->
      workflow.Refuse(contract.NotHeld(h.status))
    Confirm(..), Some(h), _ if now >= h.expires_at ->
      workflow.Refuse(contract.Lapsed)
    Confirm(..), Some(h), _ ->
      workflow.Accept(
        contract.Now(Confirmed),
        change(Hold(..h, status: Confirmed)),
      )
    Cancel(..), Some(h), _ if h.status == Held || h.status == Confirmed ->
      workflow.Accept(
        contract.Now(Released),
        change(Hold(..h, status: Released)),
      )
    Cancel(..), Some(h), _ -> workflow.Refuse(contract.NotHeld(h.status))
    Expire(..), Some(h), _ if h.status != Held ->
      workflow.Refuse(contract.NotHeld(h.status))
    // The deadline target is a public address; anyone may submit Expire.
    Expire(..), Some(h), _ if now < h.expires_at ->
      workflow.Refuse(contract.NotYetDue)
    Expire(..), Some(h), _ ->
      workflow.Accept(contract.Now(Expired), change(Hold(..h, status: Expired)))
  }
}
