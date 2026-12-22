//// The judge: it has the hosts started, tells the nodes what to do, does them
//// harm, and says whether each command was still settled once. `scripts/hosts`
//// runs it.
////
//// Each scenario has a control, the same run without a protection. A control
//// must be found wrong, or the scenario proves nothing.

import gleam/dict
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import hosts/database.{First, Second, env}
import hosts/desk
import hosts/host
import hosts/install.{type Place}
import hosts/linked
import hosts/verdict
import pog

/// The driver logs every connection that a lost server ends.
@external(erlang, "hosts_ffi", "log_nothing")
fn log_nothing() -> Nil

pub fn main() -> Nil {
  log_nothing()
  let asked = string.split(env("HOSTS_SCENARIOS"), " ")
  list.each(asked, fn(name) {
    let from = host.millis()
    let assert Ok(scenario) =
      list.key_find(
        [
          #("shared", shared),
          #("killed", killed),
          #("release", release),
          #("cut", cut),
          #("vanished", vanished),
          #("linked", linked_contexts),
          #("failover", lost_server),
          #("clocks", clocks),
        ],
        name,
      )
      as name
    scenario()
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

fn on(hosts: List(host.Host), line: String) -> Nil {
  list.each(hosts, host.tell(_, line))
}

// --- Two nodes serve and deliver for one context ----------------------------

const many = 400

fn shared() -> Nil {
  let #(at, one, other) = both("shared", "folio")
  holds(
    "two nodes were given the same "
      <> int.to_string(many)
      <> " IDs and both delivered: one receipt, reminder and payment for each, and one answer",
    list.flatten([
      verdict.settled(at, many, 1),
      verdict.agree(one, other),
      verdict.serial(one, "n", 5),
      verdict.serial(other, "n", 5),
      verdict.expect("nodes that delivered", delivering(at), 2),
    ]),
  )
  io.println(
    "    the receiver was called "
    <> int.to_string(verdict.number(
      at.other,
      "SELECT count(*) FROM outside.calls",
    ))
    <> " times; "
    <> string.inspect(list.last(one))
    <> ", "
    <> string.inspect(list.last(other)),
  )

  let #(at, one, other) = both("shared_plain", "plain")
  control(
    "the same work in statements of their own",
    list.append(verdict.credited(at, many, 1), verdict.agree(one, other)),
  )
}

fn delivering(at: Place) -> Int {
  verdict.number(at.other, "SELECT count(DISTINCT node) FROM outside.calls")
}

/// End the nodes of a run: their connections are needed for the next.
fn over(hosts: List(host.Host)) -> Nil {
  list.each(hosts, host.kill)
}

/// Two nodes submit the same IDs at once; what each said.
fn both(name: String, how: String) {
  let at = install.desk(name)
  let hosts =
    list.map(["-a", "-b"], fn(n) { host.ready(name <> n, name, "first") })
  on(hosts, "work")
  on(hosts, "load n " <> int.to_string(many) <> " 5 8 " <> how)
  let assert [one, other] = list.map(hosts, host.heard(_, "loaded", 120_000))
  verdict.idle(at, 30_000)
  over(hosts)
  #(at, one, other)
}

// --- A node is killed -------------------------------------------------------

fn killed() -> Nil {
  let #(at, answer) = in_a_turn("turn", "folio")
  holds(
    "a node was killed after its turn had saved: the other settled the ID, and it was credited once. Its answer, "
      <> answer,
    verdict.settled(at, 1, 1),
  )
  let #(at, _) = in_a_turn("turn_plain", "plain")
  control(
    "killed after a write that is a statement of its own",
    verdict.credited(at, 1, 1),
  )
  in_a_call()
  under_load()
}

/// The first node is killed between the write and what comes after it, and the
/// second is sent the same ID.
fn in_a_turn(name: String, how: String) {
  let at = install.desk(name)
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
  verdict.idle(at, 10_000)
  over([second])
  #(at, answer <> ", " <> met)
}

/// The receiver had taken the call, and its sender was killed before it heard
/// so. Folio promises that it is called again, under the same ID.
fn in_a_call() -> Nil {
  let at = install.desk("call")
  let first = host.ready("call-a", "call", "first")
  let second = host.ready("call-b", "call", "first")
  host.tell(first, "hold call")
  host.tell(first, "work")
  host.tell(second, "load c 1 1 1 folio")
  let _ = host.until(first, "held call", 10_000)
  host.kill(first)
  host.tell(second, "work")
  verdict.idle(at, 20_000)
  over([second])
  holds(
    "a node was killed while the receiver had its call: the other called again, and one payment came of it",
    verdict.settled(at, 1, 1),
  )
  control(
    "a receiver that does not look at the ID",
    verdict.expect(
      "payments",
      verdict.number(at.other, "SELECT count(*) FROM outside.calls"),
      1,
    ),
  )
}

/// Both nodes have the same IDs to settle and deliver, and one is killed when
/// some of them are done.
fn under_load() -> Nil {
  let at = install.desk("load")
  let first = host.ready("load-a", "load", "first")
  let second = host.ready("load-b", "load", "first")
  on([first, second], "work")
  on([first, second], "load n " <> int.to_string(many) <> " 5 8 folio")
  let before = host.heard(first, "settled n100 ", 60_000)
  host.kill(first)
  let after = host.heard(second, "loaded", 120_000)
  verdict.idle(at, 30_000)
  over([second])
  holds(
    "a node was killed when it had settled "
      <> int.to_string(dict.size(verdict.answers(before)))
      <> " of "
      <> int.to_string(many)
      <> " IDs: the other settled them all, with the same answers",
    list.flatten([
      verdict.settled(at, many, 1),
      verdict.agree(before, after),
      verdict.serial(after, "n", 5),
    ]),
  )
}

// --- Old and new code beside each other -------------------------------------

fn release() -> Nil {
  raising()
  unfenced()
  adding()
}

/// Two old nodes serve, and a new one waits for its release, which commits
/// while they are at work. The new one then has the same IDs to settle.
fn raising() -> Nil {
  let #(at, before, after, late) =
    rolled("raised", "second", fn(db) {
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
      verdict.settled(at, many, 100),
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

fn unfenced() -> Nil {
  let #(at, _, _, _) =
    rolled("unfenced", "unfenced", fn(db) {
      install.execute(db, desk.to_hundredths)
    })
  control(
    "the same change under the old number",
    verdict.credited(at, many, 100),
  )
}

/// Old nodes at work, then the release, then a new node with the same IDs.
/// Gives what the old nodes and the new one said, and what an old node answers
/// to one more ID afterwards.
fn rolled(name: String, to: String, migrate: fn(pog.Connection) -> Nil) {
  let at = install.desk(name)
  let old =
    list.map(["-a", "-b"], fn(n) { host.ready(name <> n, name, "first") })
  let assert [first, second] = old
  let new = host.start(name <> "-c", name, to)
  let load = "load n " <> int.to_string(many) <> " 5 8 folio"
  on(old, "work")
  on(old, load)
  let early = host.heard(first, "settled n100 ", 60_000)
  migrate(at.db)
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
  verdict.idle(at, 30_000)
  host.tell(first, "submit late a0 5000")
  let late = host.until(first, "answer late", 10_000)
  over([new, ..old])
  #(at, before, after, late)
}

/// A release that only adds: both nodes serve. What only the new code knows
/// waits until a new node has a worker, and holds nothing else up.
fn adding() -> Nil {
  let at = install.desk("beside")
  let old = host.ready("beside-a", "beside", "first")
  install.execute(at.db, desk.thanks_table)
  let new = host.ready("beside-b", "beside", "beside")
  on([old], "work")
  on([old], "load n 200 5 8 folio")
  on([new], "load m 200 5 8 folio")
  list.each([old, new], host.until(_, "loaded", 120_000))
  let waiting = fn(condition) {
    "SELECT count(*) FROM desk.folio_pending WHERE machine " <> condition
  }
  verdict.waits(at.db, waiting("<> 'thank'"), 0, 30_000)
  let left = verdict.number(at.db, waiting("= 'thank'"))
  on([new], "work")
  verdict.idle(at, 30_000)
  over([old, new])
  holds(
    "a release that only adds: old and new code settled 200 IDs each. Work for the new workflow waited for a new node's worker, and then was done once",
    list.flatten([
      verdict.expect("waiting for a new worker", left, 200),
      verdict.settled(at, 400, 1),
      verdict.expect(
        "thanks",
        verdict.number(at.db, "SELECT sum(count)::bigint FROM desk.thanks"),
        200,
      ),
    ]),
  )
}

// --- The network between a node and the database is cut ---------------------

/// What one submission may take beyond its limit, on a calm machine.
const slack = 200

/// Where a process that only slept was woken later than this, the machine was
/// not calm, and the scenario does not judge how long an answer took.
const calm = 100

fn cut() -> Nil {
  let at = install.desk("cut")
  let a = host.ready("cut-a", "cut", "first")
  let b = host.ready("cut-b", "cut", "first")
  on([b], "work")

  // Before the turn.
  host.cut(a, First)
  let answer = submitted(a, "early", "x", 2000)
  holds(
    "cut before the turn: " <> answer.line,
    list.flatten([
      ends(answer, "Busy", 2000),
      verdict.expect(
        "receipts",
        verdict.number(at.db, verdict.receipt("early")),
        0,
      ),
      ends(submitted(b, "beside", "y", 2000), "1", 2000),
    ]),
  )
  host.heal(a, First)
  settles(a, "early", "x", "1")

  // In the turn: its row is written, and its receipt is not.
  let answer = {
    host.tell(a, "hold turn")
    host.tell(a, "submit middle x 2000")
    let _ = host.until(a, "held turn", 5000)
    host.cut(a, First)
    host.tell(a, "hold none")
    answered(a, "middle")
  }
  holds(
    "cut after the turn had saved: " <> answer.line,
    list.append(
      ends(answer, "Busy", 2000),
      verdict.expect(
        "receipts",
        verdict.number(at.db, verdict.receipt("middle")),
        0,
      ),
    ),
  )
  host.heal(a, First)
  settles(a, "middle", "x", "2")

  // While PostgreSQL commits. Nothing else runs, or a conflict may end it.
  verdict.idle(at, 10_000)
  list.each(desk.slow_commit, install.execute(at.db, _))
  let committed = cut_at_commit(at, a, "late", "x")
  verdict.waits(at.db, verdict.receipt("late"), 1, 5000)
  let refused = cut_at_commit(at, a, "never", "z")
  verdict.waits(at.db, committing, 0, 5000)
  holds(
    "cut during a COMMIT that went through: "
      <> committed.line
      <> "; and during one that PostgreSQL refused: "
      <> refused.line,
    list.flatten([
      ends(committed, "Uncertain", 3000),
      ends(refused, "Uncertain", 3000),
      verdict.expect(
        "receipts",
        verdict.number(at.db, verdict.receipt("late")),
        1,
      ),
      verdict.expect(
        "receipts",
        verdict.number(at.db, verdict.receipt("never")),
        0,
      ),
    ]),
  )
  install.execute(at.db, "DROP TRIGGER slow ON desk.accounts")
  settles(a, "late", "x", "3")
  settles(a, "never", "z", "1")
  verdict.idle(at, 10_000)
  holds("each of the five IDs was settled once", verdict.settled(at, 5, 1))
  let _ = submitted(a, "late-again", "x", 5000)
  control(
    "a caller that takes a new ID after Uncertain",
    verdict.credited(at, 5, 1),
  )
  over([a, b])
}

/// Submit, lose the network once PostgreSQL is at the COMMIT, and have it back
/// when the call has answered.
fn cut_at_commit(at: Place, on: host.Host, id: String, account: String) {
  host.tell(on, "submit " <> id <> " " <> account <> " 3000")
  verdict.waits(at.db, committing, 1, 5000)
  host.cut(on, First)
  let answer = answered(on, id)
  host.heal(on, First)
  answer
}

const committing =
  "SELECT count(*) FROM pg_stat_activity
  WHERE datname = current_database() AND wait_event = 'PgSleep' AND query ILIKE 'commit%'"

type Answer {
  Answer(line: String, said: String, ms: Int, late: Int)
}

/// Submit once, and give what it came to.
fn submitted(on: host.Host, id: String, account: String, ms: Int) {
  host.tell(on, "submit " <> id <> " " <> account <> " " <> int.to_string(ms))
  answered(on, id)
}

fn answered(on: host.Host, id: String) -> Answer {
  let line = host.until(on, "answer " <> id <> " ", 30_000)
  let assert ["answer", _, ms, late, ..said] = string.split(line, " ")
  let assert [Ok(ms), Ok(late)] = list.map([ms, late], int.parse)
  let said = string.join(said, " ")
  Answer(said <> " after " <> int.to_string(ms) <> " ms", said, ms, late)
}

/// The answer and its time are what they should be.
fn ends(answer: Answer, wanted: String, limit: Int) -> List(String) {
  timely(answer.late)
  case answer.said == wanted && answer.ms <= limit + slack {
    True -> []
    False -> [
      answer.line
      <> ", not "
      <> wanted
      <> " within "
      <> int.to_string(limit + slack)
      <> " ms",
    ]
  }
}

fn timely(late: Int) -> Nil {
  let assert True = late <= calm
    as {
      "NOT JUDGED: the machine is not calm. A process that only slept was woken "
      <> int.to_string(late)
      <> " ms late. Run this again when nothing else does"
    }
  Nil
}

/// The same ID again, once the network is whole, until it is settled.
fn settles(on: host.Host, id: String, account: String, wanted: String) -> Nil {
  let from = host.millis()
  let answer = settle(on, id, account, from + 60_000)
  holds(
    "sent again, "
      <> id
      <> " was settled "
      <> int.to_string(host.millis() - from)
      <> " ms after the network was whole",
    ends(answer, wanted, 10_000),
  )
}

fn settle(on: host.Host, id, account, by: Int) {
  let answer = submitted(on, id, account, 5000)
  case answer.said {
    "Busy" | "Uncertain" ->
      case host.millis() < by {
        True -> settle(on, id, account, by)
        False -> answer
      }
    _ -> answer
  }
}

// --- A host vanishes --------------------------------------------------------

/// A host that loses its power or its network in a turn closes nothing.
/// PostgreSQL would keep its session, and the locks of its turn, until TCP ends
/// it: Folio has it end the session. The control takes that limit out.
fn vanished() -> Nil {
  let #(answer, violations) = lost("vanished", "turn")
  holds(
    "a host vanished in a turn: the other host's turn of the same account ended with "
      <> answer
      <> ", and a release went through",
    violations,
  )
  let #(answer, violations) = lost("vanished_bare", "bare")
  control(
    "the same without Folio's limit for the session, given up with " <> answer,
    violations,
  )
}

/// By when the turn of a vanished host is over: an attempt has 5 s, the
/// session a tenth and 0.1 s more, and who waits may be in a pause.
const over_by = 6000

/// The first host is cut off between a turn's save and its COMMIT, and never
/// comes back. Gives what the second meets on the same account, for 20 s, and
/// then a release.
fn lost(name: String, place: String) {
  let at = install.desk(name)
  let first = host.ready(name <> "-a", name, "first")
  let second = host.ready(name <> "-b", name, "first")
  on([second], "work")
  host.tell(first, "hold " <> place)
  host.tell(first, "submit lost x 60000")
  let _ = host.until(first, "held " <> place, 5000)
  let from = host.millis()
  host.cut(first, First)
  host.kill(first)
  // Another account is not concerned.
  let beside = ends(submitted(second, "beside", "y", 2000), "1", 2000)
  let answer = settle(second, "next", "x", from + 20_000)
  let ms = host.millis() - from
  verdict.idle(at, 5000)
  let release = case install.tried(at.db, ["desk", "2"], [desk.to_hundredths]) {
    Ok(Nil) -> []
    Error(problem) -> ["a release: " <> string.inspect(problem)]
  }
  let violations =
    list.flatten([
      beside,
      ends(answer, "1", 5000),
      case ms <= over_by {
        True -> []
        False -> ["that took " <> int.to_string(ms) <> " ms"]
      },
      verdict.settled(at, 2, 100),
      release,
    ])
  over([second])
  // Another node may get its address.
  host.heal(first, First)
  #(
    answer.said <> ", " <> int.to_string(ms) <> " ms after it vanished",
    violations,
  )
}

// --- Two contexts on two servers, joined by a link --------------------------

/// The clerk's node is cut off from the office's server, or from its own, at
/// each step of a delivery. A second node, which nothing is cut off from,
/// settles an answer that is owed meanwhile.
fn linked_contexts() -> Nil {
  let at = offices("linked")
  let clerk = host.ready("linked-a", "linked", "linked")
  let office = host.ready("linked-b", "linked", "office")
  host.tell(clerk, "work")

  // Before the delivery. The clerk itself goes on.
  host.cut(clerk, Second)
  let asked = submitted_as(clerk, "ask", "before", 2000)
  given_up(at, "before")
  whole(
    at,
    clerk,
    Second,
    "cut off from the office before the delivery: asked with " <> asked.line,
    "before",
    "done",
    [
      ends(asked, "Accepted(Nil)", 2000),
      verdict.expect("cases", verdict.number(at.other, opened("before")), 0),
    ],
  )

  // The office's turn has saved, and has not committed.
  host.tell(clerk, "hold office")
  let _ = submitted_as(clerk, "ask", "turn", 2000)
  let _ = host.until(clerk, "held office", 10_000)
  host.cut(clerk, Second)
  host.tell(clerk, "hold none")
  given_up(at, "turn")
  whole(at, clerk, Second, "in the office's turn", "turn", "done", [
    verdict.expect("cases", verdict.number(at.other, opened("turn")), 0),
  ])

  // The office commits, and its answer is lost.
  list.each(linked.slow_commit, install.execute(at.other, _))
  let _ = submitted_as(clerk, "ask", "commit", 2000)
  verdict.waits(at.other, committing, 1, 10_000)
  host.cut(clerk, Second)
  verdict.waits(at.other, opened("commit"), 1, 10_000)
  given_up(at, "commit")
  install.execute(at.other, "DROP TRIGGER slow ON office.cases")
  whole(at, clerk, Second, "while the office committed", "commit", "done", [
    verdict.expect("cases", verdict.number(at.other, opened("commit")), 1),
  ])

  // The office has answered, and the clerk's own turn has not committed.
  host.tell(clerk, "hold told")
  let _ = submitted_as(clerk, "ask", "reply", 2000)
  let _ = host.until(clerk, "held told", 10_000)
  host.cut(clerk, First)
  host.tell(clerk, "hold none")
  process.sleep(call)
  whole(
    at,
    clerk,
    First,
    "cut off from its own server while it took the answer",
    "reply",
    "done",
    [
      verdict.expect("cases", verdict.number(at.other, opened("reply")), 1),
    ],
  )

  // An answer that is owed, and is settled while the clerk is cut off.
  let _ = submitted_as(clerk, "ask", "owed", 2000)
  verdict.waits(at.other, opened("owed"), 1, 10_000)
  verdict.waits(at.db, "SELECT count(*) FROM clerk.folio_pending", 0, 10_000)
  host.cut(clerk, Second)
  let closed = submitted_as(office, "close", "owed", 5000)
  process.sleep(call)
  whole(
    at,
    clerk,
    Second,
    "while an owed answer was settled",
    "owed",
    "closed",
    [
      ends(closed, "Accepted(\"closed\")", 5000),
    ],
  )

  // The clerk has taken an owed answer, and cannot tell the office so.
  let _ = submitted_as(clerk, "ask", "owed-ack", 2000)
  verdict.waits(at.other, opened("owed-ack"), 1, 10_000)
  verdict.waits(at.db, "SELECT count(*) FROM clerk.folio_pending", 0, 10_000)
  host.tell(clerk, "hold told")
  let _ = submitted_as(office, "close", "owed-ack", 5000)
  let _ = host.until(clerk, "held told", 10_000)
  host.cut(clerk, Second)
  host.tell(clerk, "hold none")
  verdict.waits(at.db, told("owed-ack"), 1, 10_000)
  process.sleep(call)
  let again =
    verdict.number(at.other, "SELECT count(*) FROM office.folio_pending")
  host.heal(clerk, Second)
  quiet_offices(at)
  holds(
    "cut off after it took an owed answer: the office still had the reply, and the clerk took it once",
    list.flatten([
      verdict.expect("replies kept", again, 1),
      verdict.expect("told", verdict.number(at.db, told("owed-ack")), 1),
    ]),
  )

  holds(
    "each of the six cases was opened once and told once",
    list.flatten([
      verdict.expect(
        "cases",
        verdict.number(
          at.other,
          "SELECT count(*) FROM office.cases WHERE opened = 1",
        ),
        6,
      ),
      verdict.expect(
        "told",
        verdict.number(at.db, "SELECT count(*) FROM clerk.told"),
        6,
      ),
      verdict.expect(
        "told of a case",
        verdict.number(at.db, "SELECT count(DISTINCT id) FROM clerk.told"),
        6,
      ),
    ]),
  )
  over([clerk, office])
  unnumbered()
}

/// The control for a cut during the office's COMMIT.
fn unnumbered() -> Nil {
  let at = offices("unnumbered")
  let clerk = host.ready("unnumbered-a", "unnumbered", "linked")
  host.tell(clerk, "work unnumbered")
  list.each(linked.slow_commit, install.execute(at.other, _))
  let _ = submitted_as(clerk, "ask", "commit", 2000)
  verdict.waits(at.other, committing, 1, 10_000)
  host.cut(clerk, Second)
  verdict.waits(at.other, opened("commit"), 1, 10_000)
  given_up(at, "commit")
  install.execute(at.other, "DROP TRIGGER slow ON office.cases")
  host.heal(clerk, Second)
  quiet_offices(at)
  over([clerk])
  control(
    "a receiver that gives the office a new ID at each call",
    verdict.expect(
      "times the case was opened",
      verdict.number(at.other, opened("commit")),
      1,
    ),
  )
}

/// Longer than the longest call of a receiver, by when a delivery is given up.
/// What was only late would otherwise arrive once the network is whole.
const call = 6000

/// Wait until the clerk's worker gave a delivery up and put it off.
fn given_up(at: Place, id: String) -> Nil {
  let put_off =
    "SELECT count(*) FROM clerk.folio_pending WHERE machine = 'questions' AND available > 0"
  verdict.waits(at.db, put_off, 1, 20_000)
  let assert 1 = verdict.number(at.db, put_off) as id
  Nil
}

fn offices(name: String) -> Place {
  let at = install.places(name)
  install.context(at.db, "clerk", linked.clerk_tables)
  install.context(at.other, "office", linked.office_tables)
  at
}

fn opened(id: String) -> String {
  "SELECT coalesce(max(opened), 0) FROM office.cases WHERE id = '" <> id <> "'"
}

fn told(id: String) -> String {
  "SELECT count(*) FROM clerk.told WHERE id = '" <> id <> "'"
}

/// Nothing waits on either side.
fn quiet_offices(at: Place) -> Nil {
  verdict.waits(at.db, "SELECT count(*) FROM clerk.folio_pending", 0, 60_000)
  verdict.waits(
    at.other,
    "SELECT count(*) FROM office.folio_pending",
    0,
    60_000,
  )
}

/// What held while the network was cut, then the network whole again, and the
/// clerk is told once.
fn whole(
  at: Place,
  clerk: host.Host,
  from: database.Server,
  what: String,
  id: String,
  answer: String,
  while_cut: List(List(String)),
) -> Nil {
  let early =
    verdict.expect("told while cut off", verdict.number(at.db, told(id)), 0)
  host.heal(clerk, from)
  let from = host.millis()
  verdict.waits(at.db, told(id), 1, 60_000)
  let ms = host.millis() - from
  quiet_offices(at)
  holds(
    what
      <> ", and told "
      <> int.to_string(ms)
      <> " ms after the network was whole",
    list.flatten([
      early,
      verdict.expect(
        "told " <> answer,
        verdict.number(at.db, told(id) <> " AND told = '" <> answer <> "'"),
        1,
      ),
      verdict.expect(
        "times the case was opened",
        verdict.number(at.other, opened(id)),
        1,
      ),
      ..while_cut
    ]),
  )
}

fn submitted_as(on: host.Host, what: String, id: String, ms: Int) {
  host.tell(on, what <> " " <> id <> " " <> int.to_string(ms))
  answered(on, id)
}

// --- The first server is lost, and its standby takes its place --------------

fn lost_server() -> Nil {
  synchronous()
  asynchronous()
}

/// COMMIT waits for the standby. The server is lost while two nodes are at
/// work, so nothing that they were told may be missing.
fn synchronous() -> Nil {
  let at = install.desk("sync")
  host.standby()
  install.execute(at.db, "ALTER SYSTEM SET synchronous_standby_names = '*'")
  let assert Ok(_) =
    pog.execute(pog.query("SELECT pg_reload_conf()::text"), at.db)
  let in_step =
    "SELECT count(*) FROM pg_stat_replication WHERE sync_state = 'sync'"
  verdict.waits(at.db, in_step, 1, 10_000)
  let assert 1 = verdict.number(at.db, in_step)
  let hosts =
    list.map(["-a", "-b"], fn(n) { host.ready("sync" <> n, "sync", "first") })
  let assert [a, b] = hosts
  on(hosts, "work")
  on(hosts, "load n " <> int.to_string(many) <> " 5 8 folio")
  let early = host.heard(a, "settled n100 ", 60_000)
  let before =
    verdict.number(
      at.db,
      "SELECT count(*) FROM desk.folio_journal WHERE machine = 'add'",
    )
  let from = host.millis()
  host.failover()
  let at = install.again(at)
  let answer = settle(b, "after", "w", from + 60_000)
  let ms = host.millis() - from
  let one = list.append(early, host.heard(a, "loaded", 120_000))
  let other = host.heard(b, "loaded", 120_000)
  verdict.idle(at, 60_000)
  over(hosts)
  holds(
    "the server was lost when "
      <> int.to_string(before)
      <> " IDs were settled, and a synchronous standby took its place: another was settled "
      <> int.to_string(ms)
      <> " ms after the loss, and all of them once. "
      <> string.inspect(list.last(one)),
    list.flatten([
      ends(answer, "1", 10_000),
      verdict.expect("nodes still at work", int.min(many - before, 1), 1),
      verdict.settled(at, many + 1, 1),
      verdict.agree(one, other),
      verdict.serial(one, "n", 5),
    ]),
  )
}

/// COMMIT does not wait, and the standby has not received the last twenty
/// turns when the server is lost. OPERATIONS.md says what is then lost, and
/// that the same IDs repair it.
fn asynchronous() -> Nil {
  let at = install.desk("async")
  host.standby()
  let a = host.ready("async-a", "async", "first")
  host.tell(a, "work")
  host.tell(a, "load n 100 5 8 folio")
  let _ = host.until(a, "loaded", 60_000)
  verdict.idle(at, 30_000)
  let caught_up =
    "SELECT count(*) FROM pg_stat_replication WHERE replay_lsn >= pg_current_wal_lsn()"
  verdict.waits(at.db, caught_up, 1, 10_000)
  let assert 1 = verdict.number(at.db, caught_up)
  host.lag()
  host.tell(a, "load m 20 5 8 folio")
  let _ = host.until(a, "loaded", 60_000)
  verdict.idle(at, 30_000)
  let assert [] = verdict.settled(at, 120, 1)
  host.failover()
  let at = install.again(at)
  control(
    "an asynchronous standby that lagged behind, after 120 IDs were answered",
    verdict.credited(at, 120, 1),
  )
  host.tell(a, "load m 20 5 8 folio")
  let _ = host.until(a, "loaded", 60_000)
  verdict.idle(at, 60_000)
  over([a])
  holds(
    "the twenty that were lost were sent again under their IDs: the receiver was called "
      <> int.to_string(verdict.number(
      at.other,
      "SELECT count(*) FROM outside.calls",
    ))
      <> " times and took 120 payments",
    verdict.settled(at, 120, 1),
  )
}

// --- The hosts' clocks are apart --------------------------------------------

/// Seconds by which the clocks of the two nodes are wrong.
const ahead = 420

const behind = -300

/// PostgreSQL stamps every turn, so it makes no difference what time a node
/// thinks it is.
fn clocks() -> Nil {
  let #(at, one, other) = apart("clocks", "first")
  holds(
    "two nodes, one 7 minutes ahead and one 5 minutes behind, were given the same "
      <> int.to_string(many)
      <> " IDs and both delivered: each turn has the server's time, an account's turns follow each other in it, and no reminder came before it was due, or was left after 10 s",
    list.flatten([
      verdict.settled(at, many, 1),
      verdict.agree(one, other),
      verdict.serial(one, "n", 5),
      verdict.stamped(at),
      verdict.expect("nodes that delivered", delivering(at), 2),
    ]),
  )
  let #(at, _, _) = apart("clocks_unstamped", "unstamped")
  control(
    "deadlines that count from the host's clock",
    list.append(verdict.settled(at, many, 1), verdict.stamped(at)),
  )
}

fn apart(name: String, release: String) {
  let at = install.desk(name)
  let hosts =
    list.map([#("-a", ahead), #("-b", behind)], fn(node) {
      let host = host.apart(name <> node.0, name, release, node.1)
      host.until(host, "ready", 30_000)
      // Or the scenario shows nothing.
      host.tell(host, "clock")
      let assert Ok(theirs) =
        host.until(host, "clock ", 5000) |> string.drop_start(6) |> int.parse
      let wrong = theirs - verdict.number(at.db, verdict.server_clock)
      let assert True = int.absolute_value(wrong - node.1 * 1000) < 2000
        as { node.0 <> " is wrong by " <> int.to_string(wrong) <> " ms" }
      host
    })
  on(hosts, "work")
  on(hosts, "load n " <> int.to_string(many) <> " 5 8 folio")
  let assert [one, other] = list.map(hosts, host.heard(_, "loaded", 120_000))
  verdict.idle(at, 10_000)
  over(hosts)
  #(at, one, other)
}
