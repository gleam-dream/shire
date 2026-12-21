//// The inventory context, rooted on the SKU.
////
//// - `stock` (keyed by SKU) restocks and sets the stock level;
//// - `hold` (keyed by SKU and hold id) places, confirms, cancels and
////   expires one hold. A placed hold arms its own `expiry` deadline at the
////   same address, so confirm and cancel can disarm it and a confirm racing
////   the expiry is decided by one serializable turn on one instance.
////
//// The rule "stock never falls below confirmed plus held" is `admit`,
//// written once and applied by both writers. On PostgreSQL the SKU's row
//// counts what its holds take, so a placement reads that row alone and
//// placements on different SKUs do not meet. Each writer still has to call
//// `admit`; a CHECK on the row and the query `audit` stand behind them.

import folio/codec.{type Codec}
import folio/context
import folio/port.{
  type Failure, type Memory, type Port, type Postgres, type Step,
}
import folio/workflow.{type Address}
import gleam/dict.{type Dict}
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import pog
import reservations/contract.{
  type HoldAnswer, type HoldCommand, type HoldEvent, type HoldRefusal,
  type HoldStatus, type StockCommand, type StockRefusal, Cancel, Confirm,
  Confirmed, Expire, Expired, Held, Place, Released, Restock, SetStock,
}
import reservations/inventory/sql

pub type Hold {
  Hold(reference: String, quantity: Int, expires_at: Int, status: HoldStatus)
}

/// One SKU with everything held on it, by hold id.
pub type Sku {
  Sku(stock: Int, holds: Dict(String, Hold))
}

/// Quantities that count against stock: what the confirmed holds take, and
/// what they and the held ones take together.
pub type Usage {
  Usage(confirmed: Int, taken: Int)
}

/// What a hold takes from the stock. It counts while its status is `Held`,
/// even past its expiry time, until the expiry turn has run: the rule then
/// depends only on stored state, never on a clock.
fn takes(hold: Hold) -> Int {
  case hold.status {
    Held | Confirmed -> hold.quantity
    Released | Expired -> 0
  }
}

pub fn usage(holds: Dict(String, Hold)) -> Usage {
  use sum, _, hold <- dict.fold(holds, Usage(0, 0))
  let taken = sum.taken + takes(hold)
  case hold.status {
    Confirmed -> Usage(sum.confirmed + hold.quantity, taken)
    Held | Released | Expired -> Usage(..sum, taken:)
  }
}

/// The one rule: after adding `extra`, what is taken stays within stock.
/// Returns what remains available, or what was available.
pub fn admit(stock: Int, taken: Int, extra: Int) -> Result(Int, Int) {
  let available = stock - taken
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
  )
}

/// What a hold turn knows about its SKU.
pub type Shelf {
  /// Confirm, cancel and expire read only the hold.
  Unread
  Unknown
  Shelf(stock: Int, taken: Int)
}

pub type HoldChange {
  HoldChange(sku: String, hold: String, value: Hold)
}

/// The state of `stock` is the SKU's level and its change the next one; that
/// of `hold` is the hold. Usage and shelf are facts: only read.
pub type Ports(mode) {
  Ports(
    stock: Port(mode, StockCommand, Option(Int), Usage, Int),
    hold: Port(mode, HoldCommand, Option(Hold), Shelf, HoldChange),
  )
}

