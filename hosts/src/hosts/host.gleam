//// The hosts as the judge handles them. `scripts/hosts` starts a node and does
//// harm to it, as a container or as a process of this machine: the judge
//// names what is to happen and does not know which.

import gleam/int
import gleam/io
import gleam/list
import gleam/string
import hosts/database.{type Server, First, Second, env}

type Program

pub opaque type Host {
  Host(name: String, program: Program)
}

type Heard {
  Line(String)
  Exited(Int)
  Silent
}

@external(erlang, "hosts_ffi", "start")
fn start_program(program: String, arguments: List(String)) -> Program

@external(erlang, "hosts_ffi", "tell")
fn tell_program(program: Program, line: String) -> Nil

@external(erlang, "hosts_ffi", "receive_line")
fn receive_line(program: Program, timeout: Int) -> Heard

@external(erlang, "hosts_ffi", "run")
fn run(program: String, arguments: List(String)) -> #(Int, String)

@external(erlang, "hosts_ffi", "millis")
pub fn millis() -> Int

/// Start a node of a release. Names are unique in a run.
pub fn start(name: String, database: String, release: String) -> Host {
  apart(name, database, release, 0)
}

/// A node whose clock is wrong by so many seconds.
pub fn apart(name: String, database: String, release: String, by: Int) -> Host {
  let seconds = case by > 0 {
    True -> "+" <> int.to_string(by)
    False -> int.to_string(by)
  }
  Host(
    name,
    start_program(env("HOSTS_TOOL"), ["node", name, database, release, seconds]),
  )
}

/// A node that serves.
pub fn ready(name: String, database: String, release: String) -> Host {
  let host = start(name, database, release)
  until(host, "ready", 30_000)
  host
}

pub fn tell(host: Host, line: String) -> Nil {
  tell_program(host.program, line)
}

fn tool(arguments: List(String)) -> String {
  case run(env("HOSTS_TOOL"), arguments) {
    #(0, said) -> string.trim(said)
    #(status, said) ->
      panic as {
        string.join(arguments, " ")
        <> ": "
        <> int.to_string(status)
        <> " "
        <> said
      }
  }
}

/// SIGKILL, and wait until the program is gone.
pub fn kill(host: Host) -> Nil {
  let _ = tool(["kill", host.name])
  gone(host, millis() + 10_000)
}

/// From now on every packet between the node and this server is lost, and
/// nobody is told.
pub fn cut(host: Host, from: Server) -> Nil {
  let _ = tool(["cut", host.name, server(from)])
  Nil
}

pub fn heal(host: Host, from: Server) -> Nil {
  let _ = tool(["heal", host.name, server(from)])
  Nil
}

/// A streaming copy of the first server.
pub fn standby() -> Nil {
  let _ = tool(["standby"])
  Nil
}

/// From now on the copy receives nothing more.
pub fn lag() -> Nil {
  let _ = tool(["lag"])
  Nil
}

/// The first server is lost, and the copy takes its place, for the nodes at the
/// address they know.
pub fn failover() -> Nil {
  database.moved(First, tool(["failover"]))
}

fn server(server: Server) -> String {
  case server {
    First -> "first"
    Second -> "second"
  }
}

fn gone(host: Host, by: Int) -> Nil {
  case receive_line(host.program, int.max(0, by - millis())) {
    Exited(_) -> Nil
    Line(_) -> gone(host, by)
    Silent -> panic as { host.name <> " did not end" }
  }
}

/// Everything the node says up to a line that starts so, which is the last of
/// the answer.
pub fn heard(host: Host, start: String, ms: Int) -> List(String) {
  hear(host, start, millis() + ms, [])
}

fn hear(host: Host, start, by: Int, lines: List(String)) -> List(String) {
  case receive_line(host.program, int.max(0, by - millis())) {
    Line(line) ->
      case string.starts_with(line, start) {
        True -> list.reverse([line, ..lines])
        False -> hear(host, start, by, [line, ..lines])
      }
    ended -> {
      list.each(list.reverse(lines) |> list.take(40), io.println_error)
      panic as {
        host.name <> " never said " <> start <> ": " <> string.inspect(ended)
      }
    }
  }
}

pub fn until(host: Host, start: String, ms: Int) -> String {
  let assert Ok(line) = list.last(heard(host, start, ms))
  line
}
