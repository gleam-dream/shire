//// PostgreSQL entry point: `FOLIO_SOCKET=<dir> gleam run -m ledger_postgres`
//// (see run.sh, which applies the migrations first). Opens, runs the scenario
//// and compares its audits and its book with memory, then checks the credit
//// limit under concurrency, and the duplicate-submission contract.
////
//// It does all that in two databases. In `ledger` the schema keeps the limit.
//// `unprotected` lacks the migration that does it, so there the ports alone
//// hold the limit, and two ports that forget how break it. In `ledger` the
//// same two do not.

import folio/conformance
import folio/error
import folio/port.{type Db, type Postgres, type Reading}
import folio/runtime
import gleam/dict
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, Some}
import gleam/otp/actor
import gleam/result
import gleam/string
import ledger.{type Ledger, Ports}
import ledger/memory
import ledger/moment
import ledger/policy.{
  type Book, type Invoice, type Refusal, type Standing, OverLimit, Standing,
}
import ledger/postgres
import ledger/scenario
import ledger/sql
import ledger/wire.{
  type Reopen, Cancel, Issue, IssuedWithin, OpenAccount, Pay, Released, Reopen,
  SetLimit,
}
import ledger_postgres/sql as fixture
import pog

@external(erlang, "ledger_ffi", "socket")
fn socket() -> String

fn connect(database: String) -> process.Name(pog.Message) {
  let assert True = socket() != "" as "FOLIO_SOCKET is not set"
  let name = process.new_name("ledger_pool")
  let assert Ok(actor.Started(_, _)) =
    pog.default_config(name)
    |> pog.user("folio_test")
    |> pog.database(database)
    |> pog.host(socket())
    |> pog.port(5432)
    |> pog.pool_size(16)
    |> pog.start
  name
}

