//// The port, model against model: random sequences of port operations run
//// side by side on the memory backend and on Postgres, on one clock, and
//// every result is compared. Commits write lines, calls, timers, owed
//// answers and their settling; between them a reader walks, notes, reads
//// heads and claims, copies keep tracks, advance, let go and begin calls,
//// and each asks when it wakes. Runs only with a test database, a few
//// seeds by default: `SHIRE_PORT_SEEDS` runs more.

import gleam/dynamic
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp.{type Timestamp}
import rig
import shire/backend.{
  type Backend, type Claim, type Contents, type Mark, type Reading, type Stored,
  Claim, Commit, Decided, Line, Mark, Reading, WasApplied,
}
import shire/contract
import shire/memory
import shire/work.{type Track, type Work, Deliver, Fire, TimerId, Track}
import shire_conformance/support/random.{type Random, Random, next, pick}

const steps = 60

fn seeds() -> Int {
  getenv("SHIRE_PORT_SEEDS") |> result.try(int.parse) |> result.unwrap(6)
}

fn start() -> Timestamp {
  timestamp.from_unix_seconds(1_000_000)
}

fn tabs() {
  contract.name("tabs")
}

fn x() {
  contract.name("x")
}

const partitions = ["t1", "t2"]

const signals = ["k1", "k2"]

const holders = ["one", "two"]

/// One backend's side of a run: the backend, and the reader's mark in
/// tabs as its last walk left it.
type Side {
  Side(backend: Backend, mark: Mark)
}

type Run {
  Run(
    clock: memory.Clock,
    memory: Side,
    postgres: Side,
    random: Random,
    seed: Int,
    step: Int,
  )
}

pub fn the_backends_agree_on_random_port_operations_test() {
  use pool <- rig.on_postgres()
  let _ = pool
  list.each(random.numbers(1, seeds()), fn(seed) {
    let clock = memory.clock(at: start())
    let run =
      Run(
        clock:,
        memory: Side(memory.backend(clock), backend.start),
        postgres: Side(
          rig.postgres_backend(fn() { memory.now(clock) }),
          backend.start,
        ),
        random: Random(seed * 7919),
        seed:,
        step: 0,
      )
    let run = steps_of(run, steps)
    compare_state(run, "the end")
  })
}

fn steps_of(run: Run, left: Int) -> Run {
  case left {
    0 -> run
    _ -> {
      let run = Run(..run, step: run.step + 1)
      steps_of(step(run), left - 1)
    }
  }
}

fn step(run: Run) -> Run {
  let #(kind, random) = next(run.random, 16)
  let run = Run(..run, random:)
  case kind {
    0 | 1 -> tick(run)
    2 | 3 | 4 -> commit(run)
    5 -> walk(run)
    6 -> deliveries(run)
    7 -> claim_own(run)
    8 -> keep_track(run)
    9 -> advance(run)
    10 -> release(run)
    11 -> begin_call(run)
    12 -> next_wake(run)
    13 -> offered(run)
    14 -> pass_over(run)
    _ -> {
      compare_state(run, "state")
      run
    }
  }
}

// Comparing.

/// The same result on both backends, or the run fails naming its seed,
/// step and operation.
fn same(run: Run, what: String, memory: a, postgres: a) -> Nil {
  case memory == postgres {
    True -> Nil
    False ->
      panic as {
        "the backends disagree, seed "
        <> int.to_string(run.seed)
        <> " step "
        <> int.to_string(run.step)
        <> ", "
        <> what
        <> "\n  memory:   "
        <> string.inspect(memory)
        <> "\n  postgres: "
        <> string.inspect(postgres)
      }
  }
}

/// Of both backends, what `read` gives, compared.
fn both(run: Run, what: String, read: fn(Side) -> a) -> Nil {
  same(run, what, read(run.memory), read(run.postgres))
}

/// A store's failures carry the store's own words: only that it failed
/// is compared.
fn ok(found: Result(a, e)) -> Result(a, Nil) {
  result.replace_error(found, Nil)
}

/// The order of commit of a backend's lines, by rank: the store's own
/// numbers (a count in memory, transaction ids on Postgres) differ.
fn ranks(side: Side) -> List(Int) {
  let assert Ok(contents) = side.backend.contents(tabs(), None)
  list.flat_map(contents, fn(one) { list.map(one.lines, fn(line) { line.tx }) })
  |> list.unique
  |> list.sort(int.compare)
}

