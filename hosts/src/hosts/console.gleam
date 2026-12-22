//// How a node is told what to do, and how it is held at a place that it names.

import gleam/erlang/process.{type Subject}
import gleam/io

@external(erlang, "hosts_ffi", "read_line")
fn read_line() -> Result(String, Nil)

@external(erlang, "hosts_ffi", "halt")
fn halt(code: Int) -> Nil

@external(erlang, "hosts_ffi", "millis")
pub fn millis() -> Int

@external(erlang, "hosts_ffi", "set")
fn set(key: String, value: String) -> Nil

@external(erlang, "hosts_ffi", "get")
fn get(key: String, default: String) -> String

/// The lines of the standard input. It ends with the judge, and the node with
/// it, whatever the node is doing.
pub fn lines() -> Subject(String) {
  let lines = process.new_subject()
  process.spawn(fn() { read(lines) })
  lines
}

fn read(lines: Subject(String)) -> Nil {
  case read_line() {
    Ok(line) -> {
      process.send(lines, line)
      read(lines)
    }
    Error(Nil) -> halt(0)
  }
}

/// Hold whoever comes to this place, or `none`.
pub fn hold(place: String) -> Nil {
  set("hold", place)
  io.println("holding")
}

/// Stop here while the judge says so.
pub fn held(place: String, what: String) -> Nil {
  case get("hold", "none") == place {
    True -> {
      io.println("held " <> place <> " " <> what)
      released(place)
    }
    False -> Nil
  }
}

fn released(place: String) -> Nil {
  case get("hold", "none") == place {
    True -> {
      process.sleep(5)
      released(place)
    }
    False -> Nil
  }
}
