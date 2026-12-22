//// Where the two PostgreSQL servers are, from the environment, and a pool to
//// one. The network between the hosts is private to a run, so there is no TLS.

import gleam/erlang/process
import gleam/int
import gleam/option.{Some}
import gleam/otp/actor
import pog

@external(erlang, "hosts_ffi", "env")
pub fn env(name: String) -> String

/// The first server has the context that a scenario is about. The second has
/// what must be elsewhere: the other context, or what a receiver took.
pub type Server {
  First
  Second
}

pub fn pool(
  server: Server,
  database: String,
  size: Int,
) -> process.Name(pog.Message) {
  let at = case server {
    First -> "FIRST"
    Second -> "SECOND"
  }
  let port = env("HOSTS_" <> at <> "_PORT")
  pool_at(env("HOSTS_" <> at <> "_HOST"), port, database, size)
}

pub fn pool_at(
  host: String,
  port: String,
  database: String,
  size: Int,
) -> process.Name(pog.Message) {
  let name = process.new_name("hosts_pool")
  let assert Ok(port) = int.parse(port)
  let assert Ok(actor.Started(..)) =
    pog.default_config(name)
    |> pog.host(host)
    |> pog.port(port)
    |> pog.user("folio_test")
    |> pog.password(Some(env("HOSTS_PASSWORD")))
    |> pog.database(database)
    |> pog.ssl(pog.SslDisabled)
    |> pog.pool_size(size)
    |> pog.start
  name
}
