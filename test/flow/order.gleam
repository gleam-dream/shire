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
//// Every wait has its deadline (the library makes it so); a wait that has
//// nothing to do when its deadline fires waits again.

import canton.{type Effect}
import canton/contract.{
  type Inbox, type Name, type Reply, type Topic, type Uncertain, Answered,
  PassedOver, Refused,
}
import canton/storage.{type Storage}
import canton/workflow.{type Next, type Run, End, Stay, Wait, Workflow}
import flow/credit
import flow/numbers
import flow/outside.{type Issue, type Recommendation, Issue, Recommend}
import flow/payment
import gleam/int
import gleam/option.{type Option, None, Some}
import gleam/time/duration.{type Duration}
import support/rig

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
  /// Asked for the three parts; what each granted so far.
  Holding(order: Order, number: Option(Int), credit: Bool, payment: Bool)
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
  NumberCame(
    order: String,
    asked: numbers.Command,
    came: Reply(numbers.Answer, numbers.Refusal),
  )
  CreditCame(
    order: String,
    asked: credit.Command,
    came: Reply(Nil, credit.Refusal),
  )
  PaymentCame(
    order: String,
    asked: payment.Command,
    came: Reply(Nil, payment.Refusal),
  )
  HoldEnded(order: String, part: Part, why: String)
  Recommended(order: String, came: Result(Recommendation, Uncertain))
  IssueCame(
    order: String,
    issue: Issue,
    came: Result(outside.Issued, Uncertain),
  )
  /// A wait's deadline, named after its stage.
  Late(order: String, stage: String)
  /// The pause before the next try of an uncertain issue is over.
  Wake(order: String)
  Approve(order: String, by: String)
  ApproveAnyway(order: String, by: String)
  Decline(order: String, by: String, reason: String)
  Resolve(order: String, wait: Int, word: Word)
  AnswerIssue(order: String, wait: Int, word: IssueWord)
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
  contract.inbox(
    of: name(),
    version: 1,
    commands: rig.term(),
    key: fn(command: Command) { contract.partition(command.order) },
  )
  |> contract.refusing(with: rig.term())
}

pub fn issued() -> Topic(IssuedFact) {
  contract.topic(of: name(), kind: "issued", version: 1, codec: rig.term())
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

pub fn flow() -> workflow.Workflow(State, Command, Refusal) {
  Workflow(initial: New, step:, after:)
}

/// Wait in `state` on its stage's deadline, with `effects`.
fn wait(state: State, effects: List(Effect(Command))) -> Next(State, Command) {
  let #(order, stage) = case state {
    Holding(order:, ..) -> #(order, "answers")
    Deciding(order:, ..) -> #(order, "model")
    Approving(order:, ..) | Resolving(order:, ..) | Unsure(order:, ..) -> #(
      order,
      "person",
    )
    IssueRefusedWait(order:, ..) -> #(order, "person")
    Confirming(order:, ..) -> #(order, "confirm")
    Issuing(order:, ..) -> #(order, "issue")
    Sleeping(order:, try:, ..) ->
      // The pause is the wait: its deadline wakes it.
      #(order, "sleep:" <> int.to_string(try))
    New | Done(_) -> #(Order("", "", "", 0, duration.minutes(1)), "none")
  }
  case stage {
    "sleep:" <> try -> {
      let assert Ok(try) = int.parse(try)
      Wait(state, backoff(try), Wake(order.id), effects)
    }
    _ -> Wait(state, within(stage, order), Late(order.id, stage), effects)
  }
}

/// Changes nothing: the run waits on as it stands, its deadline running.
fn stay() -> Result(Next(State, Command), Refusal) {
  Ok(Stay([]))
}

fn done(outcome: Outcome, effects: List(Effect(Command))) {
  Ok(End(Done(outcome), effects))
}

