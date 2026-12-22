//// A node of the application: a pool, the store, and a worker if it is asked
//// for one. It does what the lines on its standard input say, one after
//// another except for `load`, and ends when the input ends.
////
////     work                       start the worker: `working`
////     load <prefix> <count> <accounts> <callers> <folio | plain>
////                                 submit that many IDs, each until it is
////                                 settled: `settled <id> <answer>`, and last
////                                 `loaded <prefix> <what it met>`
////     submit <id> <account> <ms>  submit once: `answer <id> <ms> <answer>`
////     hold <turn | call | none>   stop where a turn has saved, or where the
////                                 receiver was called: `held …`

import folio/error
import folio/port.{type Postgres}
import folio/runtime
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/io
import gleam/list
import gleam/result
import gleam/string
import hosts/database.{env}
import hosts/desk.{type Desk}
import pog

@external(erlang, "hosts_ffi", "read_line")
fn read_line() -> Result(String, Nil)

@external(erlang, "hosts_ffi", "halt")
fn halt(code: Int) -> Nil

@external(erlang, "hosts_ffi", "millis")
fn millis() -> Int

@external(erlang, "hosts_ffi", "set")
fn set(key: String, value: String) -> Nil

@external(erlang, "hosts_ffi", "get")
fn get(key: String, default: String) -> String

type Node {
  Node(
    name: String,
    desk: Desk,
    store: runtime.Store(Postgres),
    db: pog.Connection,
  )
}

pub fn main() -> Nil {
  let pool = database.pool(env("HOSTS_DATABASE"), 16)
  let desk =
    desk.new(desk.release(env("HOSTS_RELEASE")), saved: held("turn", _))
  let lines = process.new_subject()
  // Its input ends with the judge, also while this waits to open.
  process.spawn(fn() { read(lines) })
  let store = open(desk, pool, False)
  let db = pog.named_connection(pool)
  io.println("ready")
  serve(Node(env("HOSTS_NODE"), desk, store, db), lines)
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

/// A node that starts before its release's migration is refused, and tries
/// again.
fn open(desk: Desk, pool, waited: Bool) -> runtime.Store(Postgres) {
  case runtime.open(desk.definition, pool), waited {
    Ok(store), _ -> store
    Error(fault), False -> {
      io.println("waiting " <> string.inspect(fault))
      process.sleep(100)
      open(desk, pool, True)
    }
    Error(_), True -> {
      process.sleep(100)
      open(desk, pool, True)
    }
  }
}

/// Stop here until the judge says otherwise, if it said so.
fn held(where: String, what: String) -> Nil {
  case get("hold", "none") == where {
    True -> {
      io.println("held " <> where <> " " <> what)
      released(where)
    }
    False -> Nil
  }
}

fn released(where: String) -> Nil {
  case get("hold", "none") == where {
    True -> {
      process.sleep(5)
      released(where)
    }
    False -> Nil
  }
}

fn serve(node: Node, lines: Subject(String)) -> Nil {
  case string.split(process.receive_forever(lines), " ") {
    ["work"] -> work(node)
    ["hold", where] -> {
      set("hold", where)
      io.println("holding")
    }
    ["load", prefix, count, accounts, callers, how] -> {
      let assert [Ok(count), Ok(accounts), Ok(callers)] =
        list.map([count, accounts, callers], int.parse)
      process.spawn(fn() { load(node, prefix, count, accounts, callers, how) })
      Nil
    }
    ["submit", id, account, ms] -> {
      let assert Ok(ms) = int.parse(ms)
      process.spawn(fn() { submit(node, id, account, ms) })
      Nil
    }
    other -> panic as { "unknown: " <> string.join(other, " ") }
  }
  serve(node, lines)
}

fn work(node: Node) -> Nil {
  let assert Ok(store) =
    runtime.connect(node.store, node.desk.pay, fn(id, payment, _) {
      desk.receive(node.db, node.name, id, payment, held("call", _))
      |> result.replace_error(error.RetryLater("receiver"))
    })
  let assert Ok(_) = runtime.start(store, 20)
  io.println("working")
}

fn submit(node: Node, id: String, account: String, ms: Int) -> Nil {
  let from = millis()
  let answer =
    runtime.submit(runtime.within(node.store, ms), id, node.desk.add, #(
      account,
      1,
    ))
  io.println(
    "answer "
    <> id
    <> " "
    <> int.to_string(millis() - from)
    <> " "
    <> case answer {
      Ok(#(_, runtime.Accepted(balance))) -> int.to_string(balance)
      Ok(#(_, other)) -> string.inspect(other)
      Error(fault) -> string.inspect(fault)
    },
  )
}

fn load(
  node: Node,
  prefix: String,
  count: Int,
  accounts: Int,
  callers: Int,
  how: String,
) -> Nil {
  let done = process.new_subject()
  indexes(callers)
  |> list.each(fn(caller) {
    use <- process.spawn
    indexes(count)
    |> list.filter(fn(i) { i % callers == caller })
    |> list.each(fn(i) {
      let id = prefix <> int.to_string(i)
      let command = #("a" <> int.to_string(i % accounts), 1)
      process.send(done, settle(node, id, command, how, []))
    })
  })
  let met =
    list.flat_map(indexes(count), fn(_) { process.receive_forever(done) })
  let times = fn(what) {
    what <> "=" <> int.to_string(list.count(met, fn(m) { m == what }))
  }
  io.println(
    "loaded "
    <> prefix
    <> " "
    <> string.join(list.map(["Busy", "Uncertain", "SchemaChanged"], times), " "),
  )
}

/// Submit one ID until it is settled, and say which faults it met. An old node
/// gives up when a newer release refuses it: a new node has the ID to settle.
fn settle(node: Node, id, command, how, met: List(String)) -> List(String) {
  let again = fn(fault) {
    process.sleep(20)
    settle(node, id, command, how, [fault, ..met])
  }
  let settled = fn(answer) {
    io.println("settled " <> id <> " " <> int.to_string(answer))
    met
  }
  case how {
    "plain" ->
      case desk.plain(node.db, id, command, held("turn", _)) {
        Ok(answer) -> settled(answer)
        Error(_) -> again("Busy")
      }
    _ ->
      case runtime.submit(node.store, id, node.desk.add, command) {
        Ok(#(_, runtime.Accepted(answer))) -> settled(answer)
        Error(error.Busy) -> again("Busy")
        Error(error.Uncertain) -> again("Uncertain")
        Error(error.SchemaChanged) -> ["SchemaChanged", ..met]
        other -> panic as { id <> ": " <> string.inspect(other) }
      }
  }
}

fn indexes(count: Int) -> List(Int) {
  list.index_map(list.repeat(Nil, count), fn(_, i) { i })
}
