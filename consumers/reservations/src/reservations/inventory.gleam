//// The inventory context, rooted on the SKU.
////
//// - `stock` (keyed by SKU) restocks and sets the stock level;
//// - `hold` (keyed by SKU and hold id) places, confirms, cancels and
////   expires one hold. A placed hold arms its own `expiry` deadline at the
////   same address, so confirm and cancel can disarm it and a confirm racing
////   the expiry is decided by one serializable turn on one instance. It
////   also removes a hold whose order is erased.
////
//// The rule "stock never falls below confirmed plus held" is `admit`,
//// written once and applied by both writers. On PostgreSQL the SKU's row
//// counts what its holds take, so a placement reads that row alone and
//// placements on different SKUs do not meet. Each writer still has to call
//// `admit`; a CHECK on the row and the query `audit` stand behind them.

import folio/codec.{type Codec}
import folio/context
import folio/error.{type Fault}
import folio/port.{
  type Db, type Failure, type Memory, type Port, type Postgres, type Reading,
  type Step, type Writing,
}
import folio/runtime.{type Store}
import folio/workflow.{type Address}
import gleam/dict.{type Dict}
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/time/timestamp.{type Timestamp}
import reservations/contract.{
  type HoldAnswer, type HoldCommand, type HoldRefusal, type HoldStatus,
  type StockCommand, type StockRefusal, Cancel, Confirm, Confirmed, Expire,
  Expired, Held, Place, Released, Remove, Restock, SetStock, most,
}
import reservations/inventory/sql
import reservations/moment

