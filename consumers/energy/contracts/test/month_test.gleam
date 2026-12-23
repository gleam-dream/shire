import contracts/month.{Month}
import gleam/time/timestamp

pub fn the_month_after_a_time_test() {
  let after = fn(text) {
    let assert Ok(time) = timestamp.parse_rfc3339(text)
    month.after(time)
  }
  assert after("2026-01-01T00:00:00Z") == Month(24_313)
  assert after("2026-11-30T23:59:59.999Z") == Month(24_323)
  assert after("2026-12-31T23:59:59.999Z") == Month(24_324)
}

pub fn a_month_starts_at_its_first_moment_test() {
  let assert Ok(january) = timestamp.parse_rfc3339("2026-01-01T00:00:00Z")
  let assert Ok(december) = timestamp.parse_rfc3339("2026-12-01T00:00:00Z")
  assert month.start(Month(24_312)) == january
  assert month.start(Month(24_323)) == december
}
