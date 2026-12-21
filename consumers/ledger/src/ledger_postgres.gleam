//// PostgreSQL entry point: `FOLIO_SOCKET=<dir> gleam run -m ledger_postgres`
//// (see run.sh). Migrates, opens, runs the scenario and compares its audit
//// with memory, then checks the credit limit under concurrent issuing and
//// the duplicate-submission contract.

import folio/error
import folio/port
import folio/runtime
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{Some}
import gleam/otp/actor
import gleam/string
import ledger.{type Ledger}
import ledger/policy.{type Refusal, OverLimit}
import ledger/scenario
import ledger/wire.{
  Cancel, Issue, IssuedWithin, OpenAccount, Pay, Released, Reopen, SetLimit,
}
import pog

@external(erlang, "ledger_ffi", "socket")
fn socket() -> String

fn connect() -> process.Name(pog.Message) {
  let assert True = socket() != "" as "FOLIO_SOCKET is not set"
  let name = process.new_name("ledger_pool")
  let assert Ok(actor.Started(_, _)) =
    pog.default_config(name)
    |> pog.user("folio_test")
    |> pog.database("postgres")
    |> pog.host(socket())
    |> pog.port(5432)
    |> pog.pool_size(16)
    |> pog.start
  name
}

/// Busy and Uncertain are redelivered with the same ID and payload, as the
/// runtime contract asks. Anything else is returned to the caller.
fn redeliver(
  work: fn() -> Result(a, error.Fault),
  attempts: Int,
) -> #(Result(a, error.Fault), Int) {
  case work() {
    Error(error.Busy) | Error(error.Uncertain) if attempts < 100 -> {
      process.sleep(1 + int.random(5 + attempts))
      redeliver(work, attempts + 1)
    }
    other -> #(other, attempts)
  }
}

fn concurrently(jobs: List(fn() -> a)) -> List(a) {
  list.map(jobs, fn(job) {
    let reply = process.new_subject()
    process.spawn(fn() { process.send(reply, job()) })
    reply
  })
  |> list.map(fn(reply) {
    let assert Ok(value) = process.receive(reply, 120_000)
    value
  })
}

type Kind {
  Issued(Int)
  PaidOff(Int)
  Cancelled(Int)
  Limit(Int)
  Refused(Refusal)
}

