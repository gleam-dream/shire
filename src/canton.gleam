//// canton turns a business area into an isolated context: pure decide and
//// evolve rules per partition, one transaction per command under a partition
//// lock, a transactional outbox with a relay, timers as rows, workflows as
//// state machines, and a reconciliation, with a Postgres backend and an
//// in-memory twin for deterministic simulation testing.
////
//// The library is under design and has no public API yet.

/// A placeholder that keeps this module non-empty, since an empty module is a
/// compiler warning. Remove it when the first real definition lands.
pub type Placeholder
