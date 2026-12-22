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
  let name = process.new_name("hosts_pool")
  let port = port(server)
  let assert Ok(port) = int.parse(get(port, env(port)))
  let assert Ok(actor.Started(..)) =
    pog.default_config(name)
    |> pog.host(env("HOSTS_" <> at(server) <> "_HOST"))
    |> pog.port(port)
    |> pog.user("folio_test")
    |> pog.password(Some(env("HOSTS_PASSWORD")))
    |> pog.database(database)
    |> pog.ssl(pog.SslDisabled)
    |> pog.pool_size(size)
    |> pog.start
  name
}

fn at(server: Server) -> String {
  case server {
    First -> "FIRST"
    Second -> "SECOND"
  }
}

fn port(server: Server) -> String {
  "HOSTS_" <> at(server) <> "_PORT"
}

/// For the judge: a server is at another port from now on.
pub fn moved(server: Server, to: String) -> Nil {
  set(port(server), to)
}

@external(erlang, "hosts_ffi", "set")
fn set(key: String, value: String) -> Nil

@external(erlang, "hosts_ffi", "get")
fn get(key: String, default: String) -> String
