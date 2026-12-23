//// What a store tells its observer, on PostgreSQL, run by `postgres_check`.

import folio/codec
import folio/context
import folio/error.{Rejected, RetryLater}
import folio/port.{type Port, type Postgres}
import folio/runtime.{type Store}
import folio/telemetry.{type Event, Called, Failed}
import folio/workflow.{type Address}
import gleam/dynamic/decode as d
import gleam/erlang/process.{type Subject}
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{Some}
import gleam/otp/static_supervisor as supervisor
import gleam/result
import gleam/string
import gleam/time/duration
import installed
import pog

@external(erlang, "folio_poller", "protect")
fn protect(work: fn() -> a) -> Result(a, Nil)

@external(erlang, "folio_test_ffi", "micros")
fn micros() -> Int

/// It is in every place whose content no event may carry.
const secret = "Xq9 geheim"

pub fn run(pool: process.Name(pog.Message)) -> Nil {
  installed.new(pool, "told", 1, [
    "CREATE FUNCTION told.fail(message text, code text, name text) RETURNS integer LANGUAGE plpgsql AS $$ BEGIN IF name = '' THEN RAISE EXCEPTION USING MESSAGE = message, ERRCODE = code; END IF; RAISE EXCEPTION USING MESSAGE = message, DETAIL = message, ERRCODE = code, CONSTRAINT = name; END $$",
  ])
  let #(definition, note, news) = told()
  let assert Ok(store) =
    installed.open(definition, pool)
    |> runtime.connect(news, one_at_a_time_by: fn(_) { "" }, to: receive)
  let events = process.new_subject()
  let watched = installed.observed(store, process.send(events, _))
  private(pool, watched, note, events)
  whole(watched, note, events)
  accounted(store, note)
}

/// The turns end by the first word of their command.
fn failing() -> Port(Postgres, String, Nil, Nil, Nil) {
  let fail = fn(db, code, name) {
    use _ <- result.map(
      port.one(db, fn(db) {
        pog.query("SELECT told.fail($1, $2, $3)")
        |> pog.parameter(pog.text(secret))
        |> pog.parameter(pog.text(code))
        |> pog.parameter(pog.text(name))
        |> pog.returning(d.at([0], d.int))
        |> pog.execute(db)
      }),
    )
    #(Nil, Nil)
  }
  port.postgres(
    load: fn(db, command) {
      case command {
        "storage" <> _ -> fail(db, "P0001", "")
        "named" <> _ -> fail(db, "23514", "told_limit")
        "constraint" <> _ -> fail(db, "23514", secret)
        "forged" <> _ -> {
          use _ <- result.map(
            port.rows(db, fn(_) {
              Error(pog.PostgresqlError(code: secret, name: secret, message: ""))
            }),
          )
          #(Nil, Nil)
        }
        "corrupt" <> _ -> Error(port.unexpected(secret))
        "raise" <> _ -> panic as secret
        _ -> Ok(#(Nil, Nil))
      }
    },
    save: fn(_, _) { Ok(Nil) },
  )
}

fn told() {
  let ctx = context.new("told") |> context.revision(1)
  let #(ctx, news) = workflow.outlet(ctx, "news", codec.text)
  let #(ctx, note) =
    workflow.apart(
      ctx,
      "note",
      identity: codec.text,
      command: codec.text,
      key: fn(command) { command },
      answer: codec.text,
      refusal: codec.text,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        note,
        failing(),
        decide: fn(_, _, command, _) {
          case command {
            "refuse" <> _ -> workflow.Refuse(secret)
            "owe" <> _ -> workflow.Owe(Nil)
            _ -> workflow.Accept(secret, Nil)
          }
        },
        evolve: fn(_, _) { Nil },
        react: fn(s, _) {
          case s.command {
            "publish " <> _ -> [workflow.publish(news, s.command)]
            _ -> []
          }
        },
      ),
    )
    |> context.build
  #(definition, note, news)
}

fn receive(_: String, command: String, _) -> Result(Nil, error.Declined) {
  case command {
    "publish later" <> _ -> Error(RetryLater(secret))
    "publish no" <> _ -> Error(Rejected(secret))
    "publish raise" <> _ -> panic as secret
    _ -> Ok(Nil)
  }
}

fn submit(store: Store(Postgres), note: Address(String, a, r), command) {
  runtime.submit(store, secret <> command, note, command <> " " <> secret)
}