/// A turn whose commit got no answer is sent again with the same ID and
/// payload, as the runtime contract asks. The store itself waits out
/// contention. Anything else is returned to the caller.
fn redeliver(
  work: fn() -> Result(a, error.Fault),
  attempts: Int,
) -> #(Result(a, error.Fault), Int) {
  case work() {
    Error(error.Uncertain) if attempts < 100 -> {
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

type Store =
  runtime.Store(Postgres)

type App =
  Ledger(Postgres)

/// An account's book, read outside any turn.
type Read =
  fn(String) -> Option(Book)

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
fn hot_account(store: Store, app: App, read: Read) -> Nil {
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
  let assert #(1000, 1000) = scenario.within_limit(read("hot"))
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
    <> " redeliveries="
    <> int.to_string(busy)
    <> " open_total=1000 limit=1000",
  )
}

/// Issues, payments, cancellations and limit cuts race on one account.
/// The open total stays within the final limit and is conserved.
fn mixed_account(store: Store, app: App, read: Read) -> Nil {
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
  let #(open, final_limit) = scenario.within_limit(read("mix"))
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
fn duplicates(store: Store, app: App, read: Read) -> Nil {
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
  let assert #(100, 100) = scenario.within_limit(read("dup"))
  io.println(
    "postgres: duplicate ID returned the original outcome; changed payload and destination were rejected with ReusedId",
  )
  racing_duplicates(store, app, read)
}

/// The same IDs submitted at the same moment from many processes.
fn racing_duplicates(store: Store, app: App, read: Read) -> Nil {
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
  let assert Some(book) = read("race")
  let assert ["P"] = dict.keys(book.payments)
  let assert #(170, 1000) = scenario.within_limit(read("race"))
  io.println(
    "postgres: 12 racing identical submissions shared one outcome; 8 racing payloads under one ID -> 1 accepted, 7 ReusedId; a racing duplicate payment ID was refused once",
  )
}

/// Money is an integer from the command to the column and back, also where a
/// float would round it: 2^53 + 1 is the first that does not fit one.
fn exact_money(store: Store, app: App, read: Read) -> Nil {
  let limit = 9_007_199_254_740_995
  let amount = 9_007_199_254_740_993
  let assert Ok(#(s, runtime.Accepted(_))) =
    runtime.submit(store, "big-open", app.credit, OpenAccount("big", limit))
  let assert Ok(#(s, runtime.Accepted(IssuedWithin(2)))) =
    runtime.submit(s, "big-1", app.invoice, Issue("big", "1", amount, 10))
  let assert Ok(#(s, runtime.Accepted(IssuedWithin(1)))) =
    runtime.submit(s, "big-2", app.invoice, Issue("big", "2", 1, 10))
  let assert Ok(#(s, runtime.Refused(OverLimit(9_007_199_254_740_994, _)))) =
    runtime.submit(s, "big-3", app.invoice, Issue("big", "3", 2, 10))
  // A limit of 2^63 does not fit its column, and the refusal is recorded.
  let past = SetLimit("big", 9_223_372_036_854_775_808)
  let assert Ok(#(s, runtime.Refused(policy.InvalidLimit))) =
    runtime.submit(s, "big-limit", app.credit, past)
  let assert Ok(Some(_)) = runtime.audit(s, "big-limit")
  let assert #(9_007_199_254_740_994, 9_007_199_254_740_995) =
    scenario.within_limit(read("big"))
  io.println(
    "postgres: money past 2^53 stayed exact, and past 2^63 was refused",
  )
}

/// Settled invoices cost a decision nothing: the open total reads the open
/// ones only, so no history is too long.
fn long_history(store: Store, app: App, read: Read, db: pog.Connection) -> Nil {
  let assert Ok(#(s, runtime.Accepted(300))) =
    runtime.submit(store, "old-open", app.credit, OpenAccount("old", 300))
  let assert Ok(pog.Returned(count: 5000, ..)) =
    fixture.add_history(db, "old", 5000)
  let assert Ok(#(s, runtime.Accepted(IssuedWithin(200)))) =
    runtime.submit(s, "old-1", app.invoice, Issue("old", "1", 100, 10))
  let assert Ok(#(_, runtime.Refused(OverLimit(100, 300)))) =
    runtime.submit(s, "old-2", app.invoice, Issue("old", "2", 201, 10))
  let assert Some(book) = read("old")
  let assert 5001 = dict.size(book.invoices)
  io.println("postgres: an account with 5000 paid invoices still issues")
}

/// A `reopen` port's load: its own invoice and the account's standing.
type Load =
  fn(Db(Reading), Reopen) -> Result(#(Option(Invoice), Standing), port.Failure)

/// The control: it does not read the open total.
fn forgetful(
  db: Db(Reading),
  c: Reopen,
) -> Result(#(Option(Invoice), Standing), port.Failure) {
  use invoice <- result.try(postgres.invoice(db, c.account, c.invoice))
  use account <- result.map(postgres.account(db, c.account))
  #(invoice, Standing(account, open: 0))
}

/// The other control: it reads the standing, but on another connection, where
/// no other turn conflicts with it.
fn outside(pool: process.Name(pog.Message)) -> Load {
  fn(db, c: Reopen) {
    use invoice <- result.try(postgres.invoice(db, c.account, c.invoice))
    let elsewhere = fn(_) {
      sql.standing(pog.named_connection(pool), c.account)
    }
    use row <- result.map(port.one(db, elsewhere))
    let account = policy.Account(row.limit_cents, row.credit_cents)
    #(invoice, Standing(Some(account), row.open_cents))
  }
}

/// The ledger with this load in its `reopen` port, on the same schema.
fn reopening(pool: process.Name(pog.Message), load: Load) -> #(Store, App) {
  let assert Ok(app) =
    ledger.new(Ports(..postgres.ports(), reopen: postgres.reopen(load)))
  let assert Ok(store) = runtime.open(app.definition, pool)
  #(store, app)
}

/// What came of the reopens and issues of `crowd`.
type Crowd {
  Crowd(accepted: Int, reopens_over: Int, issues_over: Int, open: Int)
}

/// Serially first: with the account at its limit, `reopen` must not cross
/// it. Then the account has limit 1000, 800 open and four cancelled invoices
/// of 100, and four reopens race eight issues of 100, each on an invoice of
/// its own: only 200 of headroom exists. Where every workflow loads the open
/// total, exactly two commit and the rest are `OverLimit`.
fn crowd(
  store: Store,
  app: App,
  read: Read,
  account: String,
) -> #(runtime.Outcome(Int, Refusal), Crowd) {
  let assert Ok(#(_, runtime.Accepted(1000))) =
    runtime.submit(
      store,
      account <> "-open",
      app.credit,
      OpenAccount(account, 1000),
    )
  list.each(["c1", "c2", "c3", "c4", "c5"], fn(id) {
    issued(store, app, account, id, 100)
    cancelled(store, app, account, id)
  })
  list.each(["o1", "o2", "o3", "o4", "o5", "o6", "o7", "o8"], fn(id) {
    issued(store, app, account, id, 100)
  })
  issued(store, app, account, "fill", 200)
  let assert Ok(#(_, serial)) =
    runtime.submit(
      store,
      account <> "-serial",
      app.reopen,
      Reopen(account, "c5"),
    )
  cancelled(store, app, account, "fill")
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
      |> settle("issue")
    }
  }
  let jobs =
    list.interleave([
      list.map(["c1", "c2", "c3", "c4"], reopen),
      int.range(from: 0, to: 8, with: [], run: fn(acc, i) { [issue(i), ..acc] }),
    ])
  let results = concurrently(jobs)
  let assert Some(book) = read(account)
  #(
    serial,
    Crowd(
      accepted: list.count(results, string.ends_with(_, " accepted")),
      reopens_over: list.count(results, fn(r) { r == "reopen over_limit" }),
      issues_over: list.count(results, fn(r) { r == "issue over_limit" }),
      open: policy.open_total(book),
    ),
  )
}

fn issued(store, app: App, account: String, id: String, amount: Int) -> Nil {
  let assert Ok(#(_, runtime.Accepted(IssuedWithin(_)))) =
    runtime.submit(
      store,
      account <> "-" <> id,
      app.invoice,
      Issue(account, id, amount, 1_000_000),
    )
  Nil
}

fn cancelled(store, app: App, account: String, id: String) -> Nil {
  let assert Ok(#(_, runtime.Accepted(Released(_)))) =
    runtime.submit(
      store,
      account <> "-cancel-" <> id,
      app.invoice,
      Cancel(account, id),
    )
  Nil
}

/// Name what a racing reopen or issue was answered; anything else fails.
fn settle(
  result: Result(#(Store, runtime.Outcome(a, Refusal)), error.Fault),
  kind: String,
) -> String {
  case outcome(result) {
    Ok(runtime.Accepted(_)) -> kind <> " accepted"
    Ok(runtime.Refused(OverLimit(_, 1000))) -> kind <> " over_limit"
    other -> panic as { kind <> ": " <> string.inspect(other) }
  }
}

/// A turn of the account that commits.
type Rival =
  fn(Store, App, String) -> Result(Nil, error.Fault)

/// One reopen of 100, overtaken between its load and its save by another turn
/// of the same account that commits. The account has 100 of headroom, so each
/// fits alone and the two do not fit together. Returns the open totals that
/// the reopen's loads saw, its outcome, and the account's open total and
/// limit at the end. The store is not checked, because a check loads again.
///
/// The two turns share no page of an index that both read and write, except
/// through the open total. On one page, PostgreSQL would refuse the reopen
/// even if its load read the total elsewhere. So their message IDs, and their
/// invoices, have thousands of others between them.
fn overtaken(
  pool: process.Name(pog.Message),
  load: Load,
  read: Read,
  account: String,
  rival: Rival,
) -> #(List(Int), runtime.Outcome(Int, Refusal), Int, Int) {
  let #(store, app) = reopening(pool, postgres.load_reopen)
  let assert Ok(#(_, runtime.Accepted(200))) =
    runtime.submit(
      store,
      account <> "-open",
      app.credit,
      OpenAccount(account, 200),
    )
  list.each(["a", "z"], fn(id) {
    issued(store, app, account, id, 100)
    cancelled(store, app, account, id)
  })
  issued(store, app, account, "c", 100)
  let db = pog.named_connection(pool)
  let assert Ok(pog.Returned(count: 2000, ..)) =
    fixture.add_history(db, account, 2000)
  let assert Ok(pog.Returned(count: receipts, ..)) =
    fixture.spread_journal(db, account, 100_000)
  // About 400 at each place, which is two pages.
  let assert True = receipts > 1000
  let seen = process.new_subject()
  let #(slow_store, slow) =
    reopening(pool, fn(db, c) {
      use loaded <- result.map(load(db, c))
      process.send(seen, { loaded.1 }.open)
      // The rival has one message ID, so a second load repeats nothing.
      let assert [Ok(Nil)] =
        concurrently([
          fn() { redeliver(fn() { rival(store, app, account) }, 0).0 },
        ])
      loaded
    })
  let #(result, _) =
    redeliver(
      fn() {
        runtime.submit(
          slow_store,
          account <> "-early",
          slow.reopen,
          Reopen(account, "a"),
        )
      },
      0,
    )
  let assert Ok(outcome) = outcome(result)
  let assert Some(book) = read(account)
  #(drain(seen), outcome, policy.open_total(book), book.account.limit)
}

fn drain(seen: process.Subject(a)) -> List(a) {
  case process.receive(seen, 0) {
    Ok(value) -> [value, ..drain(seen)]
    Error(Nil) -> []
  }
}

/// The three workflows that can break the limit, each as the turn that
/// overtakes the reopen: one invoice issued, the limit cut to what is owed,
/// and another invoice reopened.
fn rivals() -> List(#(String, Rival)) {
  [
    #("issue", fn(store, app: App, account) {
      let command = Issue(account, "y", 100, 1_000_000)
      runtime.submit(store, account <> "-late", app.invoice, command)
      |> accepted
    }),
    #("limit", fn(store, app: App, account) {
      let command = SetLimit(account, 100)
      runtime.submit(store, account <> "-late", app.credit, command)
      |> accepted
    }),
    #("reopen", fn(store, app: App, account) {
      let command = Reopen(account, "z")
      runtime.submit(store, account <> "-late", app.reopen, command)
      |> accepted
    }),
  ]
}

fn accepted(
  result: Result(#(Store, runtime.Outcome(a, Refusal)), error.Fault),
) -> Result(Nil, error.Fault) {
  use #(_, outcome) <- result.map(result)
  let assert runtime.Accepted(_) = outcome
  Nil
}

/// The accounts that the scheduled audit reports, with what they owe.
fn audited(db: pog.Connection) -> List(#(String, Int)) {
  let assert Ok(found) = sql.over_limit(db)
  list.map(found.rows, fn(row) { #(row.id, row.open_cents) })
}

/// The limit holds because `reopen` loads the open total too, in its turn.
fn credit_limit(
  pool: process.Name(pog.Message),
  db: pog.Connection,
  read: Read,
) -> Nil {
  let #(store, app) = reopening(pool, postgres.load_reopen)
  let #(serial, crowded) = crowd(runtime.checked(store), app, read, "crowd")
  let assert runtime.Refused(OverLimit(1000, 1000)) = serial
  let assert Crowd(accepted: 2, open: 1000, ..) = crowded
  let assert 10 = crowded.reopens_over + crowded.issues_over
  io.println(
    "postgres: 4 reopens racing 8 issues on 200 headroom -> "
    <> describe(crowded),
  )
  list.each(rivals(), fn(rival) {
    let #(kind, rival) = rival
    let account = "pair-" <> kind
    let #(seen, outcome, open, limit) =
      overtaken(pool, postgres.load_reopen, read, account, rival)
    // The first attempt saw room and was not committed; a later one saw none.
    let assert [100, _, ..] = seen
    let assert True = outcome == runtime.Refused(OverLimit(open, limit))
    let assert True = open == limit
    Nil
  })
  io.println(
    "postgres: a reopen overtaken after its load by a reopen, an issue or a limit cut ran again and was refused",
  )
  let assert [] = audited(db)
  Nil
}

/// The controls, where no constraint is behind the ports. One runs the same
/// schedules over a port that does not load the total, and breaks the limit.
/// The other loads it outside the turn, which only the overtaken reopens show.
/// The crowd held the limit over that port too in every run tried, because its
/// turns share index pages.
fn controls(
  pool: process.Name(pog.Message),
  db: pog.Connection,
  read: Read,
) -> Nil {
  let #(store, app) = reopening(pool, forgetful)
  let #(serial, crowded) =
    crowd(runtime.checked(store), app, read, "control-crowd")
  let assert runtime.Accepted(100) = serial
  let assert True = crowded.reopens_over == 0 && crowded.open > 1000
    as string.inspect(crowded)
  io.println(
    "postgres: control, a reopen port that does not read the total: the same race -> "
    <> describe(crowded),
  )
  let broken =
    list.map(rivals(), fn(rival) {
      let #(kind, rival) = rival
      let account = "control-pair-" <> kind
      let #(_, outcome, open, limit) =
        overtaken(pool, forgetful, read, account, rival)
      let assert True = outcome == runtime.Accepted(100) && open > limit
      #(account, open)
    })
  let late =
    list.map(rivals(), fn(rival) {
      let #(kind, rival) = rival
      let account = "outside-pair-" <> kind
      let #(seen, outcome, open, limit) =
        overtaken(pool, outside(pool), read, account, rival)
      // It saw room, as the real port does, and nothing refused it.
      let assert True =
        seen == [100] && outcome == runtime.Accepted(100) && open > limit
        as string.inspect(#(kind, seen, outcome, open, limit))
      #(account, open)
    })
  io.println(
    "postgres: control, a reopen port that reads the total on another connection: overtaken, it broke the limit each time",
  )
  let assert True =
    audited(db)
    == list.flatten([[#("control-crowd", crowded.open)], broken, late])
  io.println(
    "postgres: the audit query found nothing before the controls, and then their 7 accounts",
  )
}

/// The same ports where the schema keeps the limit: one after another, in the
/// crowd, and overtaken.
fn protected(
  pool: process.Name(pog.Message),
  db: pog.Connection,
  read: Read,
) -> Nil {
  let #(store, app) = reopening(pool, forgetful)
  let #(serial, crowded) = crowd(runtime.checked(store), app, read, "kept")
  // The refusal is made from what the port loaded, which was no total.
  let assert runtime.Refused(OverLimit(0, 1000)) = serial
  let assert Crowd(accepted: 2, open: 1000, ..) = crowded
    as string.inspect(crowded)
  let assert 10 = crowded.reopens_over + crowded.issues_over
  io.println(
    "postgres: the port that does not read the total, with the constraint: the same race -> "
    <> describe(crowded),
  )
  list.each(rivals(), fn(rival) {
    let #(kind, rival) = rival
    let #(_, outcome, open, limit) =
      overtaken(pool, forgetful, read, "kept-pair-" <> kind, rival)
    let assert True =
      outcome == runtime.Refused(OverLimit(0, limit)) && open == limit
      as string.inspect(#(kind, outcome, open, limit))
    // The other control meets the account's row, which its turn did not see
    // change, and so runs again and sees the total.
    let #(seen, outcome, open, limit) =
      overtaken(pool, outside(pool), read, "kept-outside-" <> kind, rival)
    let assert [100, _, ..] = seen
    let assert True =
      outcome == runtime.Refused(OverLimit(open, limit)) && open == limit
      as string.inspect(#(kind, seen, outcome, open, limit))
  })
  io.println(
    "postgres: overtaken, neither control broke the limit where the schema keeps it",
  )

  // What was refused stays refused, and the record explains itself.
  let id = "kept-pair-issue-early"
  let again = fn() {
    runtime.submit(store, id, app.reopen, Reopen("kept-pair-issue", "a"))
  }
  let assert Ok(#(_, runtime.Accepted(_))) =
    runtime.submit(store, "room", app.credit, SetLimit("kept-pair-issue", 1000))
  let assert Ok(#(_, runtime.Refused(OverLimit(0, 200)))) = again()
  let assert Ok(runtime.Reproduced) = runtime.replay(store, id)

  written(db)
  let assert [] = audited(db)
  let assert Ok(pog.Returned(rows: [], ..)) = fixture.miscounted(db)
  io.println(
    "postgres: every account's total was the sum of its open invoices, and none was over its limit",
  )
}

/// The forgetful port on both stores: one receipt, which names the constraint.
fn alike(pool: process.Name(pog.Message), read: Read) -> Nil {
  let #(store, app) = reopening(pool, forgetful)
  let forgets =
    memory.reopen(fn(books, c) {
      let standing = memory.standing(books, c.account)
      #(
        memory.invoice(books, c.account, c.invoice),
        Standing(..standing, open: 0),
      )
    })
    |> memory.within_limits
  let assert Ok(reference) =
    ledger.new(Ports(..memory.ports(), reopen: forgets))
  let model = runtime.memory(reference.definition, dict.new())
  let steps = fn(app: Ledger(mode)) {
    [
      conformance.call("alike", app.credit, OpenAccount("alike", 300)),
      conformance.call("alike-a", app.invoice, Issue("alike", "a", 200, far)),
      conformance.call("alike-cancel", app.invoice, Cancel("alike", "a")),
      conformance.call("alike-b", app.invoice, Issue("alike", "b", 200, far)),
      conformance.call("alike-reopen", app.reopen, Reopen("alike", "a")),
      // The comparison needs an empty queue, and leaves one.
      conformance.call("alike-empty", app.invoice, Cancel("alike", "b")),
    ]
  }
  let assert Ok(told) =
    conformance.run(
      postgres: conformance.side(
        runtime.checked(store),
        fn(_) { read("alike") },
        steps(app),
      ),
      memory: conformance.side(
        runtime.checked(model),
        fn(store) {
          dict.get(runtime.data(store), "alike") |> option.from_result
        },
        steps(reference),
      ),
    )
  let assert [_, _, _, _, "refused OverLimit(0, 300)", "accepted Released(200)"] =
    told
    as string.inspect(told)
  io.println(
    "postgres: memory and PostgreSQL agreed on the refusal by the constraint, and on its receipt",
  )
}

/// A due time that no run reaches.
const far = 9_000_000_000_000

/// A new writer that forgets the total, in a workflow whose decision does not
/// name the constraint either. Each store ends its turn as a fault, and the
/// comparison finds it if only one of its ports forgets.
fn careless(pool: process.Name(pog.Message), read: Read) -> Nil {
  let tables =
    port.postgres(
      load: fn(db, c: wire.InvoiceCommand) {
        use account <- result.map(postgres.account(db, c.account))
        #(option.None, Some(Standing(account, open: 0)))
      },
      save: fn(db, s) {
        let c = s.command
        let next: Invoice = s.change
        port.wrote(db, rows: 1, query: sql.put_invoice(
          _,
          c.account,
          c.invoice,
          next.amount,
          next.paid,
          next.due,
          sql.Open,
          sql.Current,
        ))
      },
    )
  let books =
    port.memory(
      load: fn(books, c: wire.InvoiceCommand) {
        let standing = memory.standing(books, c.account)
        #(option.None, Some(Standing(..standing, open: 0)))
      },
      save: fn(books, s) {
        let c = s.command
        memory.put_invoice(books, c.account, c.invoice, s.change)
      },
    )
  let assert Ok(app) = ledger.new(Ports(..postgres.ports(), invoice: tables))
  let assert Ok(store) = runtime.open(app.definition, pool)
  let model = fn(ports) {
    let assert Ok(app) = ledger.new(ports)
    #(app, runtime.memory(app.definition, dict.new()))
  }
  let kept =
    model(Ports(..memory.ports(), invoice: memory.within_limits(books)))

  // A comparison needs an empty queue. The right port takes back the invoice
  // that was issued, and with it the deadline.
  let assert Ok(right) = ledger.new(postgres.ports())
  let assert Ok(repair) = runtime.open(right.definition, pool)
  let cancel = fn(account) {
    let assert Ok(#(_, runtime.Accepted(Released(60)))) =
      runtime.submit(
        repair,
        account <> "-cancel",
        right.invoice,
        Cancel(account, "1"),
      )
    Nil
  }

  // Each store by itself.
  issues_twice(store, app, "careless")
  let assert #(60, 100) = scenario.within_limit(read("careless"))
  cancel("careless")
  issues_twice(kept.1, kept.0, "careless")

  // The new port on one side, and what the application has on the other.
  let compared = fn(account, model: #(Ledger(_), runtime.Store(_))) {
    let steps = fn(app: Ledger(mode)) {
      [
        conformance.call(account, app.credit, OpenAccount(account, 100)),
        conformance.call(account <> "-1", app.invoice, issue(account, "1")),
        conformance.call(account <> "-2", app.invoice, issue(account, "2")),
      ]
    }
    conformance.run(
      postgres: conformance.side(store, fn(_) { read(account) }, steps(app)),
      memory: conformance.side(
        model.1,
        fn(store) {
          dict.get(runtime.data(store), account) |> option.from_result
        },
        steps(model.0),
      ),
    )
  }
  let differs = fn(account, model) {
    let assert Error(difference) = compared(account, model)
    let assert True = string.contains(difference, "accounts_within_limit")
      as difference
    cancel(account)
  }
  differs("careless-tables", model(memory.ports()))
  // A memory port that was not given the rule.
  differs("careless-books", model(Ports(..memory.ports(), invoice: books)))
  io.println(
    "careless: a writer that neither reads the total nor names the constraint ended with the fault in memory and on PostgreSQL, the limit held, and the comparison found it beside the right port and beside one without the rule",
  )
}

fn issue(account: String, id: String) -> wire.InvoiceCommand {
  Issue(account, id, 60, far)
}

/// Both fit the limit alone, and not together.
fn issues_twice(store, app: Ledger(mode), account: String) -> Nil {
  let assert Ok(#(s, runtime.Accepted(100))) =
    runtime.submit(store, account, app.credit, OpenAccount(account, 100))
  let assert Ok(#(s, runtime.Accepted(_))) =
    runtime.submit(s, account <> "-1", app.invoice, issue(account, "1"))
  let assert Error(error.Constraint("accounts_within_limit")) =
    runtime.submit(s, account <> "-2", app.invoice, issue(account, "2"))
  let assert Ok(option.None) = runtime.audit(s, account <> "-2")
  Nil
}

/// Writers that are no workflows, at READ COMMITTED.
fn written(db: pog.Connection) -> Nil {
  let run = fn(statement) { pog.query(statement) |> pog.execute(db) }
  let does = fn(statement) {
    let assert Ok(_) = run(statement) as statement
    Nil
  }
  let breaks = fn(statement) {
    let assert Error(pog.ConstraintViolated(
      constraint: "accounts_within_limit",
      ..,
    )) = run(statement)
      as statement
    Nil
  }
  let invoice = fn(account, id, cents) {
    "INSERT INTO ledger.invoices VALUES ('"
    <> account
    <> "', '"
    <> id
    <> "', "
    <> int.to_string(cents)
    <> ", 0, 1, 'open', 'current')"
  }
  does("INSERT INTO ledger.accounts VALUES ('p', 200, 0), ('q', 100, 0)")
  does(invoice("p", "1", 150))
  does(invoice("q", "2", 100))
  breaks(invoice("p", "3", 51))
  breaks("UPDATE ledger.invoices SET amount_cents = 201 WHERE account_id = 'p'")
  breaks("UPDATE ledger.invoices SET account_id = 'q' WHERE account_id = 'p'")
  breaks("UPDATE ledger.accounts SET limit_cents = 149 WHERE id = 'p'")
  // Deleting makes room for the invoice that moves.
  does("DELETE FROM ledger.invoices WHERE account_id = 'q'")
  does("UPDATE ledger.accounts SET limit_cents = 150 WHERE id = 'q'")
  does("UPDATE ledger.invoices SET account_id = 'q' WHERE account_id = 'p'")
  breaks(invoice("q", "4", 1))
  does(invoice("p", "5", 200))
  does(
    "UPDATE ledger.invoices SET paid_cents = 200, status = 'paid' WHERE account_id = 'p'",
  )
  // Of ten at once for two hundred, two fit.
  let ended =
    int.range(from: 0, to: 10, with: [], run: fn(jobs, n) {
      [fn() { run(invoice("p", "at-once-" <> int.to_string(n), 100)) }, ..jobs]
    })
    |> concurrently
  let assert 2 = list.count(ended, result.is_ok)
  io.println(
    "postgres: plain statements could not pass the limit by an insert, an update, a change of account, a lower limit or ten inserts at once",
  )
}

fn describe(crowd: Crowd) -> String {
  "accepted="
  <> int.to_string(crowd.accepted)
  <> " reopens_over_limit="
  <> int.to_string(crowd.reopens_over)
  <> " issues_over_limit="
  <> int.to_string(crowd.issues_over)
  <> " open_total="
  <> int.to_string(crowd.open)
  <> " limit=1000"
}

pub fn main() -> Nil {
  io.println("without the constraint:")
  let #(pool, db, read) = connected("unprotected")
  checks(pool, db, read)
  controls(pool, db, read)
  io.println("with the constraint:")
  let #(pool, db, read) = connected("ledger")
  alike(pool, read)
  careless(pool, read)
  checks(pool, db, read)
  protected(pool, db, read)
  io.println("postgres: all checks passed")
}

fn connected(
  database: String,
) -> #(process.Name(pog.Message), pog.Connection, Read) {
  let pool = connect(database)
  let db = pog.named_connection(pool)
  let read = fn(account) {
    let assert Ok(book) = postgres.book(db, account)
    book
  }
  #(pool, db, read)
}

/// Everything that holds in both databases.
fn checks(
  pool: process.Name(pog.Message),
  db: pog.Connection,
  read: Read,
) -> Nil {
  let assert Ok(app) = ledger.new(postgres.ports())
  let assert Ok(store) = runtime.open(app.definition, pool)
  let assert Ok(reference) = ledger.new(memory.ports())
  let model = runtime.memory(reference.definition, dict.new())
  // The invoices fall due so long after the start that its commands all run
  // first, on a busy machine too.
  let assert Ok(now) = runtime.now(store) |> result.map(moment.unix)
  let base = now + 10_000
  let #(steps, outcomes) = list.unzip(scenario.steps(app, base))
  let #(same, _) = list.unzip(scenario.steps(reference, base))
  let books = fn(read) {
    list.map(scenario.books(base), fn(book) { #(book.0, read(book.0)) })
  }
  let held = fn(store) {
    use account <- books
    dict.get(runtime.data(store), account) |> option.from_result
  }
  case
    conformance.run(
      postgres: conformance.side(
        runtime.checked(store),
        fn(_) { books(read) },
        steps,
      ),
      memory: conformance.side(runtime.checked(model), held, same),
    )
  {
    Error(difference) -> panic as difference
    Ok(told) -> {
      let assert True = told == outcomes as string.inspect(told)
    }
  }
  let assert True = books(read) == scenario.books(base)
  io.println(
    "postgres: memory and PostgreSQL agreed after each of "
    <> int.to_string(list.length(steps))
    <> " steps, in receipts, books and deadlines, and refused the same numbers and sums past their column",
  )
  // A second handle from a fresh definition opens the same schema.
  let assert Ok(again) = ledger.new(postgres.ports())
  let assert Ok(reopened) = runtime.open(again.definition, pool)
  let reopened = runtime.checked(reopened)
  // Recorded decisions reproduce under the current rules.
  list.each(scenario.recorded, fn(id) {
    let assert Ok(runtime.Reproduced) = runtime.replay(reopened, id) as id
  })
  hot_account(reopened, again, read)
  mixed_account(reopened, again, read)
  duplicates(reopened, again, read)
  exact_money(reopened, again, read)
  long_history(reopened, again, read, db)
  credit_limit(pool, db, read)
}
