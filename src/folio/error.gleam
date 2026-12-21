//// Errors leave the logical request unacknowledged. Redeliver an uncertain
//// commit with exactly the same id and payload.

pub type Fault {
  Busy
  Unbound(name: String)
  TraceExpired
  CallbackFailed
  Uncertain
  /// PostgreSQL refused a statement with this SQLSTATE. Connection and
  /// serialization classes are retried before they surface as `Busy`.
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
}
