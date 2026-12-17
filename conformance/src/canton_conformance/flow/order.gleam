//// The reference flow's order, a workflow (one partition per order).
////
//// Before the commitment, orchestrated: it asks for a number, a credit
//// hold and a payment hold at once, and waits for all three answers. The
//// first part refused ends the order refused, naming the part, and a hold
//// that ends meanwhile lapses it; either way every part is let go, and a
//// number or hold granted after the end is let go when its answer comes.
//// Then a decision point: the model recommends; the policy proceeds at or
//// below 100 when the model approves, or asks a person (who approves what
//// was recommended, approves anyway, or declines). A hold that ends before
//// the verdict lapses the decision. After the verdict it confirms the
//// number, then the credit, then the payment, in order; a confirm refused
//// goes to a person, who retries (the part is taken anew) or abandons
//// (what was confirmed is given back by their word). Then it issues
//// through the outside issuer under one key per request: an uncertain
//// answer is asked again under the same key after a pause, four times,
//// then a person decides; a refusal goes to a person, who retries under a
//// new key or abandons, the number voided. The commitment is the fact
//// `issued`, announced only once the issuer authorized it (or a person
//// read that it did).
////
//// Every wait names its deadline, an instant: the holds' wait keeps the
//// instant it opened with however many answers come, and a wait that has
//// nothing to do when its deadline fires waits again, from then. Once done,
//// the order rests: a number or hold granted after the end is let go when
//// its answer comes.

import canton.{type Effect}
import canton/contract.{
  type Inbox, type Name, type Reply, type Topic, Answered, PassedOver, Refused,
}
import canton/storage.{type Storage}
import canton/workflow.{
  type Answering, type Next, type Run, AnswerAtRest, Keep, Rest, Wait,
}
import canton_conformance/flow/credit
import canton_conformance/flow/numbers
import canton_conformance/flow/outside.{
  type Issue, type Recommendation, Issue, Recommend,
}
import canton_conformance/flow/payment
import canton_conformance/support/codecs
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}

/// What an order is about, fixed when it opens.
pub type Order {
  Order(
    id: String,
    series: String,
    customer: String,
    amount: Int,
    person_wait: Duration,
  )
}

pub type Part {
  NumberPart
  CreditPart
  PaymentPart
}

pub type Outcome {
  Issued(number: Int)
  RefusedBy(part: String, reason: String)
  /// A hold ended before the verdict. `opened`: the decision had opened.
  Lapsed(reason: String, opened: Bool)
  Declined(by: String, reason: String)
  Abandoned(by: String, reason: String)
}

pub type State {
  New
  /// Asked for the three parts, to answer by `due`; what each granted so
  /// far.
  Holding(
    order: Order,
    number: Option(Int),
    credit: Bool,
    payment: Bool,
    due: Timestamp,
  )
  /// The model was asked.
  Deciding(order: Order, number: Int)
  /// A person decides.
  Approving(
    order: Order,
    number: Int,
    recommended: Option(Recommendation),
    why: String,
  )
  /// The confirm of `part` was asked; the parts before it are confirmed.
  /// `waits` counts the person's waits so far.
  Confirming(order: Order, number: Int, part: Part, again: Bool, waits: Int)
  /// The confirm of `part` was refused: a person's word at wait `wait`.
  Resolving(order: Order, number: Int, part: Part, wait: Int, why: String)
  Issuing(order: Order, number: Int, attempt: Int, try: Int, waits: Int)
  /// Pausing before try `try + 1` of the same request.
  Sleeping(order: Order, number: Int, attempt: Int, try: Int, waits: Int)
  /// The issue stayed uncertain: a person's word at wait `wait`.
  Unsure(order: Order, number: Int, attempt: Int, wait: Int, why: String)
  /// The issuer refused: a person's word at wait `wait`.
  IssueRefusedWait(
    order: Order,
    number: Int,
    attempt: Int,
    wait: Int,
    why: String,
  )
  Done(outcome: Outcome)
}