/// Collect events until `enough` of them.
fn collect(
  from: Subject(Event),
  seen: List(Event),
  enough: fn(List(Event)) -> Bool,
) -> List(Event) {
  case enough(seen) {
    True -> seen
    False -> {
      let assert Ok(event) = process.receive(from, 10_000)
        as string.inspect(seen)
      collect(from, [event, ..seen], enough)
    }
  }
}

fn ending(event: Event) -> Result(telemetry.Ending, Nil) {
  case event {
    Called(ending:, ..) -> Ok(ending)
    _ -> Error(Nil)
  }
}

/// Every way to end a call, with the secret wherever a text goes, and none of
/// it in an event. The control: the journal, the faults and the quarantine
/// have it.
fn private(
  pool: process.Name(pog.Message),
  store: Store(Postgres),
  note: Address(String, String, String),
  events: Subject(Event),
) -> Nil {
  let submitted = [
    #("accept", telemetry.Accepted),
    #("refuse", telemetry.Refused),
    #("owe", telemetry.Owed),
    #("accept", telemetry.Repeated),
    #("storage", Failed("storage P0001")),
    #("named", Failed("constraint told_limit")),
    #("constraint", Failed("constraint")),
    #("forged", Failed("storage")),
    #("corrupt", Failed("corrupt")),
    #("raise", Failed("raised")),
    #("publish yes", telemetry.Accepted),
    #("publish later", telemetry.Accepted),
    #("publish no", telemetry.Accepted),
    #("publish raise", telemetry.Accepted),
  ]
  let faults =
    list.filter_map(submitted, fn(call) {
      case protect(fn() { submit(store, note, call.0) }) {
        Ok(Error(fault)) -> Ok(string.inspect(fault))
        _ -> Error(Nil)
      }
    })
  let assert True = list.any(faults, string.contains(_, secret))
  let assert Error(error.ReusedId) =
    runtime.submit(store, secret <> "accept", note, "other " <> secret)
  let assert Ok(Some(audit)) = runtime.audit(store, secret <> "accept")
  let assert True = string.contains(string.inspect(audit), secret)
  let assert Error(error.Corrupt(_)) =
    runtime.read(store, fn(_) { Error(port.unexpected(secret)) })
  let first =
    collect(events, [], fn(seen) { list.length(seen) == 17 }) |> list.reverse
  let assert True =
    list.filter_map(first, ending)
    == list.flatten([
      list.map(submitted, fn(call) { call.1 }),
      [Failed("reused id"), telemetry.Done, Failed("corrupt")],
    ])
    as string.inspect(first)

  let assert Ok(tree) =
    supervisor.new(supervisor.OneForOne)
    |> supervisor.add(runtime.supervised(store, duration.milliseconds(5)))
    |> supervisor.start
  let delivered = fn(seen, wanted) {
    list.any(seen, fn(event) {
      case event {
        Called(call: telemetry.Deliver("news", _, Some(_)), ending:, ..) ->
          ending == wanted
        _ -> False
      }
    })
  }
  let paused = fn(seen, wanted) {
    list.any(seen, fn(event) {
      case event {
        telemetry.Quarantined("told", "news", _, fault) -> fault == wanted
        _ -> False
      }
    })
  }
  let second =
    collect(events, [], fn(seen) {
      list.contains(seen, telemetry.WorkerStarted("told"))
      && delivered(seen, telemetry.Accepted)
      && delivered(seen, Failed("retry later"))
      && delivered(seen, Failed("rejected"))
      && delivered(seen, Failed("raised"))
      && paused(seen, "rejected")
      && paused(seen, "raised")
    })
  process.unlink(tree.pid)
  process.kill(tree.pid)
  let assert Ok(items) = runtime.quarantined(store, 10)
  let assert True = string.contains(string.inspect(items), secret)
  let all = list.append(first, second)
  list.each(all, fn(event) {
    let text = string.inspect(event)
    let assert False =
      string.contains(text, secret)
      || string.contains(text, "Xq9")
      || string.contains(text, "geheim")
      as text
  })
  installed.execute(pool, "DELETE FROM told.folio_pending")
  io.println(
    "postgres: "
    <> int.to_string(list.length(all))
    <> " events of calls that ended in every way carried no command, answer, refusal, message ID, key, or text of a port or a receiver",
  )
}

