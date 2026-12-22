//// Settling in a turn whose save breaks a constraint that the decision names,
//// on PostgreSQL. `owing_test` has it in memory. `scripts/check` runs this.

import folio/conformance.{call, side}
import folio/runtime.{Accepted, Refused, Reproduced}
import gleam/dict
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import installed
import owing.{Approve, Cancel, Open}
import owing_check.{type World, insist, now, opened, rows, until, working}
import pog
import reply_check.{owed, quiet, told}

type Pool =
  process.Name(pog.Message)

@external(erlang, "folio_test_ffi", "count")
fn count(key: String) -> Int

pub fn main() -> Nil {
  let admin = installed.connect("postgres", pog.pool_size(_, 2))
  installed.execute(admin, "CREATE DATABASE named")
  let pool = installed.connect("named", pog.pool_size(_, 20))
  installed.new(pool, "desk", 1, [owing.told_table])
  installed.new(pool, "office", 1, [owing.case_table, owing.one_approval])
  let w = opened(pool, pool, owing.limited)
  crowd(w)
  asked(w)
  accepted(pool)
  agreed(pool)
}

fn emptied(pool: Pool) -> Nil {
  installed.execute(
    pool,
    "TRUNCATE office.cases, office.folio_obligations, office.folio_pending, office.folio_instances, office.folio_journal, desk.told, desk.folio_pending, desk.folio_instances, desk.folio_journal",
  )
}

/// How many obligations are settled, replies wait and turns are recorded.
fn left(pool: Pool) -> #(Int, Int, Int) {
  let n = fn(what) { installed.number(pool, "SELECT count(*) FROM " <> what) }
  #(
    n("office.folio_obligations WHERE turn IS NOT NULL"),
    n("office.folio_pending WHERE machine LIKE 'folio_reply:%'"),
    n("office.folio_journal"),
  )
}

