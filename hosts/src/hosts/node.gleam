//// A node of the application: a pool, the store, and a worker if it is asked
//// for one. It does what the lines on its standard input say, one after
//// another except for `load`, and ends when the input ends.
////
////     work                       start the worker: `working`
////     load <prefix> <count> <accounts> <callers> <folio | plain>
////                                 submit that many IDs, each until it is
////                                 settled: `settled <id> <answer>`, and last
////                                 `loaded <prefix> <what it met>`
////     clock                      `clock <Unix milliseconds>`, as this host has it
////     submit <id> <account> <ms>  submit once: `answer <id> <ms> <late> <answer>`
////     hold <turn | bare | call | none>
////                                 stop where a turn has saved, `bare` without
////                                 the limit that Folio gave its session, or
////                                 where the receiver was called: `held …`

import folio/error
import folio/port.{type Postgres}
import folio/runtime
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/io
import gleam/list
import gleam/result
import gleam/string
import gleam/time/duration
import hosts/branch
import hosts/console.{held}
import hosts/database.{First, Second, env}
import hosts/desk.{type Desk}
import pog

type Node {
  Node(
    name: String,
    desk: Desk,
    store: runtime.Store(Postgres),
    db: pog.Connection,
    /// Where the receiver keeps what it took.
    receiver: pog.Connection,
  )
}

pub fn main() -> Nil {
  case env("HOSTS_RELEASE") {
    "linked" | "office" -> branch.main()
    release -> serving(release)
  }
}

fn serving(release: String) -> Nil {
  let name = env("HOSTS_DATABASE")
  let pool = database.pool(First, name, 16)
  let there = database.pool(Second, name, 8)
  let desk =
    desk.new(
      desk.release(release),
      bare: fn() { console.holds("bare") },
      saved: fn(account) {
        held("turn", account)
        held("bare", account)
      },
    )
  let lines = console.lines()
  let store = open(desk, pool, False)
  io.println("ready")
  let db = pog.named_connection(pool)
  let receiver = pog.named_connection(there)
  serve(Node(env("HOSTS_NODE"), desk, store, db, receiver), lines)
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

fn serve(node: Node, lines: Subject(String)) -> Nil {
  case string.split(process.receive_forever(lines), " ") {
    ["work"] -> work(node)
    ["hold", place] -> console.hold(place)
    ["clock"] -> io.println("clock " <> int.to_string(desk.host_clock()))
    ["load", prefix, count, accounts, callers, how] -> {
      let assert [Ok(count), Ok(accounts), Ok(callers)] =
        list.map([count, accounts, callers], int.parse)
      process.spawn(fn() { load(node, prefix, count, accounts, callers, how) })
      Nil
    }
    ["submit", id, account, ms] -> {
      let assert Ok(ms) = int.parse(ms)
      submit(node, id, account, ms)
    }
    other -> panic as { "unknown: " <> string.join(other, " ") }
  }
  serve(node, lines)
}

fn work(node: Node) -> Nil {
  let assert Ok(store) =
    runtime.connect(
      node.store,
      node.desk.pay,
      one_at_a_time_by: fn(_) { "" },
      to: fn(id, payment, _) {
        desk.receive(node.receiver, node.name, id, payment, held("call", _))
        |> result.replace_error(error.RetryLater("receiver"))
      },
    )
  let assert Ok(_) = runtime.start(store, duration.milliseconds(20))
  io.println("working")
}

fn submit(node: Node, id: String, account: String, ms: Int) -> Nil {
  use <- console.answer(id)
  let store = runtime.within(node.store, duration.milliseconds(ms))
  case runtime.submit(store, id, node.desk.add, #(account, 1)) {
    Ok(#(_, runtime.Accepted(balance))) -> int.to_string(balance)
    Ok(#(_, other)) -> string.inspect(other)
    Error(fault) -> string.inspect(fault)
  }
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
