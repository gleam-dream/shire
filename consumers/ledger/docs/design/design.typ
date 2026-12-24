#import ".render/designlib.typ": *

#let title = [Ledger]

#let credit = workflow(
  id: "credit", title: "Credit", key: (at: "account"),
  overview: [Opens an account and changes its credit limit.],
  commands: (
    (id: "open-account", from: "clerk", answer: [the limit]),
    (id: "set-limit", from: "clerk", answer: [what is left under the new limit]),
  ),
  states: (),
  rules: (
    (on: "open-account", when: [the account does not exist, and the limit is valid], change: [the account, without credit]),
    (on: "set-limit", when: [the account owes no more than the new limit], change: [the limit]),
  ),
  refusals: (
    (id: "invalid-limit", when: [it is negative or too large]),
    (id: "account-exists", when: [the ID is taken]),
    (id: "unknown-account", when: [there is no account to change the limit of]),
    (id: "over-limit", when: [the account owes more than the new limit already]),
  ),
  saves: ("accounts",), facts: ("invoices",), effects: (),
  invariants: ([A new limit leaves the credit as it is.],),
  verification: [`ledger_postgres`: a limit is cut while an invoice is being reopened], paths: (),
)

#let invoice = workflow(
  id: "invoice", title: "Invoice", key: (under: ("account", "invoice")),
  overview: [Issues an invoice within the credit limit, and cancels one that nobody has paid anything of.],
  commands: (
    (id: "issue", from: "clerk", answer: [what is left under the limit]),
    (id: "cancel", from: "clerk", answer: [the amount that is no longer owed]),
  ),
  states: (),
  rules: (
    (on: "issue", when: [the ID is new, and the account stays within its limit], change: [the invoice, open and current], react: ("due",)),
    (on: "cancel", when: [it is open, and nothing is paid], change: [the invoice, cancelled]),
  ),
  refusals: (
    (id: "invalid-amount", when: [the amount is zero, negative, or too large, or the due time is negative or too large]),
    (id: "unknown-account", when: [nobody opened the account that the invoice is for]),
    (id: "invoice-exists", when: [the account has an invoice with this ID, whatever became of it]),
    (id: "over-limit", when: [with this invoice the account would owe more than its limit]),
    (id: "unknown-invoice", when: [there is nothing to cancel]),
    (id: "not-open", when: [the invoice to cancel is paid, or cancelled already]),
    (id: "partially-paid", when: [a part of it is paid]),
  ),
  saves: ("invoices",), facts: ("accounts",),
  effects: ((arm: "due", command: "remind", to: "collection", due: [at the due time]),),
  invariants: (
    [A cancellation takes the deadline back.],
    [The amount and the due time of an invoice never change.],
  ),
  verification: [`ledger_postgres`: 48 invoices are issued at once, and ten fit the limit], paths: (),
)

#let payment = workflow(
  id: "payment", title: "Payment", key: (under: ("account", "invoice")),
  overview: [Records a payment for an open invoice, and keeps what is more than it owes as credit of the account.],
  commands: ((id: "pay", from: "bank", answer: [what the invoice took, what became credit, and whether the invoice is paid]),),
  states: (),
  rules: (
    (on: "pay", when: [it is less than the invoice owes], change: [the payment, and what is paid]),
    (on: "pay", when: [it covers what the invoice owes], change: [the payment, the invoice as paid, and a credit if it was more]),
  ),
  refusals: (
    (id: "invalid-amount", when: [it is zero, negative, or too large, or the credit would become too large]),
    (id: "unknown-account", when: [the payment names an account that nobody opened]),
    (id: "duplicate-payment", when: [the account has a payment with this ID, for this invoice or another]),
    (id: "unknown-invoice", when: [the account has no such invoice to pay]),
    (id: "not-open", when: [the invoice was paid or cancelled before the payment came]),
  ),
  saves: ("accounts", "invoices", "payments"), facts: (), effects: (),
  invariants: ([A paid invoice keeps its deadlines. `collection` refuses them when they come.],),
  verification: [`ledger_postgres`: one payment ID is used for two invoices at once], paths: (),
)

#let collection = workflow(
  id: "collection", title: "Collection", key: (under: ("account", "invoice")),
  overview: [Moves an open invoice to reminded at its due time, and then to overdue. Nothing is sent to the customer.],
  commands: (
    (id: "remind", from: ("invoice", "reopen"), answer: [reminded]),
    (id: "mark-overdue", from: ("collection", "reopen"), answer: [overdue]),
  ),
  states: ("current", "reminded", "overdue"), initial: "current", ends: ("overdue",),
  rules: (
    (from: "current", on: "remind", when: [the invoice is open, and its due time has come], to: "reminded", react: ("overdue",)),
    (from: "reminded", on: "mark-overdue", when: [the invoice is open, and its due time was at least 1 second ago], to: "overdue"),
  ),
  refusals: (
    (id: "unknown-invoice", when: [the invoice does not exist, or was deleted with its account]),
    (id: "settled", when: [the invoice is paid or cancelled]),
    (id: "out-of-step", when: [the time has not come, or the stage is another one]),
  ),
  saves: ("invoices",), facts: (),
  effects: ((arm: "overdue", command: "mark-overdue", due: [1 second after the due time]),),
  invariants: (
    [The time is checked again, because anyone who has the address can send a step.],
    [Nothing takes the deadline back: it comes for a paid or cancelled invoice too, and is refused.],
  ),
  verification: [`ledger/scenario`, on both stores: early, settled, and doubled steps], paths: (),
)

