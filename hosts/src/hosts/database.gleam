//// Where the database is, from the environment, and a pool to it. The network
//// between the hosts is private to a run, so there is no TLS.

import gleam/erlang/process
import gleam/int
import gleam/option.{None, Some}
import gleam/otp/actor
import gleam/result
import pog

@external(erlang, "hosts_ffi", "env")
pub fn env(name: String) -> String

pub fn pool(database: String, size: Int) -> process.Name(pog.Message) {
  let name = process.new_name("hosts_pool")
  let assert Ok(actor.Started(..)) =
    pog.default_config(name)
    |> pog.host(env("HOSTS_DATABASE_HOST"))
    |> pog.port(int.parse(env("HOSTS_DATABASE_PORT")) |> result.unwrap(5432))
    |> pog.user("folio_test")
    |> pog.password(case env("HOSTS_PASSWORD") {
      "" -> None
      password -> Some(password)
    })
    |> pog.database(database)
    |> pog.ssl(pog.SslDisabled)
    |> pog.pool_size(size)
    |> pog.start
  name
}