pub type Word {
  Retry(by: String)
  Abandon(by: String, reason: String)
}

pub type IssueWord {
  AskAgain(by: String)
  SaysIssued(by: String)
  SaysNeverIssued(by: String, reason: String)
}

pub type Command {
  Open(
    order: String,
    series: String,
    customer: String,
    amount: Int,
    wait_minutes: Int,
  )
  Approve(order: String, by: String)
  ApproveAnyway(order: String, by: String)
  Decline(order: String, by: String, reason: String)
  Resolve(order: String, wait: Int, word: Word)
  AnswerIssue(order: String, wait: Int, word: IssueWord)
}

/// What the order hears: its answers, results, and the holds' ends.
pub type Heard {
  NumberCame(
    asked: numbers.Command,
    came: Reply(numbers.Answer, numbers.Refusal),
  )
  CreditCame(asked: credit.Command, came: Reply(Nil, credit.Refusal))
  PaymentCame(asked: payment.Command, came: Reply(Nil, payment.Refusal))
  HoldEnded(part: Part, why: String)
  Recommended(came: Result(Recommendation, String))
  IssueCame(issue: Issue, came: Result(outside.Issued, String))
}

/// What the order arms.
pub type Timer {
  /// A wait's deadline, named after its stage.
  Late(stage: String)
  /// The pause before the next try of an uncertain issue is over.
  Wake
}

pub type Refusal {
  AlreadyOpen
  BadInput(reason: String)
  /// Not something the order takes where it stands.
  NotNow
  NothingRecommended
  StaleWait(now: Int)
  IssueMayHaveHappened
}

/// The order's announcement: issued, for good.
pub type IssuedFact {
  IssuedFact(
    order: String,
    series: String,
    customer: String,
    number: Int,
    amount: Int,
  )
}

pub fn name() -> Name {
  contract.name("orders")
}

pub fn inbox() -> Inbox(Command, Nil, Refusal) {
  contract.inbox(of: name(), commands: codecs.term(), key: fn(command: Command) {
    contract.partition(command.order)
  })
  |> contract.refusing(with: codecs.term())
}

/// The codec the order's armed deadlines are written with.
pub fn timers() -> contract.Codec(Timer) {
  codecs.term()
}

pub fn issued() -> Topic(IssuedFact) {
  contract.topic(of: name(), kind: "issued", codec: codecs.term())
}

/// Above this, a person decides.
pub const policy_limit = 100

/// How many tries of one issue request before a person decides.
pub const issue_tries = 4

fn within(stage: String, order: Order) -> Duration {
  case stage {
    "person" -> order.person_wait
    _ -> duration.minutes(1)
  }
}

/// The pause after try `try` of an uncertain issue.
pub fn backoff(try: Int) -> Duration {
  duration.seconds(int.bitwise_shift_left(1, try))
}

// The rules.

/// Wait in `state` on its stage's deadline from `at`, with `effects`; the
/// holds' wait on the instant it keeps.
fn wait(
  state: State,
  at: Timestamp,
  effects: List(Effect(Timer)),
) -> Next(State, Timer) {
  let until = case state {
    Holding(due:, ..) -> workflow.deadline(at: due, fires: Late("answers"))
    Sleeping(try:, ..) ->
      // The pause is the wait: its deadline wakes it.
      workflow.deadline(at: timestamp.add(at, backoff(try)), fires: Wake)
    _ -> {
      let #(order, stage) = case state {
        Deciding(order:, ..) -> #(order, "model")
        Approving(order:, ..)
        | Resolving(order:, ..)
        | Unsure(order:, ..)
        | IssueRefusedWait(order:, ..) -> #(order, "person")
        Confirming(order:, ..) -> #(order, "confirm")
        _ -> #(Order("", "", "", 0, duration.minutes(1)), "issue")
      }
      workflow.deadline(
        at: timestamp.add(at, within(stage, order)),
        fires: Late(stage),
      )
    }
  }
  Wait(state, until:, effects:)
}

