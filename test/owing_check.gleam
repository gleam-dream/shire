//// Obligations between two contexts on PostgreSQL. `scripts/check` runs it on a
//// cluster of its own, because it stops the server at once in the middle.

import gleam/bool
import gleam/dynamic.{type Dynamic}
import gleam/dynamic/decode as d
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{Some}
import gleam/otp/static_supervisor as supervisor
import gleam/result
import gleam/string
import gleam/time/duration
import installed
import owing.{type Desk, type Office, type Rule, Approve, Cancel}
import pog
import shire/error.{type Fault}
import shire/internal/moment
import shire/port.{type Postgres}
import shire/runtime.{type Store, Accepted, Open as Unsettled, Refused}

pub type World {
  World(
    pool: process.Name(pog.Message),
    desk: Desk(Postgres),
    office: Office(Postgres),
    asking: Store(Postgres),
    cases: Store(Postgres),
  )
}

pub fn opened(desk_pool, office_pool, rule: Rule) -> World {
  let desk = owing.desk(owing.told_postgres())
  let office = owing.office(owing.case_postgres(), rule)
  let cases = runtime.checked(installed.open(office.definition, office_pool))
  let asking = installed.open(desk.definition, desk_pool)
  let assert Ok(asking) =
    runtime.link(asking, owing.questions(desk, office), to: cases)
  World(office_pool, desk, office, asking, cases)
}

pub fn main() -> Nil {
  let configured = installed.connect("postgres", _)
  let pool = configured(pog.pool_size(_, 20))
  installed.new(pool, "desk", 1, [owing.told_table])
  installed.new(pool, "office", 1, [owing.case_table])
  let w = opened(pool, pool, owing.rule)
  boundaries(w)
  slow(w)
  race(w, "calm ", fn(_) { Nil })
  race(w, "crash ", fn(_) { crash() })
  let pool = configured(pog.pool_size(_, 20))
  blind(pool)
}

// --- helpers ---------------------------------------------------------------

/// A plain query, tried again while the pool comes back after the crash.
pub fn rows(pool, sql) -> List(#(String, String)) {
  rows_within(pool, sql, 500)
}