/// The parts of `Spent` are the whole call.
fn whole(
  store: Store(Postgres),
  note: Address(String, String, String),
  events: Subject(Event),
) -> Nil {
  let _ = drained(events)
  let gaps =
    list.map(upto(50), fn(n) {
      let from = micros()
      let assert Ok(_) = submit(store, note, "accept " <> int.to_string(n))
      let measured = micros() - from
      let assert Ok(Called(spent:, attempts: 1, conflicts:, ..)) =
        process.receive(events, 1000)
      let assert True = conflicts == telemetry.Conflicts(0, 0, 0, 0, 0)
      let sum =
        spent.instance
        + spent.place
        + spent.connection
        + spent.running
        + spent.commit
        + spent.receiver
        + spent.rest
      let assert True = spent.running > 0 && spent.commit > 0
      let assert True = sum <= measured
      measured - sum
    })
    |> list.sort(int.compare)
  // Half of them, so that a pause of the machine is not taken for a gap.
  let assert Ok(gap) = list.drop(gaps, 25) |> list.first
  let assert True = gap < 200 as int.to_string(gap)
  io.println(
    "postgres: the parts of a call's time added up to the call, but for "
    <> int.to_string(gap)
    <> " us",
  )
}

/// Each event of a known number of calls is handled, or counted as dropped.
fn accounted(
  store: Store(Postgres),
  note: Address(String, String, String),
) -> Nil {
  let told = process.new_subject()
  let name = process.new_name("late")
  let store = runtime.observed(store, by: name)
  let call = fn() {
    let assert Ok(_) = submit(store, note, "accept")
    Nil
  }
  // Nobody has the name yet.
  list.each(upto(3), fn(_) { call() })
  let observer =
    telemetry.observer(name, fn(event) {
      process.send(told, event)
      case event {
        // Hangs until the test lets it go on.
        Called(..) -> {
          let gate = process.new_subject()
          process.send_after(gate, 30_000, Nil)
          process.receive_forever(gate)
        }
        _ -> Nil
      }
    })
  let assert Ok(started) = observer.start()
  call()
  let assert Ok(telemetry.Dropped(3)) = process.receive(told, 1000)
  let assert Ok(Called(ending: telemetry.Repeated, ..)) =
    process.receive(told, 1000)
  // A name is taken once.
  let assert Error(_) = observer.start()
  // It is killed while it hangs: what waits for it is lost with it, and the
  // next one is told what was lost since.
  process.unlink(started.pid)
  process.kill(started.pid)
  until_free(name)
  let seen = process.new_subject()
  let gate = process.new_subject()
  let assert Ok(_) =
    telemetry.observer(name, fn(event) {
      let first = process.new_subject()
      process.send(gate, first)
      case event {
        telemetry.Dropped(_) -> process.send(seen, event)
        _ -> {
          process.send(seen, event)
          let _ = process.receive(first, 30_000)
          Nil
        }
      }
    }).start()
  list.each(upto(1500), fn(_) { call() })
  let handled = opened(gate, seen, 0, 0)
  let assert #(1001, 499) = handled as string.inspect(handled)
  io.println(
    "postgres: of 1500 events to a hung observer 1001 were handled later, and it was told of the 499 that were lost; so was a new one of the 3 before it",
  )
}

/// Let the observer go on after each event, until all are accounted for.
fn opened(
  gate: Subject(Subject(Nil)),
  seen: Subject(Event),
  calls: Int,
  lost: Int,
) -> #(Int, Int) {
  case calls + lost >= 1500 {
    True -> #(calls, lost)
    False -> {
      let assert Ok(go) = process.receive(gate, 5000)
        as string.inspect(#(calls, lost))
      process.send(go, Nil)
      case process.receive(seen, 5000) {
        Ok(telemetry.Dropped(n)) -> opened(gate, seen, calls, lost + n)
        _ -> opened(gate, seen, calls + 1, lost)
      }
    }
  }
}

fn until_free(name: process.Name(a)) -> Nil {
  case process.named(name) {
    Error(Nil) -> Nil
    Ok(_) -> {
      process.sleep(1)
      until_free(name)
    }
  }
}

fn drained(events: Subject(a)) -> Nil {
  case process.receive(events, 50) {
    Ok(_) -> drained(events)
    Error(Nil) -> Nil
  }
}

fn upto(n: Int) -> List(Int) {
  list.index_map(list.repeat(Nil, n), fn(_, i) { i + 1 })
}
