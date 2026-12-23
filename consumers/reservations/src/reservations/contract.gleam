//// The published contract of the inventory context: the hold commands
//// any caller (including the orders context, through its outlet) may send,
//// their answers and refusals. Both contexts depend on this module and on
//// nothing else of each other.
////
//// Every codec here is `codec.initial`: its text is kept in receipts and
//// pending work, and only a wrapped codec can change without losing them.

import shire/codec.{type Codec}

/// The largest number that a `bigint` column holds. Memory has no columns, so
/// the rules of both contexts bound what they accept, and each refuses the same
/// commands on both of its stores.
pub const most = 9_223_372_036_854_775_807

pub type HoldStatus {
  Held
  Confirmed
  Released
  Expired
}

pub const hold_statuses = [
  #("held", Held),
  #("confirmed", Confirmed),
  #("released", Released),
  #("expired", Expired),
]

/// Commands addressed to one hold, keyed by `#(sku, hold)`. `Expire` is
/// the deadline the hold arms for itself; nothing stops another caller
/// from submitting it (see FRICTION.md). `Remove` deletes the hold, whatever
/// its status: a held one is released, and a confirmed one leaves with its
/// goods, so the stock falls by them.
pub type HoldCommand {
  Place(sku: String, hold: String, quantity: Int, expires_at: Int)
  Confirm(sku: String, hold: String)
  Cancel(sku: String, hold: String)
  Expire(sku: String, hold: String)
  Remove(sku: String, hold: String)
}

pub type HoldAnswer {
  /// The hold was placed; what remains available on the SKU.
  Placed(available: Int)
  /// The hold moved to this status, or had it when it was removed.
  Now(status: HoldStatus)
}

pub type HoldRefusal {
  UnknownSku
  UnknownHold
  HoldExists
  /// A quantity that is not positive, or a quantity or an expiry past `most`.
  InvalidQuantity
  /// A placement whose expiry is not in the future.
  AlreadyExpired
  Oversubscribed(requested: Int, available: Int)
  /// The hold is no longer held; carries the status that won.
  NotHeld(status: HoldStatus)
  /// A confirmation at or after the expiry time, before the deadline ran.
  Lapsed
  /// An expiry submitted before the expiry time.
  NotYetDue
}

pub type StockCommand {
  Restock(sku: String, quantity: Int)
  SetStock(sku: String, stock: Int)
}

pub type StockRefusal {
  /// A restock of nothing, or a level below zero or past `most`.
  InvalidStock
  BelowConfirmed(confirmed: Int)
  BelowCommitted(committed: Int)
}

pub fn status_tag(status: HoldStatus) -> String {
  case status {
    Held -> "held"
    Confirmed -> "confirmed"
    Released -> "released"
    Expired -> "expired"
  }
}

fn sku_hold() -> Codec(#(String, String)) {
  codec.pair(codec.text, codec.text)
}

pub fn hold_status() -> Codec(HoldStatus) {
  codec.enum(hold_statuses)
}

