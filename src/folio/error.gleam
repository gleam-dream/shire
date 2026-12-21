//// Errors leave the logical request unacknowledged. Redeliver an uncertain
//// commit with exactly the same id and payload.

pub type Fault {
  Busy
  Unbound(name: String)
  TraceExpired
  CallbackFailed
  Uncertain
  /// PostgreSQL refused a statement with this SQLSTATE. A turn retries
  /// only serialization failures (40001), deadlocks (40P01), lock timeouts
  /// (55P03), and a connection lost or shut down while beginning or
  /// committing (class 08, 57P01), up to five attempts, then returns
  /// `Busy`; those codes never surface here from that point. Any other
  /// code, including a connection lost during a statement, surfaces here.
  /// The delivery worker additionally postpones classes 08, 40, 53 and 57P
  /// and 55P03 instead of counting them towards quarantine.
  Storage(sqlstate: String)
  /// The engine could not complete an attempt for a reason of its own,
  /// such as a row it wrote that it cannot read back. The reason is
  /// diagnostic text, not a contract.
  Internal(reason: String)
  Constraint(String)
  Corrupt(resource: String)
  Invalid(resource: String)
  Mismatch(resource: String)
  ReadLimit(table: String, limit: Int)
  /// A protected read found no row where the write it guards needs one.
  MissingRow(table: String)
  StaleWrite(table: String)
  DuplicateWrite(table: String)
  DuplicateSlot(slot: String)
  ReusedId
  Obsolete
  TooEarly
  SchemaChanged
  /// An outlet's receiver did not acknowledge the delivery. Only a
  /// delivery returns it, carrying the receiver's own answer.
  Unacknowledged(declined: Declined)
}

/// What an outlet's receiver answers when it did not durably accept a
/// command. A receiver returns `Ok(Nil)` once it did, or one of these; it
/// never returns a `Fault`, so nothing it answers can be read as the
/// source context's own failure.
pub type Declined {
  /// Not accepted now: call again later with the same ID. The worker
  /// postpones the item with a growing delay and never quarantines it.
  RetryLater(reason: String)
  /// Not accepted: counted like any failed delivery. The third rejection
  /// quarantines the item with reason `rejected <reason>`.
  Rejected(reason: String)
}
