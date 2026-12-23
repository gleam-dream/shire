//// The meters of the households and what they read. `meter` is one household's
//// meter, `reading` one month of it. This context does not know who asks it, or
//// who hears of a reading.

import gleam/int
import gleam/option.{type Option, Some}
import gleam/result
import gleam/string
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}
import metering/meter.{type Meter}
import metering/reading.{type Month, type UseKnown}
import shire/codec.{type Codec}
import shire/context
import shire/event.{type Event}
import shire/port.{type Port}
import shire/workflow.{type Address, Accept, Refuse}

pub type Metering(mode) {
  Metering(
    definition: context.Definition(mode),
    meter: Address(meter.Command, Nil, meter.Refusal),
    reading: Address(reading.Command, reading.Answer, reading.Refusal),
    use_known: Event(UseKnown),
    /// Deletes all rows of the household that it names. It refuses while a visit is
    /// to come, for its meter or after a doubt, because whoever asked is owed an
    /// answer.
    closing: Address(String, Nil, Nil),
  )
}

/// A change is the meter or the month as it is from then on.
pub type Ports(mode) {
  Ports(
    meter: Port(mode, meter.Command, Option(Meter), Nil, Meter),
    reading: Port(mode, reading.Command, Option(Month), reading.Facts, Month),
    /// The state is whether the household has rows, and the fact whether somebody
    /// is owed an answer about it.
    closing: Port(mode, String, Bool, Bool, Nil),
  )
}

/// How long this context waits for people.
pub type Waits {
  Waits(
    /// From the question to the visit, and from a missed visit to the next.
    until_visit: Duration,
    /// From the visit to the report of the visitor.
    to_report: Duration,
    /// From the end of a month to its reading.
    to_read: Duration,
    /// From the first doubt to the report of the visitor.
    to_look: Duration,
  )
}

pub fn waits() -> Waits {
  let days = fn(n) { duration.hours(24 * n) }
  Waits(
    until_visit: days(14),
    to_report: days(1),
    to_read: days(10),
    to_look: days(14),
  )
}

pub fn new(
  ports: Ports(mode),
  waits: Waits,
) -> Result(Metering(mode), context.Problem) {
  let ctx = context.rooted("metering", codec.text) |> context.revision(1)
  let #(ctx, use_known) =
    event.declare(ctx, "use_known", command: reading.use_known(), key: fn(u) {
      [u.household, int.to_string(u.month), int.to_string(u.reading.version)]
      |> string.join("/")
    })
  let #(ctx, meter) =
    workflow.at(
      ctx,
      "meter",
      command: codec.initial("meter", meter.command()),
      key: fn(c) { c.household },
      answer: codec.initial("meter answer", codec.unit),
      refusal: codec.initial("meter refusal", meter.refusal()),
    )
  let #(ctx, reading) =
    workflow.under(
      ctx,
      "reading",
      part: codec.integer,
      command: codec.initial("reading", reading.command()),
      key: fn(c) { #(c.household, c.month) },
      answer: codec.initial("reading answer", reading.answer()),
      refusal: codec.initial("reading refusal", reading.refusal()),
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
  let #(ctx, unreported) =
    workflow.deadline(ctx, "unreported", of: meter, to: meter)
  let #(ctx, estimate) =
    workflow.deadline(ctx, "estimate", of: reading, to: reading)
  let #(ctx, give_up) =
    workflow.deadline(ctx, "give_up", of: reading, to: reading)

  let metering =
    workflow.define(
      meter,
      ports.meter,
      decide: fn(meter, _, command, now) {
        meter.decide(meter, command, now, waits.until_visit)
      },
      evolve: fn(_, meter) { Some(meter) },
      react: fn(step, _) { meter.react(step, unreported, waits.to_report) },
    )
  let read =
    workflow.define(
      reading,
      ports.reading,
      decide: reading.decide,
      evolve: fn(_, month) { Some(month) },
      react: fn(step, now) {
        reading.react(
          step,
          now,
          use_known:,
          estimate:,
          to_read: waits.to_read,
          give_up:,
          to_look: waits.to_look,
        )
      },
    )
  let close =
    workflow.define(
      closing,
      ports.closing,
      decide: fn(_, owes, _, _) {
        case owes {
          True -> Refuse(Nil)
          False -> Accept(Nil, Nil)
        }
      },
      evolve: fn(_, _) { False },
      react: fn(_, _) { [] },
    )
  use definition <- result.map(
    ctx
    |> context.workflow(metering)
    |> context.workflow(read)
    |> context.workflow(close)
    |> context.build,
  )
  Metering(definition:, meter:, reading:, use_known:, closing:)
}

/// Whether a command, an event or its copy is about the household, for
/// `runtime.erase`.
pub fn about(
  household: String,
) -> fn(String, String, Timestamp) -> Result(Bool, Nil) {
  fn(name, text, _) {
    case name {
      "meter" -> {
        decode(codec.initial("meter", meter.command()), text, fn(c) {
          c.household
        })
      }
      "reading" -> {
        decode(codec.initial("reading", reading.command()), text, fn(c) {
          c.household
        })
      }
      "use_known" -> decode(reading.use_known(), text, fn(u) { u.household })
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
