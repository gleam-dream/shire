//// Invoices, payments and a title editor. A customer's balance is the total
//// of its open invoices, a rule over many rows that every issue and payment
//// keeps in the customer's own row. PostgreSQL keeps customers and invoices
//// in two tables of the application's own: `priv/migrations` creates them,
//// and each query is a file in `billing/sql/`.

import adversity_support as support
import billing/sql
import folio/codec.{type Codec}
import folio/conformance.{type Step}
import folio/context
import folio/error
import folio/port.{
  type Db, type Failure, type Memory, type Port, type Postgres, type Writing,
}
import folio/runtime
import folio/schedule.{type Run, Submit}
import folio/simulation.{type Simulation}
import folio/workflow.{type Address, Accept, Refuse}
import gleam/dict.{type Dict}
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import installed
import pog

pub type Status {
  Open
  Paid
}

pub type Line {
  Line(title: String, cents: Int, status: Status)
}

/// What an issue or a payment changes: the customer's balance, and one
/// invoice.
pub type Account {
  Account(balance: Int, invoice: Option(Line))
}

/// The customer, then the invoice, its title and its amount.
pub type Issue =
  #(String, #(String, #(String, Int)))

/// The customer and the invoice.
pub type Payment =
  #(String, String)

/// The customer, then the invoice and its new title.
pub type Rename =
  #(String, #(String, String))

