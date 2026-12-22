//// The judge: it has the hosts started, tells the nodes what to do, does them
//// harm, and says whether each command was still settled once. `scripts/hosts`
//// runs it.
////
//// Each scenario has a control, the same run without a protection. A control
//// must be found wrong, or the scenario proves nothing.

import gleam/dict
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import hosts/database.{env}
import hosts/desk
import hosts/host
import hosts/install
import hosts/verdict
import pog

pub fn main() -> Nil {
  let admin = pog.named_connection(database.pool("postgres", 1))
  let asked = string.split(env("HOSTS_SCENARIOS"), " ")
  list.each(asked, fn(name) {
    let from = host.millis()
    let assert Ok(scenario) =
      list.key_find(
        [#("shared", shared), #("killed", killed), #("release", release)],
        name,
      )
      as name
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

// --- A node is killed -------------------------------------------------------

fn killed(admin: pog.Connection) -> Nil {
  let #(db, answer) = in_a_turn(admin, "turn", "folio")
  holds(
    "a node was killed after its turn had saved: the other settled the ID, and it was credited once. Its answer, "
      <> answer,
    verdict.settled(db, 1, 1),
  )
  let #(db, _) = in_a_turn(admin, "turn_plain", "plain")
  control(
    "killed after a write that is a statement of its own",
    verdict.credited(db, 1, 1),
  )
  in_a_call(admin)
  under_load(admin)
}

/// The first node is killed between the write and what comes after it, and the
/// second is sent the same ID.
fn in_a_turn(admin, name: String, how: String) {
  let db = open(admin, name)
  let first = host.ready(name <> "-a", name, "first")
  let second = host.ready(name <> "-b", name, "first")
  host.tell(first, "hold turn")
  host.tell(first, "load k 1 1 1 " <> how)
  let _ = host.until(first, "held turn", 10_000)
  host.kill(first)
  host.tell(second, "work")
  host.tell(second, "load k 1 1 1 " <> how)
  let answer = host.until(second, "settled", 20_000)
  let met = host.until(second, "loaded", 1000)
  verdict.idle(db, 10_000)
  over([second])
  #(db, answer <> ", " <> met)
}

/// The receiver had taken the call, and its sender was killed before it heard
/// so. Folio promises that it is called again, under the same ID.
fn in_a_call(admin) -> Nil {
  let db = open(admin, "call")
  let first = host.ready("call-a", "call", "first")
  let second = host.ready("call-b", "call", "first")
  host.tell(first, "hold call")
  host.tell(first, "work")
  host.tell(second, "load c 1 1 1 folio")
  let _ = host.until(first, "held call", 10_000)
  host.kill(first)
  host.tell(second, "work")
  verdict.idle(db, 20_000)
  over([second])
  holds(
    "a node was killed while the receiver had its call: the other called again, and one payment came of it",
    verdict.settled(db, 1, 1),
  )
  control(
    "a receiver that does not look at the ID",
    verdict.expect(
      "payments",
      verdict.number(db, "SELECT count(*) FROM outside.calls"),
      1,
    ),
  )
}

/// Both nodes have the same IDs to settle and deliver, and one is killed when
/// some of them are done.
fn under_load(admin) -> Nil {
  let db = open(admin, "load")
  let first = host.ready("load-a", "load", "first")
  let second = host.ready("load-b", "load", "first")
  on([first, second], "work")
  on([first, second], "load n " <> int.to_string(many) <> " 5 8 folio")
  let before = host.heard(first, "settled n100 ", 60_000)
  host.kill(first)
  let after = host.heard(second, "loaded", 120_000)
  verdict.idle(db, 30_000)
  over([second])
  holds(
    "a node was killed when it had settled "
      <> int.to_string(dict.size(verdict.answers(before)))
      <> " of "
      <> int.to_string(many)
      <> " IDs: the other settled them all, with the same answers",
    list.flatten([
      verdict.settled(db, many, 1),
      verdict.agree(before, after),
      verdict.serial(after, "n", 5),
    ]),
  )
}

// --- Old and new code beside each other -------------------------------------

fn release(admin: pog.Connection) -> Nil {
  raising(admin)
  unfenced(admin)
  adding(admin)
}

/// Two old nodes serve, and a new one waits for its release, which commits
/// while they are at work. The new one then has the same IDs to settle.
fn raising(admin) -> Nil {
  let #(db, before, after, late) =
    rolled(admin, "raised", "second", fn(db) {
      install.apply(db, ["desk", "2"], [desk.to_hundredths])
    })
  let refused = verdict.refused(before)
  holds(
    "a release that raises the revision, with "
      <> int.to_string(dict.size(verdict.answers(before)))
      <> " IDs settled before it: "
      <> int.to_string(refused)
      <> " submissions of the old nodes were refused, and the new one settled every ID once and gave the old answers. Afterwards: "
      <> late,
    list.flatten([
      verdict.settled(db, many, 100),
      verdict.agree(before, after),
      verdict.serial(after, "n", 5),
      verdict.expect(
        "an old node that was refused in its work",
        int.min(refused, 1),
        1,
      ),
      case string.ends_with(late, "SchemaChanged") {
        True -> []
        False -> [late]
      },
    ]),
  )
}

fn unfenced(admin) -> Nil {
  let #(db, _, _, _) =
    rolled(admin, "unfenced", "unfenced", fn(db) {
      install.execute(db, desk.to_hundredths)
    })
  control(
    "the same change under the old number",
    verdict.credited(db, many, 100),
  )
}

/// Old nodes at work, then the release, then a new node with the same IDs.
/// Gives what the old nodes and the new one said, and what an old node answers
/// to one more ID afterwards.
fn rolled(admin, name: String, to: String, migrate: fn(pog.Connection) -> Nil) {
  let db = open(admin, name)
  let old =
    list.map(["-a", "-b"], fn(n) { host.ready(name <> n, name, "first") })
  let assert [first, second] = old
  let new = host.start(name <> "-c", name, to)
  let load = "load n " <> int.to_string(many) <> " 5 8 folio"
  on(old, "work")
  on(old, load)
  let early = host.heard(first, "settled n100 ", 60_000)
  migrate(db)
  let _ = host.until(new, "ready", 30_000)
  on([new], "work")
  on([new], load)
  let before =
    list.flatten([
      early,
      host.heard(first, "loaded", 120_000),
      host.heard(second, "loaded", 120_000),
    ])
  let after = host.heard(new, "loaded", 120_000)
  verdict.idle(db, 30_000)
  host.tell(first, "submit late a0 5000")
  let late = host.until(first, "answer late", 10_000)
  over([new, ..old])
  #(db, before, after, late)
}

/// A release that only adds: both nodes serve. What only the new code knows
/// waits until a new node has a worker, and holds nothing else up.
fn adding(admin) -> Nil {
  let db = open(admin, "beside")
  let old = host.ready("beside-a", "beside", "first")
  install.execute(db, desk.thanks_table)
  let new = host.ready("beside-b", "beside", "beside")
  on([old], "work")
  on([old], "load n 200 5 8 folio")
  on([new], "load m 200 5 8 folio")
  list.each([old, new], host.until(_, "loaded", 120_000))
  let waiting = fn(condition) {
    "SELECT count(*) FROM desk.folio_pending WHERE machine " <> condition
  }
  verdict.waits(db, waiting("<> 'thank'"), 0, 30_000)
  let left = verdict.number(db, waiting("= 'thank'"))
  on([new], "work")
  verdict.idle(db, 30_000)
  over([old, new])
  holds(
    "a release that only adds: old and new code settled 200 IDs each. Work for the new workflow waited for a new node's worker, and then was done once",
    list.flatten([
      verdict.expect("waiting for a new worker", left, 200),
      verdict.settled(db, 400, 1),
      verdict.expect(
        "thanks",
        verdict.number(db, "SELECT sum(count)::bigint FROM desk.thanks"),
        200,
      ),
    ]),
  )
}