fn done(outcome: Outcome, effects: List(Effect(Timer))) -> Next(State, Timer) {
  Rest(Done(outcome), effects)
}

/// Every command an order takes is answered when the order next rests.
pub fn decide(
  state: State,
  at: Timestamp,
  command: Command,
) -> Result(Answering(State, Timer), Refusal) {
  rules(state, at, command) |> result.map(AnswerAtRest)
}

fn rules(
  state: State,
  at: Timestamp,
  command: Command,
) -> Result(Next(State, Timer), Refusal) {
  case state, command {
    New, Open(id, series, customer, amount, minutes) ->
      case amount > 0, minutes > 0 {
        False, _ -> Error(BadInput("the input does not read: amount"))
        _, False -> Error(BadInput("the input does not read: wait"))
        True, True -> {
          let order =
            Order(id, series, customer, amount, duration.minutes(minutes))
          let due = timestamp.add(at, within("answers", order))
          Ok(
            wait(Holding(order, None, False, False, due), at, [
              canton.ask(numbers.inbox(), numbers.Take(series, id)),
              canton.ask(credit.inbox(), credit.Place(customer, id, amount)),
              canton.ask(payment.inbox(), payment.Place(customer, id, amount)),
            ]),
          )
        }
      }
    New, _ -> Error(NotNow)
    _, Open(..) -> Error(AlreadyOpen)

    // The decision point's verdicts.
    Approving(order, number, Some(Recommend(True)), _), Approve(..) ->
      Ok(proceed(order, number, at))
    Approving(..), Approve(..) -> Error(NothingRecommended)
    Approving(order, number, _, _), ApproveAnyway(..) ->
      Ok(proceed(order, number, at))
    Approving(order:, ..), Decline(by:, reason:, ..)
    | Deciding(order:, ..), Decline(by:, reason:, ..)
    -> Ok(done(Declined(by, reason), release(order)))

    // A person's word on a refused confirm.
    Resolving(order, number, part, wait, _), Resolve(wait: at_wait, word:, ..)
    ->
      case at_wait == wait, word {
        False, _ -> Error(StaleWait(wait))
        True, Retry(_) -> Ok(retake(order, number, part, wait, at))
        True, Abandon(by, reason) ->
          Ok(done(Abandoned(by, reason), give_back(order)))
      }

    // A person's word on the issue.
    Unsure(order, number, attempt, wait, _),
      AnswerIssue(wait: at_wait, word:, ..)
    ->
      case at_wait == wait, word {
        False, _ -> Error(StaleWait(wait))
        True, AskAgain(_) -> Ok(issue(order, number, attempt, 1, wait, at))
        True, SaysIssued(_) -> Ok(issued_now(order, number))
        True, SaysNeverIssued(by, reason) ->
          Ok(done(
            Abandoned(by, "the issuer never issued it: " <> reason),
            give_back_voided(order),
          ))
      }
    Unsure(..), Resolve(..) -> Error(IssueMayHaveHappened)
    IssueRefusedWait(order, number, attempt, wait, _),
      Resolve(wait: at_wait, word:, ..)
    ->
      case at_wait == wait, word {
        False, _ -> Error(StaleWait(wait))
        True, Retry(_) -> Ok(issue(order, number, attempt + 1, 1, wait, at))
        True, Abandon(by, reason) ->
          Ok(done(Abandoned(by, reason), give_back_voided(order)))
      }

    // A person's word where it does not fit is refused.
    _, Approve(..)
    | _, ApproveAnyway(..)
    | _, Decline(..)
    | _, Resolve(..)
    | _, AnswerIssue(..)
    -> Error(NotNow)
  }
}