pub fn hold_command() -> Codec(HoldCommand) {
  let place =
    codec.variant(
      "place",
      codec.pair(sku_hold(), codec.pair(codec.integer, codec.integer)),
      fn(p) { Place(p.0.0, p.0.1, p.1.0, p.1.1) },
    )
  let confirm =
    codec.variant("confirm", sku_hold(), fn(p) { Confirm(p.0, p.1) })
  let cancel = codec.variant("cancel", sku_hold(), fn(p) { Cancel(p.0, p.1) })
  let expire = codec.variant("expire", sku_hold(), fn(p) { Expire(p.0, p.1) })
  let remove = codec.variant("remove", sku_hold(), fn(p) { Remove(p.0, p.1) })
  codec.initial(
    "hold",
    codec.variants(
      [
        codec.case_of(place),
        codec.case_of(confirm),
        codec.case_of(cancel),
        codec.case_of(expire),
        codec.case_of(remove),
      ],
      fn(c) {
        case c {
          Place(sku, hold, quantity, expires_at) ->
            codec.tag(place, #(#(sku, hold), #(quantity, expires_at)))
          Confirm(sku, hold) -> codec.tag(confirm, #(sku, hold))
          Cancel(sku, hold) -> codec.tag(cancel, #(sku, hold))
          Expire(sku, hold) -> codec.tag(expire, #(sku, hold))
          Remove(sku, hold) -> codec.tag(remove, #(sku, hold))
        }
      },
    ),
  )
}

pub fn hold_answer() -> Codec(HoldAnswer) {
  let placed = codec.variant("placed", codec.integer, Placed)
  let now = codec.variant("now", hold_status(), Now)
  codec.initial(
    "hold answer",
    codec.variants([codec.case_of(placed), codec.case_of(now)], fn(a) {
      case a {
        Placed(available) -> codec.tag(placed, available)
        Now(status) -> codec.tag(now, status)
      }
    }),
  )
}

pub fn refusal_tag(refusal: HoldRefusal) -> String {
  case refusal {
    UnknownSku -> "unknown_sku"
    UnknownHold -> "unknown_hold"
    HoldExists -> "hold_exists"
    InvalidQuantity -> "invalid_quantity"
    AlreadyExpired -> "already_expired"
    Oversubscribed(..) -> "oversubscribed"
    NotHeld(status) -> "not_held:" <> status_tag(status)
    Lapsed -> "lapsed"
    NotYetDue -> "not_yet_due"
  }
}

pub fn hold_refusal() -> Codec(HoldRefusal) {
  let oversubscribed =
    codec.variant(
      "oversubscribed",
      codec.pair(codec.integer, codec.integer),
      fn(p) { Oversubscribed(p.0, p.1) },
    )
  let not_held = codec.variant("not_held", hold_status(), NotHeld)
  let unknown_sku = codec.constant("unknown_sku", UnknownSku)
  let unknown_hold = codec.constant("unknown_hold", UnknownHold)
  let hold_exists = codec.constant("hold_exists", HoldExists)
  let invalid_quantity = codec.constant("invalid_quantity", InvalidQuantity)
  let already_expired = codec.constant("already_expired", AlreadyExpired)
  let lapsed = codec.constant("lapsed", Lapsed)
  let not_yet_due = codec.constant("not_yet_due", NotYetDue)
  codec.initial(
    "hold refusal",
    codec.variants(
      [
        codec.case_of(oversubscribed),
        codec.case_of(not_held),
        codec.case_of(unknown_sku),
        codec.case_of(unknown_hold),
        codec.case_of(hold_exists),
        codec.case_of(invalid_quantity),
        codec.case_of(already_expired),
        codec.case_of(lapsed),
        codec.case_of(not_yet_due),
      ],
      fn(r) {
        case r {
          Oversubscribed(requested, available) ->
            codec.tag(oversubscribed, #(requested, available))
          NotHeld(status) -> codec.tag(not_held, status)
          UnknownSku -> codec.tag(unknown_sku, Nil)
          UnknownHold -> codec.tag(unknown_hold, Nil)
          HoldExists -> codec.tag(hold_exists, Nil)
          InvalidQuantity -> codec.tag(invalid_quantity, Nil)
          AlreadyExpired -> codec.tag(already_expired, Nil)
          Lapsed -> codec.tag(lapsed, Nil)
          NotYetDue -> codec.tag(not_yet_due, Nil)
        }
      },
    ),
  )
}

pub fn stock_command() -> Codec(StockCommand) {
  let sku_count = codec.pair(codec.text, codec.integer)
  let restock = codec.variant("restock", sku_count, fn(p) { Restock(p.0, p.1) })
  let set = codec.variant("set", sku_count, fn(p) { SetStock(p.0, p.1) })
  codec.initial(
    "stock",
    codec.variants([codec.case_of(restock), codec.case_of(set)], fn(c) {
      case c {
        Restock(sku, quantity) -> codec.tag(restock, #(sku, quantity))
        SetStock(sku, stock) -> codec.tag(set, #(sku, stock))
      }
    }),
  )
}

/// The new stock level.
pub fn stock_answer() -> Codec(Int) {
  codec.initial("stock answer", codec.integer)
}

pub fn stock_refusal() -> Codec(StockRefusal) {
  let invalid = codec.constant("invalid", InvalidStock)
  let confirmed =
    codec.variant("below_confirmed", codec.integer, BelowConfirmed)
  let committed =
    codec.variant("below_committed", codec.integer, BelowCommitted)
  codec.initial(
    "stock refusal",
    codec.variants(
      [
        codec.case_of(invalid),
        codec.case_of(confirmed),
        codec.case_of(committed),
      ],
      fn(r) {
        case r {
          InvalidStock -> codec.tag(invalid, Nil)
          BelowConfirmed(n) -> codec.tag(confirmed, n)
          BelowCommitted(n) -> codec.tag(committed, n)
        }
      },
    ),
  )
}