pub type Billing(mode) {
  Billing(
    program: context.Definition(mode),
    issue: Address(Issue, Int, String),
    pay: Address(Payment, #(String, Int), String),
    rename: Address(Rename, Bool, String),
  )
}

pub type Ports(mode) {
  Ports(
    /// The change is the new invoice.
    issue: Port(mode, Issue, Account, Nil, Line),
    /// The change is the amount paid.
    pay: Port(mode, Payment, Account, Nil, Int),
    /// The change is the new title.
    rename: Port(mode, Rename, Option(Line), Nil, String),
  )
}

fn line() -> Codec(Line) {
  let status = codec.enum([#("open", Open), #("paid", Paid)])
  codec.pair(codec.text, codec.pair(codec.integer, status))
  |> codec.map(
    format: "line-v1",
    into: fn(line: Line) { #(line.title, #(line.cents, line.status)) },
    from: fn(parts) {
      let #(title, #(cents, status)) = parts
      Ok(Line(title, cents, status))
    },
  )
}

fn account() -> Codec(Account) {
  codec.pair(codec.integer, codec.option(line()))
  |> codec.map(
    format: "account-v1",
    into: fn(account: Account) { #(account.balance, account.invoice) },
    from: fn(parts) { Ok(Account(parts.0, parts.1)) },
  )
}

pub fn new(ports: Ports(mode)) -> Result(Billing(mode), context.Problem) {
  let ctx = context.rooted("billing", codec.text) |> context.revision(1)
  let pair = codec.pair(codec.text, codec.text)
  let amount = codec.pair(codec.text, codec.integer)
  let #(ctx, issue) =
    workflow.at(
      ctx,
      "issue",
      key: fn(c: Issue) { c.0 },
      command: codec.pair(codec.text, codec.pair(codec.text, amount)),
      answer: codec.integer,
      refusal: codec.text,
    )
  let #(ctx, pay) =
    workflow.under(
      ctx,
      "collect",
      part: codec.text,
      key: fn(c: Payment) { c },
      command: pair,
      answer: amount,
      refusal: codec.text,
    )
  let #(ctx, rename) =
    workflow.under(
      ctx,
      "edit",
      part: codec.text,
      key: fn(c: Rename) { #(c.0, c.1.0) },
      command: codec.pair(codec.text, pair),
      answer: codec.boolean,
      refusal: codec.text,
    )
  let issuing =
    workflow.define(
      issue,
      ports.issue |> port.recorded(state: account(), facts: codec.unit),
      decide: fn(account: Account, _, c: Issue, _) {
        let #(_, #(_, #(title, cents))) = c
        case account.invoice {
          Some(_) -> Refuse("duplicate")
          None if cents <= 0 -> Refuse("invalid amount")
          None -> Accept(account.balance + cents, Line(title, cents, Open))
        }
      },
      evolve: fn(account, line) {
        Account(account.balance + line.cents, Some(line))
      },
      react: fn(_, _) { [] },
    )
  let collecting =
    workflow.define(
      pay,
      ports.pay |> port.recorded(state: account(), facts: codec.unit),
      decide: fn(account: Account, _, _, _) {
        case account.invoice {
          None -> Refuse("missing")
          Some(Line(status: Paid, ..)) -> Refuse("already paid")
          Some(Line(title:, cents:, ..)) ->
            Accept(#(title, account.balance - cents), cents)
        }
      },
      evolve: fn(account, cents) {
        Account(
          account.balance - cents,
          option.map(account.invoice, fn(line) { Line(..line, status: Paid) }),
        )
      },
      react: fn(_, _) { [] },
    )
  let editing =
    workflow.define(
      rename,
      ports.rename
        |> port.recorded(state: codec.option(line()), facts: codec.unit),
      decide: fn(line, _, c: Rename, _) {
        case line {
          None -> Refuse("missing")
          Some(Line(status:, ..)) -> Accept(status == Paid, c.1.1)
        }
      },
      evolve: fn(line, title) {
        option.map(line, fn(line) { Line(..line, title:) })
      },
      react: fn(_, _) { [] },
    )
  use program <- result.map(
    ctx
    |> context.workflow(issuing)
    |> context.workflow(collecting)
    |> context.workflow(editing)
    |> context.build,
  )
  Billing(program, issue, pay, rename)
}

// --- memory ----------------------------------------------------------------

/// Balances by customer, and lines by customer and invoice.
pub type Books {
  Books(balances: Dict(String, Int), invoices: Dict(#(String, String), Line))
}

pub fn no_books() -> Books {
  Books(balances: dict.new(), invoices: dict.new())
}

fn find(books: Books, customer: String, id: String) -> Account {
  Account(
    balance: dict.get(books.balances, customer) |> result.unwrap(0),
    invoice: dict.get(books.invoices, #(customer, id)) |> option.from_result,
  )
}

fn enter(
  invoices: Dict(#(String, String), Line),
  customer: String,
  id: String,
  line: Option(Line),
) -> Dict(#(String, String), Line) {
  case line {
    Some(line) -> dict.insert(invoices, #(customer, id), line)
    None -> dict.delete(invoices, #(customer, id))
  }
}

fn keep(books: Books, customer: String, id: String, after: Account) -> Books {
  Books(
    balances: dict.insert(books.balances, customer, after.balance),
    invoices: enter(books.invoices, customer, id, after.invoice),
  )
}

pub fn memory() -> Ports(Memory(Books)) {
  Ports(
    issue: port.memory(
      load: fn(books, c: Issue) { #(find(books, c.0, c.1.0), Nil) },
      save: fn(books, s) { keep(books, s.command.0, s.command.1.0, s.after) },
    ),
    pay: port.memory(
      load: fn(books, c: Payment) { #(find(books, c.0, c.1), Nil) },
      save: fn(books, s) { keep(books, s.command.0, s.command.1, s.after) },
    ),
    rename: port.memory(
      load: fn(books, c: Rename) { #(find(books, c.0, c.1.0).invoice, Nil) },
      save: fn(books: Books, s) {
        let #(customer, #(id, _)) = s.command
        Books(..books, invoices: enter(books.invoices, customer, id, s.after))
      },
    ),
  )
}

// --- PostgreSQL ------------------------------------------------------------

fn to_line(title: String, cents: Int, paid: Bool) -> Line {
  Line(title:, cents:, status: case paid {
    True -> Paid
    False -> Open
  })
}

fn invoice(
  db: Db(access),
  customer: String,
  id: String,
) -> Result(Option(Line), Failure) {
  use row <- result.map(port.optional(db, sql.invoice(_, customer, id)))
  use row <- option.map(row)
  to_line(row.title, row.cents, row.paid)
}

fn read(
  db: Db(access),
  customer: String,
  id: String,
) -> Result(#(Account, Nil), Failure) {
  use balance <- result.try(port.optional(db, sql.balance(_, customer)))
  use invoice <- result.map(invoice(db, customer, id))
  let balance = case balance {
    Some(row) -> row.balance_cents
    None -> 0
  }
  #(Account(balance:, invoice:), Nil)
}

fn put_balance(
  db: Db(Writing),
  customer: String,
  balance: Int,
) -> Result(Nil, Failure) {
  port.wrote(db, sql.put_balance(_, customer, balance), rows: 1)
}

/// Every save writes the customer before the invoice, and only the columns
/// that its workflow changes.
pub fn postgres() -> Ports(Postgres) {
  Ports(
    issue: port.postgres(
      load: fn(db, c: Issue) { read(db, c.0, c.1.0) },
      save: fn(db, s) {
        let #(customer, #(id, _)) = s.command
        let Line(title:, cents:, ..) = s.change
        use _ <- result.try(put_balance(db, customer, s.after.balance))
        port.wrote(db, sql.add_invoice(_, customer, id, title, cents), rows: 1)
      },
    ),
    pay: port.postgres(
      load: fn(db, c: Payment) { read(db, c.0, c.1) },
      save: fn(db, s) {
        use _ <- result.try(put_balance(db, s.command.0, s.after.balance))
        port.wrote(db, sql.settle_invoice(_, s.command.0, s.command.1), rows: 1)
      },
    ),
    rename: port.postgres(
      load: fn(db, c: Rename) {
        use line <- result.map(invoice(db, c.0, c.1.0))
        #(line, Nil)
      },
      save: fn(db, s) {
        let #(customer, #(id, _)) = s.command
        port.wrote(db, sql.retitle_invoice(_, customer, id, s.change), rows: 1)
      },
    ),
  )
}

/// Everything the tables hold, outside any turn.
pub fn stored(pool: process.Name(pog.Message)) -> Books {
  let db = pog.named_connection(pool)
  let assert Ok(customers) = sql.customers(db)
  let assert Ok(invoices) = sql.invoices(db)
  Books(
    balances: dict.from_list(
      list.map(customers.rows, fn(row) { #(row.id, row.balance_cents) }),
    ),
    invoices: dict.from_list(
      list.map(invoices.rows, fn(row) {
        #(#(row.customer_id, row.id), to_line(row.title, row.cents, row.paid))
      }),
    ),
  )
}

/// The audit of the rule: the customers whose balance is not the total of
/// their open invoices.
fn unbalanced(pool: process.Name(pog.Message)) -> List(String) {
  let assert Ok(found) = sql.unbalanced(pog.named_connection(pool))
  list.map(found.rows, fn(row) { row.id })
}

// --- one scenario for both -------------------------------------------------

pub fn scenario(start: runtime.Store(m), a: Billing(m)) -> runtime.Store(m) {
  let start = runtime.checked(start)
  let cmd = #("acme", #("one", #("first", 120)))
  let assert Ok(#(s, runtime.Refused("missing"))) =
    runtime.submit(start, "absent", a.pay, #("acme", "one"))
  let assert Ok(#(s, runtime.Accepted(120))) =
    runtime.submit(s, "first", a.issue, cmd)
  let assert Ok(#(s, runtime.Accepted(150))) =
    runtime.submit(s, "second", a.issue, #("acme", #("two", #("next", 30))))
  let assert Ok(#(s, runtime.Accepted(5))) =
    runtime.submit(s, "other", a.issue, #(
      "other",
      #("one", #("independent", 5)),
    ))
  let assert Ok(#(s, runtime.Refused("duplicate"))) =
    runtime.submit(s, "dupe", a.issue, cmd)
  let assert Ok(#(s, runtime.Accepted(False))) =
    runtime.submit(s, "title", a.rename, #("acme", #("one", "Fatura 'α'")))
  let assert Ok(#(s, runtime.Accepted(#("Fatura 'α'", 30)))) =
    runtime.submit(s, "payment", a.pay, #("acme", "one"))
  let assert Ok(#(s, runtime.Refused("already paid"))) =
    runtime.submit(s, "later", a.pay, #("acme", "one"))
  let assert Ok(#(s, runtime.Accepted(True))) =
    runtime.submit(s, "change", a.rename, #("acme", #("one", "amended")))
  let assert Ok(#(s, runtime.Accepted(#("Fatura 'α'", 30)))) =
    runtime.submit(s, "payment", a.pay, #("acme", "one"))
  let assert Ok(#(s, runtime.Accepted(#("independent", 0)))) =
    runtime.submit(s, "other_pay", a.pay, #("other", "one"))
  let assert Ok(#(s, runtime.Refused("missing"))) =
    runtime.submit(s, "absent", a.pay, #("acme", "one"))
  list.each(["absent", "first", "payment", "change", "dupe"], fn(id) {
    let assert Ok(runtime.Reproduced) = runtime.replay(s, id)
    Nil
  })
  s
}

// --- the same schedules on both --------------------------------------------

const seeds = 200

type Call {
  Issuing(Issue)
  Paying(Payment)
  Renaming(Rename)
}

/// Each seed has a customer and message IDs of its own.
fn calls(seed: Int) -> List(#(String, Call)) {
  let seed = int.to_string(seed)
  let c = "c" <> seed
  [
    #("issue", Issuing(#(c, #("1", #("a", 50))))),
    #("issue2", Issuing(#(c, #("2", #("b", 70))))),
    #("pay", Paying(#(c, "1"))),
    #("rename", Renaming(#(c, #("1", "Fatura 'α'")))),
    #("again", Paying(#(c, "1"))),
  ]
  |> list.map(fn(call) { #(call.0 <> "-" <> seed, call.1) })
}

fn called(a: Billing(m), call: #(String, Call)) -> simulation.Call {
  case call.1 {
    Issuing(c) -> simulation.call(call.0, a.issue, c)
    Paying(c) -> simulation.call(call.0, a.pay, c)
    Renaming(c) -> simulation.call(call.0, a.rename, c)
  }
}

/// Every balance is the total of the customer's open invoices.
fn balanced(books: Books) -> Result(Nil, String) {
  use #(customer, balance) <- list.try_each(dict.to_list(books.balances))
  let open =
    dict.filter(books.invoices, fn(id, line) {
      id.0 == customer && line.status == Open
    })
    |> dict.values
    |> list.map(fn(line) { line.cents })
    |> int.sum
  case balance == open {
    True -> Ok(Nil)
    False -> Error("the balance of " <> customer <> " is not its open total")
  }
}

/// One seed's calls in memory. The world is the store, for its receipts.
fn simulated(
  ports: Ports(Memory(Books)),
  seed: Int,
) -> Simulation(runtime.Store(Memory(Books))) {
  let assert Ok(a) = new(ports)
  let start = runtime.memory(a.program, no_books()) |> runtime.checked
  let anything = fn(_) { Ok(Nil) }
  let assert Ok(sim) =
    simulation.new(
      world: start,
      contexts: [simulation.context(start, fn(_, store) { store })],
      links: [],
      calls: list.map(calls(seed), called(a, _)),
      always: fn(store) { balanced(runtime.data(store)) },
      idle: anything,
      settled: anything,
    )
  sim
}

/// Explore one seed's calls in memory, and run its schedule again on a fresh
/// store.
fn explored(seed: Int) -> Run(runtime.Store(Memory(Books))) {
  case simulation.explore(simulated(memory(), seed), seed, 60) {
    Error(failure) -> panic as schedule.show(failure)
    Ok(run) -> {
      let assert Ok(again) =
        simulation.run(simulated(memory(), seed), run.schedule)
      let assert True = run.trace == again.trace
      run
    }
  }
}

/// Submit what each schedule kept, in its order, to both stores, and compare
/// them after each command.
pub fn agreement(pool: process.Name(pog.Message)) -> Nil {
  installed.emptied(pool, "billing")
  let kept = {
    use seed <- list.flat_map(support.range(0, seeds - 1))
    let commands = calls(seed)
    use frame <- list.filter_map(explored(seed).trace)
    case frame.action {
      Submit(id) -> list.find(commands, fn(call) { call.0 == id })
      _ -> Error(Nil)
    }
  }
  let assert Ok(a) = new(postgres())
  let assert Ok(b) = new(memory())
  let told =
    conformance.run(
      postgres: conformance.side(
        installed.open(a.program, pool) |> runtime.checked,
        fn(_) { stored(pool) },
        steps(a, kept),
      ),
      memory: conformance.side(
        runtime.memory(b.program, no_books()) |> runtime.checked,
        runtime.data,
        steps(b, kept),
      ),
    )
  case told {
    Error(difference) -> panic as difference
    Ok(_) ->
      io.println(
        "Memory and PostgreSQL billing left the same receipts and rows after each of "
        <> int.to_string(list.length(kept))
        <> " commands of "
        <> int.to_string(seeds)
        <> " schedules, but for one balance past its column",
      )
  }
  let assert [] = unbalanced(pool)
  Nil
}

fn steps(a: Billing(mode), kept: List(#(String, Call))) -> List(Step) {
  let kept = {
    use #(id, call) <- list.map(kept)
    case call {
      Issuing(c) -> conformance.call(id, a.issue, c)
      Paying(c) -> conformance.call(id, a.pay, c)
      Renaming(c) -> conformance.call(id, a.rename, c)
    }
  }
  // Each amount fits its column, and the balance of both does not.
  let issue = fn(id, cents) {
    conformance.call(id, a.issue, #("rich", #(id, #("vast", cents))))
  }
  list.append(kept, [
    issue("most", 9_223_372_036_854_775_807),
    issue("more", 1)
      |> conformance.only_postgres(fails: error.Port(
        "a parameter does not fit int8",
      )),
  ])
}

fn send(
  db: runtime.Store(m),
  a: Billing(m),
  id: String,
  call: Call,
) -> Result(Nil, error.Fault) {
  case call {
    Issuing(c) -> runtime.submit(db, id, a.issue, c) |> result.replace(Nil)
    Paying(c) -> runtime.submit(db, id, a.pay, c) |> result.replace(Nil)
    Renaming(c) -> runtime.submit(db, id, a.rename, c) |> result.replace(Nil)
  }
}

// --- the balance under concurrency -----------------------------------------

/// Payments, renames and new invoices of one customer at once. Each payment
/// is an instance of its own, so only PostgreSQL keeps two of them from
/// writing the same balance. The control is a payment that forgets the
/// balance: the audit finds it, and so does a checked store.
pub fn totals(pool: process.Name(pog.Message)) -> Nil {
  let assert [] = burst(pool, postgres())
  let assert 1000 = dict.get(stored(pool).balances, "c") |> result.unwrap(0)
  let forgetful =
    Ports(
      ..postgres(),
      pay: port.postgres(
        load: fn(db, c: Payment) { read(db, c.0, c.1) },
        save: fn(db, s) {
          port.wrote(
            db,
            sql.settle_invoice(_, s.command.0, s.command.1),
            rows: 1,
          )
        },
      ),
    )
  let assert ["c"] = burst(pool, forgetful)
  let assert Ok(a) = new(forgetful)
  let db = installed.open(a.program, pool) |> runtime.checked
  let assert Error(error.Port(_)) =
    runtime.submit(db, "checked", a.pay, #("c", "new-0"))
  io.println(
    "Concurrent payments and issues kept a customer's balance, and the audit found a payment that forgot it",
  )
}

/// The customers left out of balance. The four new invoices stay open, at
/// 250 cents each.
fn burst(
  pool: process.Name(pog.Message),
  ports: Ports(Postgres),
) -> List(String) {
  let assert Ok(a) = new(ports)
  installed.emptied(pool, "billing")
  let db = installed.open(a.program, pool)
  let settled = fn(id, call) {
    support.settle(fn() { send(db, a, id, call) }, 40, support.Contention)
  }
  let first = support.repeat(12, fn(i) { "old-" <> int.to_string(i) })
  list.each(first, fn(id) {
    let assert Ok(Nil) =
      settled("issue-" <> id, Issuing(#("c", #(id, #("old", 100)))))
  })
  let assert [] = unbalanced(pool)
  let jobs =
    list.flat_map(first, fn(id) {
      [
        #("pay-" <> id, Paying(#("c", id))),
        #("rename-" <> id, Renaming(#("c", #(id, "new")))),
      ]
    })
    |> list.append(
      support.repeat(4, fn(i) {
        let id = "new-" <> int.to_string(i)
        #("issue-" <> id, Issuing(#("c", #(id, #("new", 250)))))
      }),
    )
  support.concurrent(
    list.map(jobs, fn(job) { fn() { settled(job.0, job.1) } }),
    30_000,
  )
  |> list.each(fn(answer) {
    let assert Ok(Nil) = answer
  })
  list.each(jobs, fn(job) {
    let assert Ok(Some(runtime.Audit(
      recorded: runtime.Recorded(_, runtime.Accepted(_)),
      ..,
    ))) = runtime.audit(db, job.0)
  })
  let lines = dict.values(stored(pool).invoices)
  let assert True =
    list.count(lines, fn(line) { line == Line("new", 100, Paid) }) == 12
  let assert True =
    list.count(lines, fn(line) { line == Line("new", 250, Open) }) == 4
  unbalanced(pool)
}

pub fn main() -> Nil {
  let assert Ok(a) = new(memory())
  let _ = scenario(runtime.memory(a.program, no_books()), a)
  list.each(support.range(0, seeds - 1), explored)
  io.println(
    "Balances matched the open invoices across "
    <> int.to_string(seeds)
    <> " schedules, which ran again on fresh stores",
  )
}
