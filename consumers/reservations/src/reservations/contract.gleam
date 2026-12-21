//// The published contract of the inventory context: the hold commands
//// any caller (including the orders context, through its outlet) may send,
//// their answers and refusals, and the event inventory publishes when a
//// hold lapses. Both contexts depend on this module and on nothing else of
//// each other.

import folio/codec.{type Codec}
import gleam/int
import reservations/wire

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
/// from submitting it (see FRICTION.md).
pub type HoldCommand {
  Place(
    sku: String,
    hold: String,
    reference: String,
    quantity: Int,
    expires_at: Int,
  )
  Confirm(sku: String, hold: String)
  Cancel(sku: String, hold: String)
  Expire(sku: String, hold: String)
}

pub type HoldAnswer {
  /// The hold was placed; what remains available on the SKU.
  Placed(available: Int)
  /// The hold moved to this status.
  Now(status: HoldStatus)
}

pub type HoldRefusal {
  UnknownSku
  UnknownHold
  HoldExists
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
  InvalidStock
  BelowConfirmed(confirmed: Int)
  BelowCommitted(committed: Int)
}

/// Published when a hold that carries a reference expires.
pub type HoldEvent {
  HoldLapsed(sku: String, hold: String, reference: String)
}

pub fn status_tag(status: HoldStatus) -> String {
  case status {
    Held -> "held"
    Confirmed -> "confirmed"
    Released -> "released"
    Expired -> "expired"
  }
}

fn status_from(tag: String) -> Result(HoldStatus, Nil) {
  case tag {
    "held" -> Ok(Held)
    "confirmed" -> Ok(Confirmed)
    "released" -> Ok(Released)
    "expired" -> Ok(Expired)
    _ -> Error(Nil)
  }
}

pub fn hold_command() -> Codec(HoldCommand) {
  wire.fields(
    "inventory.hold.v1",
    fn(c) {
      case c {
        Place(sku, hold, reference, quantity, expires_at) -> [
          "place",
          sku,
          hold,
          reference,
          int.to_string(quantity),
          int.to_string(expires_at),
        ]
        Confirm(sku, hold) -> ["confirm", sku, hold]
        Cancel(sku, hold) -> ["cancel", sku, hold]
        Expire(sku, hold) -> ["expire", sku, hold]
      }
    },
    fn(parts) {
      case parts {
        ["place", sku, hold, reference, quantity, expires_at] -> {
          case wire.int(quantity), wire.int(expires_at) {
            Ok(q), Ok(e) -> Ok(Place(sku, hold, reference, q, e))
            _, _ -> Error(Nil)
          }
        }
        ["confirm", sku, hold] -> Ok(Confirm(sku, hold))
        ["cancel", sku, hold] -> Ok(Cancel(sku, hold))
        ["expire", sku, hold] -> Ok(Expire(sku, hold))
        _ -> Error(Nil)
      }
    },
  )
}

pub fn hold_answer() -> Codec(HoldAnswer) {
  wire.fields(
    "inventory.hold-answer.v1",
    fn(a) {
      case a {
        Placed(available) -> ["placed", int.to_string(available)]
        Now(status) -> ["now", status_tag(status)]
      }
    },
    fn(parts) {
      case parts {
        ["placed", n] ->
          case wire.int(n) {
            Ok(n) -> Ok(Placed(n))
            Error(Nil) -> Error(Nil)
          }
        ["now", tag] ->
          case status_from(tag) {
            Ok(status) -> Ok(Now(status))
            Error(Nil) -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    },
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
  wire.fields(
    "inventory.hold-refusal.v1",
    fn(r) {
      case r {
        Oversubscribed(requested, available) -> [
          "oversubscribed",
          int.to_string(requested),
          int.to_string(available),
        ]
        NotHeld(status) -> ["not_held", status_tag(status)]
        UnknownSku -> ["unknown_sku"]
        UnknownHold -> ["unknown_hold"]
        HoldExists -> ["hold_exists"]
        InvalidQuantity -> ["invalid_quantity"]
        AlreadyExpired -> ["already_expired"]
        Lapsed -> ["lapsed"]
        NotYetDue -> ["not_yet_due"]
      }
    },
    fn(parts) {
      case parts {
        ["oversubscribed", requested, available] ->
          case wire.int(requested), wire.int(available) {
            Ok(r), Ok(a) -> Ok(Oversubscribed(r, a))
            _, _ -> Error(Nil)
          }
        ["not_held", tag] ->
          case status_from(tag) {
            Ok(status) -> Ok(NotHeld(status))
            Error(Nil) -> Error(Nil)
          }
        ["unknown_sku"] -> Ok(UnknownSku)
        ["unknown_hold"] -> Ok(UnknownHold)
        ["hold_exists"] -> Ok(HoldExists)
        ["invalid_quantity"] -> Ok(InvalidQuantity)
        ["already_expired"] -> Ok(AlreadyExpired)
        ["lapsed"] -> Ok(Lapsed)
        ["not_yet_due"] -> Ok(NotYetDue)
        _ -> Error(Nil)
      }
    },
  )
}

pub fn stock_command() -> Codec(StockCommand) {
  wire.fields(
    "inventory.stock.v1",
    fn(c) {
      case c {
        Restock(sku, quantity) -> ["restock", sku, int.to_string(quantity)]
        SetStock(sku, stock) -> ["set", sku, int.to_string(stock)]
      }
    },
    fn(parts) {
      case parts {
        ["restock", sku, n] ->
          case wire.int(n) {
            Ok(n) -> Ok(Restock(sku, n))
            Error(Nil) -> Error(Nil)
          }
        ["set", sku, n] ->
          case wire.int(n) {
            Ok(n) -> Ok(SetStock(sku, n))
            Error(Nil) -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    },
  )
}

pub fn stock_refusal() -> Codec(StockRefusal) {
  wire.fields(
    "inventory.stock-refusal.v1",
    fn(r) {
      case r {
        InvalidStock -> ["invalid"]
        BelowConfirmed(n) -> ["below_confirmed", int.to_string(n)]
        BelowCommitted(n) -> ["below_committed", int.to_string(n)]
      }
    },
    fn(parts) {
      case parts {
        ["invalid"] -> Ok(InvalidStock)
        ["below_confirmed", n] ->
          case wire.int(n) {
            Ok(n) -> Ok(BelowConfirmed(n))
            Error(Nil) -> Error(Nil)
          }
        ["below_committed", n] ->
          case wire.int(n) {
            Ok(n) -> Ok(BelowCommitted(n))
            Error(Nil) -> Error(Nil)
          }
        _ -> Error(Nil)
      }
    },
  )
}

pub fn hold_event() -> Codec(HoldEvent) {
  wire.fields(
    "inventory.hold-event.v1",
    fn(e: HoldEvent) { ["lapsed", e.sku, e.hold, e.reference] },
    fn(parts) {
      case parts {
        ["lapsed", sku, hold, reference] -> Ok(HoldLapsed(sku, hold, reference))
        _ -> Error(Nil)
      }
    },
  )
}
