//// The judge: it has the hosts started, tells the nodes what to do, does them
//// harm, and says whether each command was still settled once. `scripts/hosts`
//// runs it.
////
//// Each scenario has a control, the same run without a protection. A control
//// must be found wrong, or the scenario proves nothing.

import gleam/int
import gleam/io
import gleam/list
import gleam/string
import hosts/database.{env}
import hosts/host
import hosts/install
import hosts/verdict
import pog

pub fn main() -> Nil {
  let admin = pog.named_connection(database.pool("postgres", 1))
  let asked = string.split(env("HOSTS_SCENARIOS"), " ")
  list.each(asked, fn(name) {
    let from = host.millis()
    let assert Ok(scenario) = list.key_find([#("shared", shared)], name) as name
    scenario(admin)
    io.println(name <> ": " <> int.to_string(host.millis() - from) <> " ms")
  })
}

fn holds(what: String, violations: List(String)) -> Nil {
  case violations {
    [] -> io.println("  holds: " <> what)
    _ -> panic as { what <> ": " <> string.join(violations, "; ") }
  }
}

fn control(what: String, violations: List(String)) -> Nil {
  case violations {
    [] -> panic as { "the control found nothing wrong: " <> what }
    _ ->
      io.println("  CONTROL, " <> what <> ": " <> string.join(violations, "; "))
  }
}

fn open(admin, name: String) -> pog.Connection {
  pog.named_connection(install.fresh(admin, name))
}

fn on(hosts: List(host.Host), line: String) -> Nil {
  list.each(hosts, host.tell(_, line))
}

// --- Two nodes serve and deliver for one context ----------------------------

const many = 400

fn shared(admin: pog.Connection) -> Nil {
  let #(db, one, other) = both(admin, "shared", "folio")
  holds(
    "two nodes were given the same "
      <> int.to_string(many)
      <> " IDs and both delivered: one receipt, reminder and payment for each, and one answer",
    list.flatten([
      verdict.settled(db, many, 1),
      verdict.agree(one, other),
      verdict.serial(one, "n", 5),
      verdict.serial(other, "n", 5),
      verdict.expect("nodes that delivered", delivering(db), 2),
    ]),
  )
  io.println(
    "    the receiver was called "
    <> int.to_string(verdict.number(db, "SELECT count(*) FROM outside.calls"))
    <> " times; "
    <> string.inspect(list.last(one))
    <> ", "
    <> string.inspect(list.last(other)),
  )

  let #(db, one, other) = both(admin, "shared_plain", "plain")
  control(
    "the same work in statements of their own",
    list.append(verdict.credited(db, many, 1), verdict.agree(one, other)),
  )
}

fn delivering(db: pog.Connection) -> Int {
  verdict.number(db, "SELECT count(DISTINCT node) FROM outside.calls")
}

/// End the nodes of a run: their connections are needed for the next.
fn over(hosts: List(host.Host)) -> Nil {
  list.each(hosts, host.kill)
}

/// Two nodes submit the same IDs at once; what each said.
fn both(admin, name: String, how: String) {
  let db = open(admin, name)
  let hosts =
    list.map(["-a", "-b"], fn(n) { host.ready(name <> n, name, "first") })
  on(hosts, "work")
  on(hosts, "load n " <> int.to_string(many) <> " 5 8 " <> how)
  let assert [one, other] = list.map(hosts, host.heard(_, "loaded", 120_000))
  verdict.idle(db, 30_000)
  over(hosts)
  #(db, one, other)
}
