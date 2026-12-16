//// The reference flow put together: its contexts in one plan, started on
//// a backend of the rig with a manual clock, with the fakes of the
//// outside, and the verbs a test drives it by. Every storage goes through
//// `flow/switch`, so a test can take a context down or break its state.

import canton.{type Answer}
import canton/backend.{type Backend}
import canton/contract
import canton/memory
import canton/postgres
import canton/system.{type Context, type Handle, type Plan, type System}
import canton/work
import canton/workflow.{type Run}
import flow/credit
import flow/invariants.{Scope}
import flow/ledger
import flow/notifier
import flow/numbers
import flow/order
import flow/outside
import flow/payment
import flow/points
import flow/state
import flow/switch
import gleam/dynamic
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/time/duration.{type Duration}
import gleam/time/timestamp
import pog
import support/origin.{type Origin}
import support/reads
import support/rig.{type Rig}

pub type Handles {
  Handles(
    orders: Handle(
      Run(order.State, order.Signal),
      order.Command,
      order.Signal,
      Nil,
      order.Refusal,
    ),
    numbers: Handle(
      numbers.State,
      numbers.Command,
      Nil,
      numbers.Answer,
      numbers.Refusal,
    ),
    credit: Handle(
      credit.State,
      credit.Command,
      credit.Signal,
      Nil,
      credit.Refusal,
    ),
    payment: Handle(
      payment.State,
      payment.Command,
      payment.Signal,
      Nil,
      payment.Refusal,
    ),
    ledger: Handle(ledger.State, ledger.Command, ledger.Signal, Nil, Nil),
    notifier: Handle(
      Run(notifier.State, notifier.Signal),
      notifier.Command,
      notifier.Signal,
      Nil,
      notifier.Refusal,
    ),
    points: Option(
      Handle(points.State, points.Command, points.Signal, Nil, Nil),
    ),
  )
}

/// One running copy of the flow.
pub type App {
  App(
    tag: String,
    rig: Rig,
    clock: memory.Clock,
    backend: Backend,
    plan: Plan(Origin),
    handles: Handles,
    system: System(Origin),
    orders: invariants.Orders,
    numbers: Context(
      numbers.State,
      numbers.Command,
      Nil,
      numbers.Answer,
      numbers.Refusal,
      Origin,
    ),
    credit: Context(
      credit.State,
      credit.Command,
      credit.Signal,
      Nil,
      credit.Refusal,
      Origin,
    ),
    payment: Context(
      payment.State,
      payment.Command,
      payment.Signal,
      Nil,
      payment.Refusal,
      Origin,
    ),
    ledger: Context(
      ledger.State,
      ledger.Command,
      ledger.Signal,
      Nil,
      Nil,
      Origin,
    ),
    notifier: Context(
      Run(notifier.State, notifier.Signal),
      notifier.Command,
      notifier.Signal,
      Nil,
      notifier.Refusal,
      Origin,
    ),
    points: Option(
      Context(points.State, points.Command, points.Signal, Nil, Nil, Origin),
    ),
  )
}

/// How long a hold lasts before it expires.
pub const hold_minutes = 30

pub fn options() -> system.Options {
  system.Options(
    ..system.defaults(),
    max_attempts: 3,
    pause: duration.seconds(1),
    longest_pause: duration.seconds(30),
    claim: duration.seconds(1),
  )
}

pub fn t0() -> timestamp.Timestamp {
  timestamp.from_unix_seconds(1_000_000)
}

/// The flow's plan, every storage of the rig behind a switch under `tag`.
pub fn plan(
  rig: Rig,
  tag: String,
  with_points: Bool,
) -> #(Plan(Origin), Handles) {
  plan_holding(rig, tag, with_points, duration.minutes(hold_minutes))
}

/// The same, with holds that last `hold_for`.
pub fn plan_holding(
  rig: Rig,
  tag: String,
  with_points: Bool,
  hold_for: Duration,
) -> #(Plan(Origin), Handles) {
  plan_issuing(rig, tag, with_points, hold_for, outside.issuer_does(tag))
}