fn rank(side: Side, tx: Int) -> Int {
  case tx {
    0 -> 0
    _ ->
      list.index_fold(ranks(side), 0, fn(found, one, index) {
        case one == tx {
          True -> index + 1
          False -> found
        }
      })
  }
}

fn ranked_mark(side: Side, mark: Mark) -> Mark {
  Mark(..mark, tx: rank(side, mark.tx))
}

fn ranked_line(side: Side, line: Stored) -> Stored {
  backend.Stored(..line, tx: rank(side, line.tx))
}

fn ranked_contents(side: Side, contents: List(Contents)) -> List(Contents) {
  list.map(contents, fn(one) {
    backend.Contents(..one, lines: list.map(one.lines, ranked_line(side, _)))
  })
}

fn compare_state(run: Run, what: String) -> Nil {
  both(run, what <> ": contents", fn(side) {
    side.backend.contents(tabs(), None)
    |> result.map(ranked_contents(side, _))
    |> ok
  })
  both(run, what <> ": tracks", fn(side) {
    list.map(works(run, side), side.backend.track) |> list.map(ok)
  })
  both(run, what <> ": set aside", fn(side) { side.backend.set_aside() |> ok })
  both(run, what <> ": watched", fn(side) {
    list.map([tabs(), x()], fn(reader) {
      side.backend.watched(reader)
      |> result.map(fn(watched) {
        backend.Watched(
          ..watched,
          // What an open transaction elsewhere holds back is no fact of
          // the run's: compared apart, in the driving tests.
          held_back: None,
          behind: list.sort(watched.behind, fn(a, b) {
            string.compare(string.inspect(a), string.inspect(b))
          }),
          marks: list.map(watched.marks, fn(one) {
            #(one.0, ranked_mark(side, one.1))
          }),
        )
      })
      |> ok
    })
  })
  both(run, what <> ": places", fn(side) {
    side.backend.places(x(), tabs()) |> ok
  })
  Nil
}

// Choosing.

fn now(run: Run) -> Timestamp {
  memory.now(run.clock)
}

fn seconds(n: Int) -> duration.Duration {
  duration.seconds(n)
}

fn claim(run: Run) -> #(Claim, Run) {
  let #(holder, random) = pick(run.random, holders)
  let at = now(run)
  #(
    Claim(holder:, now: at, until: timestamp.add(at, seconds(60))),
    Run(..run, random:),
  )
}

/// Every piece of work the run may name: deliveries of tabs' lines to the
/// reader, firings of each signal's first instances, and calls.
fn works(_run: Run, side: Side) -> List(Work) {
  let assert Ok(contents) = side.backend.contents(tabs(), None)
  let lines =
    list.flat_map(contents, fn(one) {
      list.flat_map(one.lines, fn(line) {
        case line.message {
          backend.Call(..) -> [work.Call(line.id)]
          _ -> [Deliver(x(), line.id)]
        }
      })
    })
  let fires =
    list.flat_map(partitions, fn(partition) {
      list.flat_map(signals, fn(signal) {
        list.map([1, 2, 3], fn(generation) {
          Fire(TimerId(
            tabs(),
            contract.partition(partition),
            signal,
            generation,
          ))
        })
      })
    })
  list.append(lines, fires)
}

fn work_of(run: Run) -> #(Option(Work), Run) {
  case works(run, run.memory) {
    [] -> #(None, run)
    found -> {
      let #(one, random) = pick(run.random, found)
      #(Some(one), Run(..run, random:))
    }
  }
}

fn calls(side: Side) -> List(work.LineId) {
  let assert Ok(contents) = side.backend.contents(tabs(), None)
  list.flat_map(contents, fn(one) {
    list.filter_map(one.lines, fn(line) {
      case line.message {
        backend.Call(..) -> Ok(line.id)
        _ -> Error(Nil)
      }
    })
  })
}

fn reading() -> Reading {
  Reading(reader: x(), source: tabs(), kinds: [#("a", backend.start)])
}

// The operations.

fn tick(run: Run) -> Run {
  let #(by, random) = next(run.random, 71)
  memory.set(run.clock, to: timestamp.add(now(run), seconds(by)))
  Run(..run, random:)
}

fn message(random: Random, n: Int) -> #(backend.Message, Random) {
  let #(kind, random) = next(random, 4)
  let body = "m" <> int.to_string(n)
  #(
    case kind {
      0 -> backend.Fact(of: tabs(), kind: "a", body:)
      1 -> backend.Fact(of: tabs(), kind: "b", body:)
      _ -> backend.Call(outside: "mail", body:)
    },
    random,
  )
}

