//// How "no slot" is stored and compared, run by `postgres_check`. A
//// parameter of a generated query cannot be null, so the queries take the
//// slot in an array of at most one. No text may stand for "no slot", also
//// none that a turn does not produce today.

import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import installed
import pog
import shire/error
import shire/internal/meter
import shire/internal/postgres as pg
import shire/internal/protocol as p
import shire/internal/sql

const schema = p.Schema("slots", [#("w", "")], 1)

/// Texts that look like nothing somewhere: in SQL, or in an array's text.
const texts = [
  "", " ", "NULL", "null", "{}", "{NULL}", "{\"\"}", "\"\"", "\\N", "\\", "'",
  ",", "a,b", "none",
]

pub fn run(name: process.Name(pog.Message)) -> Nil {
  installed.new(name, schema.name, schema.revision, [])
  // A store does this when it opens.
  installed.execute(
    name,
    "INSERT INTO slots.shire_deployment VALUES (true, 'here')",
  )
  let pool = pog.named_connection(name)
  let call = fn() {
    sql.call(pool, schema, sql.within(10_000), meter.new(False))
  }
  let slots = [None, ..list.map(texts, Some)]
  let works = list.index_map(slots, work)
  let assert Ok(_) = turn(pool, "queue", list.map(works, p.Queue), None)
  // Each comes back as it was given, and one of them has no slot.
  let assert Ok(found) = sql.serial(call(), pg.due(_, ["w"], 0, 100, False))
  let assert True =
    list.sort(found, fn(a, b) { string.compare(a.id, b.id) }) == works
  let assert 1 = without_slot(name)
  // An item is itself only with the slot it has.
  list.each(works, fn(item) {
    use slot <- list.each(slots)
    let assert Ok(#(_, found)) = pg.outgoing(call(), p.Work(..item, slot:))
    let assert True = { found == pg.Waiting } == { slot == item.slot }
      as string.inspect(#(item.slot, slot))
  })
  list.each(works, fn(item) {
    list.each(list.filter(slots, fn(slot) { slot != item.slot }), fn(slot) {
      let assert Error(error.Obsolete) =
        turn(pool, "other", [], Some(p.Work(..item, slot:)))
        as string.inspect(#(item.slot, slot))
    })
    let assert Ok(_) = turn(pool, "take " <> item.id, [], Some(item))
  })
  let assert Ok([]) = sql.serial(call(), pg.due(_, ["w"], 0, 100, False))
  // Items without a slot do not replace each other. Items of one slot do, and
  // cancelling the empty text leaves those without a slot.
  let queue = fn(n, slot) { p.Queue(work(slot, n)) }
  let assert Ok(_) =
    turn(
      pool,
      "again",
      [
        queue(20, None),
        queue(21, None),
        queue(22, Some("")),
        queue(23, Some("")),
      ],
      None,
    )
  let assert Ok([_, _, p.Work(id: "work-23", ..)]) =
    sql.serial(call(), pg.due(_, ["w"], 0, 100, False))
  let assert Ok(_) = turn(pool, "cancel", [p.Cancel("")], None)
  let assert 2 = without_slot(name)
  io.println(
    "postgres: work without a slot was kept apart from "
    <> int.to_string(list.length(texts))
    <> " slots that could be read as none, when queued, checked, taken and cancelled",
  )
}

fn without_slot(name: process.Name(pog.Message)) -> Int {
  installed.number(
    name,
    "SELECT count(*) FROM slots.shire_pending WHERE slot IS NULL",
  )
}

fn work(slot: Option(String), n: Int) -> p.Work {
  let id = "work-" <> string.pad_start(int.to_string(n), 2, "0")
  p.Work(id, 0, p.Envelope("w", "command"), slot, None, 0)
}

/// One turn as the engine runs it: claim, take, record and queue.
fn turn(
  pool: pog.Connection,
  id: String,
  actions: List(p.Action),
  source: Option(p.Work),
) -> Result(p.Saved, error.Fault) {
  let message = p.Envelope("w", "command")
  let cause = case source {
    Some(work) -> p.Item(work, p.Taken)
    None -> p.Asked(0, None)
  }
  let dispatch = p.Dispatch(id, "one", message, cause)
  use session <- pg.transact(
    sql.call(pool, schema, sql.within(10_000), meter.new(False)),
    dispatch,
    fn(_) { Nil },
  )
  use _ <- result.try(session.receipt())
  use _ <- result.map(case source {
    Some(work) -> session.take(work)
    None -> Ok(Nil)
  })
  let receipt = p.receipt(id, "one", message, session.now, p.Yes(""), "null")
  p.Commit(receipt, actions, Nil, None)
}