/// The same, with the issuer performed by `issuer`.
pub fn plan_issuing(
  rig: Rig,
  tag: String,
  with_points: Bool,
  hold_for: Duration,
  issuer: fn(contract.Id, outside.Issue) ->
    system.Performed(outside.Issued, Nil),
) -> #(Plan(Origin), Handles) {
  let #(plan, orders) =
    system.plan(origins: origin.codec())
    |> system.add(
      order.definition(switch.wrap(
        rig.storage(rig, order.initial()),
        tag,
        "orders",
      )),
    )
  let #(plan, numbers) =
    system.add(
      plan,
      numbers.definition(switch.wrap(
        rig.storage(rig, numbers.initial()),
        tag,
        "numbers",
      )),
    )
  let #(plan, credit) =
    system.add(
      plan,
      credit.definition(
        hold_for,
        switch.wrap(rig.storage(rig, credit.initial()), tag, "credit"),
      ),
    )
  let #(plan, payment) =
    system.add(
      plan,
      payment.definition(
        hold_for,
        switch.wrap(rig.storage(rig, payment.initial()), tag, "payment"),
      ),
    )
  let #(plan, ledger) =
    system.add(
      plan,
      ledger.definition(switch.wrap(
        rig.storage(rig, ledger.initial()),
        tag,
        "ledger",
      )),
    )
  let #(plan, notifier) =
    system.add(
      plan,
      notifier.definition(switch.wrap(
        rig.storage(rig, notifier.initial()),
        tag,
        "notifier",
      )),
    )
  let plan =
    plan
    |> system.performs(outside.model(), with: outside.model_says(tag))
    |> system.performs(outside.issuer(), with: issuer)
    |> system.performs(outside.provider(), with: outside.provider_does(tag))
  let handles =
    Handles(
      orders:,
      numbers:,
      credit:,
      payment:,
      ledger:,
      notifier:,
      points: None,
    )
  case with_points {
    False -> #(plan, handles)
    True -> add_points(rig, tag, plan, handles)
  }
}

/// The plan grown by the points listener.
pub fn add_points(
  rig: Rig,
  tag: String,
  plan: Plan(Origin),
  handles: Handles,
) -> #(Plan(Origin), Handles) {
  let #(plan, points) =
    system.add(
      plan,
      points.definition(switch.wrap(
        rig.storage(rig, points.initial()),
        tag,
        "points",
      )),
    )
  #(plan, Handles(..handles, points: Some(points)))
}

/// A fresh flow on a fresh backend of the rig, with the points listener.
pub fn new(rig: Rig) -> App {
  new_with(rig, True)
}

pub fn new_with(rig: Rig, with_points: Bool) -> App {
  let tag = "app" <> int.to_string(state.unique())
  let clock = memory.clock(at: t0())
  let backend = rig.backend(rig, clock)
  let #(plan, handles) = plan(rig, tag, with_points)
  start(tag, rig, clock, backend, plan, handles)
}

/// Start `plan` on `backend`: a first start, a restart, or another copy.
pub fn start(tag, rig, clock, backend, plan, handles: Handles) -> App {
  let assert Ok(app) = try_start(tag, rig, clock, backend, plan, handles)
  app
}

/// As `start`, or the problems that kept the system from starting.
pub fn try_start(
  tag,
  rig,
  clock,
  backend,
  plan,
  handles: Handles,
) -> Result(App, List(system.Problem)) {
  use started <- result.map(system.start_with(
    plan,
    on: backend,
    options: options(),
  ))
  App(
    tag:,
    rig:,
    clock:,
    backend:,
    plan:,
    handles:,
    system: started,
    orders: get(started, handles.orders),
    numbers: get(started, handles.numbers),
    credit: get(started, handles.credit),
    payment: get(started, handles.payment),
    ledger: get(started, handles.ledger),
    notifier: get(started, handles.notifier),
    points: option.map(handles.points, get(started, _)),
  )
}

/// The same flow started again on the same backend: a crash and restart,
/// or a second copy running beside the first.
pub fn restart(app: App) -> App {
  // The copy that died held claims on what it was doing; the new one takes
  // that work over once they lapse.
  memory.advance(app.clock, by: options().claim)
  start(app.tag, app.rig, app.clock, app.backend, app.plan, app.handles)
}

/// The flow started on `backend` instead (a faulty wrap of its own).
pub fn on(app: App, backend: Backend) -> App {
  start(app.tag, app.rig, app.clock, backend, app.plan, app.handles)
}

/// The flow with the points listener added, started again.
pub fn with_points(app: App) -> App {
  let #(plan, handles) = add_points(app.rig, app.tag, app.plan, app.handles)
  start(app.tag, app.rig, app.clock, app.backend, plan, handles)
}

// The verbs.

