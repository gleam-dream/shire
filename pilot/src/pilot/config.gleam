//// Runtime settings come only from the environment. Nothing secret is
//// compiled in; PGPASSWORD is optional and never printed.

import gleam/erlang/process
import gleam/int
import gleam/option.{None, Some}
import gleam/result
import gleam/string
import pog

pub type Settings {
  Settings(
    host: String,
    port: Int,
    database: String,
    user: String,
    password: option.Option(String),
    schema: String,
    pool_size: Int,
    poll_ms: Int,
  )
}

@external(erlang, "pilot_ffi", "getenv")
pub fn getenv(name: String) -> Result(String, Nil)

fn text(name: String, default: String) -> String {
  getenv(name) |> result.unwrap(default)
}

fn number(
  name: String,
  default: Int,
  low: Int,
  high: Int,
) -> Result(Int, String) {
  case getenv(name) {
    Error(_) -> Ok(default)
    Ok(raw) ->
      case int.parse(raw) {
        Ok(n) if n >= low && n <= high -> Ok(n)
        _ ->
          Error(
            name
            <> " must be an integer in "
            <> int.to_string(low)
            <> ".."
            <> int.to_string(high),
          )
      }
  }
}

/// FOLIO_SOCKET (a Unix socket directory) takes precedence over PGHOST.
pub fn load() -> Result(Settings, String) {
  let host = case getenv("FOLIO_SOCKET") {
    Ok(socket) -> socket
    Error(_) -> text("PGHOST", "localhost")
  }
  use port <- result.try(number("PGPORT", 5432, 1, 65_535))
  use pool_size <- result.try(number("PILOT_POOL_SIZE", 8, 1, 100))
  use poll_ms <- result.try(number("PILOT_POLL_MS", 200, 1, 60_000))
  let password = case getenv("PGPASSWORD") {
    Ok(p) -> Some(p)
    Error(_) -> None
  }
  Ok(Settings(
    host:,
    port:,
    database: text("PGDATABASE", "postgres"),
    user: text("PGUSER", "folio_test"),
    password:,
    schema: text("PILOT_SCHEMA", "casedesk"),
    pool_size:,
    poll_ms:,
  ))
}

pub fn pool(settings: Settings, name: process.Name(pog.Message)) -> pog.Config {
  pog.default_config(name)
  |> pog.host(settings.host)
  |> pog.ssl(case string.starts_with(settings.host, "/") {
    True -> pog.SslDisabled
    False -> pog.SslVerified
  })
  |> pog.port(settings.port)
  |> pog.database(settings.database)
  |> pog.user(settings.user)
  |> pog.password(settings.password)
  |> pog.pool_size(settings.pool_size)
}

pub fn describe(s: Settings) -> String {
  "host="
  <> s.host
  <> " port="
  <> int.to_string(s.port)
  <> " database="
  <> s.database
  <> " user="
  <> s.user
  <> " schema="
  <> s.schema
}
