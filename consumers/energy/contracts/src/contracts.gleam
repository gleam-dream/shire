//// Which tariff each household has, and how it changes to another one. Six
//// workflows, all but `tariff` rooted on the household. The rules stand in a
//// module each; this one says what each step sends, and how long it waits.
////
////     use ──────► offer ──accepted──► switch ──active──► contract
////      └─────────corrected──────────────┘ │                 └─► tariff_started
////                 asks debt, meter, grid ◄┘
////
//// This context does not know who answers its questions, nor who listens.

import contracts/contract.{type Period, type TariffStarted, Change}
import contracts/formats
import contracts/ids.{type Household, type TariffId}
import contracts/internal.{Ours}
import contracts/month.{type Month}
import contracts/offer.{type Offer}
import contracts/switch.{
  type Stage, type Switch, Active, AskingGrid, Checking, Refused, Review,
  Scheduled, Switch, Switching, Unclear, Undoing, Withdrawn,
}
import contracts/tariff.{type Tariff}
import contracts/usage.{type Heard, type Newest, type Resting}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}
import shire/codec.{type Codec}
import shire/context
import shire/event.{type Event}
import shire/port.{type Port}
import shire/workflow.{type Address, type Outlet, Accept, Refuse}

pub type Contracts(mode) {
  Contracts(
    definition: context.Definition(mode),
    tariff: Address(tariff.Command, Nil, tariff.Refusal),
    contract: Address(contract.Command, Nil, contract.Refusal),
    use_known: Address(Heard, Nil, usage.Refusal),
    offer: Address(offer.Command, offer.Standing, offer.Refusal),
    switch: Address(switch.Command, Stage, switch.Refusal),
    /// Has the household a debt? Comes back as `switch.DebtAnswered`.
    debt: Outlet(Question),
    /// Can its meter do night prices? Comes back as `switch.MeterAnswered`.
    meter: Outlet(Question),
    /// The grid operator says what came of it with `switch.GridAnswered`.
    grid: Outlet(GridOrder),
    tariff_started: Event(TariffStarted),
    /// Deletes all rows of the household that it names. It refuses while a switch
    /// is under way: the grid operator may have it, and would switch a household
    /// that nobody here knows.
    closing: Address(Household, Nil, Nil),
  )
}

/// The number of the switch comes back with the answer.
pub type Question {
  Question(household: Household, switch: Int)
}

pub type GridOrder {
  SwitchOver(household: Household, switch: Int)
  Undo(household: Household, switch: Int)
}