pub fn react(
  state: State,
  at: Timestamp,
  heard: Heard,
) -> Result(Next(State, Timer), String) {
  Ok(case state, heard {
    // Before the verdict: the holds. The first refusal or lapse ends it.
    Holding(order:, ..) as holding, NumberCame(asked: numbers.Take(..), came:)
    ->
      case came {
        Answered(numbers.Number(n)) ->
          gathered(Holding(..holding, number: Some(n)), at)
        Answered(numbers.Done) ->
          refused(order, "numbers", "no number answered")
        Refused(numbers.NoNumberHeld) ->
          refused(order, "numbers", "no number held")
        PassedOver(by:, because:) ->
          refused(order, "numbers", passed_over(by, because))
      }
    Holding(order:, ..) as holding, CreditCame(asked: credit.Place(..), came:)
    ->
      case came {
        Answered(Nil) -> gathered(Holding(..holding, credit: True), at)
        Refused(refusal) -> refused(order, "credit", credit.describe(refusal))
        PassedOver(by:, because:) ->
          refused(order, "credit", passed_over(by, because))
      }
    Holding(order:, ..) as holding, PaymentCame(asked: payment.Place(..), came:)
    ->
      case came {
        Answered(Nil) -> gathered(Holding(..holding, payment: True), at)
        Refused(refusal) -> refused(order, "payment", payment.describe(refusal))
        PassedOver(by:, because:) ->
          refused(order, "payment", passed_over(by, because))
      }
    Holding(order:, ..), HoldEnded(why:, ..) ->
      done(Lapsed(why, opened: False), release(order))

    // The decision point.
    Deciding(order, number), Recommended(came:) ->
      case came {
        Ok(Recommend(True)) if order.amount <= policy_limit ->
          proceed(order, number, at)
        Ok(Recommend(True) as recommended) ->
          approving(
            order,
            number,
            Some(recommended),
            "review: over " <> int.to_string(policy_limit),
            at,
          )
        Ok(Recommend(False) as recommended) ->
          approving(
            order,
            number,
            Some(recommended),
            "the model advises against",
            at,
          )
        Error(reason) ->
          approving(order, number, None, "no recommendation: " <> reason, at)
      }
    Deciding(order:, ..), HoldEnded(why:, ..)
    | Approving(order:, ..), HoldEnded(why:, ..)
    -> done(Lapsed(why, opened: True), release(order))

    // After the verdict: the confirms, in order.
    Confirming(order, number, NumberPart, _, waits),
      NumberCame(asked: numbers.Use(..), came: Answered(_))
    -> confirm(order, number, CreditPart, False, waits, at)
    Confirming(order, number, CreditPart, _, waits),
      CreditCame(asked: credit.Confirm(..), came: Answered(_))
    | Confirming(order, number, CreditPart, _, waits),
      CreditCame(asked: credit.Take(..), came: Answered(_))
    -> confirm(order, number, PaymentPart, False, waits, at)
    Confirming(order, number, PaymentPart, _, waits),
      PaymentCame(asked: payment.Confirm(..), came: Answered(_))
    | Confirming(order, number, PaymentPart, _, waits),
      PaymentCame(asked: payment.Take(..), came: Answered(_))
    -> issue(order, number, 1, 1, waits, at)
    Confirming(order, number, NumberPart, again, waits),
      NumberCame(asked: numbers.Use(..), came: Refused(_))
    ->
      refused_confirm(
        order,
        number,
        NumberPart,
        again,
        waits,
        "no number held",
        at,
      )
    Confirming(order, number, CreditPart, again, waits),
      CreditCame(asked: credit.Confirm(..), came: Refused(refusal))
    | Confirming(order, number, CreditPart, again, waits),
      CreditCame(asked: credit.Take(..), came: Refused(refusal))
    ->
      refused_confirm(
        order,
        number,
        CreditPart,
        again,
        waits,
        credit.describe(refusal),
        at,
      )
    Confirming(order, number, PaymentPart, again, waits),
      PaymentCame(asked: payment.Confirm(..), came: Refused(refusal))
    | Confirming(order, number, PaymentPart, again, waits),
      PaymentCame(asked: payment.Take(..), came: Refused(refusal))
    ->
      refused_confirm(
        order,
        number,
        PaymentPart,
        again,
        waits,
        payment.describe(refusal),
        at,
      )
    Confirming(order, number, NumberPart as part, again, waits),
      NumberCame(came: PassedOver(by:, because:), ..)
    | Confirming(order, number, CreditPart as part, again, waits),
      CreditCame(came: PassedOver(by:, because:), ..)
    | Confirming(order, number, PaymentPart as part, again, waits),
      PaymentCame(came: PassedOver(by:, because:), ..)
    ->
      refused_confirm(
        order,
        number,
        part,
        again,
        waits,
        passed_over(by, because),
        at,
      )

    // The issue.
    Issuing(order, number, attempt, try, waits), IssueCame(issue:, came:) ->
      case issue.key == key(order, attempt), came, issue.try == try {
        // The answer to another request: a refused one, done with.
        False, _, _ -> Keep(state, [])
        True, Ok(outside.Authorized), _ -> issued_now(order, number)
        True, Ok(outside.IssueRefused(reason)), _ ->
          wait(
            IssueRefusedWait(
              order,
              number,
              attempt,
              waits + 1,
              "the issue refused: " <> reason,
            ),
            at,
            [],
          )
        True, Error(reason), True ->
          uncertain(order, number, attempt, try, waits, reason, at)
        // An uncertain answer of an earlier try: the current one answers.
        True, Error(_), False -> Keep(state, [])
      }
    Sleeping(order:, number:, attempt:, ..),
      IssueCame(issue:, came: Ok(outside.Authorized))
    | Unsure(order:, number:, attempt:, ..),
      IssueCame(issue:, came: Ok(outside.Authorized))
    ->
      case issue.key == key(order, attempt) {
        True -> issued_now(order, number)
        False -> Keep(state, [])
      }

    // Done: a number or a hold granted after the end is let go.
    Done(_), NumberCame(asked: numbers.Take(series, order), came: Answered(_))
    -> Keep(state, [canton.tell(numbers.inbox(), numbers.Free(series, order))])
    Done(_),
      CreditCame(asked: credit.Place(customer, order, _), came: Answered(_))
    ->
      Keep(state, [canton.tell(credit.inbox(), credit.Release(customer, order))])
    Done(_),
      PaymentCame(asked: payment.Place(customer, order, _), came: Answered(_))
    ->
      Keep(state, [
        canton.tell(payment.inbox(), payment.Release(customer, order)),
      ])

    // Anything else that arrives (a late answer, a hold ending after the
    // verdict) changes nothing.
    _, _ -> Keep(state, [])
  })
}