fn commit(run: Run) -> Run {
  let id = "c" <> int.to_string(run.step)
  let #(partition, random) = pick(run.random, partitions)
  let partition = contract.partition(partition)
  let #(count, random) = next(random, 3)
  let #(messages, random) =
    list.fold(random.numbers(1, count), #([], random), fn(acc, n) {
      let #(messages, random) = acc
      let #(one, random) = message(random, run.step * 10 + n)
      #([one, ..messages], random)
    })
  let #(timer, random) = next(random, 6)
  let #(signal, random) = pick(random, signals)
  let #(due, random) = next(random, 9)
  let #(generation, random) = next(random, 3)
  let timers = case timer {
    0 | 1 -> [
      backend.Arm(signal:, due: timestamp.add(now(run), seconds(due * 10))),
    ]
    2 -> [backend.Disarm(signal:)]
    3 -> [backend.Spend(signal:, generation: generation + 1)]
    _ -> []
  }
  let #(owes, random) = next(random, 3)
  let #(settles, random) = next(random, 2)
  let run = Run(..run, random:)
  let at = now(run)
  let turn = fn(side: Side) {
    side.backend.turn(
      tabs(),
      partition,
      backend.Entry(contract.id(id), backend.Unguarded),
      fn(session) {
        let settled = case settles, session.owed() {
          1, Ok([owing, ..]) -> [backend.Settled(owing:, answer: "a-" <> id)]
          _, _ -> []
        }
        #(
          Commit(
            record: Decided(
              id: contract.id(id),
              command: "d-" <> id,
              outcome: WasApplied(""),
              source: backend.Direct("o-" <> id),
              at:,
            ),
            lines: list.map(messages, Line(cause: contract.id(id), message: _)),
            timers:,
            owes: case owes {
              0 ->
                Some(backend.OwedToCaller(
                  id: contract.id(id),
                  command: "d-" <> id,
                  since: at,
                ))
              _ -> None
            },
            settled:,
          ),
          dynamic.nil(),
        )
      },
    )
    |> result.replace(Nil)
    |> ok
  }
  both(run, "commit " <> id, turn)
  run
}

fn walk(run: Run) -> Run {
  let #(limit, random) = next(run.random, 4)
  let #(claim, run) = claim(Run(..run, random:))
  let walked = fn(side: Side) {
    let assert Ok(walked) =
      side.backend.walk(tabs(), [#(reading(), side.mark)], limit + 1)
    let assert Ok(noted) = side.backend.note(x(), walked, claim)
    let mark = case walked {
      [one] -> one.mark
      _ -> side.mark
    }
    #(Side(..side, mark:), walked, noted)
  }
  let #(memory, m_walked, m_noted) = walked(run.memory)
  let #(postgres, p_walked, p_noted) = walked(run.postgres)
  let ranked = fn(side, walked: List(backend.Walked)) {
    list.map(walked, fn(one) {
      #(
        list.map(one.lines, ranked_line(side, _)),
        ranked_mark(side, one.mark),
        one.more,
      )
    })
  }
  same(
    run,
    "walk at most " <> int.to_string(limit + 1),
    ranked(memory, m_walked),
    ranked(postgres, p_walked),
  )
  same(run, "note", m_noted, p_noted)
  Run(..run, memory:, postgres:)
}

/// What the reader is offered, as `pending` finds it: surveyed, its heads
/// read, and claimed.
fn deliveries(run: Run) -> Run {
  let #(at_most, random) = next(run.random, 3)
  let #(claim, run) = claim(Run(..run, random:))
  both(run, "deliveries", fn(side) {
    let assert Ok(survey) =
      side.backend.survey(x(), [tabs()], at_most + 1, claim)
    let places =
      list.filter_map(survey.offers, fn(offer) {
        case offer {
          backend.Behind(place) -> Ok(place)
          _ -> Error(Nil)
        }
      })
    let assert Ok(heads) =
      side.backend.heads(
        tabs(),
        list.map(places, fn(place) { #(reading(), place) }),
      )
    let claimed =
      side.backend.claim(
        x(),
        list.map(heads, fn(head) { Deliver(x(), head.1) }),
        claim,
      )
    #(
      list.map(survey.marks, fn(one) { #(one.0, ranked_mark(side, one.1)) }),
      places,
      heads,
      ok(claimed),
    )
  })
  run
}

/// The state machine's own timers and calls, surveyed and claimed, and some
/// named outright.
fn claim_own(run: Run) -> Run {
  let #(at_most, random) = next(run.random, 3)
  let #(named, run) = work_of(Run(..run, random:))
  let #(claim, run) = claim(run)
  both(run, "own work", fn(side) {
    let assert Ok(survey) = side.backend.survey(tabs(), [], at_most + 1, claim)
    let ready =
      list.filter_map(survey.offers, fn(offer) {
        case offer {
          backend.Ready(work, ..) -> Ok(work)
          _ -> Error(Nil)
        }
      })
    let own = case named {
      Some(Deliver(..)) | None -> ready
      Some(one) -> list.append(ready, [one]) |> list.unique
    }
    #(survey.offers, ok(side.backend.claim(tabs(), own, claim)))
  })
  run
}

fn track_of(random: Random, at: Timestamp) -> #(Track, Random) {
  let #(kind, random) = next(random, 4)
  let #(later, random) = next(random, 9)
  #(
    case kind {
      0 ->
        Track(
          1,
          1,
          Some(timestamp.add(at, seconds(later * 10))),
          None,
          work.Open,
        )
      1 -> Track(2, 1, None, Some(work.Conflict), work.Open)
      _ ->
        Track(3, 3, None, Some(work.Conflict), work.Parked(work.Conflict, at))
    },
    random,
  )
}

fn keep_track(run: Run) -> Run {
  case work_of(run) {
    #(None, run) -> run
    #(Some(work), run) -> {
      let #(track, random) = track_of(run.random, now(run))
      let run = Run(..run, random:)
      both(run, "keep_track " <> string.inspect(work), fn(side) {
        #(
          ok(side.backend.keep_track(work, track)),
          ok(side.backend.track(work)),
        )
      })
      run
    }
  }
}

