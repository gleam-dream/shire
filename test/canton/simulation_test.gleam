//// The simulation, over seven systems of different shapes, each with its
//// invariants, through many seeds with every fault on: a projection
//// hearing two sources; a checkout asking the holds, waiting, and giving
//// up on a deadline; an approval calling an outside model and handing to
//// a person; a chain of three contexts telling each other a bounded
//// number of times; one hot partition many sources tell; and a desk that
//// owes its answers to direct callers and to a clerk who asks it; and
//// trips asking errands, workflows answered when their runs rest.
////
//// The chain also runs once on Postgres, to show the scenarios do not
//// depend on the memory backend.
////
//// The default run takes `seeds()` seeds per scenario. Set the variable
//// `CANTON_SEEDS` to run more: `CANTON_SEEDS=5000 gleam test`.

import canton
import canton/backend.{type Backend}
import canton/contract.{type Partition}
import canton/memory
import canton/simulation.{type Scenario}
import canton/storage
import canton/system.{type Context}
import canton/work
import canton/workflow.{type Run, Resting}
import gleam/dict
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{Some}
import gleam/result
import gleam/string
import gleam/time/duration
import support/approval
import support/chain
import support/checkout
import support/clerk
import support/desk
import support/errand
import support/flows
import support/holds
import support/joined
import support/ledger
import support/meter
import support/origin.{type Origin}
import support/picky
import support/projection
import support/reads
import support/rig.{type Rig}

/// Seeds per scenario: `CANTON_SEEDS`, or 150.
pub fn seeds() -> Int {
  case getenv("CANTON_SEEDS") |> result.try(int.parse) {
    Ok(n) -> n
    Error(Nil) -> 150
  }
}

const budget = 4000

fn options() -> system.Options {
  system.Options(
    ..system.defaults(),
    max_attempts: 3,
    pause: duration.seconds(1),
    longest_pause: duration.seconds(30),
    claim: duration.seconds(30),
  )
}

fn get(started: system.System(Origin), handle) {
  let assert Ok(ctx) = system.get(started, handle)
  ctx
}

fn start(plan: system.Plan(Origin), backend: Backend) -> system.System(Origin) {
  let assert Ok(started) =
    system.start_with(plan, on: backend, options: options())
  started
}

