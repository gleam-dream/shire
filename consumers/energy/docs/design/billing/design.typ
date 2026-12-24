#import "../.render/designlib.typ": *
#let title = [Billing]

#let account = workflow(
  id: "account", title: "Account", key: (at: "household"),
  overview: [Records which tariff a household has from which month on, and has the bills from then on priced again.],
  commands: ((id: "tariff-started", from: "contracts"),),
  states: (),
  rules: (
    (on: "tariff-started", when: [no tariff starts in that month yet], change: [the tariff and its prices], react: ("reprice",)),
  ),
  refusals: (
    (id: "invalid-month", when: [the tariff would start out of range]),
    (id: "invalid-tariff", when: [a price is negative or too large]),
    (id: "already-started", when: [a tariff starts in that month already]),
  ),
  saves: ("periods",), facts: ("bills",),
  effects: ((send: "reprice", to: "bill"),),
  invariants: ([A tariff that has started is never taken back.],),
  verification: [`gleam test`], paths: (),
)

#let debt = workflow(
  id: "debt", title: "Debt", key: (at: "household"),
  overview: [Answers whether a household owes anything that is past due, less its credits. It changes nothing.],
  commands: ((id: "ask-debt", from: "contracts", answer: [clear, small, or large]),),
  states: (),
  rules: ((on: "ask-debt"),),
  refusals: (), saves: (), facts: ("bills", "lines", "payments"), effects: (),
  invariants: ([A bill that is within its time or in dispute adds nothing to a debt.],),
  verification: [`gleam test`], paths: (),
)