#let reopen = workflow(
  id: "reopen", title: "Reopen", key: (under: ("account", "invoice")),
  overview: [Opens a cancelled invoice again, under the same rule as a new one, and has collection go on from the stage it was at.],
  commands: ((id: "reopen", from: "clerk", answer: [the amount that is owed again]),),
  states: (),
  rules: (
    (on: "reopen", when: [cancelled, within the limit, and current], change: [the invoice, open], react: ("collect",)),
    (on: "reopen", when: [cancelled, within the limit, and reminded], change: [the invoice, open], react: ("collect",)),
    (on: "reopen", when: [cancelled, within the limit, and overdue], change: [the invoice, open]),
  ),
  refusals: (
    (id: "unknown-invoice", when: [there is nothing to reopen]),
    (id: "unknown-account", when: [the invoice has no account, which the tables rule out]),
    (id: "not-cancelled", when: [it is open or paid]),
    (id: "over-limit", when: [with the reopened invoice the account would owe more than its limit]),
  ),
  saves: ("invoices",), facts: ("accounts",),
  effects: ((arm: "collect", command: ("remind", "mark-overdue"), to: "collection", due: [at the due time, or 1 second after it when it was reminded]),),
  invariants: (
    [This deadline is not the one of `invoice`: a later cancellation cannot take it back, and `collection` refuses the step while the invoice is cancelled.],
    [If the constraint on the limit stops the save, that is the refusal `over-limit` too.],
  ),
  verification: [`ledger_postgres`: four reopen and eight issue at once, and two fit the limit], paths: (),
)

#let closing = workflow(
  id: "closing", title: "Closing", key: (at: "account"),
  overview: [Deletes an account that owes nothing, with its invoices and payments.],
  commands: ((id: "close", from: "clerk"),),
  states: (),
  rules: ((on: "close", when: [the account owes nothing], change: [every row of the account, deleted]),),
  refusals: (
    (id: "unknown-account", when: [there is no account to delete]),
    (id: "over-limit", when: [an invoice is open: the limit is taken as zero]),
  ),
  saves: ("accounts", "invoices", "payments"), facts: (), effects: (),
  invariants: ([Credit does not keep an account from being deleted. It goes with it.],),
  verification: [`ledger_erasure`, and `ledger/scenario` for the refusals], paths: (),
)

#let body = [
  A company's customers have accounts with a credit limit. It issues invoices to
  them, records what they pay, and follows up what is late. One context does
  this. Six workflows write its three tables, and one rule spans them: an account
  never owes more than its limit.

  #section(title: "Foundation", lead: "What the ledger promises.", body: [
    #goal(title: "Nobody owes more than their limit")[
      The open invoices of an account never add up to more than its credit limit,
      whoever issues, reopens, or changes the limit at the same moment.
    ]
    #no-goal(title: "A product")[
      Nobody signs in, and no reminder leaves the ledger. The code does not say
      who sends a command: clerk and bank are the words of this design.
    ]
    #invariant(title: "The limit holds for every writer", enforcement: "mechanism")[
      A trigger counts what an account owes, and a constraint holds that to the
      limit, also for a writer that forgets to look.
    ]
    #principle(title: "The workflow answers, the database guarantees")[
      A workflow loads the open total and refuses with the numbers. The
      constraint is behind it.
    ]
  ])

  #section(title: "Context", lead: "Everything is rooted on the account.", body: [
    #bounded-context(
      id: "ledger", title: "Ledger context",
      overview: [Knows what each account may owe, what it owes, and how far the collection of each invoice has gone.],
      root: "account",
      outside: (
        (id: "clerk", role: [Opens and closes accounts, sets limits, and issues, cancels, and reopens invoices.]),
        (id: "bank", role: [Reports payments, each under an ID.]),
      ),
      data: (
        (id: "accounts", key: ("account",), holds: [The limit, the credit, and what it owes, which only a trigger writes]),
        (id: "invoices", key: ("account", "invoice"), holds: [The amount, what is paid, when it is due, its status, and its stage],
          refers: ((to: "accounts", cardinality: "0..n : 1", on: ("account",), by: "foreign-key"),)),
        (id: "payments", key: ("account", "payment"), holds: [The invoice, the amount, and the part that the invoice took],
          refers: ((to: "invoices", cardinality: "0..n : 1", on: ("account", "invoice"), by: "foreign-key"),)),
      ),
      shared-rules: (
        (rule: [An account owes no more than its limit.], over: ("accounts", "invoices"), enforcement: "mechanism", by: [constraint `accounts_within_limit`, over a total that the trigger `keep_open_total` counts; `credit`, `invoice`, and `reopen` refuse first]),
        (rule: [An invoice is paid exactly when its whole amount is paid, and a cancelled one has no payment.], over: ("invoices",), enforcement: "mechanism", by: [two `CHECK`s on the table]),
        (rule: [A payment is recorded once in an account, for an invoice of that account.], over: ("payments", "invoices"), enforcement: "mechanism", by: [the primary key, and a foreign key]),
        (rule: [An account that owes something is not deleted.], over: ("accounts", "invoices", "payments"), enforcement: "partial", by: [`closing` loads the open total and refuses]),
      ),
      workflows: (credit, closing, invoice, payment, collection, reopen),
      verification: [`consumers/ledger/run.sh`: both stores compared, races at the limit with and without the trigger, and an erasure], paths: ("src",),
    )[
      The keys are named by what they mean. In the tables an account is `id` in
      `accounts` and `account_id` elsewhere, an invoice is `id` or `invoice_id`,
      and a payment is `id`.

      No single workflow has the whole life of an invoice, so each of them draws
      no states of it. Together they make this:

      #state-machine(
        states: ("none", "open", "paid", "cancelled"),
        transitions: (
          ("none", "open", "issue"),
          ("open", "paid", "pay"),
          ("open", "cancelled", "cancel"),
          ("cancelled", "open", "reopen"),
        ),
        initial: "none",
        accepting: ("paid",),
      )
    ]
  ])
]
