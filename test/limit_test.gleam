//// When a cancelled statement counts as the limit of its call. PostgreSQL
//// answers both with 57014, and a worker counts only the other as a failure.

import folio/internal/sql
import gleam/list

/// The server's own cancellation is the limit for any window, also if its
/// clock runs 1% ahead of Erlang's, which may be corrected by that much, and
/// if both read a millisecond less.
pub fn a_statement_that_used_its_time_test() {
  use window <- list.each([1, 2, 5, 10, 68, 733, 1000, 5000])
  let given = sql.allowance(window)
  let cancelled = given - given / 100 - 1
  assert sql.timed_out(1000 + cancelled, 1000, 1000 + window)
}

/// One that ended after half its time was cancelled by somebody else.
pub fn a_statement_somebody_cancelled_test() {
  use window <- list.each([68, 733, 1000, 5000])
  assert !sql.timed_out(1000 + window / 2, 1000, 1000 + window)
}
