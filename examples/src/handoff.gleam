//// An award in one context credits an account in another. Sender and receiver
//// commit apart, so the receiver may have committed when the sender loses the
//// acknowledgement: the next delivery has the same message ID and gets the
//// receipt. One link joins the two, in memory and on PostgreSQL.

import bank.{type Bank}
import check
import gleam/dict
import gleam/int
import gleam/io
import gleam/list
import gleam/result
import gleam/set.{type Set}
import gleam/time/duration
import handoff/sql
import installed
import shire/codec
import shire/context
import shire/error
import shire/link.{type Link}
import shire/port.{type Memory, type Port, type Postgres}
import shire/runtime
import shire/schedule
import shire/simulation
import shire/workflow.{type Address, type Outlet}

type Awards(mode) {
  Awards(
    program: context.Definition(mode),
    grant: Address(String, Nil, Nil),
    pay: Outlet(#(String, Int)),
  )
}

/// Everybody gets one award. The state is whether it was given.
fn awards(given: Port(mode, String, Bool, Nil, Nil)) -> Awards(mode) {
  let ctx = context.rooted("award_source", codec.text) |> context.revision(1)
  let #(ctx, pay) =
    workflow.outlet(ctx, "pay", codec.pair(codec.text, codec.integer))
  let #(ctx, grant) =
    workflow.at(
      ctx,
      "grant",
      command: codec.text,
      key: fn(s) { s },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let granting =
    workflow.define(
      grant,
      given,
      decide: fn(given, _, _, _) {
        case given {
          True -> workflow.Refuse(Nil)
          False -> workflow.Owe(Nil)
        }
      },
      evolve: fn(_, _) { True },
      react: fn(s, _) { [workflow.publish(pay, #(s.command, 10))] },
    )
  let assert Ok(program) = ctx |> context.workflow(granting) |> context.build
  Awards(program:, grant:, pay:)
}

fn memory() -> Port(Memory(Set(String)), String, Bool, Nil, Nil) {
  port.memory(
    load: fn(given, recipient) { #(set.contains(given, recipient), Nil) },
    save: fn(given, s) { set.insert(given, s.command) },
  )
}

fn postgres() -> Port(Postgres, String, Bool, Nil, Nil) {
  port.postgres(
    load: fn(db, recipient) {
      use row <- result.map(port.one(db, sql.given(_, recipient)))
      #(row.given, Nil)
    },
    save: fn(db, s) { port.wrote(db, sql.give(_, s.command), rows: 1) },
  )
}

/// What an award pays is a credit at the bank.
fn pays(awards: Awards(m), bank: Bank(n)) -> Link {
  link.forward(from: awards.pay, to: bank.credit, command: fn(credit) { credit })
}

pub fn main() -> Nil {
  simulated()
  delivered()
}

type World {
  World(given: Set(String), balances: dict.Dict(String, Int))
}

/// However the deliveries are ordered, repeated or cut off after a commit, an
/// account never has more than its award, and in the end has it.
fn simulated() -> Nil {
  let awards = awards(memory())
  let assert Ok(bank) = bank.new(bank.memory())
  let balance = fn(world: World, who) {
    dict.get(world.balances, who) |> result.unwrap(0)
  }
  let people = ["ana", "bia"]
  let every = fn(world, holds, problem) {
    list.try_each(people, fn(who) {
      case holds(balance(world, who)) {
        True -> Ok(Nil)
        False -> Error(who <> problem)
      }
    })
  }
  let assert Ok(sim) =
    simulation.new(
      world: World(set.new(), dict.new()),
      contexts: [
        simulation.context(runtime.memory(awards.program, set.new()), fn(w, s) {
          World(..w, given: runtime.data(s))
        }),
        simulation.context(
          runtime.memory(bank.program, bank.no_books()),
          fn(w, s) { World(..w, balances: runtime.data(s).balances) },
        ),
      ],
      links: [pays(awards, bank)],
      calls: list.map(people, fn(who) {
        simulation.call(who, awards.grant, who)
      }),
      always: every(_, fn(balance) { balance <= 10 }, " was paid twice"),
      idle: fn(_) { Ok(Nil) },
      settled: every(_, fn(balance) { balance == 10 }, " was not paid"),
    )
  let runs =
    int.range(from: 0, to: 100, with: [], run: fn(runs, seed) {
      case simulation.explore(sim, seed, 20) {
        Ok(run) -> [run, ..runs]
        Error(failure) -> panic as schedule.show(failure)
      }
    })
  // In some of them the bank had committed before its answer was lost.
  let assert True =
    list.any(runs, fn(run) {
      use frame <- list.any(run.trace)
      use commit <- list.any(frame.commits)
      commit.context == "bank" && commit.again
    })
  io.println("Handoff in memory paid every award once across 100 schedules")
}

fn delivered() -> Nil {
  let pool = check.connect()
  let awards = awards(postgres())
  let assert Ok(bank) = bank.new(bank.postgres())
  let books = installed.open(bank.program, pool)
  let db = runtime.checked(installed.open(awards.program, pool))
  let assert Ok(#(_, runtime.Owed)) =
    runtime.submit(db, "a", awards.grant, "user")
  let assert Ok([payment]) = runtime.ready(db, 5)
  // Without a receiver nothing is delivered, and no worker starts.
  let assert Error(error.Unbound("pay")) = runtime.deliver(db, payment)
  let assert Error(_) = runtime.start(db, duration.milliseconds(10))
  // A delivery that got as far as the bank's commit and no further: the link
  // submits under this ID.
  let id = "shire:award_source:" <> runtime.id(payment)
  let assert Ok(#(_, runtime.Accepted(10))) =
    runtime.submit(books, id, bank.credit, #("user", 10))
  let assert Ok(#(_, runtime.Accepted(11))) =
    runtime.submit(books, "other", bank.credit, #("user", 1))
  let reopened = installed.open(awards.program, pool)
  let assert Ok(next) = runtime.link(reopened, pays(awards, bank), to: books)
  let assert Ok([again]) = runtime.ready(next, 1)
  let assert Ok(_) = runtime.deliver(next, again)
  let assert Ok(_) = runtime.deliver(next, again)
  let assert Ok(runtime.Reproduced) =
    runtime.replay_delivery(next, runtime.id(again))
  let assert Ok([]) = runtime.ready(next, 1)
  let assert [#("user", 11)] = dict.to_list(bank.stored(pool).balances)
  io.println(
    "Typed handoff recovered the receiver receipt without repeating the credit",
  )
}