fn classify(
  label: String,
  result: Result(#(runtime.Store(m), runtime.Outcome(a, Refusal)), error.Fault),
  accept: fn(a) -> Kind,
) -> Kind {
  case outcome(result) {
    Ok(runtime.Accepted(answer)) -> accept(answer)
    Ok(runtime.Refused(reason)) -> Refused(reason)
    other ->
      panic as {
        label <> " is not a business outcome: " <> string.inspect(other)
      }
  }
}

fn outcome(
  result: Result(#(runtime.Store(m), runtime.Outcome(a, r)), error.Fault),
) -> Result(runtime.Outcome(a, r), error.Fault) {
  case result {
    Ok(#(_, outcome)) -> Ok(outcome)
    Error(fault) -> Error(fault)
  }
}

fn count(kinds: List(Kind), keep: fn(Kind) -> Bool) -> Int {
  list.count(kinds, keep)
}

/// Many processes issue 100 against one account with limit 1000 at once.
/// Exactly ten may commit and every other answer is a typed OverLimit.
fn hot_account(store: runtime.Store(port.Postgres), app: Ledger(mode)) -> Nil {
  let assert Ok(#(_, runtime.Accepted(1000))) =
    runtime.submit(store, "hot-open", app.credit, OpenAccount("hot", 1000))
  let n = 48
  let jobs =
    int.range(from: 0, to: n, with: [], run: fn(acc, i) {
      let id = "hot-" <> int.to_string(i)
      let command = Issue("hot", int.to_string(i), 100, 1_000_000)
      [
        fn() {
          let #(result, busy) =
            redeliver(
              fn() { runtime.submit(store, id, app.invoice, command) },
              0,
            )
          #(id, command, result, busy)
        },
        ..acc
      ]
    })
  let results = concurrently(jobs)
  let kinds =
    list.map(results, fn(r) {
      classify(r.0, r.2, fn(answer) {
        let assert IssuedWithin(_) = answer
        Issued(100)
      })
    })
  let accepted = count(kinds, fn(k) { k == Issued(100) })
  let over =
    count(kinds, fn(k) {
      case k {
        Refused(OverLimit(_, 1000)) -> True
        _ -> False
      }
    })
  let busy = int.sum(list.map(results, fn(r) { r.3 }))
  let assert True = accepted == 10 && over == n - 10
    as { "accepted " <> int.to_string(accepted) }
  let assert #(1000, 1000) = scenario.within_limit(store, app, "hot")
  // Resubmitting each ID afterwards returns its original outcome.
  list.each(results, fn(r) {
    let assert True =
      outcome(runtime.submit(store, r.0, app.invoice, r.1)) == outcome(r.2)
  })
  io.println(
    "postgres: "
    <> int.to_string(n)
    <> " concurrent issues -> accepted="
    <> int.to_string(accepted)
    <> " over_limit="
    <> int.to_string(over)
    <> " busy_redeliveries="
    <> int.to_string(busy)
    <> " open_total=1000 limit=1000",
  )
}

/// Issues, payments, cancellations and limit cuts race on one account.
/// The open total stays within the final limit and is conserved.
fn mixed_account(
  store: runtime.Store(port.Postgres),
  app: Ledger(mode),
) -> Nil {
  let assert Ok(#(store, runtime.Accepted(1000))) =
    runtime.submit(store, "mix-open", app.credit, OpenAccount("mix", 1000))
  let seeded = ["s0", "s1", "s2", "s3", "s4", "s5"]
  list.each(seeded, fn(i) {
    let assert Ok(#(_, runtime.Accepted(_))) =
      runtime.submit(store, "mix-" <> i, app.invoice, Issue("mix", i, 100, 50))
  })
  let issue = fn(i: Int) {
    fn() {
      let id = "mix-new-" <> int.to_string(i)
      let #(r, _) =
        redeliver(
          fn() {
            runtime.submit(store, id, app.invoice, Issue("mix", id, 100, 60))
          },
          0,
        )
      classify(id, r, fn(_) { Issued(100) })
    }
  }
  let pay = fn(i: String) {
    fn() {
      let #(r, _) =
        redeliver(
          fn() {
            runtime.submit(
              store,
              "mix-pay-" <> i,
              app.payment,
              Pay("mix", i, "p-" <> i, 100),
            )
          },
          0,
        )
      classify(i, r, fn(receipt: wire.Receipt) { PaidOff(receipt.applied) })
    }
  }
  let cancel = fn(i: String) {
    fn() {
      let #(r, _) =
        redeliver(
          fn() {
            runtime.submit(
              store,
              "mix-cancel-" <> i,
              app.invoice,
              Cancel("mix", i),
            )
          },
          0,
        )
      classify(i, r, fn(answer) {
        let assert wire.Released(n) = answer
        Cancelled(n)
      })
    }
  }
  let limit = fn(n: Int) {
    fn() {
      let #(r, _) =
        redeliver(
          fn() {
            runtime.submit(
              store,
              "mix-limit-" <> int.to_string(n),
              app.credit,
              SetLimit("mix", n),
            )
          },
          0,
        )
      classify("limit", r, fn(_) { Limit(n) })
    }
  }
  let jobs =
    list.flatten([
      int.range(from: 0, to: 24, with: [], run: fn(acc, i) { [issue(i), ..acc] }),
      [pay("s0"), pay("s1"), pay("s2")],
      [cancel("s3"), cancel("s4")],
      [limit(800), limit(1200), limit(700)],
    ])
  let kinds = concurrently(jobs)
  let issued = count(kinds, fn(k) { k == Issued(100) })
  let paid =
    int.sum(
      list.map(kinds, fn(k) {
        case k {
          PaidOff(n) -> n
          _ -> 0
        }
      }),
    )
  let cancelled =
    int.sum(
      list.map(kinds, fn(k) {
        case k {
          Cancelled(n) -> n
          _ -> 0
        }
      }),
    )
  let refused =
    count(kinds, fn(k) {
      case k {
        Refused(_) -> True
        _ -> False
      }
    })
  let #(open, final_limit) = scenario.within_limit(store, app, "mix")
  let assert True = open == 600 + 100 * issued - paid - cancelled
    as "open total is not conserved"
  io.println(
    "postgres: mixed race -> issued="
    <> int.to_string(issued)
    <> " paid="
    <> int.to_string(paid)
    <> " cancelled="
    <> int.to_string(cancelled)
    <> " refused="
    <> int.to_string(refused)
    <> " open_total="
    <> int.to_string(open)
    <> " limit="
    <> int.to_string(final_limit),
  )
}

/// Same ID and payload returns the original outcome, even after the facts
/// changed; same ID with another payload or destination is rejected.
fn duplicates(store: runtime.Store(port.Postgres), app: Ledger(mode)) -> Nil {
  let assert Ok(#(s, runtime.Accepted(100))) =
    runtime.submit(store, "dup-open", app.credit, OpenAccount("dup", 100))
  let first = Issue("dup", "1", 100, 10)
  let original = runtime.submit(s, "dup-1", app.invoice, first)
  let assert Ok(#(s, runtime.Accepted(IssuedWithin(0)))) = original
  let assert Ok(#(s, runtime.Refused(OverLimit(100, 100)))) =
    runtime.submit(s, "dup-2", app.invoice, Issue("dup", "2", 1, 10))
  // A later retry of the first ID would now be over the limit if decided
  // again; it returns the recorded acceptance instead.
  let assert True =
    outcome(runtime.submit(s, "dup-1", app.invoice, first)) == outcome(original)
  let assert Error(error.ReusedId) =
    runtime.submit(s, "dup-1", app.invoice, Issue("dup", "1", 50, 10))
  let assert Error(error.ReusedId) =
    runtime.submit(s, "dup-1", app.credit, SetLimit("dup", 500))
  let assert #(100, 100) = scenario.within_limit(s, app, "dup")
  io.println(
    "postgres: duplicate ID returned the original outcome; changed payload and destination were rejected with ReusedId",
  )
  racing_duplicates(store, app)
}

/// The same IDs submitted at the same moment from many processes.
fn racing_duplicates(
  store: runtime.Store(port.Postgres),
  app: Ledger(mode),
) -> Nil {
  let assert Ok(#(_, runtime.Accepted(1000))) =
    runtime.submit(store, "race-open", app.credit, OpenAccount("race", 1000))
  // Identical envelopes: one decision, one row, one answer for everybody.
  let same =
    concurrently(list.repeat(
      fn() {
        redeliver(
          fn() {
            runtime.submit(
              store,
              "race-same",
              app.invoice,
              Issue("race", "same", 100, 10),
            )
          },
          0,
        ).0
        |> outcome
      },
      12,
    ))
  let assert [Ok(runtime.Accepted(IssuedWithin(900))) as first, ..rest] = same
  let assert True = list.all(rest, fn(r) { r == first })
  // One ID, different payloads on different instances: one wins.
  let different =
    concurrently(
      int.range(from: 0, to: 8, with: [], run: fn(acc, i) {
        [
          fn() {
            redeliver(
              fn() {
                runtime.submit(
                  store,
                  "race-diff",
                  app.invoice,
                  Issue("race", "d" <> int.to_string(i), 10, 10),
                )
              },
              0,
            ).0
            |> outcome
          },
          ..acc
        ]
      }),
    )
  let winners =
    list.count(different, fn(r) { r == Ok(runtime.Accepted(IssuedWithin(890))) })
  let reused = list.count(different, fn(r) { r == Error(error.ReusedId) })
  let assert True = winners == 1 && reused == 7 as string.inspect(different)
  // One payment ID on two invoices under different message IDs: one row.
  let assert Ok(#(_, runtime.Accepted(_))) =
    runtime.submit(
      store,
      "race-inv-2",
      app.invoice,
      Issue("race", "two", 100, 10),
    )
  let payments =
    concurrently([
      fn() {
        redeliver(
          fn() {
            runtime.submit(
              store,
              "race-pay-a",
              app.payment,
              Pay("race", "same", "P", 40),
            )
          },
          0,
        ).0
        |> outcome
      },
      fn() {
        redeliver(
          fn() {
            runtime.submit(
              store,
              "race-pay-b",
              app.payment,
              Pay("race", "two", "P", 40),
            )
          },
          0,
        ).0
        |> outcome
      },
    ])
  let assert True =
    list.count(payments, fn(r) {
      case r {
        Ok(runtime.Accepted(_)) -> True
        _ -> False
      }
    })
    == 1
    as string.inspect(payments)
  let assert True =
    list.count(payments, fn(r) {
      r == Ok(runtime.Refused(policy.DuplicatePayment))
    })
    == 1
    as string.inspect(payments)
  let assert Ok([#("P", _)]) = runtime.inspect(store, app.payments("race"))
  let assert #(170, 1000) = scenario.within_limit(store, app, "race")
  io.println(
    "postgres: 12 racing identical submissions shared one outcome; 8 racing payloads under one ID -> 1 accepted, 7 ReusedId; a racing duplicate payment ID was refused once",
  )
}

/// The negative control on PostgreSQL. Serially, a forgetful reopen at the
/// limit must be refused. Then the account has limit 1000, 800 open and
/// four cancelled invoices of 100, and four forgetful reopens race
/// eight issues of 100: only 200 of headroom exists. With the invariant
/// exactly two turns commit and the total ends at the limit; every reopen
/// that does not fit is an InvariantViolation, every issue that does not
/// fit a typed OverLimit. Without it the reopens never check and all
/// commit, so the same race ends over the limit.
fn forgetful(
  store: runtime.Store(port.Postgres),
  app: Ledger(mode),
  tag: String,
) -> #(#(Int, Int), Int, Int, Int, Int) {
  let account = "fg-" <> tag
  let assert Ok(#(_, runtime.Accepted(1000))) =
    runtime.submit(
      store,
      account <> "-open",
      app.credit,
      OpenAccount(account, 1000),
    )
  let seed = fn(id: String, cancel: Bool) {
    let assert Ok(#(_, runtime.Accepted(IssuedWithin(_)))) =
      runtime.submit(
        store,
        account <> "-" <> id,
        app.invoice,
        Issue(account, id, 100, 1_000_000),
      )
    case cancel {
      False -> Nil
      True -> {
        let assert Ok(#(_, runtime.Accepted(Released(100)))) =
          runtime.submit(
            store,
            account <> "-cancel-" <> id,
            app.invoice,
            Cancel(account, id),
          )
        Nil
      }
    }
  }
  list.each(["c1", "c2", "c3", "c4", "c5"], seed(_, True))
  list.each(["o1", "o2", "o3", "o4", "o5", "o6", "o7", "o8"], seed(_, False))
  // Serially first: at the limit, a reopen would cross it.
  let assert Ok(#(_, runtime.Accepted(IssuedWithin(0)))) =
    runtime.submit(
      store,
      account <> "-fill",
      app.invoice,
      Issue(account, "fill", 200, 1_000_000),
    )
  let serial =
    outcome(runtime.submit(
      store,
      account <> "-serial",
      app.reopen,
      Reopen(account, "c5"),
    ))
  let serial_open = scenario.open_total(store, app, account)
  let serial_breach = case serial {
    Ok(runtime.InvariantViolation("credit_limit")) -> 1
    Ok(runtime.Accepted(100)) -> 0
    other -> panic as string.inspect(other)
  }
  let assert Ok(#(_, runtime.Accepted(Released(200)))) =
    runtime.submit(
      store,
      account <> "-unfill",
      app.invoice,
      Cancel(account, "fill"),
    )
  let reopen = fn(id: String) {
    fn() {
      redeliver(
        fn() {
          runtime.submit(
            store,
            account <> "-reopen-" <> id,
            app.reopen,
            Reopen(account, id),
          )
        },
        0,
      ).0
      |> outcome
      |> settle("reopen")
    }
  }
  let issue = fn(i: Int) {
    fn() {
      let id = "n" <> int.to_string(i)
      redeliver(
        fn() {
          runtime.submit(
            store,
            account <> "-issue-" <> id,
            app.invoice,
            Issue(account, id, 100, 1_000_000),
          )
        },
        0,
      ).0
      |> outcome
      |> settle("issue")
    }
  }
  let jobs =
    list.interleave([
      list.map(["c1", "c2", "c3", "c4"], reopen),
      int.range(from: 0, to: 8, with: [], run: fn(acc, i) { [issue(i), ..acc] }),
    ])
  let results = concurrently(jobs)
  let accepted = list.count(results, string.ends_with(_, " accepted"))
  let violations = list.count(results, fn(r) { r == "reopen violation" })
  let over = list.count(results, fn(r) { r == "issue over_limit" })
  let assert True = accepted + violations + over == 12
    as string.inspect(results)
  let open = scenario.open_total(store, app, account)
  #(#(serial_breach, serial_open), accepted, violations, over, open)
}

/// Name what a racing reopen or issue was answered; anything else fails.
fn settle(
  result: Result(runtime.Outcome(a, Refusal), error.Fault),
  kind: String,
) -> String {
  case result {
    Ok(runtime.Accepted(_)) -> kind <> " accepted"
    Ok(runtime.InvariantViolation("credit_limit")) -> kind <> " violation"
    Ok(runtime.Refused(OverLimit(_, 1000))) -> kind <> " over_limit"
    other -> panic as { kind <> ": " <> string.inspect(other) }
  }
}

fn negative_control(
  store: runtime.Store(port.Postgres),
  app: Ledger(mode),
  plain: runtime.Store(port.Postgres),
  control: Ledger(mode),
) -> Nil {
  let #(serial, accepted, violations, over, open) =
    forgetful(store, app, "guarded")
  let assert True = serial == #(1, 1000) && accepted == 2 && open == 1000
    as string.inspect(#(serial, accepted, violations, over, open))
  // Nothing else may refuse a reopen: each one that lost is a violation.
  let assert True = violations + over == 10
  let assert #(1000, 1000) = scenario.within_limit(store, app, "fg-guarded")
  io.println(
    "postgres: invariant: serial forgetful reopen -> InvariantViolation(credit_limit); 4 reopens racing 8 issues on 200 headroom -> accepted="
    <> int.to_string(accepted)
    <> " invariant_violation="
    <> int.to_string(violations)
    <> " over_limit="
    <> int.to_string(over)
    <> " open_total="
    <> int.to_string(open)
    <> " limit=1000",
  )
  let #(serial, accepted, violations, over, open) =
    forgetful(plain, control, "control")
  let assert True = serial == #(0, 1100) && violations == 0 && open > 1000
    as string.inspect(#(serial, accepted, violations, over, open))
  io.println(
    "postgres: control without the invariant: serial forgetful reopen accepted (open_total=1100 limit=1000); same race -> accepted="
    <> int.to_string(accepted)
    <> " over_limit="
    <> int.to_string(over)
    <> " open_total="
    <> int.to_string(open)
    <> " limit=1000",
  )
}

pub fn main() -> Nil {
  let pool = connect()
  let assert Ok(app) = ledger.new("ledger")
  let assert Ok(Nil) = runtime.migrate(app.definition, pool)
  let assert Ok(Nil) = runtime.migrate(app.definition, pool)
  let assert Ok(store) = runtime.open(app.definition, pool)
  // The invoices fall due a second after the scenario starts, so its
  // business turns all run first; memory runs it from the same base.
  let assert Ok(now) = runtime.now(store)
  let base = now + 1000
  let pg = scenario.run(store, app, base, scenario.database())
  let assert Ok(reference) = ledger.new("ledger")
  let mem =
    scenario.run(
      runtime.memory(reference.definition, Nil),
      reference,
      base,
      scenario.memory(),
    )
  // Only the turn time differs: PostgreSQL stamps its own.
  let untimed = fn(audit) {
    let assert Ok(Some(audit)) = audit
    runtime.Audit(..audit, time: 0)
  }
  list.each(["inv-1", "inv-3", "lower", "p-2", "cancel-3", "early"], fn(id) {
    let assert True =
      untimed(runtime.audit(pg, id)) == untimed(runtime.audit(mem, id))
      as id
  })
  io.println("postgres: scenario passed and audits matched memory")
  // A second handle from a fresh definition opens the same schema.
  let assert Ok(again) = ledger.new("ledger")
  let assert Ok(reopened) = runtime.open(again.definition, pool)
  let assert Ok(runtime.Reproduced) = runtime.replay(reopened, "p-2")
  hot_account(reopened, again)
  mixed_account(reopened, again)
  duplicates(reopened, again)
  let assert Ok(control) = ledger.without_invariant("ledger_control")
  let assert Ok(Nil) = runtime.migrate(control.definition, pool)
  let assert Ok(plain) = runtime.open(control.definition, pool)
  negative_control(reopened, again, plain, control)
  io.println("postgres: all checks passed")
}