/// A deadline come due, or the pause before the next try of an uncertain
/// issue over.
pub fn fire(
  state: State,
  at: Timestamp,
  timer: Timer,
) -> Result(Next(State, Timer), String) {
  Ok(case state, timer {
    // The answers are late: they are waited for anew.
    Holding(order:, ..) as holding, Late(..) ->
      wait(
        Holding(..holding, due: timestamp.add(at, within("answers", order))),
        at,
        [],
      )
    Deciding(order, number), Late(stage: "model") ->
      approving(
        order,
        number,
        None,
        "no recommendation: the model was late",
        at,
      )
    Issuing(order, number, attempt, try, waits), Late(stage: "issue") ->
      uncertain(order, number, attempt, try, waits, "no answer in time", at)
    Sleeping(order, number, attempt, try, waits), Wake ->
      issue(order, number, attempt, try + 1, waits, at)
    // A deadline with nothing to do: the wait starts anew from now.
    Deciding(..), Late(..)
    | Approving(..), Late(..)
    | Confirming(..), Late(..)
    | Resolving(..), Late(..)
    | Issuing(..), Late(..)
    | Unsure(..), Late(..)
    | IssueRefusedWait(..), Late(..)
    -> wait(state, at, [])
    // A timer of a stage left behind: nothing to do.
    _, _ -> Keep(state, [])
  })
}

