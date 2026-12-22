//// A store on a pool of its own has places of its own. Conflicts narrow a
//// context to one turn at a time, a slow turn takes that place, and a call
//// through the same pool has to wait. A call through a second pool does not.
////
//// It checks what waits and in which order calls end, not how long they take.

import adversity_support.{sql} as s
import bank
import bank/sql as queries
import check
import folio/error
import folio/port
import folio/runtime
import folio/telemetry
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/result
import gleam/time/duration
import installed
import pog

/// How many turns of any context wait for a place on this node.
@external(erlang, "adversity_ffi", "waiting")
fn waiting() -> Int

const calls = 20

pub fn main() -> Nil {
  let first = check.connect()
  let second = check.connect()
  let look = pog.named_connection(check.connect())
  installed.emptied(first, "bank")
  sql(look, "CREATE TABLE IF NOT EXISTS public.released (yes boolean)")
  sql(look, "TRUNCATE public.released")
  // Every write to this account is a conflict.
  sql(
    look,
    "CREATE OR REPLACE FUNCTION bank.fought() RETURNS trigger LANGUAGE plpgsql
      AS $$ BEGIN RAISE serialization_failure; END $$",
  )
  sql(
    look,
    "CREATE OR REPLACE TRIGGER fought BEFORE INSERT OR UPDATE ON bank.accounts
      FOR EACH ROW WHEN (NEW.id = 'fought') EXECUTE FUNCTION bank.fought()",
  )
  let ports = bank.postgres()
  let assert Ok(app) =
    bank.new(
      bank.Ports(
        ..ports,
        credit: port.postgres(
          load: fn(_, c: bank.Credit) {
            case c.0 {
              "slow" -> released(look)
              _ -> Nil
            }
            Ok(#(0, Nil))
          },
          save: fn(db, s) {
            port.wrote(
              db,
              queries.put_balance(_, s.command.0, s.after),
              rows: 1,
            )
          },
        ),
      ),
    )
  let events = process.new_subject()
  let open = fn(pool, name) {
    installed.open(app.program, pool)
    |> installed.observed(fn(event) { process.send(events, #(name, event)) })
  }
  let shared = open(first, "shared")
  let own = open(second, "own")
  let credit = fn(store, id, account) {
    runtime.submit(store, id, app.credit, #(account, 1))
    |> result.replace(Nil)
  }

  // The slow turn has a place, and there are seven more.
  let slow = background(fn() { credit(shared, "slow", "slow") })
  let assert Ok(Nil) = credit(shared, "wide", "other")
    as "a wide context serves others beside a slow turn"
  let _ = place(events, "shared")

  // Three conflicts take eight places down to one, which the slow turn has.
  let conflicts =
    narrowed(events, 0, fn() {
      credit(
        runtime.within(shared, duration.milliseconds(500)),
        "fought",
        "fought",
      )
    })

  // The control: through the same pool a call on an account that nobody else
  // uses has to wait.
  let held = background(fn() { credit(shared, "held", "other") })
  let assert Ok(Nil) = until(400, fn() { waiting() == 1 })
    as "the call through the narrowed pool waits"

  // The same call through a pool of its own, meanwhile.
  let places =
    list.map(s.repeat(calls, int.to_string), fn(n) {
      let assert Ok(Nil) = credit(own, "own" <> n, "mine")
        as "a pool of its own serves"
      place(events, "own")
    })
  let assert 1 = waiting() as "the first call still waits"
  let assert Error(Nil) = process.receive(held, 0) as "and has no answer"

  sql(look, "INSERT INTO public.released VALUES (true)")
  let assert Ok(Ok(Nil)) = process.receive(held, 10_000)
  let assert Ok(Ok(Nil)) = process.receive(slow, 10_000)
  let waited = int.max(place(events, "shared"), place(events, "shared"))
  let assert Ok(own) =
    list.sort(places, int.compare) |> list.drop(calls / 2) |> list.first
  let assert True = own < 1000 as "a place on a pool of its own is free"
  let assert True = waited > int.sum(places) as "the control's place was not"
  io.println(
    "A context with one place after "
    <> int.to_string(conflicts)
    <> " conflicts: a store on its own pool took "
    <> int.to_string(calls)
    <> " calls, each "
    <> int.to_string(own)
    <> " us for a place (p50), while CONTROL, a call on the first pool, waited "
    <> int.to_string(waited / 1000)
    <> " ms",
  )
}

/// The slow turn's load: it goes on once the row is there.
fn released(look: pog.Connection) -> Nil {
  case s.scalar(look, "SELECT count(*) FROM public.released") {
    0 -> {
      process.sleep(5)
      released(look)
    }
    _ -> Nil
  }
}

type Events =
  process.Subject(#(String, telemetry.Event))

/// What the next call of this store spent waiting for a place.
fn place(events: Events, name: String) -> Int {
  let assert Ok(#(
    from,
    telemetry.Called(spent:, ending: telemetry.Accepted, ..),
  )) = process.receive(events, 5000)
  let assert True = from == name as from
  spent.place
}

/// Submit until the context has met three conflicts, and count them. They are
/// counted over the calls: a slow machine meets one or two in a call, and once
/// there are three in all no other call has a place to meet one in.
fn narrowed(
  events: Events,
  met: Int,
  fight: fn() -> Result(Nil, error.Fault),
) -> Int {
  let assert Error(error.Busy) = fight()
  let assert Ok(#("shared", telemetry.Called(conflicts:, ..))) =
    process.receive(events, 5000)
  case met + conflicts.serialization {
    n if n >= 3 -> n
    n -> narrowed(events, n, fight)
  }
}

fn background(work: fn() -> a) -> process.Subject(a) {
  let done = process.new_subject()
  process.spawn(fn() { process.send(done, work()) })
  done
}

fn until(tries: Int, holds: fn() -> Bool) -> Result(Nil, Nil) {
  case holds(), tries {
    True, _ -> Ok(Nil)
    False, 0 -> Error(Nil)
    False, _ -> {
      process.sleep(5)
      until(tries - 1, holds)
    }
  }
}
