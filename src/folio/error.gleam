//// Errors leave the logical request unacknowledged. Redeliver an uncertain
//// commit with exactly the same id and payload.

pub type Fault {
  Busy
  Unbound(name: String)
  TraceExpired
  CallbackFailed
  Uncertain
  Storage(String)
  Constraint(String)
  Corrupt(resource: String)
  Invalid(resource: String)
  Mismatch(resource: String)
  ReadLimit(table: String, limit: Int)
  MissingGuard(table: String)
  StaleWrite(table: String)
  DuplicateWrite(table: String)
  DuplicateSlot(slot: String)
  ReusedId
  Obsolete
  TooEarly
  SchemaChanged
  // Used inside a storage attempt. Public sends translate exhaustion to Busy.
  Conflict
}