/// The issuer's idempotency key of one request: the same on every try.
fn key(order: Order, attempt: Int) -> String {
  order.id <> "#" <> int.to_string(attempt)
}

/// Why a part did not answer: a person passed its ask over.
fn passed_over(by: String, because: String) -> String {
  "passed over by " <> by <> ": " <> because
}

/// A part refused: the order ends refused, naming it, and every part is
/// let go.
fn refused(order: Order, part: String, reason: String) -> Next(State, Timer) {
  done(RefusedBy(part, reason), release(order))
}

/// All three granted: on to the decision; until then, it keeps its wait.
fn gathered(holding: State, at: Timestamp) -> Next(State, Timer) {
  case holding {
    Holding(order, Some(n), True, True, _) ->
      wait(Deciding(order, n), at, [
        canton.call(outside.model(), outside.Asked(order.id, order.amount)),
      ])
    _ -> Keep(holding, [])
  }
}

fn approving(order, number, recommended, why, at) -> Next(State, Timer) {
  wait(Approving(order, number, recommended, why), at, [])
}

/// The verdict is to proceed: confirm the number first.
fn proceed(order: Order, number: Int, at: Timestamp) -> Next(State, Timer) {
  confirm(order, number, NumberPart, False, 0, at)
}

fn confirm(
  order: Order,
  number: Int,
  part: Part,
  again: Bool,
  waits: Int,
  at: Timestamp,
) -> Next(State, Timer) {
  let ask = case part, again {
    NumberPart, _ ->
      canton.ask(numbers.inbox(), numbers.Use(order.series, order.id))
    CreditPart, False ->
      canton.ask(credit.inbox(), credit.Confirm(order.customer, order.id))
    CreditPart, True ->
      canton.ask(
        credit.inbox(),
        credit.Take(order.customer, order.id, order.amount),
      )
    PaymentPart, False ->
      canton.ask(payment.inbox(), payment.Confirm(order.customer, order.id))
    PaymentPart, True ->
      canton.ask(
        payment.inbox(),
        payment.Take(order.customer, order.id, order.amount),
      )
  }
  wait(Confirming(order, number, part, again, waits), at, [ask])
}

fn retake(
  order: Order,
  number: Int,
  part: Part,
  wait: Int,
  at: Timestamp,
) -> Next(State, Timer) {
  confirm(order, number, part, True, wait, at)
}

fn refused_confirm(
  order,
  number,
  part,
  again,
  waits,
  reason,
  at,
) -> Next(State, Timer) {
  let why = case again {
    False -> "the " <> part_name(part) <> " confirm refused: " <> reason
    True -> part_name(part) <> "'s hold, again refused: " <> reason
  }
  wait(Resolving(order, number, part, waits + 1, why), at, [])
}

pub fn part_name(part: Part) -> String {
  case part {
    NumberPart -> "numbers"
    CreditPart -> "credit"
    PaymentPart -> "payment"
  }
}

fn issue(
  order: Order,
  number: Int,
  attempt: Int,
  try: Int,
  waits: Int,
  at: Timestamp,
) -> Next(State, Timer) {
  let request =
    Issue(
      key: key(order, attempt),
      order: order.id,
      series: order.series,
      customer: order.customer,
      number:,
      amount: order.amount,
      try:,
    )
  wait(Issuing(order, number, attempt, try, waits), at, [
    canton.call(outside.issuer(), request),
  ])
}

fn uncertain(
  order,
  number,
  attempt,
  try,
  waits,
  reason,
  at,
) -> Next(State, Timer) {
  case try < issue_tries {
    True -> wait(Sleeping(order, number, attempt, try, waits), at, [])
    False ->
      wait(
        Unsure(
          order,
          number,
          attempt,
          waits + 1,
          " after " <> int.to_string(try) <> " tries: " <> reason,
        ),
        at,
        [],
      )
  }
}

