//// A rule over many rows on PostgreSQL, run by `postgres_check`: the same
//// scenario as memory with matching audits and replays, duplicates, a race
//// of turns that fit alone but not together, and the `CHECK` behind a port
//// that forgot the rule.

import crew.{type Crew}
import folio/error
import folio/port.{type Postgres}
import folio/runtime.{Accepted, Refused}
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None}
import gleam/string
import installed
import pog
import race
import timing

fn scenario(s: runtime.Store(m), app: Crew(m)) -> runtime.Store(m) {
  let s = runtime.checked(s)
  let assert Ok(#(s, Accepted(Nil))) =
    runtime.submit(s, "open-a", app.open, #("a", 1))
  let assert Ok(#(s, Accepted(Nil))) =
    runtime.submit(s, "open-b", app.open, #("b", 1))
  let assert Ok(#(s, Accepted(Nil))) =
    runtime.submit(s, "ann", app.join, #("a", "ann"))
  let assert Ok(#(s, Refused("full"))) =
    runtime.submit(s, "bob", app.join, #("a", "bob"))
  let assert Ok(#(s, Accepted(Nil))) =
    runtime.submit(s, "move", app.move, #("ann", #("a", "b")))
  let assert Ok(#(s, Refused("full"))) =
    runtime.submit(s, "cid", app.join, #("b", "cid"))
  let assert Ok(#(s, Refused("not on shift"))) =
    runtime.submit(s, "nobody", app.leave, #("a", "nobody"))
  let assert Ok(#(s, Refused("staffed"))) =
    runtime.submit(s, "shrink", app.open, #("b", 0))
  let assert Ok(#(s, Refused("no shift"))) =
    runtime.submit(s, "nowhere", app.join, #("c", "ann"))
  let assert Ok(#(s, Accepted(Nil))) =
    runtime.submit(s, "note", app.note, #("k", "v"))
  s
}

const recorded = ["ann", "bob", "move", "cid", "nobody", "shrink", "nowhere"]

fn staff(pool: process.Name(pog.Message), shift: String) -> Int {
  installed.number(
    pool,
    "SELECT count(*) FROM crew.staff WHERE shift = '" <> shift <> "'",
  )
}

/// Two people join each shift of capacity one at once. Each join alone fits.
fn joins(store: runtime.Store(Postgres), app: Crew(Postgres), shifts: Int) {
  let names = list.map(race.upto(shifts), fn(i) { "race" <> int.to_string(i) })
  list.each(names, fn(shift) {
    let assert Ok(#(_, Accepted(Nil))) =
      runtime.submit(store, "open-" <> shift, app.open, #(shift, 1))
  })
  race.together({
    use shift <- list.flat_map(names)
    use person <- list.map(["ann", "bob"])
    fn() {
      use <- race.settled
      runtime.submit(store, shift <> "-" <> person, app.join, #(shift, person))
    }
  })
  |> list.map(fn(answer) {
    let assert Ok(#(_, outcome)) = answer
    outcome
  })
}

pub fn run(pool: process.Name(pog.Message)) -> Nil {
  installed.new(pool, "crew", 1, crew.tables)
  let app = crew.new(crew.postgres())
  let store = installed.open(app.definition, pool)
  let pg = scenario(store, app)
  let assert 1 = staff(pool, "b")
  let assert 0 = staff(pool, "a")
  let twin = crew.new(crew.memory())
  let mem = scenario(runtime.memory(twin.definition, crew.empty()), twin)
  let assert 1 = crew.staff(runtime.data(mem), "b")
  let assert 0 = crew.staff(runtime.data(mem), "a")
  list.each(["note", ..recorded], fn(id) {
    // PostgreSQL stamps its own time; everything else matches memory.
    let assert True =
      timing.untimed(runtime.audit(pg, id))
      == timing.untimed(runtime.audit(mem, id))
      as id
  })
  list.each(recorded, fn(id) {
    let assert Ok(runtime.Reproduced) = runtime.replay(pg, id) as id
  })
  // A duplicate returns the recorded refusal after the facts changed.
  let assert Ok(#(_, Accepted(Nil))) =
    runtime.submit(store, "leave-ann", app.leave, #("b", "ann"))
  let assert Ok(#(_, Refused("full"))) =
    runtime.submit(store, "cid", app.join, #("b", "cid"))
  let assert Ok(runtime.Reproduced) = runtime.replay(store, "cid")
  io.println(
    "postgres: audits of joins within and over a capacity matched memory and replayed; a duplicate returned the recorded refusal",
  )

  let shifts = 30
  let outcomes = joins(store, app, shifts)
  let accepted = list.count(outcomes, fn(o) { o == Accepted(Nil) })
  let full = list.count(outcomes, fn(o) { o == Refused("full") })
  let over =
    installed.number(
      pool,
      "SELECT count(*) FROM (SELECT FROM crew.staff GROUP BY shift HAVING count(*) > 1) s",
    )
  io.println(
    "postgres: "
    <> int.to_string(shifts)
    <> " shifts of capacity 1, two concurrent joins each -> accepted="
    <> int.to_string(accepted)
    <> " full="
    <> int.to_string(full)
    <> " overfilled_shifts="
    <> int.to_string(over),
  )
  let assert True = accepted == shifts && full == shifts && over == 0
    as string.inspect(#(accepted, full, over))
  let assert 0 = installed.number(pool, crew.audit)

  // A port that forgot the rule: the turn ends with the constraint's name,
  // and its message ID is unused.
  let assert Ok(#(_, Accepted(Nil))) =
    runtime.submit(store, "last", app.join, #("b", "ann"))
  let careless = crew.new(crew.forgetful())
  let bad = installed.open(careless.definition, pool)
  let assert Error(error.Constraint("within_capacity")) =
    runtime.submit(bad, "extra", careless.join, #("b", "bob"))
  let assert Ok(None) = runtime.audit(store, "extra")
  let assert 1 = staff(pool, "b")
  let assert Ok(#(_, Refused("full"))) =
    runtime.submit(store, "extra", app.join, #("b", "bob"))
  io.println(
    "postgres: the CHECK refused a join whose port had not read who was on, and left the ID unused",
  )
}