/// Forty turns approve forty cases at once, and the table lets one of them.
/// The others settle nothing and queue nothing.
fn crowd(w: World) -> Nil {
  let ids = int.range(1, 41, [], fn(ids, n) { [int.to_string(n), ..ids] })
  let due = now(w) + 600_000
  list.each(ids, fn(id) { insist(w.asking, id, w.desk.ask, #(id, due)) })
  let assert Ok(tickets) = runtime.ready(w.asking, 100)
  let assert 40 = list.length(tickets)
  list.each(tickets, fn(ticket) {
    let assert Ok(_) = runtime.deliver(w.asking, ticket)
  })
  let assert #(0, 0, 40) = left(w.pool)
  let done = process.new_subject()
  list.each(ids, fn(id) {
    use <- process.spawn
    insist(w.cases, id <> " yes", w.office.cases, Approve(id))
    |> process.send(done, _)
  })
  let ends =
    list.map(ids, fn(_) {
      let assert Ok(end) = process.receive(done, 60_000)
      end
    })
  let assert 1 = list.count(ends, fn(end) { end == Accepted("approved") })
  let assert 39 = list.count(ends, fn(end) { end == Refused("another") })
  let assert #(1, 1, 80) = left(w.pool)
  let assert 39 =
    installed.number(
      w.pool,
      "SELECT count(*) FROM office.cases WHERE status = 'open'",
    )
  // Their deadlines wait as before.
  let assert 39 =
    installed.number(
      w.pool,
      "SELECT count(*) FROM office.folio_pending WHERE machine = 'cases'",
    )
  list.each(ids, fn(id) {
    let assert Ok(Reproduced) = runtime.replay(w.cases, id <> " yes")
  })
  io.println(
    "postgres: of 40 turns that settled at once under a constraint for one, 39 were refused by it: they settled nothing, queued no reply and left their deadlines",
  )
  emptied(w.pool)
}

/// Whoever asked hears of the settlement that came after the refused one.
fn asked(w: World) -> Nil {
  use <- working(w)
  let due = now(w) + 600_000
  use id <- list.each(["first", "second"])
  insist(w.asking, id, w.desk.ask, #(id, due))
  owed(w, id, 1)
  let approved = insist(w.cases, id <> " yes", w.office.cases, Approve(id))
  let end = case id {
    "first" -> {
      let assert Accepted("approved") = approved
      "approved"
    }
    _ -> {
      let assert Refused("another") = approved
      owed(w, id, 1)
      let assert Accepted("cancelled") =
        insist(w.cases, id <> " no", w.office.cases, Cancel(id))
      "cancelled"
    }
  }
  until("the reply", 500, fn() { quiet(w, w.pool) })
  let assert True = told(w.pool, id) == [#(id, end)]
  Nil
}

/// The first attempt breaks the constraint and the second does not: the turn
/// settles once and its reply is queued once.
fn accepted(pool: Pool) -> Nil {
  emptied(pool)
  let port =
    owing.case_postgres_with(fn(command) {
      case command == Approve("b") && count("approvals of b") == 2 {
        True ->
          installed.execute(
            pool,
            "UPDATE office.cases SET status = 'withdrawn' WHERE id = 'a'",
          )
        False -> Nil
      }
    })
  let app = owing.office(port, owing.limited)
  let cases = installed.open(app.definition, pool)
  let desk = owing.desk(owing.told_postgres())
  let assert Ok(asking) =
    runtime.link(
      installed.open(desk.definition, pool),
      owing.questions(desk, app),
      to: cases,
    )
  list.each(["a", "b"], fn(id) {
    insist(asking, id, desk.ask, #(id, 4_000_000_000_000))
  })
  let assert Ok(tickets) = runtime.ready(asking, 10)
  list.each(tickets, fn(ticket) {
    let assert Ok(_) = runtime.deliver(asking, ticket)
  })
  let assert Accepted(_) = insist(cases, "a yes", app.cases, Approve("a"))
  let assert Accepted(_) = insist(cases, "b yes", app.cases, Approve("b"))
  let assert 3 = count("approvals of b")
  let assert #(2, 2, 4) = left(pool)
  let assert 2 =
    installed.number(
      pool,
      "SELECT count(DISTINCT turn) FROM office.folio_obligations",
    )
  let assert Ok(Reproduced) = runtime.replay(cases, "b yes")
  let assert [] =
    rows(
      pool,
      "SELECT id, trace::text FROM office.folio_journal WHERE trace::text LIKE '%broken%'",
    )
  io.println(
    "postgres: a settlement whose first attempt broke the constraint and whose second did not was recorded once, with one reply and no word of the first",
  )
}

fn agreed(pool: Pool) -> Nil {
  let status = fn(_) {
    rows(pool, "SELECT id, status FROM office.cases")
    |> list.map(fn(row) { #(row.0, [row.1]) })
    |> dict.from_list
  }
  let compared = fn(memory_port) {
    emptied(pool)
    let postgres = owing.office(owing.case_postgres(), owing.limited)
    let memory = owing.office(memory_port, owing.limited)
    let steps = fn(cases) {
      [
        call("a", cases, Open("a", 0)),
        call("b", cases, Open("b", 0)),
        call("a yes", cases, Approve("a")),
        call("b yes", cases, Approve("b")),
        call("b no", cases, Cancel("b")),
      ]
    }
    conformance.run(
      postgres: side(
        installed.open(postgres.definition, pool),
        status,
        steps(postgres.cases),
      ),
      memory: side(
        runtime.memory(memory.definition, dict.new()),
        runtime.data,
        steps(memory.cases),
      ),
    )
  }
  let told = compared(owing.limited_memory())
  let assert True =
    told
    == Ok([
      "owed", "owed", "accepted \"approved\"", "refused \"another\"",
      "accepted \"cancelled\"",
    ])
    as string.inspect(told)
  // The control: a memory port that does not keep the constraint.
  let assert Error(report) = compared(owing.case_memory())
  let assert True = string.contains(report, "at b yes:") as report
  io.println(
    "postgres: conformance found both stores alike in a settlement that the table refused, and found the memory port without the constraint",
  )
}