/// The states of every partition of a context.
fn states(
  ctx: Context(state, command, signal, answer, refusal, origin),
) -> system.View(List(#(Partition, state))) {
  system.view(of: ctx, by: reads.state)
}

/// Run every seed; fail on the first failure, with how to run it again.
pub fn check(name: String, build: fn(Backend) -> Scenario(Origin)) -> Nil {
  let seeds = seeds()
  let began = monotonic_microseconds()
  case
    simulation.check(
      build,
      seeds: list.index_map(list.repeat(Nil, seeds), fn(_, index) { index + 1 }),
      faults: simulation.every_fault(),
      budget:,
    )
  {
    Ok(passed) -> {
      assert passed == seeds
      let took = int.max(monotonic_microseconds() - began, 1)
      case getenv("CANTON_SEEDS") {
        Ok(_) ->
          io.println(
            "\n"
            <> name
            <> ": "
            <> int.to_string(seeds)
            <> " seeds in "
            <> int.to_string(took / 1000)
            <> " ms, "
            <> int.to_string(seeds * 1_000_000 / took)
            <> " seeds per second",
          )
        Error(Nil) -> Nil
      }
    }
    Error(failed) -> panic as simulation.describe(failed)
  }
}

// (a) A projection hearing facts from two sources.

pub fn projection_build(store: Backend) -> Scenario(Origin) {
  let #(plan, east) =
    system.plan(origins: origin.codec())
    |> system.add(meter.definition("east", memory.storage(meter.initial())))
  let #(plan, west) =
    system.add(plan, meter.definition("west", memory.storage(meter.initial())))
  let #(plan, seen) =
    system.add(
      plan,
      projection.definition(memory.storage(projection.initial())),
    )
  let #(plan, fussy) =
    system.add(
      plan,
      picky.definition(
        "picky",
        meter.moved("east"),
        memory.storage(picky.initial()),
      ),
    )
  let #(plan, book) = system.add(plan, ledger.definition(memory.storage([])))
  let started = start(plan, store)
  let east = get(started, east)
  let west = get(started, west)
  let seen = get(started, seen)
  let fussy = get(started, fussy)
  let book = get(started, book)
  let adds = [
    #(east, "t1", 5),
    #(west, "t1", 7),
    #(east, "t2", 60),
    #(west, "t2", 3),
    #(east, "t1", 12),
    #(west, "t1", 55),
    #(east, "t2", 8),
    #(west, "t2", 9),
    #(east, "t1", 70),
    #(west, "t1", 1),
  ]
  let script =
    list.flatten([
      list.index_map(adds, fn(add, index) {
        let #(ctx, tab, amount) = add
        simulation.send(
          ctx,
          "add-" <> int.to_string(index),
          origin.a_test(),
          meter.Read(tab, amount),
        )
      }),
      [simulation.advance(by: duration.hours(2))],
    ])
  let sums = system.both(system.both(states(east), states(west)), states(seen))
  let compare = fn(exact: Bool) {
    fn(read) {
      let #(#(east, west), seen) = read
      joined.union([joined.keys(east), joined.keys(west), joined.keys(seen)])
      |> list.filter_map(fn(partition) {
        let seen = joined.at(seen, partition, projection.initial())
        let east = joined.at(east, partition, meter.initial())
        let west = joined.at(west, partition, meter.initial())
        let ok = case exact {
          True -> seen.east == east.total && seen.west == west.total
          False -> seen.east <= east.total && seen.west <= west.total
        }
        case ok {
          True -> Error(Nil)
          False ->
            Ok(
              partition
              <> ": heard "
              <> string.inspect(seen)
              <> " of east "
              <> int.to_string(east.total)
              <> ", west "
              <> int.to_string(west.total),
            )
        }
      })
    }
  }
  let sorted = fn(ctx, partition) {
    reads.state(ctx, partition) |> result.map(list.sort(_, string.compare))
  }
  // The picky listener is not insensitive to order: a reading it sets
  // aside holds back the readings after it in its partition. What it took
  // is the east readings of each meter, in the order east wrote them, up
  // to the first it set aside: all of them, at the end.
  let east = contract.name("east")
  let taken_and_written = fn(ctx, partition) {
    use taken <- result.try(reads.state(ctx, partition))
    use contents <- result.map(
      store.contents(east, Some(partition))
      |> result.map_error(fn(failure) {
        storage.LoadFailed(string.inspect(failure))
      }),
    )
    let written =
      list.flat_map(contents, fn(one) { one.lines })
      |> list.filter_map(fn(line) {
        case line.message {
          backend.Fact(body:, ..) ->
            case string.split(body, "|") {
              [_, amount] -> int.parse(amount)
              _ -> Error(Nil)
            }
          _ -> Error(Nil)
        }
      })
      |> list.take_while(fn(amount) { amount <= 50 })
    #(taken, written)
  }
  let in_order = fn(at_end: Bool) {
    fn(read: List(#(Partition, #(List(Int), List(Int))))) {
      list.filter_map(read, fn(one) {
        let #(partition, #(taken, written)) = one
        let ok = case at_end {
          True -> taken == written
          False -> list.take(written, list.length(taken)) == taken
        }
        case ok {
          True -> Error(Nil)
          False ->
            Ok(
              contract.partition_text(partition)
              <> ": took "
              <> string.inspect(taken)
              <> " of "
              <> string.inspect(written),
            )
        }
      })
    }
  }
  let taken = system.view(of: fussy, by: taken_and_written)
  simulation.scenario(started, script)
  |> simulation.always(system.invariant(
    named: "the projection is never ahead of its sources",
    over: sums,
    check: compare(False),
  ))
  |> simulation.finally(system.invariant(
    named: "the projection heard all of both sources",
    over: sums,
    check: compare(True),
  ))
  |> simulation.expect_parked(fn(parked) {
    case parked.work, parked.why {
      work.Deliver(reader, _), work.SetAside(_) ->
        reader == contract.name("picky")
      _, _ -> False
    }
  })
  |> simulation.always(system.invariant(
    named: "the picky listener took east's readings in order, none past one set aside",
    over: taken,
    check: in_order(False),
  ))
  |> simulation.finally(system.invariant(
    named: "the picky listener took every reading before the first it set aside",
    over: taken,
    check: in_order(True),
  ))
  |> simulation.order_insensitive(system.both(
    sums,
    system.view(of: book, by: sorted),
  ))
}

pub fn a_projection_hearing_two_sources_test() {
  check("projection", projection_build)
}

// (b) The holds, asked by a checkout that waits and gives up.

const accounts = ["acc1", "acc2"]

pub fn checkout_build(backend: Backend) -> Scenario(Origin) {
  checkout_scenario(backend).0
}

/// The checkout scenario, and its checkout context.
pub fn checkout_scenario(backend: Backend) {
  let #(plan, out) =
    system.plan(origins: origin.codec())
    |> system.add(checkout.definition(memory.storage(checkout.initial())))
  let #(plan, held) =
    system.add(plan, holds.definition(memory.storage(holds.initial())))
  let started = start(plan, backend)
  let out = get(started, out)
  let held = get(started, held)
  let started_orders = [
    #("o1", "acc1", 8, 10, True),
    #("o2", "acc1", 9, 40, True),
    #("o3", "acc1", 6, 20, False),
    #("o4", "acc2", 12, 10, True),
    #("o5", "acc2", 10, 60, True),
    #("o6", "acc2", 3, 5, False),
    // Its hold request crashes until a person passes it over.
    #("o7", "frozen", 2, 10, False),
  ]
  let script =
    list.flatten([
      list.map(accounts, fn(account) {
        simulation.send(
          held,
          "limit-" <> account,
          origin.a_test(),
          holds.SetLimit(account, 20),
        )
      }),
      list.flat_map(started_orders, fn(one) {
        let #(order, account, amount, minutes, pays) = one
        [
          simulation.send(
            out,
            "start-" <> order,
            origin.a_test(),
            checkout.Start(order, account, amount, minutes),
          ),
          ..case pays {
            True -> [
              simulation.insist(
                out,
                "pay-" <> order,
                origin.a_test(),
                checkout.Pay(order),
              ),
            ]
            False -> []
          }
        ]
      }),
      [simulation.advance(by: duration.minutes(3))],
      // A person passes over what is parked by then: the frozen
      // account's hold request, owed an answer, or a refused confirmation.
      [
        simulation.advance(by: duration.minutes(1)),
        simulation.skip_parked(by: "ana", because: "the account is frozen"),
        simulation.skip_parked(by: "ana", because: "the account is frozen"),
      ],
    ])
  let runs = states(out)
  let accounts_view = states(held)
  let where =
    dict.from_list(list.map(started_orders, fn(one) { #(one.0, one.1) }))
  let scenario =
    simulation.scenario(started, script)
    |> simulation.always(
      system.invariant(
        named: "an account never holds more than its limit",
        over: accounts_view,
        check: fn(accounts) {
          list.filter_map(accounts, fn(one) {
            let #(partition, state) = one
            case holds.available(state) >= 0 {
              True -> Error(Nil)
              False ->
                Ok(contract.partition_text(partition) <> " is over its limit")
            }
          })
        },
      ),
    )
    |> simulation.always(workflow.awake(of: out))
    |> simulation.always(flows.rests_unarmed(out))
    |> simulation.between_steps(
      named: "an order paid, lost, given up or expired stays so",
      over: runs,
      check: flows.final_once(fn(state) {
        case state {
          checkout.Paid(_)
          | checkout.Lost(_)
          | checkout.GaveUp
          | checkout.Expired -> True
          checkout.New | checkout.Holding(..) | checkout.Held(..) -> False
        }
      }),
    )
    |> simulation.finally(
      system.invariant(
        named: "every order ends paid, refused or given up, its hold used or released accordingly",
        over: system.both(runs, accounts_view),
        check: fn(both) {
          let #(runs, accounts) = both
          list.filter_map(runs, fn(one) {
            let #(partition, run) = one
            let order = contract.partition_text(partition)
            let assert Ok(account) = dict.get(where, order)
            // An account no turn wrote holds what it starts with.
            let state =
              list.key_find(accounts, contract.partition(account))
              |> result.unwrap(holds.initial())
            let hold = dict.get(state.holds, order)
            let fine = case run.standing, run.state, hold {
              Resting, checkout.Paid(amount), Ok(holds.Used(used)) ->
                used == amount
              // The hold expired before the payment's confirmation reached
              // it: the confirmation is refused and parked.
              Resting, checkout.Paid(_), Error(Nil) -> True
              Resting, checkout.Lost(_), Error(Nil) -> True
              Resting, checkout.GaveUp, Error(Nil) -> True
              Resting, checkout.Expired, Error(Nil) -> True
              _, _, _ -> False
            }
            case fine {
              True -> Error(Nil)
              False ->
                Ok(
                  order
                  <> ": "
                  <> string.inspect(run)
                  <> " with hold "
                  <> string.inspect(hold),
                )
            }
          })
        },
      ),
    )
    |> simulation.expect_parked(fn(parked) {
      case parked.work, parked.why {
        work.Deliver(reader, _), work.Refused(_)
        | work.Deliver(reader, _), work.NotWritten(canton.Crashed(_))
        -> reader == contract.name("holds")
        _, _ -> False
      }
    })
  #(scenario, out)
}

pub fn a_checkout_asking_holds_with_deadlines_test() {
  check("checkout", checkout_build)
}

// (c) An approval calling an outside model, handing to a person.

const approvals = ["a1", "a2", "a3", "a4", "a5", "a6"]

/// The model approves "fine", is unsure of "unsure", never answers
/// "never", and doubts anything else.
fn model(id: contract.Id, subject: String) {
  case subject {
    "never" -> panic as "the model never answers"
    _ -> approval.model_says(id, subject)
  }
}

pub fn approval_build(backend: Backend) -> Scenario(Origin) {
  let #(plan, handle) =
    system.plan(origins: origin.codec())
    |> system.add(approval.definition(memory.storage(approval.initial())))
  let plan = system.performs(plan, approval.model(), with: model)
  let started = start(plan, backend)
  let ctx = get(started, handle)
  let subjects = ["fine", "unsure", "never", "maybe", "fine", "never"]
  let script =
    list.flatten([
      list.map(list.zip(approvals, subjects), fn(one) {
        simulation.send(
          ctx,
          "open-" <> one.0,
          origin.a_test(),
          approval.Open(one.0, one.1),
        )
      }),
      [simulation.advance(by: duration.minutes(2)), simulation.retry_parked()],
      // Nobody gives a verdict for days: the reminders run out, and the
      // run rests with the person, reminded no more.
      list.repeat(simulation.advance(by: duration.hours(49)), 5),
      list.index_map(approvals, fn(one, index) {
        simulation.insist(
          ctx,
          "verdict-" <> one,
          origin.a_test(),
          approval.Verdict(one, "ana", index % 2 == 0),
        )
      }),
      [simulation.skip_parked(by: "ana", because: "the model is down")],
    ])
  let runs = states(ctx)
  simulation.scenario(started, script)
  |> simulation.always(workflow.awake(of: ctx))
  |> simulation.always(flows.rests_unarmed(ctx))
  |> simulation.between_steps(
    named: "an approval approved or rejected stays so",
    over: runs,
    check: flows.final_once(fn(state) {
      case state {
        approval.Approved(_) | approval.Rejected(_) -> True
        approval.New | approval.Modelling(..) | approval.WithPerson(..) -> False
      }
    }),
  )
  |> simulation.finally(
    system.invariant(named: "every approval ends", over: runs, check: fn(runs) {
      list.filter_map(runs, fn(one) {
        let #(partition, run): #(
          Partition,
          Run(approval.State, approval.Signal),
        ) = one
        case run.standing, run.state {
          Resting, approval.Approved(_) | Resting, approval.Rejected(_) ->
            Error(Nil)
          _, _ ->
            Ok(
              contract.partition_text(partition) <> ": " <> string.inspect(run),
            )
        }
      })
    }),
  )
  |> simulation.expect_parked(fn(parked) {
    // A call of the model, or its result: a line its own context reads.
    case parked.work {
      work.Deliver(reader, line) -> reader == line.of
      _ -> False
    }
  })
}

pub fn an_approval_with_an_outside_model_and_a_person_test() {
  check("approval", approval_build)
}

// (d) A chain: a tells b, b announces, c hears and tells a back.

const chains = [#("x", 4), #("y", 3), #("z", 5)]

pub fn chain_build(backend: Backend) -> Scenario(Origin) {
  chain_on(rig.Memory)(backend)
}

/// The chain, its states kept by the rig's storage.
pub fn chain_on(rig: Rig) -> fn(Backend) -> Scenario(Origin) {
  fn(backend) { chain_scenario(rig, backend) }
}

fn chain_scenario(rig: Rig, backend: Backend) -> Scenario(Origin) {
  let #(plan, a) =
    system.plan(origins: origin.codec())
    |> system.add(chain.a(chain.storage(rig)))
  let #(plan, b) = system.add(plan, chain.b(chain.storage(rig)))
  let #(plan, c) = system.add(plan, chain.c(chain.storage(rig)))
  let started = start(plan, backend)
  let a = get(started, a)
  let b = get(started, b)
  let c = get(started, c)
  let script =
    list.map(chains, fn(one) {
      simulation.send(
        a,
        "begin-" <> one.0,
        origin.a_test(),
        chain.Link(one.0, 1, one.1),
      )
    })
  let all = system.both(states(a), system.both(states(b), states(c)))
  let shape = fn(at_end: Bool) {
    fn(all) {
      let #(a, #(b, c)) = all
      chains
      |> list.filter_map(fn(one) {
        let #(key, bound) = one
        let a = joined.at(a, key, chain.initial())
        let b = joined.at(b, key, chain.initial())
        let c = joined.at(c, key, chain.initial())
        let counting = fn(taken: List(Int)) {
          taken == list.index_map(taken, fn(_, index) { index + 1 })
        }
        let la = list.length(a)
        let lb = list.length(b)
        let lc = list.length(c)
        let ok =
          counting(a)
          && counting(b)
          && counting(c)
          && lb <= la
          && lc <= lb
          && la <= lc + 1
          && la <= bound
          && case at_end {
            True -> la == bound && lc == bound
            False -> True
          }
        case ok {
          True -> Error(Nil)
          False -> Ok(key <> ": " <> string.inspect(#(a, b, c)))
        }
      })
    }
  }
  simulation.scenario(started, script)
  |> simulation.always(system.invariant(
    named: "each link is taken once, in order, after the one before",
    over: all,
    check: shape(False),
  ))
  |> simulation.finally(system.invariant(
    named: "every chain reaches its bound",
    over: all,
    check: shape(True),
  ))
  |> simulation.order_insensitive(all)
}

pub fn a_chain_telling_back_a_bounded_number_of_times_test() {
  check("chain", chain_build)
}

/// The scenarios are the backend's to keep: the chain, run on Postgres on
/// the run's manual clock, makes the very choices it makes on the memory
/// backend and ends as it does, in order and out of it.
pub fn a_scenario_runs_the_same_on_postgres_test() {
  use _ <- rig.on_postgres()
  let on_memory =
    simulation.run(
      chain_build,
      seed: 7,
      faults: simulation.no_faults(),
      budget:,
    )
  let on_postgres =
    simulation.run_on(
      chain_on(rig.Postgres),
      on: fn(clock) { rig.postgres_backend(fn() { memory.now(clock) }) },
      seed: 7,
      faults: simulation.no_faults(),
      budget:,
    )
  let assert Ok(on_memory) = on_memory
  let assert Ok(on_postgres) = on_postgres
  assert on_postgres.trace == on_memory.trace
  assert on_postgres.steps == on_memory.steps
}

// (e) A hot partition: one ledger partition many sources tell.

pub fn hot_build(backend: Backend) -> Scenario(Origin) {
  let #(plan, north) =
    system.plan(origins: origin.codec())
    |> system.add(meter.definition("north", memory.storage(meter.initial())))
  let #(plan, south) =
    system.add(plan, meter.definition("south", memory.storage(meter.initial())))
  let #(plan, book) = system.add(plan, ledger.definition(memory.storage([])))
  let started = start(plan, backend)
  let north = get(started, north)
  let south = get(started, south)
  let book = get(started, book)
  let script =
    list.flatten([
      list.flat_map([1, 2, 3, 4, 5, 6], fn(i) {
        let n = int.to_string(i)
        let tab = case i % 2 {
          0 -> "t1"
          _ -> "t2"
        }
        [
          simulation.attempt(
            north,
            "north-add-" <> n,
            origin.a_test(),
            meter.Read(tab, 1),
          ),
          simulation.attempt(
            south,
            "south-add-" <> n,
            origin.a_test(),
            meter.Read("t1", 1),
          ),
          simulation.attempt(
            book,
            "direct-" <> n,
            origin.a_test(),
            "direct-" <> n,
          ),
        ]
      }),
      [
        simulation.send(book, "direct-bad", origin.a_test(), "bad"),
        // A partition of its own: the refused entry it tells holds back
        // the lines after it in its partition.
        simulation.send(
          north,
          "north-note",
          origin.a_test(),
          meter.Note("notes", "bad"),
        ),
      ],
    ])
  let all =
    system.both(
      system.both(states(north), states(south)),
      system.view(of: book, by: fn(ctx, p) {
        reads.state(ctx, p) |> result.map(list.sort(_, string.compare))
      }),
    )
  let entries = fn(exact: Bool) {
    fn(all) {
      let #(#(north, south), book) = all
      let entries = joined.at(book, "book", [])
      let counted = fn(entry) { list.count(entries, fn(one) { one == entry }) }
      let tabs_wrong =
        joined.union([joined.keys(north), joined.keys(south)])
        |> list.filter_map(fn(tab) {
          let north = joined.at(north, tab, meter.initial())
          let south = joined.at(south, tab, meter.initial())
          let added = north.total + south.total
          let ok = case exact {
            True -> counted(tab) == added
            False -> counted(tab) <= added
          }
          case ok {
            True -> Error(Nil)
            False ->
              Ok(
                tab
                <> ": "
                <> int.to_string(counted(tab))
                <> " entries of "
                <> int.to_string(added)
                <> " added",
              )
          }
        })
      let twice =
        list.filter(list.unique(entries), fn(entry) {
          string.starts_with(entry, "direct-") && counted(entry) > 1
        })
        |> list.map(fn(entry) { entry <> " entered more than once" })
      list.append(tabs_wrong, twice)
    }
  }
  simulation.scenario(started, script)
  |> simulation.always(system.invariant(
    named: "the ledger holds no entry it was not told, nor any twice",
    over: all,
    check: entries(False),
  ))
  |> simulation.finally(system.invariant(
    named: "the ledger holds every entry it was told",
    over: all,
    check: entries(True),
  ))
  |> simulation.expect_parked(fn(parked) {
    case parked.work, parked.why {
      work.Deliver(reader, _), work.Refused(_) ->
        reader == contract.name("ledger")
      _, _ -> False
    }
  })
  |> simulation.order_insensitive(all)
}

pub fn a_hot_partition_told_by_many_test() {
  check("hot", hot_build)
}

@external(erlang, "support_ffi", "getenv")
fn getenv(name: String) -> Result(String, Nil)

@external(erlang, "support_ffi", "monotonic_microseconds")
fn monotonic_microseconds() -> Int

// (f) A desk that owes its answers, asked by direct callers and by a
// clerk, settled by decisions, by the desk's closing and by lapses.

pub fn desk_build(backend: Backend) -> Scenario(Origin) {
  let #(plan, front) =
    system.plan(origins: origin.codec())
    |> system.add(desk.definition(memory.storage(desk.initial())))
  let #(plan, filer) =
    system.add(plan, clerk.definition(memory.storage(clerk.initial())))
  let started = start(plan, backend)
  let front = get(started, front)
  let filer = get(started, filer)
  let request = fn(id, at, ticket) {
    simulation.send(front, id, origin.a_test(), desk.Request(at, ticket))
  }
  let decide = fn(id, at, ticket, granted, settles) {
    simulation.send(
      front,
      id,
      origin.a_test(),
      desk.Decide(at, ticket, granted, settles),
    )
  }
  let file = fn(id, at, ticket) {
    simulation.send(filer, id, origin.a_test(), clerk.File("c", at, ticket))
  }
  let script = [
    request("r1", "d1", "t1"),
    file("f1", "d1", "t1"),
    simulation.attempt(front, "r2", origin.a_test(), desk.Request("d1", "t2")),
    request("r3", "d2", "t3"),
    file("f2", "d2", "t4"),
    simulation.send(
      filer,
      "w1",
      origin.a_test(),
      clerk.Forward("c", "d1", "t5"),
    ),
    decide("x1", "d1", "t1", True, desk.Every),
    simulation.advance(by: duration.minutes(20)),
    request("r4", "d1", "t1"),
    simulation.send(front, "q1", origin.a_test(), desk.Quick("d2", "t6")),
    decide("x2", "d2", "t3", False, desk.Own),
    simulation.advance(by: duration.minutes(50)),
    file("f3", "d2", "t7"),
    simulation.send(front, "c2", origin.a_test(), desk.Close("d2")),
  ]
  let answered = fn(ctx, partition) {
    reads.state(ctx, partition)
    |> result.map(fn(state: clerk.State) { state.heard })
  }
  simulation.scenario(started, script)
  |> simulation.finally(
    system.invariant(
      named: "the clerk heard each ticket it filed once",
      over: system.view(of: filer, by: answered),
      check: fn(read) {
        list.flat_map(read, fn(one) {
          let heard = list.map({ one.1 }, fn(heard) { heard.0 })
          list.filter_map(["t1", "t4", "t7"], fn(ticket) {
            case list.count(heard, fn(one) { one == ticket }) {
              1 -> Error(Nil)
              n -> Ok(ticket <> " heard " <> int.to_string(n) <> " times")
            }
          })
        })
      },
    ),
  )
}

pub fn a_desk_owing_answers_to_callers_and_a_clerk_test() {
  check("desk", desk_build)
}

// (g) Trips asking errands, two workflows: an errand's rest answers the
// trip that asked it, done in time, lapsed on its own deadline, or done
// late after it lapsed, which answers nobody again.

pub fn trips_build(backend: Backend) -> Scenario(Origin) {
  let #(plan, errands) =
    system.plan(origins: origin.codec())
    |> system.add(errand.errand(memory.storage(errand.errand_initial())))
  let #(plan, trips) =
    system.add(plan, errand.trip(memory.storage(errand.trip_initial())))
  let started = start(plan, backend)
  let errands = get(started, errands)
  let trips = get(started, trips)
  let go = fn(trip, minutes) {
    simulation.send(
      trips,
      "go-" <> trip,
      origin.a_test(),
      errand.Go(trip, "e-" <> trip, minutes),
    )
  }
  let finish = fn(id, trip) {
    simulation.send(errands, id, origin.a_test(), errand.Finish("e-" <> trip))
  }
  let script = [
    go("in-time", 30),
    go("lapses", 10),
    go("late", 10),
    simulation.advance(by: duration.minutes(5)),
    finish("f-in-time", "in-time"),
    simulation.advance(by: duration.minutes(10)),
    finish("f-late", "late"),
  ]
  let trip_states = system.view(of: trips, by: reads.state)
  simulation.scenario(started, script)
  |> simulation.finally(
    system.invariant(
      named: "every trip rests: back with what its errand answered, or given up",
      over: trip_states,
      check: fn(read) {
        list.filter_map(read, fn(one) {
          let #(partition, run) = one
          let run: Run(errand.Trip, errand.TripSignal) = run
          case run.standing, run.state {
            // The clock may pass the trip's day before its errand answers.
            Resting, errand.Back(_) | Resting, errand.GaveUp -> Error(Nil)
            _, state ->
              Ok(
                contract.partition_text(partition)
                <> ": "
                <> string.inspect(state),
              )
          }
        })
      },
    ),
  )
  |> simulation.always(
    system.invariant(
      named: "a trip back heard its errand once the errand rested",
      over: trip_states,
      check: fn(read) {
        list.filter_map(read, fn(one) {
          let #(partition, run) = one
          let run: Run(errand.Trip, errand.TripSignal) = run
          case run.state {
            errand.Back(errand.Working) | errand.Back(errand.Idle) ->
              Ok(
                contract.partition_text(partition)
                <> ": answered before its errand rested",
              )
            _ -> Error(Nil)
          }
        })
      },
    ),
  )
  |> simulation.always(workflow.awake(of: trips))
  |> simulation.always(workflow.awake(of: errands))
}

pub fn trips_asking_errands_answered_at_their_rest_test() {
  check("trips", trips_build)
}