pub fn set_limit(
  app: App,
  customer: String,
  limit: Int,
) -> Answer(Nil, credit.Refusal) {
  set_limit_as(
    app,
    "limit:" <> customer <> ":" <> int.to_string(state.unique()),
    customer,
    limit,
  )
}

/// Set a limit under the command id `id`.
pub fn set_limit_as(app: App, id: String, customer: String, limit: Int) {
  system.send(
    app.credit,
    contract.id(id),
    origin.a_test(),
    credit.SetLimit(customer, limit),
  )
}

pub fn honour_method(app: App, customer: String) {
  system.send(
    app.payment,
    contract.id("honour:" <> customer <> ":" <> int.to_string(state.unique())),
    origin.a_test(),
    payment.HonourMethod(customer),
  )
}

/// Run `body` in a process of its own, and answer what it answers; `Error`
/// if it was killed or did not end in `ms`.
pub fn in_process(body: fn() -> a, ms: Int) -> Result(a, Nil) {
  let told = process.new_subject()
  let _ = process.spawn_unlinked(fn() { process.send(told, body()) })
  process.receive(told, ms)
}

/// Settle in a process of its own until it ends or a turn hangs
/// (`switch.Hangs`); a hanging one is killed, as a copy dies mid-turn.
/// Whether it was killed.
pub fn settle_until_hang(app: App) -> Bool {
  switch.listen(app.tag)
  let worker =
    process.spawn_unlinked(fn() {
      let _ = system.settle(app.system)
      switch.done(app.tag)
    })
  case switch.await_hang(app.tag, 10_000) {
    Ok(pid) if pid == worker -> {
      process.kill(worker)
      True
    }
    _ -> {
      process.kill(worker)
      False
    }
  }
}

pub fn decline_method(app: App, customer: String) {
  system.send(
    app.payment,
    contract.id("decline:" <> customer <> ":" <> int.to_string(state.unique())),
    origin.a_test(),
    payment.DeclineMethod(customer),
  )
}

/// Open order `id` for `customer` on series "A", with a person's wait of
/// a day.
pub fn open(app: App, id: String, customer: String, amount: Int) {
  open_with(app, id, "A", customer, amount, 24 * 60)
}

pub fn open_with(
  app: App,
  id: String,
  series: String,
  customer: String,
  amount: Int,
  wait_minutes: Int,
) -> Answer(Nil, order.Refusal) {
  system.send(
    app.orders,
    contract.id("open:" <> id),
    origin.a_test(),
    order.Open(id, series, customer, amount, wait_minutes),
  )
}

/// A person's command to order `id`, under the given id text.
pub fn word(app: App, said: String, command: order.Command) {
  system.send(app.orders, contract.id(said), origin.a_test(), command)
}

pub fn approve(app: App, id: String) {
  word(app, "approve:" <> id, order.Approve(id, "ana"))
}

pub fn approve_anyway(app: App, id: String) {
  word(app, "approve-anyway:" <> id, order.ApproveAnyway(id, "ana"))
}

pub fn decline(app: App, id: String, reason: String) {
  word(app, "decline:" <> id, order.Decline(id, "ana", reason))
}

pub fn resolve(app: App, id: String, wait: Int, choice: order.Word) {
  word(
    app,
    "resolve:" <> id <> ":" <> int.to_string(wait),
    order.Resolve(id, wait, choice),
  )
}

pub fn answer_issue(app: App, id: String, wait: Int, choice: order.IssueWord) {
  word(
    app,
    "answer-issue:" <> id <> ":" <> int.to_string(wait),
    order.AnswerIssue(id, wait, choice),
  )
}

/// Run every pending piece of work until none is left.
pub fn settle(app: App) -> Int {
  let assert Ok(count) = system.settle(app.system)
  count
}

/// Move the clock on by `by`, then settle.
pub fn wait(app: App, by: Duration) -> Int {
  memory.advance(app.clock, by)
  settle(app)
}

/// Where order `id` stands.
pub fn order(app: App, id: String) -> order.State {
  let assert Ok(run) = reads.state(app.orders, contract.partition(id))
  run.state
}

pub fn credit_of(app: App, customer: String) -> credit.State {
  let assert Ok(line) = reads.state(app.credit, contract.partition(customer))
  line
}

pub fn payment_of(app: App, customer: String) -> payment.State {
  let assert Ok(method) = reads.state(app.payment, contract.partition(customer))
  method
}