fn advance(run: Run) -> Run {
  case work_of(run) {
    #(Some(Deliver(_, line)), run) -> {
      both(run, "advance", fn(side) { ok(side.backend.advance(x(), line)) })
      run
    }
    #(_, run) -> run
  }
}

fn release(run: Run) -> Run {
  let #(holder, random) = pick(run.random, holders)
  let #(reader, random) = pick(random, [tabs(), x()])
  let run = Run(..run, random:)
  both(run, "release " <> holder, fn(side) {
    ok(side.backend.release(reader, holder))
  })
  run
}

fn begin_call(run: Run) -> Run {
  case calls(run.memory) {
    [] -> run
    found -> {
      let #(call, random) = pick(run.random, found)
      let #(claim, run) = claim(Run(..run, random:))
      both(run, "begin_call", fn(side) {
        ok(side.backend.begin_call(tabs(), call, claim))
      })
      run
    }
  }
}

fn next_wake(run: Run) -> Run {
  let #(holder, random) = pick(run.random, holders)
  let #(later, random) = next(random, 120)
  let run = Run(..run, random:)
  let at = timestamp.add(now(run), seconds(later))
  let claim = Claim(holder:, now: at, until: timestamp.add(at, seconds(60)))
  both(run, "next_wake at +" <> int.to_string(later) <> "s", fn(side) {
    ok(side.backend.next_wake([tabs(), x()], claim))
  })
  run
}

fn offered(run: Run) -> Run {
  case work_of(run) {
    #(Some(Deliver(_, line)), run) -> {
      both(run, "offered", fn(side) {
        ok(side.backend.offered(x(), line, now(run)))
      })
      run
    }
    #(Some(work.Call(line)), run) -> {
      both(run, "offered", fn(side) {
        ok(side.backend.offered(tabs(), line, now(run)))
      })
      run
    }
    #(_, run) -> run
  }
}

fn pass_over(run: Run) -> Run {
  let #(odds, random) = next(run.random, 4)
  case odds, work_of(Run(..run, random:)) {
    0, #(Some(work), run) -> {
      let track = Track(1, 1, None, None, work.Skipped("ana", "why", now(run)))
      both(run, "pass_over " <> string.inspect(work), fn(side) {
        ok(side.backend.pass_over(work, track, None))
      })
      run
    }
    _, #(_, run) -> run
  }
}

@external(erlang, "postgres_test_ffi", "getenv")
fn getenv(name: String) -> Result(String, Nil)