pub type Hold {
  Hold(quantity: Int, expires_at: Int, status: HoldStatus)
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

/// The goods that leave the stock with a hold that is removed.
fn shipped(hold: Option(Hold)) -> Int {
  case hold {
    Some(Hold(status: Confirmed, quantity:, ..)) -> quantity
    _ -> 0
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
  )
}

/// What a hold turn knows about its SKU.
pub type Shelf {
  /// Every command but a placement reads only the hold.
  Unread
  Unknown
  Shelf(stock: Int, taken: Int)
}

/// The state of `stock` is the SKU's level and its change the next one; that
/// of `hold` is the hold, and its change the next one or, once it is removed,
/// none. Usage and shelf are facts: only read.
pub type Ports(mode) {
  Ports(
    stock: Port(mode, StockCommand, Option(Int), Usage, Int),
    hold: Port(mode, HoldCommand, Option(Hold), Shelf, Option(Hold)),
  )
}

/// The context's name is its schema's, which the queries spell out.
pub fn new(ports: Ports(mode)) -> Result(Inventory(mode), context.Problem) {
  let ctx = context.rooted("inventory", codec.text) |> context.revision(1)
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

  let #(ctx, expiry) = workflow.deadline(ctx, "expiry", of: hold, to: hold)
  let stocking =
    workflow.define(
      stock,
      ports.stock,
      decide: decide_stock,
      evolve: fn(_, stock) { Some(stock) },
      react: fn(_, _) { [] },
    )

  let holding =
    workflow.define(
      hold,
      ports.hold
        |> port.recorded(state: codec.option(hold_state()), facts: shelf()),
      decide: decide_hold,
      evolve: fn(_, next) { next },
      react: fn(s, _) {
        let #(sku, id) = #(s.command.sku, s.command.hold)
        case s.change {
          Some(Hold(status: Held, expires_at: due, ..)) -> [
            workflow.arm(expiry, Expire(sku, id), due: moment.timestamp(due)),
          ]
          Some(Hold(status: Expired, ..)) -> []
          Some(_) | None -> [workflow.disarm(expiry)]
        }
      },
    )

  use definition <- result.map(
    ctx
    |> context.workflow(stocking)
    |> context.workflow(holding)
    |> context.build,
  )
  Inventory(definition:, stock:, hold:)
}

fn decide_stock(
  current: Option(Int),
  used: Usage,
  command: StockCommand,
  _now: Timestamp,
) -> workflow.Decision(Int, Int, StockRefusal) {
  case command {
    Restock(quantity:, ..) if quantity <= 0 ->
      workflow.Refuse(contract.InvalidStock)
    Restock(quantity:, ..) -> {
      let stock = option.unwrap(current, 0) + quantity
      case stock <= most {
        True -> workflow.Accept(stock, stock)
        False -> workflow.Refuse(contract.InvalidStock)
      }
    }
    SetStock(stock:, ..) if stock < 0 || stock > most ->
      workflow.Refuse(contract.InvalidStock)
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
  now: Timestamp,
) -> workflow.Decision(HoldAnswer, Option(Hold), HoldRefusal) {
  let now = moment.unix(now)
  let to = fn(h, status) {
    workflow.Accept(contract.Now(status), Some(Hold(..h, status:)))
  }
  case command, current, shelf {
    Place(quantity:, expires_at:, ..), _, _
      if quantity <= 0 || quantity > most || expires_at > most
    -> workflow.Refuse(contract.InvalidQuantity)
    Place(expires_at:, ..), _, _ if expires_at <= now ->
      workflow.Refuse(contract.AlreadyExpired)
    Place(..), Some(_), _ -> workflow.Refuse(contract.HoldExists)
    Place(..), None, Unknown -> workflow.Refuse(contract.UnknownSku)
    Place(_, _, quantity, expires_at), None, Shelf(stock, taken) ->
      case admit(stock, taken, quantity) {
        Ok(left) ->
          workflow.Accept(
            contract.Placed(left),
            Some(Hold(quantity, expires_at, Held)),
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
    Confirm(..), Some(h), _ -> to(h, Confirmed)
    Cancel(..), Some(h), _ if h.status == Held || h.status == Confirmed ->
      to(h, Released)
    Cancel(..), Some(h), _ -> workflow.Refuse(contract.NotHeld(h.status))
    Expire(..), Some(h), _ if h.status != Held ->
      workflow.Refuse(contract.NotHeld(h.status))
    // The deadline target is a public address; anyone may submit Expire.
    Expire(..), Some(h), _ if now < h.expires_at ->
      workflow.Refuse(contract.NotYetDue)
    Expire(..), Some(h), _ -> to(h, Expired)
    Remove(..), Some(h), _ -> workflow.Accept(contract.Now(h.status), None)
  }
}

// --- evidence for replay ---------------------------------------------------

fn hold_state() -> Codec(Hold) {
  codec.pair(codec.integer, codec.pair(codec.integer, contract.hold_status()))
  |> codec.map(
    format: "hold state",
    into: fn(h: Hold) { #(h.quantity, #(h.expires_at, h.status)) },
    from: fn(p) { Ok(Hold(p.0, p.1.0, p.1.1)) },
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
          _, _ -> Unread
        }
        #(option.from_result(hold), shelf)
      },
      save: fn(skus: Dict(String, Sku), s) {
        let assert Ok(sku) = dict.get(skus, s.command.sku)
        let sku = case s.change {
          Some(hold) ->
            Sku(..sku, holds: dict.insert(sku.holds, s.command.hold, hold))
          None ->
            Sku(
              stock: sku.stock - shipped(s.before),
              holds: dict.delete(sku.holds, s.command.hold),
            )
        }
        dict.insert(skus, s.command.sku, sku)
      },
    ),
  )
}

// --- PostgreSQL ------------------------------------------------------------

pub fn postgres() -> Ports(Postgres) {
  Ports(
    stock: port.postgres(load: load_stock, save: fn(db, s) {
      port.wrote(db, sql.put_stock(_, s.command.sku, s.change), rows: 1)
    }),
    hold: port.postgres(load: load_hold, save: save_hold),
  )
}

fn load_stock(
  db: Db(Reading),
  c: StockCommand,
) -> Result(#(Option(Int), Usage), Failure) {
  use shelf <- result.try(port.optional(db, sql.shelf(_, c.sku)))
  use confirmed <- result.map(port.one(db, sql.confirmed(_, c.sku)))
  case shelf {
    Some(row) -> #(Some(row.stock), Usage(confirmed.quantity, row.taken))
    None -> #(None, Usage(0, 0))
  }
}

fn load_hold(
  db: Db(Reading),
  c: HoldCommand,
) -> Result(#(Option(Hold), Shelf), Failure) {
  use row <- result.try(port.optional(db, sql.hold(_, c.sku, c.hold)))
  use hold <- result.try(case row {
    Some(row) ->
      stored_hold(row.quantity, row.expires_at, row.status)
      |> result.map(Some)
    None -> Ok(None)
  })
  case c {
    Place(..) -> {
      use row <- result.map(port.optional(db, sql.shelf(_, c.sku)))
      case row {
        Some(row) -> #(hold, Shelf(row.stock, row.taken))
        None -> #(hold, Unknown)
      }
    }
    _ -> Ok(#(hold, Unread))
  }
}

/// The SKU first and then the hold, so every turn writes in one order.
fn save_hold(
  db: Db(Writing),
  s: Step(HoldCommand, Option(Hold), Option(Hold)),
) -> Result(Nil, Failure) {
  let #(sku, id) = #(s.command.sku, s.command.hold)
  let taken = fn(hold) { option.map(hold, takes) |> option.unwrap(0) }
  let gone = case s.change {
    Some(_) -> 0
    None -> shipped(s.before)
  }
  use _ <- result.try(case gone, taken(s.change) - taken(s.before) {
    0, 0 -> Ok(Nil)
    0, moved -> port.wrote(db, sql.take(_, sku, moved), rows: 1)
    _, _ -> port.wrote(db, sql.ship(_, sku, gone), rows: 1)
  })
  let write = case s.change {
    Some(hold) -> {
      let status = contract.status_tag(hold.status)
      sql.put_hold(_, sku, id, hold.quantity, hold.expires_at, status)
    }
    None -> sql.remove_hold(_, sku, id)
  }
  port.wrote(db, write, rows: 1)
}

fn stored_hold(
  quantity: Int,
  expires_at: Int,
  status: String,
) -> Result(Hold, Failure) {
  list.key_find(contract.hold_statuses, status)
  |> result.map(Hold(quantity, expires_at, _))
  |> result.replace_error(port.unexpected("hold status " <> status))
}

/// One SKU as the tables hold it, outside any turn.
pub fn stored(
  store: Store(Postgres),
  sku: String,
) -> Result(Option(Sku), Fault) {
  use db <- runtime.read(store)
  use shelf <- result.try(port.optional(db, sql.shelf(_, sku)))
  use rows <- result.try(port.rows(db, sql.holds(_, sku)))
  use holds <- result.map(
    list.try_map(rows, fn(row) {
      stored_hold(row.quantity, row.expires_at, row.status)
      |> result.map(fn(hold) { #(row.hold_id, hold) })
    }),
  )
  option.map(shelf, fn(row) { Sku(row.stock, dict.from_list(holds)) })
}

/// Whether a command concerns one of these holds, for `runtime.erase`.
pub fn about(
  holds: List(String),
) -> fn(String, String, Timestamp) -> Result(Bool, Nil) {
  fn(workflow, command, _) {
    case workflow {
      "hold" ->
        codec.decode(contract.hold_command(), command)
        |> result.map(fn(c) { list.contains(holds, c.hold) })
      // A stock level is nobody's.
      "stock" -> Ok(False)
      _ -> Error(Nil)
    }
  }
}

/// The SKUs whose counter is not what their holds take, with both numbers.
/// To be run on a schedule: any row means a writer broke the rule.
pub fn audit(store: Store(Postgres)) -> Result(List(sql.AuditRow), Fault) {
  use db <- runtime.read(store)
  port.rows(db, sql.audit)
}