#let bill = workflow(
  id: "bill", title: "Bill", key: (under: ("household", "month")),
  overview: [Holds a household's bill for a month. It waits for a use and a tariff, which come in any order. What changes afterwards adds a line and alters none.],
  commands: (
    (id: "heard", from: "metering"),
    (id: "reprice", from: "account"),
    (id: "pay", from: "bank"),
    (id: "dispute", from: "household"),
    (id: "answered", from: "metering"),
    (id: "fall-due", from: "bill"),
  ),
  states: ("none", "waiting", "issued", "overdue", "disputed", "paid"), initial: "none", ends: (),
  rules: (
    (from: ("none", "waiting"), on: "heard", when: [newer, no tariff yet], change: [the use], to: "waiting"),
    (from: ("none", "waiting"), on: "heard", when: [newer, and the month costs something], change: [the use and the first line], to: "issued", react: ("letter", "fall due")),
    (from: ("none", "waiting"), on: "heard", when: [newer, and the month costs nothing], change: [the use and the first line], to: "paid", react: ("letter",)),
    (from: "waiting", on: "reprice", when: [the month costs something], change: [the first line], to: "issued", react: ("letter", "fall due")),
    (from: "waiting", on: "reprice", when: [the month costs nothing], change: [the first line], to: "paid", react: ("letter",)),
    (from: ("issued", "overdue", "paid"), on: "heard", when: [newer, another price, something is owed], change: [the use and a line], to: "issued", react: ("letter", "fall due")),
    (from: ("issued", "overdue", "paid"), on: "heard", when: [newer, another price, nothing is owed], change: [the use and a line], to: "paid", react: ("letter",)),
    (from: ("issued", "overdue", "paid"), on: "reprice", when: [another price, something is owed], change: [a line], to: "issued", react: ("letter", "fall due")),
    (from: ("issued", "overdue", "paid"), on: "reprice", when: [another price, nothing is owed], change: [a line], to: "paid", react: ("letter",)),
    (from: ("issued", "overdue"), on: "pay", when: [it is just what is owed], change: [the payment], to: "paid"),
    (from: ("issued", "overdue"), on: "pay", when: [it is more than is owed], change: [the payment, and a credit], to: "paid", react: ("letter",)),
    (from: ("issued", "overdue"), on: "dispute", to: "disputed", react: ("doubt",)),
    (from: "issued", on: "heard", when: [newer, the same price], change: [the use], to: "issued"),
    (from: "issued", on: "pay", when: [something is still owed], change: [the payment], to: "issued"),
    (from: "issued", on: "fall-due", to: "overdue", react: ("payment-overdue",)),
    (from: "overdue", on: "heard", when: [newer, the same price], change: [the use], to: "overdue"),
    (from: "overdue", on: "pay", when: [something is still owed], change: [the payment], to: "overdue"),
    (from: "disputed", on: "heard", when: [newer, the same price], change: [the use], to: "disputed"),
    (from: "disputed", on: "heard", when: [newer, another price], change: [the use and a line], to: "disputed", react: ("letter",)),
    (from: "disputed", on: "reprice", when: [another price], change: [a line], to: "disputed", react: ("letter",)),
    (from: "disputed", on: "pay", when: [it leaves no credit], change: [the payment], to: "disputed"),
    (from: "disputed", on: "pay", when: [it leaves a credit], change: [the payment, and the credit], to: "disputed", react: ("letter",)),
    (from: "disputed", on: "answered", when: [something is owed], change: [a new time to pay], to: "issued", react: ("fall due",)),
    (from: "disputed", on: "answered", when: [nothing is owed], to: "paid"),
    (from: "paid", on: "heard", when: [newer, the same price], change: [the use], to: "paid"),
    (from: "paid", on: "pay", change: [the payment, a credit], to: "paid", react: ("letter",)),
  ),
  refusals: (
    (id: "invalid-month", when: [it is out of range]),
    (id: "invalid-use", when: [an amount is negative or too large]),
    (id: "invalid-payment", when: [it is zero, negative, or too large]),
    (id: "outdated", when: [this version or a later one was heard before]),
    (id: "unchanged", when: [the month costs what it did]),
    (id: "not-billed", when: [the month has no bill yet]),
    (id: "not-open", when: [it is paid or disputed]),
    (id: "not-disputed", when: [nobody waits for an answer]),
    (id: "known-reference", when: [the bank's reference was recorded before, for this bill or another]),
  ),
  saves: ("bills", "lines", "payments"), facts: ("periods",),
  effects: (
    (publish: "letter", to: "post"),
    (publish: "doubt", to: "metering"),
    (announce: "payment-overdue", key: [household, month, and due time]),
    (arm: "fall due", command: "fall-due", due: [14 days after the household is asked to pay]),
  ),
  invariants: (
    [The lines add up to the price of the use and the tariff we know.],
    [A letter goes out for each new line, and for a credit that grew.],
    [A bill in dispute asks metering once.],
  ),
  verification: [`gleam test`], paths: (),
)

#let closing = workflow(
  id: "billing-closing", title: "Closing", key: (at: "household"),
  overview: [Deletes everything the context holds about a household.],
  commands: ((id: "close-household", from: "clerk"),),
  states: (),
  rules: ((on: "close-household", change: [every row of the household, deleted]),),
  refusals: (), saves: ("periods", "bills", "lines", "payments"), facts: (), effects: (),
  invariants: (), verification: [`gleam test`], paths: (),
)

#let body = [
  #bounded-context(
    id: "billing", title: "Billing context",
    overview: [Knows what a household owes for each month, and whether it is late.],
    root: "household",
    outside: (
      (id: "household", role: [Disputes a bill.]),
      (id: "clerk", role: [Closes households.]),
      (id: "bank", role: [Reports each payment under a reference of its own.]),
      (id: "metering", role: [Says what was used, and whether a disputed month is right.]),
      (id: "contracts", role: [Says which tariff starts, and asks for debts.]),
      (id: "post", role: [Sends letters.]),
    ),
    data: (
      (id: "periods", key: ("household", "from_month"), holds: [The tariff from that month on, with its prices]),
      (id: "bills", key: ("household", "month"), holds: [The use, its version, the stage, and when it is due],
        refers: ((to: "periods", cardinality: "0..n : 0..1", on: ("household", "month ≥ from_month"), by: "query"),)),
      (id: "lines", key: ("household", "month", "number"), holds: [What one version and tariff add to the price],
        refers: ((to: "bills", cardinality: "0..n : 1", on: ("household", "month"), by: "foreign-key"),)),
      (id: "payments", key: ("reference",), holds: [An amount paid for one bill],
        refers: ((to: "bills", cardinality: "0..n : 1", on: ("household", "month"), by: "foreign-key"),)),
    ),
    shared-rules: (
      (rule: [One tariff starts in a month.], over: ("periods",), enforcement: "mechanism", by: [primary key `periods_one_a_month`]),
      (rule: [A bill is priced by the latest tariff that started by its month.], over: ("periods", "bills", "lines"), enforcement: "partial", by: [`account` has every bill from that month on priced again]),
      (rule: [A payment is recorded once.], over: ("payments",), enforcement: "mechanism", by: [primary key `payments_reference_once`]),
    ),
    workflows: (account, debt, closing, bill),
    verification: [`gleam test`, and `billing_postgres` compares the two stores], paths: ("billing",),
  )
]