pub fn numbers_of(app: App, series: String) -> numbers.State {
  let assert Ok(taken) = reads.state(app.numbers, contract.partition(series))
  taken
}

pub fn books_of(app: App, customer: String) -> ledger.State {
  let assert Ok(books) = reads.state(app.ledger, contract.partition(customer))
  books
}

pub fn points_of(app: App, customer: String) -> Int {
  let assert Some(points_ctx) = app.points
  let assert Ok(points) = reads.state(points_ctx, contract.partition(customer))
  points.total(points)
}

pub fn notice_of(app: App, id: String) -> notifier.State {
  let assert Ok(run) = reads.state(app.notifier, contract.partition(id))
  run.state
}

/// The invariants' scope: every partition of the flow's contexts.
pub fn scope(app: App) -> invariants.Scope {
  Scope(
    authorizations: fn() { outside.authorizations(app.tag) },
    orders: app.orders,
    numbers: app.numbers,
    credit: app.credit,
    payment: app.payment,
    ledger: app.ledger,
    notifier: app.notifier,
    points: app.points,
  )
}

/// Reconcile with every invariant, settled.
pub fn reconcile(app: App, scope: invariants.Scope) -> system.Report {
  let assert Ok(report) =
    system.reconcile(
      app.system,
      duration.minutes(5),
      invariants.all(scope, settled: True),
    )
  report
}

fn get(
  started: System(Origin),
  handle: Handle(s, c, sg, answer, r),
) -> Context(s, c, sg, answer, r, Origin) {
  let assert Ok(ctx) = system.get(started, handle)
  ctx
}

// What a test reads, in the reference's words.

/// Where an order stands, as a person would say it.
pub type Act {
  NotOpened
  Issued(number: Int)
  RefusedBy(part: String, reason: String)
  Lapsed(reason: String)
  Declined(by: String, reason: String)
  Abandoned(by: String, reason: String)
  WithAPerson(on: Stage, why: String)
  InFlight(stage: String)
}

pub type Stage {
  OnApproval
  OnRefusedConfirm
  OnRefusedIssue
  OnUncertainIssue
}

pub fn act(app: App, id: String) -> Act {
  case order(app, id) {
    order.New -> NotOpened
    order.Done(order.Issued(n)) -> Issued(n)
    order.Done(order.RefusedBy(part, reason)) -> RefusedBy(part, reason)
    order.Done(order.Lapsed(reason, _)) -> Lapsed(reason)
    order.Done(order.Declined(by, reason)) -> Declined(by, reason)
    order.Done(order.Abandoned(by, reason)) -> Abandoned(by, reason)
    order.Approving(why:, ..) -> WithAPerson(OnApproval, why)
    order.Resolving(why:, ..) -> WithAPerson(OnRefusedConfirm, why)
    order.Unsure(why:, ..) -> WithAPerson(OnUncertainIssue, why)
    order.IssueRefusedWait(why:, ..) -> WithAPerson(OnRefusedIssue, why)
    order.Holding(number:, credit:, ..) ->
      InFlight(case number, credit {
        None, _ -> "numbers"
        _, False -> "credit"
        _, _ -> "payment"
      })
    order.Deciding(..) -> InFlight("deciding")
    order.Confirming(part:, ..) ->
      InFlight("confirming " <> order.part_name(part))
    order.Issuing(..) -> InFlight("issuing")
    order.Sleeping(..) -> InFlight("sleeping")
  }
}

/// The decision point's record of an order: never opened, open, decided
/// or expired. The order's own state says it; there is no record apart
/// (see the findings).
pub fn decision(app: App, id: String) -> Result(String, String) {
  case order(app, id) {
    order.New | order.Holding(..) -> Error("no such occurrence")
    order.Done(order.RefusedBy(..)) -> Error("no such occurrence")
    order.Done(order.Lapsed(opened: False, ..)) -> Error("no such occurrence")
    order.Done(order.Lapsed(opened: True, ..)) -> Ok("expired")
    order.Deciding(..) | order.Approving(..) -> Ok("open")
    order.Done(order.Declined(..)) -> Ok("declined")
    _ -> Ok("approved")
  }
}

/// The wait a person's word answers now, if a person is asked.
pub fn wait_of(app: App, id: String) -> Result(Int, Nil) {
  case order(app, id) {
    order.Resolving(wait:, ..)
    | order.Unsure(wait:, ..)
    | order.IssueRefusedWait(wait:, ..) -> Ok(wait)
    _ -> Error(Nil)
  }
}