fn rows_within(pool, sql, left: Int) -> List(#(String, String)) {
  let found =
    pog.query(sql)
    |> pog.returning({
      use a <- d.field(0, d.string)
      use b <- d.field(1, d.string)
      d.success(#(a, b))
    })
    |> pog.execute(pog.named_connection(pool))
  case found {
    Ok(found) -> found.rows
    Error(pog.QueryTimeout) | Error(pog.ConnectionUnavailable) if left > 0 -> {
      process.sleep(20)
      rows_within(pool, sql, left - 1)
    }
    Error(reason) -> panic as { sql <> string.inspect(reason) }
  }
}

@external(erlang, "shire_poller", "stop")
pub fn stop(supervisor: process.Pid) -> Result(Nil, Fault)

pub fn working(w: World, work: fn() -> a) -> a {
  let assert Ok(tree) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(runtime.supervised(w.cases, duration.milliseconds(5)))
    |> supervisor.add(runtime.supervised(w.asking, duration.milliseconds(5)))
    |> supervisor.start
  let result = work()
  let assert Ok(Nil) = stop(tree.pid)
  result
}

pub fn until(what: String, left: Int, holds: fn() -> Bool) -> Nil {
  use <- bool.guard(holds(), Nil)
  let assert True = left > 0 as { "waited for " <> what }
  process.sleep(20)
  until(what, left - 1, holds)
}

/// Submit until the answer is known, as a caller does.
pub fn insist(store, id, address, command) {
  case runtime.submit(store, id, address, command) {
    Ok(#(_, outcome)) -> outcome
    Error(error.Busy) | Error(error.Uncertain) -> {
      process.sleep(20)
      insist(store, id, address, command)
    }
    Error(fault) -> panic as { id <> string.inspect(fault) }
  }
}

pub fn now(w: World) -> Int {
  let assert Ok(now) = runtime.now(w.cases)
  moment.unix(now)
}

// --- every transaction of an owed request fails once -----------------------

/// Refuse the receipt of the n-th transaction, by who writes it.
const transactions = [
  #("desk", "ask"),
  #("office", "cases|open"),
  #("desk", "questions"),
  #("office", "cases|approve"),
  #("desk", "told"),
  #("office", "shire_reply"),
]

fn boundaries(w: World) -> Nil {
  let on = installed.execute(w.pool, _)
  on("CREATE TABLE public.failing (context text, machine text, command text)")
  on("CREATE TABLE public.failed (n bigint GENERATED ALWAYS AS IDENTITY)")
  on("CREATE SEQUENCE public.refused")
  on(
    "CREATE FUNCTION public.refuse() RETURNS trigger LANGUAGE plpgsql AS $$ BEGIN
      IF EXISTS (SELECT FROM public.failing f WHERE f.context = TG_TABLE_SCHEMA
        AND starts_with(NEW.machine, f.machine) AND starts_with(NEW.command, f.command))
      THEN PERFORM nextval('public.refused'); RAISE EXCEPTION 'refused' USING ERRCODE = '53400'; END IF;
      RETURN NEW; END $$",
  )
  list.each(["desk", "office"], fn(context) {
    on(
      "CREATE TRIGGER refuse BEFORE INSERT ON "
      <> context
      <> ".shire_journal FOR EACH ROW EXECUTE FUNCTION public.refuse()",
    )
  })
  let refusals = fn() {
    installed.number(
      w.pool,
      "SELECT CASE WHEN is_called THEN last_value ELSE 0 END FROM public.refused",
    )
  }
  working(w, fn() {
    list.index_map(transactions, fn(one, n) {
      let #(context, machine) = one
      let #(machine, command) =
        string.split_once(machine, "|") |> result.unwrap(#(machine, ""))
      let id = "boundary " <> int.to_string(n)
      let before = refusals()
      on(
        "INSERT INTO public.failing VALUES ('"
        <> context
        <> "','"
        <> machine
        <> "','"
        <> command
        <> "')",
      )
      let heal = fn() {
        until("refusal " <> id, 500, fn() { refusals() > before })
        on("TRUNCATE public.failing")
      }
      let due = now(w) + 600_000
      let step = fn(work: fn() -> Bool) { until("step of " <> id, 500, work) }
      step(fn() {
        case runtime.submit(w.asking, id, w.desk.ask, #(id, due)) {
          Ok(_) -> True
          Error(_) -> {
            case n {
              0 -> heal()
              _ -> Nil
            }
            False
          }
        }
      })
      case n {
        1 | 2 -> heal()
        _ -> Nil
      }
      let approve = fn() {
        case
          runtime.submit(w.cases, id <> " approve", w.office.cases, Approve(id))
        {
          Ok(#(_, outcome)) -> outcome == Accepted("approved")
          Error(_) -> {
            heal()
            False
          }
        }
      }
      until("the case", 500, fn() {
        rows(w.pool, "SELECT id, status FROM office.cases")
        |> list.contains(#(id, "open"))
      })
      step(approve)
      case n {
        4 | 5 -> heal()
        _ -> Nil
      }
      until("the reply", 500, fn() {
        rows(w.pool, "SELECT id, told FROM desk.told WHERE id = '" <> id <> "'")
        == [#(id, "approved")]
      })
      let assert True = refusals() > before
    })
    until("the queues", 500, fn() { idle(w) })
  })
  consistent(w, "boundary ")
  let assert Ok(runtime.Reproduced) =
    runtime.replay(w.cases, "boundary 0 approve")
  let assert Ok(runtime.Reproduced) = runtime.replay(w.asking, "boundary 0")
  list.each(["desk", "office"], fn(context) {
    on("DROP TRIGGER refuse ON " <> context <> ".shire_journal")
  })
  io.println(
    "postgres: each of the six transactions of an owed request was refused once; every case was settled once and told once",
  )
}

pub fn idle(w: World) -> Bool {
  installed.number(
    w.pool,
    "SELECT (SELECT count(*) FROM desk.shire_pending) + (SELECT count(*) FROM office.shire_pending)",
  )
  == 0
}

/// One terminal result for each case: in the obligation, the case, the
/// receipts of the turns that ended it, and what the desk was told.
fn consistent(w: World, prefix: String) -> List(#(String, String)) {
  let where = " WHERE starts_with(id, '" <> prefix <> "')"
  let cases =
    rows(
      w.pool,
      "SELECT id, status FROM office.cases" <> where <> " ORDER BY 1",
    )
  let assert True = cases != []
  let assert True =
    cases
    == rows(
      w.pool,
      "SELECT id, told FROM desk.told" <> where <> " ORDER BY 1, 2",
    )
    as "told"
  let ended =
    rows(
      w.pool,
      "SELECT substr(j.owner, 7), o.detail FROM office.shire_obligations o
        JOIN office.shire_journal j ON j.id = o.turn
        WHERE starts_with(j.owner, 'cases:" <> prefix <> "') ORDER BY 1, 2",
    )
  let assert True = cases == ended as "obligations"
  let accepted =
    rows(w.pool, "SELECT substr(owner, 7), detail FROM office.shire_journal
        WHERE starts_with(owner, 'cases:" <> prefix <> "') AND result = 'ok' ORDER BY 1, 2")
  let assert True = cases == accepted as "receipts"
  cases
}

// --- one receiver that is slow ---------------------------------------------

/// Another transaction holds one case at the office. A request to another
/// case, published later, does not wait for it.
fn slow(w: World) -> Nil {
  list.each(["slow", "fast"], fn(id) {
    insist(w.asking, id, w.desk.ask, #(id, now(w) + 60_000))
  })
  let opened = fn(id) {
    list.contains(rows(w.pool, "SELECT id, status FROM office.cases"), #(
      id,
      "open",
    ))
  }
  let held = process.new_subject()
  process.spawn(fn() {
    let _ =
      pog.transaction(pog.named_connection(w.pool), fn(db) {
        let assert Ok(_) =
          pog.query(
            "INSERT INTO office.shire_instances (owner, turn) VALUES ('cases:slow', 'none')",
          )
          |> pog.execute(db)
        process.send(held, Nil)
        process.sleep(2500)
        Error(Nil)
      })
    process.send(held, Nil)
  })
  let assert Ok(Nil) = process.receive(held, 1000)
  let start = now(w)
  working(w, fn() {
    until("the fast one", 500, fn() { opened("fast") })
    let took = now(w) - start
    io.println(
      "postgres: beside a receiver held for 2500 ms, a request to another took "
      <> int.to_string(took)
      <> " ms",
    )
    until("the slow one", 500, fn() { opened("slow") })
    // In one lane with the slow one it would be the 2500 ms.
    let assert True = took < 2000 as "the slow receiver held the other back"
    // Close both, or their deadlines are all the next check waits for.
    list.each(["slow", "fast"], fn(id) {
      insist(w.cases, id <> " cancel", w.office.cases, Cancel(id))
    })
  })
  let assert Ok(Nil) = process.receive(held, 5000)
  Nil
}

// --- settlement, cancellation and expiry race ------------------------------

const cases = 110

/// How a case of the race is to end. Each end is sure to occur, however late
/// the deadlines are: three cases in ten are not raced. One hears nobody before
/// its time has passed, and two have a time that never comes.
type Fate {
  Raced
  Expires
  Approved
  Withdrawn
}

fn fate(n: Int) -> Fate {
  case n % 10 {
    0 -> Expires
    1 -> Approved
    2 -> Withdrawn
    _ -> Raced
  }
}

@external(erlang, "file", "write_file")
fn write_file(path: String, text: String) -> Dynamic

@external(erlang, "filelib", "is_file")
fn is_file(path: String) -> Bool

@external(erlang, "shire_test_ffi", "socket")
fn socket() -> String

/// The script stops the server at once and starts it again.
fn crash() -> Nil {
  let _ = write_file(socket() <> "/crash.ready", "")
  until("the restart", 1500, fn() { is_file(socket() <> "/crash.done") })
}

fn race(w: World, prefix: String, meanwhile: fn(Nil) -> Nil) -> Nil {
  let ids = int.range(1, cases + 1, [], fn(ids, n) { [n, ..ids] })
  let id = fn(n) { prefix <> int.to_string(n) }
  let done = process.new_subject()
  // All cases must be open before the first deadline, also on a busy machine.
  let start = now(w) + 5000
  working(w, fn() {
    list.each(ids, fn(n) {
      let due = case fate(n) {
        Raced | Expires -> start + n * 15
        Approved | Withdrawn -> start + 3_600_000
      }
      let command = #(id(n), due)
      let assert Accepted(Nil) = insist(w.asking, id(n), w.desk.ask, command)
    })
    until("the cases", 500, fn() {
      list.length(obligations(w, prefix)) == cases
    })
    let owed = obligations(w, prefix)
    list.each(ids, fn(n) {
      let send = fn(name, command) {
        let outcome = insist(w.cases, id(n) <> name, w.office.cases, command)
        process.send(done, #(id(n) <> name, command, outcome))
      }
      let approve = fn() { send(" approve", Approve(id(n))) }
      let cancel = fn() { send(" cancel", Cancel(id(n))) }
      let end = fn() {
        use <- until("the end of " <> id(n), 3000)
        settled(w, obligation(owed, id(n))) != Unsettled
      }
      // Each list is what one caller does, in this order.
      let callers = case fate(n) {
        Raced -> [[approve], [cancel]]
        Expires -> [[end, approve, cancel]]
        Approved -> [[approve, cancel]]
        Withdrawn -> [[cancel, approve]]
      }
      use steps <- list.each(callers)
      process.spawn(fn() {
        let wait = start + n * 15 - now(w) + int.random(30) - 12
        process.sleep(int.max(0, wait))
        list.each(steps, fn(step) { step() })
      })
    })
    process.sleep(int.max(0, start + 700 - now(w)))
    let seen = settlements(w, ids, prefix)
    meanwhile(Nil)
    let answers =
      list.map(list.append(ids, ids), fn(_) {
        let assert Ok(answer) = process.receive(done, 60_000)
        answer
      })
    until("the queues", 3000, fn() {
      result.unwrap(
        result.map(runtime.backlog(w.cases), fn(b) { b.pending == 0 }),
        False,
      )
      && result.unwrap(
        result.map(runtime.backlog(w.asking), fn(b) { b.pending == 0 }),
        False,
      )
    })
    // A new pool and new handles, as after a restart of the node.
    let pool = installed.connect("postgres", pog.pool_size(_, 8))
    let w = opened(pool, pool, owing.rule)
    let after = settlements(w, ids, prefix)
    list.each(list.zip(seen, after), fn(pair) {
      let assert True = pair.0 == Unsettled || pair.0 == pair.1
      let assert True = pair.1 != Unsettled
    })
    // Every answer again, by its ID and under a new one.
    list.each(answers, fn(answer) {
      let #(name, command, outcome) = answer
      let assert True =
        insist(w.cases, name, w.office.cases, command) == outcome
      let assert Refused("closed") =
        insist(w.cases, name <> " again", w.office.cases, command)
    })
    let assert True = after == settlements(w, ids, prefix)
    io.println(
      "postgres: "
      <> int.to_string(list.count(seen, fn(s) { s != Unsettled }))
      <> " of "
      <> int.to_string(cases)
      <> " were settled at the "
      <> prefix
      <> "point, and stayed so",
    )
  })
  let pool = installed.connect("postgres", pog.pool_size(_, 2))
  let ended = consistent(World(..w, pool:), prefix)
  let assert True = list.length(ended) == cases
  let raced = {
    use n <- list.filter_map(ids)
    let assert Ok(end) = list.key_find(ended, id(n))
    let sure = fn(expected) {
      let assert True = end == expected
        as { id(n) <> " was to be " <> expected <> ", and is " <> end }
      Error(Nil)
    }
    case fate(n) {
      Raced -> Ok(end)
      Expires -> sure("expired")
      Approved -> sure("approved")
      Withdrawn -> sure("cancelled")
    }
  }
  let count = fn(end) { list.count(raced, fn(other) { other == end }) }
  let #(a, c, e) = #(count("approved"), count("cancelled"), count("expired"))
  io.println(
    "postgres: "
    <> prefix
    <> "race of "
    <> int.to_string(list.length(raced))
    <> " cases: "
    <> int.to_string(a)
    <> " approved, "
    <> int.to_string(c)
    <> " cancelled, "
    <> int.to_string(e)
    <> " expired. Beside it "
    <> int.to_string(cases - list.length(raced))
    <> " ended as they had to, a third each way; one result each, and the desk was told it once",
  )
  // It was a race: no way of ending had all of it.
  let assert True =
    int.max(a, int.max(c, e)) < list.length(raced)
    && a + c + e == list.length(raced)
  Nil
}

fn settlements(w: World, ids, prefix) {
  let owed = obligations(w, prefix)
  use n <- list.map(ids)
  settled(w, obligation(owed, prefix <> int.to_string(n)))
}

/// What is owed for each case: the case's instance, and the message ID that
/// `runtime.settlement` asks for.
fn obligations(w: World, prefix: String) -> List(#(String, String)) {
  rows(
    w.pool,
    "SELECT owner, substr(id, 7) FROM office.shire_obligations WHERE starts_with(owner, 'cases:"
      <> prefix
      <> "')",
  )
}

fn obligation(owed: List(#(String, String)), id: String) -> String {
  let assert Ok(id) = list.key_find(owed, "cases:" <> id)
  id
}

/// Ask until the answer is known. The server may stop during the read too.
pub fn settled(w: World, id: String) {
  case runtime.settlement(w.cases, id, w.office.cases) {
    Ok(Some(settlement)) -> settlement
    Error(error.Busy) | Error(error.Uncertain) -> {
      process.sleep(20)
      settled(w, id)
    }
    other -> panic as string.inspect(other)
  }
}

// --- a decision that does not look -----------------------------------------

/// The control. The rule settles without looking at the state, so two turns
/// each decide an end. Shire's row lets one of them commit.
fn blind(pool) -> Nil {
  let w = opened(pool, pool, owing.blind)
  let id = fn(n) { "blind " <> int.to_string(n) }
  let ids = int.range(1, 41, [], fn(ids, n) { [n, ..ids] })
  working(w, fn() {
    list.each(ids, fn(n) {
      insist(w.asking, id(n), w.desk.ask, #(id(n), now(w) + 60_000))
    })
    until("the cases", 500, fn() {
      installed.number(
        pool,
        "SELECT count(*) FROM office.cases WHERE starts_with(id, 'blind ')",
      )
      == 40
    })
    let done = process.new_subject()
    list.each(ids, fn(n) {
      use #(name, command) <- list.each([
        #(" approve", Approve(id(n))),
        #(" cancel", Cancel(id(n))),
      ])
      process.spawn(fn() {
        runtime.submit(w.cases, id(n) <> name, w.office.cases, command)
        |> result.replace(Nil)
        |> process.send(done, _)
      })
    })
    let ends =
      list.map(list.append(ids, ids), fn(_) {
        let assert Ok(end) = process.receive(done, 30_000)
        end
      })
    let count = fn(end) { list.count(ends, fn(e) { e == end }) }
    io.println(
      "postgres: decisions that did not look: "
      <> int.to_string(count(Ok(Nil)))
      <> " committed, "
      <> int.to_string(count(Error(error.Invalid("settlement of cases"))))
      <> " refused by the row",
    )
    until("the queues", 500, fn() { idle(w) })
  })
  let assert 40 = list.length(consistent(w, "blind "))
  Nil
}