fn issued_now(order: Order, number: Int) -> Next(State, Timer) {
  done(Issued(number), [
    canton.announce(
      issued(),
      IssuedFact(order.id, order.series, order.customer, number, order.amount),
    ),
  ])
}

/// Before the verdict: let every hold go.
fn release(order: Order) -> List(Effect(Timer)) {
  [
    canton.tell(numbers.inbox(), numbers.Free(order.series, order.id)),
    canton.tell(credit.inbox(), credit.Release(order.customer, order.id)),
    canton.tell(payment.inbox(), payment.Release(order.customer, order.id)),
  ]
}

/// After the verdict, by a person's word, before anything was shown
/// outside: what was confirmed is given back, what was held let go.
fn give_back(order: Order) -> List(Effect(Timer)) {
  [
    canton.tell(numbers.inbox(), numbers.Free(order.series, order.id)),
    canton.tell(credit.inbox(), credit.Restore(order.customer, order.id)),
    canton.tell(payment.inbox(), payment.Refund(order.customer, order.id)),
  ]
}

/// The same once the issuer was asked: the number is voided, never given
/// to another order.
fn give_back_voided(order: Order) -> List(Effect(Timer)) {
  [
    canton.tell(numbers.inbox(), numbers.Void(order.series, order.id)),
    canton.tell(credit.inbox(), credit.Restore(order.customer, order.id)),
    canton.tell(payment.inbox(), payment.Refund(order.customer, order.id)),
  ]
}

pub fn initial() -> fn(contract.Partition) -> Run(State, Timer) {
  workflow.resting(fn(_) { New })
}

pub fn definition(
  storage: Storage(Run(State, Timer), Command, workflow.Moved(State, Timer)),
) -> workflow.Defined(State, Command, Timer, Nil, Refusal) {
  canton.context(named: name(), storage:, evolve: workflow.evolve)
  |> canton.accepts(inbox(), decide: workflow.deciding(decide))
  |> canton.hears(
    [
      canton.on_answer(numbers.inbox(), fn(asked, came) {
        NumberCame(asked, came)
      }),
      canton.on_answer(credit.inbox(), fn(asked, came) {
        CreditCame(asked, came)
      }),
      canton.on_answer(payment.inbox(), fn(asked, came) {
        PaymentCame(asked, came)
      }),
      canton.on_fact(
        credit.ended(),
        from: canton.FromBeginning,
        as_heard: fn(heard) {
          let ended = heard.fact
          [#(contract.partition(ended.order), HoldEnded(CreditPart, ended.why))]
        },
      ),
      canton.on_fact(
        payment.ended(),
        from: canton.FromBeginning,
        as_heard: fn(heard) {
          let ended = heard.fact
          [
            #(
              contract.partition(ended.order),
              HoldEnded(PaymentPart, ended.why),
            ),
          ]
        },
      ),
      canton.on_result(outside.model(), fn(_asked, came) {
        Recommended(result_of(came))
      }),
      canton.on_result(outside.issuer(), fn(issue, came) {
        IssueCame(issue, result_of(came))
      }),
    ],
    react: workflow.reacting(react),
  )
  |> canton.timers(codec: timers(), fire: workflow.reacting(fire))
}

/// A call's result as these rules read it: a person's skip of the call
/// leaves its outcome unknown.
fn result_of(
  came: contract.Reply(output, contract.NotDone(Nil)),
) -> Result(output, String) {
  case came {
    contract.Answered(output) -> Ok(output)
    contract.Refused(contract.Uncertain(reason)) -> Error(reason)
    contract.Refused(contract.Failed(Nil)) -> Error("failed")
    contract.PassedOver(by:, because:) ->
      Error("passed over by " <> by <> ": " <> because)
  }
}