pub type Credit {
  Credit(limit: Int, used: Int, available: Int)
}

pub fn credit(app: App, customer: String) -> Credit {
  let line = credit_of(app, customer)
  Credit(line.limit, credit.used(line), credit.available(line))
}

pub fn charged(app: App, customer: String) -> Int {
  payment.charged(payment_of(app, customer))
}

pub fn posted(app: App, customer: String) -> Int {
  ledger.total(books_of(app, customer))
}

/// The number the next order of series "A" would take.
pub fn next_number(app: App) -> Int {
  numbers.lowest_free(numbers_of(app, "A"))
}

pub fn authorizations(app: App, id: String) -> Int {
  outside.authorized(app.tag, id)
}

/// The work parked for a person, of the context named `at` (every
/// context: "").
pub fn parked(app: App, at: String) -> List(system.ParkedWork(String)) {
  let assert Ok(parked) = system.parked(app.system)
  list.filter(parked, fn(one) {
    at == "" || contract.name_text(reader(one.work)) == at
  })
}

/// The context a piece of work runs in.
pub fn reader(work: work.Work) -> contract.Name {
  case work {
    work.Deliver(reader, _) -> reader
    work.Call(call) -> call.of
    work.Fire(timer) -> timer.of
  }
}

/// Write lines and timer changes straight into a partition of a context,
/// in a turn of their own under `cause`: what a bug, an old build or a
/// forger would leave.
pub fn inject(
  app: App,
  context: contract.Name,
  partition: String,
  cause: String,
  lines: List(backend.Message),
  timers: List(backend.TimerChange),
) -> Nil {
  let id = contract.id(cause)
  let assert Ok(_) =
    app.backend.turn(
      context,
      contract.partition(partition),
      backend.Entry(id:, guard: backend.Unguarded),
      fn(_session) {
        #(
          backend.Commit(
            record: backend.Record(
              id:,
              command: cause,
              outcome: backend.WasApplied(""),
              source: backend.Direct("a forger|it injects"),
              at: app.backend.now(),
            ),
            lines: list.map(lines, backend.Line(id, _, 0)),
            timers:,
            owes: option.None,
            settled: [],
          ),
          dynamic.nil(),
        )
      },
    )
  Nil
}

/// The fact "issued" said again, on a line of its own in the order's
/// partition: the same fact (or a changed one) on another line.
pub fn say_issued(app: App, cause: String, fact: order.IssuedFact) -> Nil {
  inject(app, order.name(), fact.order, cause, [issued_line(fact)], [])
}

pub fn issued_line(fact: order.IssuedFact) -> backend.Message {
  let topic = order.issued()
  backend.Fact(
    of: order.name(),
    kind: contract.topic_kind(topic),
    body: contract.topic_codec(topic).encode(fact),
  )
}

/// The names of every context of the flow.
pub fn names() -> List(contract.Name) {
  [
    order.name(),
    numbers.name(),
    credit.name(),
    payment.name(),
    ledger.name(),
    notifier.name(),
    points.name(),
  ]
}

/// The stores of the flow's contexts on `pool`, each in a fresh schema,
/// installed.
pub fn stores(pool: pog.Connection) -> List(postgres.Store) {
  stores_on(pool, pool)
}

/// The same, installed through `install` and run through `run`.
pub fn stores_on(
  install: pog.Connection,
  run: pog.Connection,
) -> List(postgres.Store) {
  list.map(names(), fn(name) {
    let schema = rig.fresh_schema(contract.name_text(name))
    let assert Ok(Nil) = postgres.install(install, schema)
    postgres.store(name, run, schema)
  })
}

/// A fresh flow on Postgres through `pool`, with the points listener.
pub fn on_pool(pool: pog.Connection) -> App {
  on_pools(install: pool, run: pool)
}

/// A fresh flow on Postgres, installed through `install`, run through
/// `run`.
pub fn on_pools(
  install install: pog.Connection,
  run run: pog.Connection,
) -> App {
  let tag = "app" <> int.to_string(state.unique())
  let clock = memory.clock(at: t0())
  let assert Ok(backend) =
    postgres.backend(stores_on(install, run), fn() { memory.now(clock) })
  let #(plan, handles) = plan(rig.Postgres, tag, True)
  start(tag, rig.Postgres, clock, backend, plan, handles)
}
