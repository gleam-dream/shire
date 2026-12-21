//// Errors leave the logical request unacknowledged. Redeliver an uncertain
//// commit with exactly the same id and payload.

pub type Fault {
  /// Nothing was committed and the engine's retries are spent: contention,
  /// a full admission lane or pool, or a connection that failed before
  /// COMMIT was sent. Redeliver later.
  Busy
  Unbound(name: String)
  TraceExpired
  CallbackFailed
  /// The connection failed, by an error or a driver exception, while
  /// COMMIT was outstanding: the turn may or may not have committed.
  /// Redeliver with the same id and payload to learn which.
  Uncertain
  /// PostgreSQL refused a statement with this SQLSTATE. A connection
  /// failure (classes 08 and 57P0, a closed socket, or a driver exception)
  /// never surfaces here: before COMMIT is sent it is retried within the
  /// budget and then `Busy`, and while COMMIT is outstanding it is
  /// `Uncertain`. Serialization failures, deadlocks and lock timeouts are
  /// retried the same way.
  /// Of the codes that do surface, the delivery worker postpones classes
  /// 40, 53 and 57P instead of counting them towards quarantine.
  Storage(sqlstate: String)
  /// The engine could not complete an attempt for a reason of its own,
  /// such as a row it wrote that it cannot read back. The reason is
  /// diagnostic text, not a contract.
  Internal(reason: String)
  Constraint(String)
  /// A written port broke its contract: a query gave an unexpected number of
  /// rows or a value the driver cannot read, an integer does not fit its
  /// column, the port ended the turn's transaction, or, under
  /// `runtime.checked`, what it saved does not load as the evolved state.
  /// The turn recorded nothing and its message ID is unused. A port that
  /// ended the transaction may have committed later writes of its own. The
  /// reason is diagnostic text, not a contract.
  Port(reason: String)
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
