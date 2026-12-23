//// What each household is billed. `bill` is one month of a household, `account`
//// takes the tariffs that start, and `debt` answers whether it owes anything.
////
//// The same rules run in memory for a simulation: a bill needs a tariff and a
//// use, and no delivery. Its letters then stay in the queue of the memory store.

import billing/account.{
  type AskDebt, type Debt, type Started, type TariffStarted,
}
import billing/bill.{type Bill, type Doubt, type Letter, type PaymentOverdue}
import billing/price.{type Tariff}
import gleam/int
import gleam/list
import gleam/option.{type Option, Some}
import gleam/result
import gleam/string
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}
import shire/codec.{type Codec}
import shire/context
import shire/event.{type Event}
import shire/port.{type Port}
import shire/workflow.{type Address, type Outlet, Accept}

pub type Billing(mode) {
  Billing(
    definition: context.Definition(mode),
    account: Address(TariffStarted, Nil, account.Refusal),
    debt: Address(AskDebt, Debt, Nil),
    bill: Address(bill.Command, Nil, bill.Refusal),
    letters: Outlet(Letter),
    /// Metering's answer comes back as `bill.Answered`.
    doubts: Outlet(Doubt),
    payment_overdue: Event(PaymentOverdue),
    /// Deletes all rows of the household that it names.
    closing: Address(String, Nil, Nil),
  )
}

pub type Ports(mode) {
  Ports(
    /// The state is the tariff that starts in the month. The facts are the
    /// months from then on that have a bill.
    account: Port(mode, TariffStarted, Option(Tariff), List(Int), Started),
    /// The fact is what is past due of all the household's bills.
    debt: Port(mode, AskDebt, Nil, Int, Nil),
    /// The fact is the tariff that the household has in the month.
    bill: Port(mode, bill.Command, Option(Bill), Option(Tariff), Bill),
    /// The state is whether the household has rows. The fact, and the change, is
    /// how many bills it has.
    closing: Port(mode, String, Bool, Int, Int),
  )
}

/// How long a household has to pay.
pub fn to_pay() -> Duration {
  duration.hours(24 * 14)
}

pub fn new(
  ports: Ports(mode),
  to_pay: Duration,
) -> Result(Billing(mode), context.Problem) {
  let ctx = context.rooted("billing", codec.text) |> context.revision(1)
  let #(ctx, letters) =
    workflow.outlet(ctx, "letters", codec.initial("letter", bill.letter()))
  let #(ctx, doubts) =
    workflow.outlet(ctx, "doubts", codec.initial("doubt", bill.doubt()))
  let #(ctx, payment_overdue) =
    event.declare(
      ctx,
      "payment_overdue",
      command: codec.initial("payment overdue", bill.payment_overdue()),
      key: fn(o) {
        let due = timestamp.to_rfc3339(o.due, duration.seconds(0))
        string.join([o.household, int.to_string(o.month), due], "/")
      },
    )
  let #(ctx, account) =
    workflow.at(
      ctx,
      "account",
      command: codec.initial("account", account.command()),
      key: fn(c) { c.household },
      answer: codec.initial("account answer", codec.unit),
      refusal: codec.initial("account refusal", account.refusal()),
    )
  let #(ctx, debt) =
    workflow.at(
      ctx,
      "debt",
      command: codec.initial("debt", account.ask_debt()),
      key: fn(c) { c.household },
      answer: codec.initial("debt answer", account.debt_answer()),
      refusal: codec.unit,
    )
  let #(ctx, bill) =
    workflow.under(
      ctx,
      "bill",
      part: codec.integer,
      command: codec.initial("bill", bill.command()),
      key: fn(c) { #(c.household, c.month) },
      answer: codec.initial("bill answer", codec.unit),
      refusal: codec.initial("bill refusal", bill.refusal()),
    )
  let #(ctx, closing) =
    workflow.at(
      ctx,
      "closing",
      command: codec.text,
      key: fn(household) { household },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, fall_due) = workflow.deadline(ctx, "fall_due", of: bill, to: bill)

  let accounting =
    workflow.define(
      account,
      ports.account,
      decide: fn(before, billed, command, _) {
        account.decide(before, billed, command)
      },
      evolve: fn(_, started) { Some(started.tariff) },
      react: fn(step, _) {
        use month <- list.map(step.change.billed)
        workflow.send(bill, bill.Reprice(step.command.household, month))
      },
    )
  let answering =
    workflow.define(
      debt,
      ports.debt,
      decide: fn(_, owed, _, _) { Accept(account.debt(owed), Nil) },
      evolve: fn(_, _) { Nil },
      react: fn(_, _) { [] },
    )
  let billing =
    workflow.define(
      bill,
      ports.bill,
      decide: fn(bill, tariff, command, now) {
        bill.decide(bill, tariff, command, timestamp.add(now, to_pay))
      },
      evolve: fn(_, bill) { Some(bill) },
      react: fn(step, _) {
        bill.react(step, letters:, doubts:, payment_overdue:, fall_due:)
      },
    )
  let close =
    workflow.define(
      closing,
      ports.closing,
      decide: fn(_, bills, _, _) { Accept(Nil, bills) },
      evolve: fn(_, _) { False },
      react: fn(_, _) { [] },
    )
  use definition <- result.map(
    ctx
    |> context.workflow(accounting)
    |> context.workflow(answering)
    |> context.workflow(billing)
    |> context.workflow(close)
    |> context.build,
  )
  Billing(
    definition:,
    account:,
    debt:,
    bill:,
    letters:,
    doubts:,
    payment_overdue:,
    closing:,
  )
}

/// Whether a command, a letter, a doubt or an event is about the household, for
/// `runtime.erase`.
pub fn about(
  household: String,
) -> fn(String, String, Timestamp) -> Result(Bool, Nil) {
  fn(name, text, _) {
    case name {
      "account" -> {
        decode(codec.initial("account", account.command()), text, fn(c) {
          c.household
        })
      }
      "debt" -> {
        decode(codec.initial("debt", account.ask_debt()), text, fn(c) {
          c.household
        })
      }
      "bill" -> {
        decode(codec.initial("bill", bill.command()), text, fn(c) {
          c.household
        })
      }
      "letters" ->
        decode(codec.initial("letter", bill.letter()), text, fn(l) {
          l.household
        })
      "doubts" ->
        decode(codec.initial("doubt", bill.doubt()), text, fn(d) { d.household })
      "payment_overdue" ->
        decode(
          codec.initial("payment overdue", bill.payment_overdue()),
          text,
          fn(o) { o.household },
        )
      "closing" -> decode(codec.text, text, fn(household) { household })
      _ -> Error(Nil)
    }
    |> result.map(fn(named) { named == household })
  }
}

fn decode(
  codec: Codec(a),
  text: String,
  household: fn(a) -> String,
) -> Result(String, Nil) {
  codec.decode(codec, text) |> result.map(household)
}
