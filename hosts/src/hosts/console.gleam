//// How a node is told what to do, and how it is held at a place that it names.

import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/io

@external(erlang, "hosts_ffi", "read_line")
fn read_line() -> Result(String, Nil)

@external(erlang, "hosts_ffi", "halt")
fn halt(code: Int) -> Nil

@external(erlang, "hosts_ffi", "timed")
fn timed(work: fn() -> a) -> #(a, Int, Int)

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

/// Do this beside everything else, and say `answer <id> <ms> <late> <answer>`.
/// `late` says how calm the machine was: the most by which a process that only
/// slept meanwhile was woken too late.
pub fn answer(id: String, work: fn() -> String) -> Nil {
  process.spawn(fn() {
    let #(answer, ms, late) = timed(work)
    io.println(
      "answer "
      <> id
      <> " "
      <> int.to_string(ms)
      <> " "
      <> int.to_string(late)
      <> " "
      <> answer,
    )
  })
  Nil
}

/// Hold whoever comes to this place, or `none`.
pub fn hold(place: String) -> Nil {
  set("hold", place)
  io.println("holding")
}

/// Whether the judge holds this place.
pub fn holds(place: String) -> Bool {
  get("hold", "none") == place
}

/// Stop here while the judge says so.
pub fn held(place: String, what: String) -> Nil {
  case holds(place) {
    True -> {
      io.println("held " <> place <> " " <> what)
      released(place)
    }
    False -> Nil
  }
}

fn released(place: String) -> Nil {
  case holds(place) {
    True -> {
      process.sleep(5)
      released(place)
    }
    False -> Nil
  }
}