/// The context's name is its schema's, which the queries spell out.
pub fn new(ports: Ports(mode)) -> Result(Inventory(mode), context.Problem) {
  let ctx = context.rooted("inventory", codec.text) |> context.revision(1)
  let #(ctx, events) =
    workflow.outlet(ctx, "hold_events", contract.hold_event())

  let #(ctx, stock) =
    workflow.at(
      ctx,
      "stock",
      key: fn(c: StockCommand) { c.sku },
      command: contract.stock_command(),
      answer: contract.stock_answer(),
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
      ports.stock,
      decide: decide_stock,
      evolve: fn(_, stock) { Some(stock) },
      react: fn(_, _, _) { [] },
    )

  let holding =
    workflow.define(
      hold,
      ports.hold
        |> port.recorded(state: codec.option(hold_state()), facts: shelf()),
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

  use definition <- result.map(
    ctx
    |> context.workflow(stocking)
    |> context.workflow(holding)
    |> context.build,
  )
  Inventory(definition:, stock:, hold:, events:)
}

fn decide_stock(
  current: Option(Int),
  used: Usage,
  command: StockCommand,
  _now: Int,
) -> workflow.Decision(Int, Int, StockRefusal) {
  case command {
    Restock(quantity:, ..) if quantity <= 0 ->
      workflow.Refuse(contract.InvalidStock)
    Restock(quantity:, ..) -> {
      let stock = option.unwrap(current, 0) + quantity
      workflow.Accept(stock, stock)
    }
    SetStock(stock:, ..) if stock < 0 -> workflow.Refuse(contract.InvalidStock)
    SetStock(stock:, ..) if stock < used.confirmed ->
      workflow.Refuse(contract.BelowConfirmed(used.confirmed))
    SetStock(stock:, ..) ->
      case admit(stock, used.taken, 0) {
        Ok(_) -> workflow.Accept(stock, stock)
        Error(_) -> workflow.Refuse(contract.BelowCommitted(used.taken))
      }
  }
}

fn decide_hold(
  current: Option(Hold),
  shelf: Shelf,
  command: HoldCommand,
  now: Int,
) -> workflow.Decision(HoldAnswer, HoldChange, HoldRefusal) {
  let change = fn(value) { HoldChange(command.sku, command.hold, value) }
  case command, current, shelf {
    Place(quantity:, ..), _, _ if quantity <= 0 ->
      workflow.Refuse(contract.InvalidQuantity)
    Place(expires_at:, ..), _, _ if expires_at <= now ->
      workflow.Refuse(contract.AlreadyExpired)
    Place(..), Some(_), _ -> workflow.Refuse(contract.HoldExists)
    Place(..), None, Unknown -> workflow.Refuse(contract.UnknownSku)
    Place(_, _, reference, quantity, expires_at), None, Shelf(stock, taken) ->
      case admit(stock, taken, quantity) {
        Ok(left) ->
          workflow.Accept(
            contract.Placed(left),
            change(Hold(reference, quantity, expires_at, Held)),
          )
        Error(available) ->
          workflow.Refuse(contract.Oversubscribed(quantity, available))
      }
    // `load` reads the shelf for every Place; the facts type cannot say so.
    Place(..), None, Unread -> panic as "place without its shelf"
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

// --- evidence for replay ---------------------------------------------------

fn hold_state() -> Codec(Hold) {
  codec.pair(
    codec.pair(codec.text, codec.integer),
    codec.pair(codec.integer, contract.hold_status()),
  )
  |> codec.map(
    format: "hold state",
    into: fn(h: Hold) {
      #(#(h.reference, h.quantity), #(h.expires_at, h.status))
    },
    from: fn(p) { Ok(Hold(p.0.0, p.0.1, p.1.0, p.1.1)) },
  )
}

fn shelf() -> Codec(Shelf) {
  let unread = codec.constant("unread", Unread)
  let unknown = codec.constant("unknown", Unknown)
  let known =
    codec.variant("shelf", codec.pair(codec.integer, codec.integer), fn(p) {
      Shelf(p.0, p.1)
    })
  codec.variants(
    [codec.case_of(unread), codec.case_of(unknown), codec.case_of(known)],
    fn(shelf) {
      case shelf {
        Unread -> codec.tag(unread, Nil)
        Unknown -> codec.tag(unknown, Nil)
        Shelf(stock, taken) -> codec.tag(known, #(stock, taken))
      }
    },
  )
}

// --- memory ----------------------------------------------------------------

/// The SKUs by name. Usage is summed from the holds, so here no counter can
/// be wrong.
pub fn memory() -> Ports(Memory(Dict(String, Sku))) {
  Ports(
    stock: port.memory(
      load: fn(skus: Dict(String, Sku), c: StockCommand) {
        case dict.get(skus, c.sku) {
          Ok(sku) -> #(Some(sku.stock), usage(sku.holds))
          Error(Nil) -> #(None, Usage(0, 0))
        }
      },
      save: fn(skus, s) {
        use found <- dict.upsert(skus, s.command.sku)
        case found {
          Some(sku) -> Sku(..sku, stock: s.change)
          None -> Sku(s.change, dict.new())
        }
      },
    ),
    hold: port.memory(
      load: fn(skus: Dict(String, Sku), c: HoldCommand) {
        let sku = dict.get(skus, c.sku)
        let hold = result.try(sku, fn(sku) { dict.get(sku.holds, c.hold) })
        let shelf = case c, sku {
          Place(..), Ok(sku) -> Shelf(sku.stock, usage(sku.holds).taken)
          Place(..), Error(Nil) -> Unknown
          Confirm(..), _ | Cancel(..), _ | Expire(..), _ -> Unread
        }
        #(option.from_result(hold), shelf)
      },
      save: fn(skus: Dict(String, Sku), s) {
        let HoldChange(id, hold, value) = s.change
        let assert Ok(sku) = dict.get(skus, id)
        let holds = dict.insert(sku.holds, hold, value)
        dict.insert(skus, id, Sku(..sku, holds:))
      },
    ),
  )
}

// --- PostgreSQL ------------------------------------------------------------

pub fn postgres() -> Ports(Postgres) {
  Ports(
    stock: port.postgres(load: load_stock, save: fn(db, s) {
      use stock <- result.try(port.bigint(s.change))
      port.wrote(sql.put_stock(db, s.command.sku, stock), rows: 1)
    }),
    hold: port.postgres(load: load_hold, save: save_hold),
  )
}

fn load_stock(
  db: pog.Connection,
  c: StockCommand,
) -> Result(#(Option(Int), Usage), Failure) {
  use shelf <- result.try(port.optional(sql.shelf(db, c.sku)))
  use confirmed <- result.map(port.one(sql.confirmed(db, c.sku)))
  case shelf {
    Some(row) -> #(Some(row.stock), Usage(confirmed.quantity, row.taken))
    None -> #(None, Usage(0, 0))
  }
}

fn load_hold(
  db: pog.Connection,
  c: HoldCommand,
) -> Result(#(Option(Hold), Shelf), Failure) {
  use row <- result.try(port.optional(sql.hold(db, c.sku, c.hold)))
  use hold <- result.try(case row {
    Some(row) ->
      stored_hold(row.reference, row.quantity, row.expires_at, row.status)
      |> result.map(Some)
    None -> Ok(None)
  })
  case c {
    Place(..) -> {
      use row <- result.map(port.optional(sql.shelf(db, c.sku)))
      case row {
        Some(row) -> #(hold, Shelf(row.stock, row.taken))
        None -> #(hold, Unknown)
      }
    }
    Confirm(..) | Cancel(..) | Expire(..) -> Ok(#(hold, Unread))
  }
}

/// The SKU first and then the hold, so every turn writes in one order.
fn save_hold(
  db: pog.Connection,
  s: Step(HoldCommand, Option(Hold), HoldChange),
) -> Result(Nil, Failure) {
  let HoldChange(sku, id, hold) = s.change
  let before = option.map(s.before, takes) |> option.unwrap(0)
  use moved <- result.try(port.bigint(takes(hold) - before))
  use _ <- result.try(case moved {
    0 -> Ok(Nil)
    _ -> port.wrote(sql.take(db, sku, moved), rows: 1)
  })
  use quantity <- result.try(port.bigint(hold.quantity))
  use expires_at <- result.try(port.bigint(hold.expires_at))
  let status = contract.status_tag(hold.status)
  sql.put_hold(db, sku, id, hold.reference, quantity, expires_at, status)
  |> port.wrote(rows: 1)
}

fn stored_hold(
  reference: String,
  quantity: Int,
  expires_at: Int,
  status: String,
) -> Result(Hold, Failure) {
  list.key_find(contract.hold_statuses, status)
  |> result.map(Hold(reference, quantity, expires_at, _))
  |> result.replace_error(port.unexpected("hold status " <> status))
}

/// One SKU as the tables hold it, outside any turn.
pub fn stored(
  pool: process.Name(pog.Message),
  sku: String,
) -> Result(Option(Sku), Failure) {
  let db = pog.named_connection(pool)
  use shelf <- result.try(port.optional(sql.shelf(db, sku)))
  use rows <- result.try(port.rows(sql.holds(db, sku)))
  use holds <- result.map(
    list.try_map(rows, fn(row) {
      stored_hold(row.reference, row.quantity, row.expires_at, row.status)
      |> result.map(fn(hold) { #(row.hold_id, hold) })
    }),
  )
  option.map(shelf, fn(row) { Sku(row.stock, dict.from_list(holds)) })
}

/// The SKUs whose counter is not what their holds take, with both numbers.
/// To be run on a schedule: any row means a writer broke the rule.
pub fn audit(
  pool: process.Name(pog.Message),
) -> Result(List(sql.AuditRow), Failure) {
  port.rows(sql.audit(pog.named_connection(pool)))
}
