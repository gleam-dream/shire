//// When a cancelled statement counts as the limit of its call. PostgreSQL
//// answers both with 57014, and a worker counts only the other as a failure.

import gleam/list
import shire/internal/sql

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

/// PostgreSQL ends the session of a host that is silent only after the host
/// itself would have ended the attempt, also if its clock runs 1% ahead and the
/// host is a little late. It reads 0 as no limit.
pub fn a_silent_host_has_its_whole_attempt_test() {
  use window <- list.each([0, 1, 10, 68, 733, 1000, 5000])
  let silence = sql.silence(window)
  assert silence - silence / 100 >= window + 50
  assert silence <= window * 11 / 10 + 100
}