pub fn step(
  state: State,
  command: Command,
) -> Result(Next(State, Command), Refusal) {
  case state, command {
    New, Open(id, series, customer, amount, minutes) ->
      case amount > 0, minutes > 0 {
        False, _ -> Error(BadInput("the input does not read: amount"))
        _, False -> Error(BadInput("the input does not read: wait"))
        True, True -> {
          let order =
            Order(id, series, customer, amount, duration.minutes(minutes))
          Ok(
            wait(Holding(order, None, False, False), [
              canton.ask(numbers.inbox(), numbers.Take(series, id)),
              canton.ask(credit.inbox(), credit.Place(customer, id, amount)),
              canton.ask(payment.inbox(), payment.Place(customer, id, amount)),
            ]),
          )
        }
      }
    New, _ -> Error(NotNow)
    _, Open(..) -> Error(AlreadyOpen)

    // Before the verdict: the holds. The first refusal or lapse ends it.
    Holding(order:, ..) as holding,
      NumberCame(asked: numbers.Take(..), came:, ..)
    ->
      case came {
        Answered(numbers.Number(n)) ->
          gathered(Holding(..holding, number: Some(n)))
        Answered(numbers.Done) ->
          refused(order, "numbers", "no number answered")
        Refused(numbers.NoNumberHeld) ->
          refused(order, "numbers", "no number held")
        PassedOver(by:, because:) ->
          refused(order, "numbers", passed_over(by, because))
      }
    Holding(order:, ..) as holding,
      CreditCame(asked: credit.Place(..), came:, ..)
    ->
      case came {
        Answered(Nil) -> gathered(Holding(..holding, credit: True))
        Refused(refusal) -> refused(order, "credit", credit.describe(refusal))
        PassedOver(by:, because:) ->
          refused(order, "credit", passed_over(by, because))
      }
    Holding(order:, ..) as holding,
      PaymentCame(asked: payment.Place(..), came:, ..)
    ->
      case came {
        Answered(Nil) -> gathered(Holding(..holding, payment: True))
        Refused(refusal) -> refused(order, "payment", payment.describe(refusal))
        PassedOver(by:, because:) ->
          refused(order, "payment", passed_over(by, because))
      }
    Holding(order:, ..), HoldEnded(why:, ..) ->
      done(Lapsed(why, opened: False), release(order))

    // The decision point.
    Deciding(order, number), Recommended(came:, ..) ->
      case came {
        Ok(Recommend(True)) if order.amount <= policy_limit ->
          proceed(order, number)
        Ok(Recommend(True) as recommended) ->
          approving(
            order,
            number,
            Some(recommended),
            "review: over " <> int.to_string(policy_limit),
          )
        Ok(Recommend(False) as recommended) ->
          approving(
            order,
            number,
            Some(recommended),
            "the model advises against",
          )
        Error(contract.Uncertain(reason)) ->
          approving(order, number, None, "no recommendation: " <> reason)
      }
    Deciding(order, number), Late(stage: "model", ..) ->
      approving(order, number, None, "no recommendation: the model was late")
    Approving(order, number, Some(Recommend(True)), _), Approve(..) ->
      proceed(order, number)
    Approving(..), Approve(..) -> Error(NothingRecommended)
    Approving(order, number, _, _), ApproveAnyway(..) -> proceed(order, number)
    Approving(order:, ..), Decline(by:, reason:, ..)
    | Deciding(order:, ..), Decline(by:, reason:, ..)
    -> done(Declined(by, reason), release(order))
    Deciding(order:, ..), HoldEnded(why:, ..)
    | Approving(order:, ..), HoldEnded(why:, ..)
    -> done(Lapsed(why, opened: True), release(order))

    // After the verdict: the confirms, in order.
    Confirming(order, number, NumberPart, _, waits),
      NumberCame(asked: numbers.Use(..), came: Answered(_), ..)
    -> confirm(order, number, CreditPart, False, waits)
    Confirming(order, number, CreditPart, _, waits),
      CreditCame(asked: credit.Confirm(..), came: Answered(_), ..)
    | Confirming(order, number, CreditPart, _, waits),
      CreditCame(asked: credit.Take(..), came: Answered(_), ..)
    -> confirm(order, number, PaymentPart, False, waits)
    Confirming(order, number, PaymentPart, _, waits),
      PaymentCame(asked: payment.Confirm(..), came: Answered(_), ..)
    | Confirming(order, number, PaymentPart, _, waits),
      PaymentCame(asked: payment.Take(..), came: Answered(_), ..)
    -> issue(order, number, 1, 1, waits)
    Confirming(order, number, NumberPart, again, waits),
      NumberCame(asked: numbers.Use(..), came: Refused(_), ..)
    ->
      refused_confirm(order, number, NumberPart, again, waits, "no number held")
    Confirming(order, number, CreditPart, again, waits),
      CreditCame(asked: credit.Confirm(..), came: Refused(refusal), ..)
    | Confirming(order, number, CreditPart, again, waits),
      CreditCame(asked: credit.Take(..), came: Refused(refusal), ..)
    ->
      refused_confirm(
        order,
        number,
        CreditPart,
        again,
        waits,
        credit.describe(refusal),
      )
    Confirming(order, number, PaymentPart, again, waits),
      PaymentCame(asked: payment.Confirm(..), came: Refused(refusal), ..)
    | Confirming(order, number, PaymentPart, again, waits),
      PaymentCame(asked: payment.Take(..), came: Refused(refusal), ..)
    ->
      refused_confirm(
        order,
        number,
        PaymentPart,
        again,
        waits,
        payment.describe(refusal),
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
      )
    Resolving(order, number, part, wait, _), Resolve(wait: at, word:, ..) ->
      case at == wait, word {
        False, _ -> Error(StaleWait(wait))
        True, Retry(_) -> retake(order, number, part, wait)
        True, Abandon(by, reason) ->
          done(Abandoned(by, reason), give_back(order))
      }

    // The issue.
    Issuing(order, number, attempt, try, waits), IssueCame(issue:, came:, ..) ->
      case issue.key == key(order, attempt), came, issue.try == try {
        // The answer to another request: a refused one, done with.
        False, _, _ -> stay()
        True, Ok(outside.Authorized), _ -> issued_now(order, number)
        True, Ok(outside.IssueRefused(reason)), _ ->
          Ok(
            wait(
              IssueRefusedWait(
                order,
                number,
                attempt,
                waits + 1,
                "the issue refused: " <> reason,
              ),
              [],
            ),
          )
        True, Error(contract.Uncertain(reason)), True ->
          uncertain(order, number, attempt, try, waits, reason)
        // An uncertain answer of an earlier try: the current one answers.
        True, Error(_), False -> stay()
      }
    Issuing(order, number, attempt, try, waits), Late(stage: "issue", ..) ->
      uncertain(order, number, attempt, try, waits, "no answer in time")
    Sleeping(order, number, attempt, try, waits), Wake(..) ->
      issue(order, number, attempt, try + 1, waits)
    Sleeping(order:, number:, attempt:, ..),
      IssueCame(issue:, came: Ok(outside.Authorized), ..)
    | Unsure(order:, number:, attempt:, ..),
      IssueCame(issue:, came: Ok(outside.Authorized), ..)
    ->
      case issue.key == key(order, attempt) {
        True -> issued_now(order, number)
        False -> stay()
      }
    Unsure(order, number, attempt, wait, _), AnswerIssue(wait: at, word:, ..) ->
      case at == wait, word {
        False, _ -> Error(StaleWait(wait))
        True, AskAgain(_) -> issue(order, number, attempt, 1, wait)
        True, SaysIssued(_) -> issued_now(order, number)
        True, SaysNeverIssued(by, reason) ->
          done(
            Abandoned(by, "the issuer never issued it: " <> reason),
            give_back_voided(order),
          )
      }
    Unsure(..), Resolve(..) -> Error(IssueMayHaveHappened)
    IssueRefusedWait(order, number, attempt, wait, _),
      Resolve(wait: at, word:, ..)
    ->
      case at == wait, word {
        False, _ -> Error(StaleWait(wait))
        True, Retry(_) -> issue(order, number, attempt + 1, 1, wait)
        True, Abandon(by, reason) ->
          done(Abandoned(by, reason), give_back_voided(order))
      }

    // A person's word where it does not fit is refused.
    _, Approve(..)
    | _, ApproveAnyway(..)
    | _, Decline(..)
    | _, Resolve(..)
    | _, AnswerIssue(..)
    -> Error(NotNow)
    // Anything else that arrives (a late answer, a hold ending after the
    // verdict, a deadline with nothing to do) changes nothing: never a
    // refusal, which would park what only arrived late.
    _, _ -> stay()
  }
}