/// The state is what each workflow changes, and the facts what it only reads.
pub type Ports(mode) {
  Ports(
    tariff: Port(mode, tariff.Command, Option(Tariff), Nil, Tariff),
    contract: Port(
      mode,
      contract.Command,
      Option(Period),
      Option(#(TariffId, Tariff)),
      TariffStarted,
    ),
    use_known: Port(mode, Heard, Option(Int), Resting, Newest),
    offer: Port(mode, offer.Command, Option(Offer), offer.Facts, offer.Change),
    switch: Port(mode, switch.Command, Option(Switch), switch.Months, Switch),
    /// The state is whether the household has rows. The change is how many offers
    /// it has.
    closing: Port(mode, Household, Bool, Closing, Int),
  )
}

pub type Closing {
  /// An accepted offer has a switch under way before that has started.
  Closing(offers: Int, is_switching: Bool)
}

/// How long each wait is, so that a test need not wait for days.
pub type Waits {
  Waits(
    offer: Duration,
    review: Duration,
    grid: Duration,
    /// When a month begins.
    first_day: fn(Month) -> Timestamp,
  )
}

pub fn waits() -> Waits {
  let days = fn(days) { duration.hours(24 * days) }
  Waits(
    offer: days(14),
    review: days(5),
    grid: days(10),
    first_day: month.start,
  )
}

pub fn new(
  ports: Ports(mode),
  waits: Waits,
) -> Result(Contracts(mode), context.Problem) {
  let ctx =
    context.rooted("contracts", formats.household()) |> context.revision(1)
  let #(ctx, tariff) =
    workflow.apart(
      ctx,
      "tariff",
      identity: formats.tariff_id(),
      command: codec.initial("tariff", formats.tariff_command()),
      key: fn(c) { c.tariff },
      answer: codec.initial("tariff answer", codec.unit),
      refusal: codec.initial("tariff refusal", formats.tariff_refusal()),
    )
  let #(ctx, contract) =
    workflow.at(
      ctx,
      "contract",
      command: codec.initial("contract", formats.contract_command()),
      key: fn(c) { c.household },
      answer: codec.initial("contract answer", codec.unit),
      refusal: codec.initial("contract refusal", formats.contract_refusal()),
    )
  let #(ctx, use_known) =
    workflow.at(
      ctx,
      "use",
      command: codec.initial("use", formats.heard()),
      key: fn(c) { c.household },
      answer: codec.initial("use answer", codec.unit),
      refusal: codec.initial("use refusal", formats.use_refusal()),
    )
  let #(ctx, offer) =
    workflow.under(
      ctx,
      "offer",
      part: formats.offer_id(),
      command: codec.initial("offer", formats.offer_command()),
      key: fn(c) { #(c.household, c.offer) },
      answer: codec.initial("offer answer", formats.standing()),
      refusal: codec.initial("offer refusal", formats.offer_refusal()),
    )
  let #(ctx, switch) =
    workflow.at(
      ctx,
      "switch",
      command: codec.initial("switch", formats.switch_command()),
      key: fn(c) { c.household },
      answer: codec.initial("switch answer", formats.stage()),
      refusal: codec.initial("switch refusal", formats.switch_refusal()),
    )
  let #(ctx, closing) =
    workflow.at(
      ctx,
      "closing",
      command: formats.household(),
      key: fn(household) { household },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, expiry) =
    workflow.deadline(ctx, "offer expires", of: offer, to: offer)
  let #(ctx, patience) =
    workflow.deadline(ctx, "switch waits", of: switch, to: switch)
  let question = codec.initial("question", question())
  let #(ctx, debt) = workflow.outlet(ctx, "debt", question)
  let #(ctx, meter) = workflow.outlet(ctx, "meter", question)
  let #(ctx, grid) =
    workflow.outlet(ctx, "grid", codec.initial("grid order", grid_order()))
  let #(ctx, tariff_started) =
    event.declare(
      ctx,
      "tariff_started",
      command: codec.initial("tariff started", formats.tariff_started()),
      key: fn(started) {
        started.household.id <> "/" <> int.to_string(started.from.count)
      },
    )

  let selling =
    workflow.define(
      tariff,
      ports.tariff,
      decide: fn(tariff, _, command, _) {
        tariff.decide(tariff, command) |> decision(fn(_) { Nil })
      },
      evolve: fn(_, tariff) { Some(tariff) },
      react: fn(_, _) { [] },
    )
  let contracting =
    workflow.define(
      contract,
      ports.contract,
      decide: fn(latest, tariff, command, now) {
        contract.decide(latest, tariff, command, now)
        |> decision(fn(_) { Nil })
        |> workflow.Unless(
          constraint: "one_tariff_a_month",
          refusal: contract.MonthTaken,
        )
      },
      evolve: fn(_, started: TariffStarted) {
        Some(contract.Period(started.from, started.tariff))
      },
      react: fn(step, _) { [event.announce(tariff_started, step.change)] },
    )
  let hearing =
    workflow.define(
      use_known,
      ports.use_known,
      decide: fn(known, resting, heard, _) {
        usage.decide(known, resting, heard) |> decision(fn(_) { Nil })
      },
      evolve: fn(_, newest: Newest) { Some(newest.version) },
      react: fn(step, _) {
        let household = step.command.household
        let corrects = step.change.corrects
        let offers = {
          use id <- list.map(corrects.offers)
          workflow.send(offer, offer.MonthCorrected(household, id, Ours))
        }
        case corrects.switch {
          True -> [
            workflow.send(switch, switch.MonthCorrected(household, Ours)),
            ..offers
          ]
          False -> offers
        }
      },
    )
  let offering =
    workflow.define(
      offer,
      ports.offer
        |> port.recorded(formats.offer_state(), formats.offer_facts()),
      decide: fn(offer, facts, command, _) {
        offer.decide(offer, facts, command)
        |> decision(offer.standing)
        |> workflow.Unless(
          constraint: "one_offer_a_switch",
          refusal: offer.SwitchOpen,
        )
      },
      evolve: offer.evolve,
      react: fn(step, now) {
        let #(household, id) = #(step.command.household, step.command.offer)
        case offer.standing(step.change) {
          offer.Saved -> [
            workflow.arm(
              expiry,
              offer.TimeUp(household, id, Ours),
              due: timestamp.add(now, waits.offer),
            ),
          ]
          offer.Accepted(number) -> [
            workflow.disarm(expiry),
            workflow.send(switch, switch.Start(household, number, Ours)),
          ]
          offer.Discarded | offer.Expired | offer.Outdated -> [
            workflow.disarm(expiry),
          ]
        }
      },
    )
  let switching =
    workflow.define(
      switch,
      ports.switch
        |> port.recorded(formats.switch_state(), formats.switch_facts()),
      decide: fn(switch, months, command, now) {
        switch.decide(switch, months, command, now, waits.first_day)
        |> decision(fn(switch: Switch) { switch.stage })
      },
      evolve: fn(_, switch) { Some(switch) },
      // What a switch does when it enters a stage. While it stays in one, its
      // deadline stays too.
      react: fn(step, now) {
        let household = step.command.household
        let Switch(number:, stage:) = step.change
        let wait_until = fn(due) {
          workflow.arm(patience, switch.TimeUp(household, Ours), due:)
        }
        let before = option.map(step.before, fn(switch) { switch.stage })
        case before, stage {
          Some(Checking(..)), Checking(..)
          | Some(Review(_)), Review(_)
          | Some(AskingGrid(Switching(_))), AskingGrid(Switching(_))
          -> []
          _, Checking(..) -> [
            workflow.publish(debt, Question(household, number)),
            workflow.publish(meter, Question(household, number)),
          ]
          _, Review(_) -> [wait_until(timestamp.add(now, waits.review))]
          _, AskingGrid(question) -> {
            let order = case question {
              Switching(_) -> SwitchOver(household, number)
              Undoing(_) -> Undo(household, number)
            }
            [
              workflow.publish(grid, order),
              wait_until(timestamp.add(now, waits.grid)),
            ]
          }
          _, Scheduled(from) | _, switch.Fixed(from) -> [
            wait_until(waits.first_day(from)),
          ]
          _, Active(from) -> [
            workflow.disarm(patience),
            workflow.send(contract, Change(household, number, from, Ours)),
          ]
          _, Unclear(_) | _, Refused(_) | _, Withdrawn | _, switch.Outdated -> [
            workflow.disarm(patience),
          ]
        }
      },
    )
  let close =
    workflow.define(
      closing,
      ports.closing,
      decide: fn(_, found: Closing, _, _) {
        case found.is_switching {
          True -> Refuse(Nil)
          False -> Accept(Nil, found.offers)
        }
      },
      evolve: fn(_, _) { False },
      react: fn(_, _) { [] },
    )
  use definition <- result.map(
    ctx
    |> context.workflow(selling)
    |> context.workflow(contracting)
    |> context.workflow(hearing)
    |> context.workflow(offering)
    |> context.workflow(switching)
    |> context.workflow(close)
    |> context.build,
  )
  Contracts(
    definition:,
    tariff:,
    contract:,
    use_known:,
    offer:,
    switch:,
    debt:,
    meter:,
    grid:,
    tariff_started:,
    closing:,
  )
}

/// Whether a command, a question, an order or an event is about the household, for
/// `runtime.erase`.
pub fn about(
  household: Household,
) -> fn(String, String, Timestamp) -> Result(Bool, Nil) {
  fn(name, text, _) {
    case name {
      "tariff" ->
        decode("tariff", formats.tariff_command(), text, fn(_) { None })
      "contract" -> {
        use c <- decode("contract", formats.contract_command(), text)
        Some(c.household)
      }
      "use" -> {
        use c <- decode("use", formats.heard(), text)
        Some(c.household)
      }
      "offer" -> {
        use c <- decode("offer", formats.offer_command(), text)
        Some(c.household)
      }
      "switch" -> {
        use c <- decode("switch", formats.switch_command(), text)
        Some(c.household)
      }
      "debt" | "meter" -> {
        use q <- decode("question", question(), text)
        Some(q.household)
      }
      "grid" -> {
        use order <- decode("grid order", grid_order(), text)
        Some(order.household)
      }
      "tariff_started" -> {
        use started <- decode("tariff started", formats.tariff_started(), text)
        Some(started.household)
      }
      "closing" -> codec.decode(formats.household(), text) |> result.map(Some)
      _ -> Error(Nil)
    }
    |> result.map(fn(named) { named == Some(household) })
  }
}

fn decode(
  name: String,
  codec: Codec(a),
  text: String,
  household: fn(a) -> Option(Household),
) -> Result(Option(Household), Nil) {
  codec.decode(codec.initial(name, codec), text) |> result.map(household)
}

fn decision(
  decided: Result(change, refusal),
  answer: fn(change) -> answer,
) -> workflow.Decision(answer, change, refusal) {
  case decided {
    Ok(change) -> Accept(answer(change), change)
    Error(refusal) -> Refuse(refusal)
  }
}

fn question() -> Codec(Question) {
  codec.map(
    codec.pair(formats.household(), codec.integer),
    format: "question",
    into: fn(q: Question) { #(q.household, q.switch) },
    from: fn(p) { Ok(Question(p.0, p.1)) },
  )
}

fn grid_order() -> Codec(GridOrder) {
  let numbered = codec.pair(formats.household(), codec.integer)
  let switch = codec.variant("switch", numbered, fn(p) { SwitchOver(p.0, p.1) })
  let undo = codec.variant("undo", numbered, fn(p) { Undo(p.0, p.1) })
  use order <- codec.variants([codec.case_of(switch), codec.case_of(undo)])
  let numbered = #(order.household, order.switch)
  case order {
    SwitchOver(..) -> codec.tag(switch, numbered)
    Undo(..) -> codec.tag(undo, numbered)
  }
}
