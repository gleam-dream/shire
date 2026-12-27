/// What `bench_load` understands.
pub type Reply {
  Accepted(Int)
  Refused
  Busy
  Failed(String)
}
