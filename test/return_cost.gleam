//// What a worker's look for owed replies costs the other context: one more
//// poll there, idle, beside a backlog and under load. `scripts/qualify` runs it,
//// beside nothing.

import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/otp/static_supervisor as supervisor
import gleam/time/duration
import installed
import owing
import owing_check.{insist, now, opened, stop, until, working}
import pog
import shire/runtime.{Accepted}
import shire/telemetry.{Called, Upkeep}

pub fn main() -> Nil {
  let pool = installed.connect("postgres", pog.pool_size(_, 20))
  installed.new(pool, "desk", 1, [owing.told_table])
  installed.new(pool, "office", 1, [owing.case_table])
  looks(pool, 0)
  looks(pool, 20_000)
  looks(pool, 200_000)
  installed.execute(pool, "DELETE FROM office.shire_pending")
  load(pool)
}

/// The time of a look at an office with this many items of its own due.
fn looks(pool, backlog: Int) -> Nil {
  installed.execute(
    pool,
    "INSERT INTO office.shire_pending (id, machine, command, due, depth)
      SELECT 'x' || i, 'cases', 'eA', i, 0 FROM generate_series((SELECT count(*) FROM office.shire_pending) + 1, " <> int.to_string(
      backlog,
    ) <> ") i",
  )
  installed.execute(pool, "ANALYZE office.shire_pending")
  let events = process.new_subject()
  let w = opened(pool, pool, owing.rule)
  let cases = installed.observed(w.cases, process.send(events, _))
  let assert Ok(asking) =
    runtime.link(
      installed.open(w.desk.definition, pool),
      owing.questions(w.desk, w.office),
      to: cases,
    )
  let assert Ok(tree) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(runtime.supervised(asking, duration.milliseconds(100)))
    |> supervisor.start
  process.sleep(5000)
  let assert Ok(Nil) = stop(tree.pid)
  let spent = taken(events, []) |> list.sort(int.compare)
  let assert [_, ..] = spent
  let assert Ok(median) = list.first(list.drop(spent, list.length(spent) / 2))
  let assert Ok(most) = list.last(spent)
  let assert True = median < 50_000 as int.to_string(median)
  io.println(
    "postgres: "
    <> int.to_string(list.length(spent))
    <> " looks in 5 s with a poll of 100 ms, beside "
    <> int.to_string(backlog)
    <> " due items of the office: median "
    <> int.to_string(median)
    <> " us, most "
    <> int.to_string(most)
    <> " us",
  )
}

fn taken(events, spent: List(Int)) -> List(Int) {
  case process.receive(events, 0) {
    Ok(Called(call: Upkeep, spent: s, ..)) ->
      taken(events, [
        s.instance
          + s.place
          + s.connection
          + s.running
          + s.commit
          + s.receiver
          + s.rest,
        ..spent
      ])
    Ok(_) -> taken(events, spent)
    Error(Nil) -> spent
  }
}

/// 500 requests that are owed and settled, by two workers.
fn load(pool) -> Nil {
  let w = opened(pool, pool, owing.rule)
  let ids =
    int.range(1, 501, [], fn(ids, n) { ["l" <> int.to_string(n), ..ids] })
  let due = now(w) + 600_000
  list.each(ids, fn(id) {
    let assert Accepted(Nil) = insist(w.asking, id, w.desk.ask, #(id, due))
  })
  let start = now(w)
  working(w, fn() {
    until("the requests", 3000, fn() {
      installed.number(pool, "SELECT count(*) FROM office.cases") == 500
    })
    let asked = now(w)
    list.each(ids, fn(id) {
      insist(w.cases, id <> " y", w.office.cases, owing.Approve(id))
    })
    let settled = now(w)
    until("the replies", 3000, fn() {
      installed.number(pool, "SELECT count(*) FROM desk.told") == 500
    })
    let told = now(w)
    let assert True = told - settled < 5000 as "the replies were late"
    io.println(
      "postgres: 500 requests reached the office in "
      <> int.to_string(asked - start)
      <> " ms; settled one after another in "
      <> int.to_string(settled - asked)
      <> " ms; the last reply arrived "
      <> int.to_string(told - settled)
      <> " ms later",
    )
  })
}