/// Once the order is done: what arrives late (an answer, a result, a hold
/// ending, a deadline) is taken with nothing to do, but a number or a hold
/// granted after the end is let go; an open or a person's word is refused.
pub fn after(
  _state: State,
  command: Command,
) -> Result(List(Effect(Command)), Refusal) {
  case command {
    Open(..) -> Error(AlreadyOpen)
    NumberCame(asked: numbers.Take(series, order), came: Answered(_), ..) ->
      Ok([canton.tell(numbers.inbox(), numbers.Free(series, order))])
    CreditCame(asked: credit.Place(customer, order, _), came: Answered(_), ..) ->
      Ok([canton.tell(credit.inbox(), credit.Release(customer, order))])
    PaymentCame(asked: payment.Place(customer, order, _), came: Answered(_), ..) ->
      Ok([canton.tell(payment.inbox(), payment.Release(customer, order))])
    Approve(..)
    | ApproveAnyway(..)
    | Decline(..)
    | Resolve(..)
    | AnswerIssue(..) -> Error(NotNow)
    NumberCame(..)
    | CreditCame(..)
    | PaymentCame(..)
    | HoldEnded(..)
    | Recommended(..)
    | IssueCame(..)
    | Late(..)
    | Wake(..) -> Ok([])
  }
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
fn refused(order: Order, part: String, reason: String) {
  done(RefusedBy(part, reason), release(order))
}

/// All three granted: on to the decision; until then, it waits on.
fn gathered(holding: State) -> Result(Next(State, Command), Refusal) {
  case holding {
    Holding(order, Some(n), True, True) ->
      Ok(
        wait(Deciding(order, n), [
          canton.call(outside.model(), outside.Asked(order.id, order.amount)),
        ]),
      )
    _ -> Ok(wait(holding, []))
  }
}

fn approving(order, number, recommended, why) {
  Ok(wait(Approving(order, number, recommended, why), []))
}

/// The verdict is to proceed: confirm the number first.
fn proceed(order: Order, number: Int) -> Result(Next(State, Command), Refusal) {
  confirm(order, number, NumberPart, False, 0)
}

fn confirm(
  order: Order,
  number: Int,
  part: Part,
  again: Bool,
  waits: Int,
) -> Result(Next(State, Command), Refusal) {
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
  Ok(wait(Confirming(order, number, part, again, waits), [ask]))
}

fn retake(order: Order, number: Int, part: Part, wait: Int) {
  confirm(order, number, part, True, wait)
}

fn refused_confirm(order, number, part, again, waits, reason) {
  let why = case again {
    False -> "the " <> part_name(part) <> " confirm refused: " <> reason
    True -> part_name(part) <> "'s hold, again refused: " <> reason
  }
  Ok(wait(Resolving(order, number, part, waits + 1, why), []))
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
) -> Result(Next(State, Command), Refusal) {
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
  Ok(
    wait(Issuing(order, number, attempt, try, waits), [
      canton.call(outside.issuer(), request),
    ]),
  )
}

fn uncertain(order, number, attempt, try, waits, reason) {
  case try < issue_tries {
    True -> Ok(wait(Sleeping(order, number, attempt, try, waits), []))
    False ->
      Ok(
        wait(
          Unsure(
            order,
            number,
            attempt,
            waits + 1,
            " after " <> int.to_string(try) <> " tries: " <> reason,
          ),
          [],
        ),
      )
  }
}

fn issued_now(
  order: Order,
  number: Int,
) -> Result(Next(State, Command), Refusal) {
  done(Issued(number), [
    canton.announce(
      issued(),
      IssuedFact(order.id, order.series, order.customer, number, order.amount),
    ),
  ])
}

/// Before the verdict: let every hold go.
fn release(order: Order) -> List(Effect(Command)) {
  [
    canton.tell(numbers.inbox(), numbers.Free(order.series, order.id)),
    canton.tell(credit.inbox(), credit.Release(order.customer, order.id)),
    canton.tell(payment.inbox(), payment.Release(order.customer, order.id)),
  ]
}

/// After the verdict, by a person's word, before anything was shown
/// outside: what was confirmed is given back, what was held let go.
fn give_back(order: Order) -> List(Effect(Command)) {
  [
    canton.tell(numbers.inbox(), numbers.Free(order.series, order.id)),
    canton.tell(credit.inbox(), credit.Restore(order.customer, order.id)),
    canton.tell(payment.inbox(), payment.Refund(order.customer, order.id)),
  ]
}

/// The same once the issuer was asked: the number is voided, never given
/// to another order.
fn give_back_voided(order: Order) -> List(Effect(Command)) {
  [
    canton.tell(numbers.inbox(), numbers.Void(order.series, order.id)),
    canton.tell(credit.inbox(), credit.Restore(order.customer, order.id)),
    canton.tell(payment.inbox(), payment.Refund(order.customer, order.id)),
  ]
}

pub fn initial() -> Run(State, Command) {
  workflow.not_started(flow())
}

pub fn definition(
  storage: Storage(Run(State, Command), Command, workflow.Moved(State, Command)),
) -> canton.Definition(Run(State, Command), Command, Nil, Refusal) {
  canton.context(
    decider: workflow.decider(flow()),
    storage:,
    accepts: inbox(),
    answer: canton.no_answer,
    hears: [
      canton.on_answer(numbers.inbox(), fn(partition, asked, came) {
        NumberCame(contract.partition_text(partition), asked, came)
      }),
      canton.on_answer(credit.inbox(), fn(partition, asked, came) {
        CreditCame(contract.partition_text(partition), asked, came)
      }),
      canton.on_answer(payment.inbox(), fn(partition, asked, came) {
        PaymentCame(contract.partition_text(partition), asked, came)
      }),
      canton.on_fact(credit.ended(), fn(ended) {
        option.Some(HoldEnded(ended.order, CreditPart, ended.why))
      }),
      canton.on_fact(payment.ended(), fn(ended) {
        option.Some(HoldEnded(ended.order, PaymentPart, ended.why))
      }),
      canton.on_result(outside.model(), fn(partition, _asked, came) {
        Recommended(contract.partition_text(partition), result_of(came))
      }),
      canton.on_result(outside.issuer(), fn(partition, issue, came) {
        IssueCame(contract.partition_text(partition), issue, result_of(came))
      }),
    ],
  )
}

/// A call's result as these rules read it: a person's skip of the call
/// leaves its outcome unknown.
fn result_of(
  came: contract.Reply(output, contract.Uncertain),
) -> Result(output, contract.Uncertain) {
  case came {
    contract.Answered(output) -> Ok(output)
    contract.Refused(uncertain) -> Error(uncertain)
    contract.PassedOver(by:, because:) ->
      Error(contract.Uncertain("passed over by " <> by <> ": " <> because))
  }
}
