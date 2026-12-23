//// The ports in memory.

import gleam/dict.{type Dict}
import gleam/int
import gleam/list
import gleam/option
import metering.{type Ports, Ports}
import metering/meter.{type Meter, Booked}
import metering/reading.{type Month, type Reading, Facts, Known, Missing}
import shire/port.{type Memory}

/// The meters by household, and their months.
pub type Meters {
  Meters(meters: Dict(String, Meter), months: Dict(#(String, Int), Month))
}

pub fn no_meters() -> Meters {
  Meters(meters: dict.new(), months: dict.new())
}

pub fn ports() -> Ports(Memory(Meters)) {
  Ports(
    meter: port.memory(
      load: fn(all: Meters, c: meter.Command) {
        #(option.from_result(dict.get(all.meters, c.household)), Nil)
      },
      save: fn(all, s) {
        Meters(
          ..all,
          meters: dict.insert(all.meters, s.command.household, s.change),
        )
      },
    ),
    reading: port.memory(
      load: fn(all: Meters, c: reading.Command) {
        #(
          option.from_result(dict.get(all.months, #(c.household, c.month))),
          Facts(
            has_meter: dict.has_key(all.meters, c.household),
            earlier: list.map(year(all, c.household, before: c.month), fn(m) {
              m.1
            }),
          ),
        )
      },
      save: fn(all, s) {
        let key = #(s.command.household, s.command.month)
        Meters(..all, months: dict.insert(all.months, key, s.change))
      },
    ),
    closing: port.memory(
      load: fn(all: Meters, household) {
        let verifying = fn(key: #(String, Int), month) {
          case month {
            Known(verifying:, ..) -> verifying && key.0 == household
            Missing -> False
          }
        }
        let is_booked = case dict.get(all.meters, household) {
          Ok(Booked(..)) -> True
          _ -> False
        }
        let is_verifying = !dict.is_empty(dict.filter(all.months, verifying))
        #(dict.has_key(all.meters, household), is_booked || is_verifying)
      },
      save: fn(all, s) {
        Meters(
          meters: dict.delete(all.meters, s.command),
          months: dict.filter(all.months, fn(key, _) { key.0 != s.command }),
        )
      },
    ),
  )
}

/// The last twelve months with a reading before this one, the last one first.
pub fn year(
  all: Meters,
  household: String,
  before before: Int,
) -> List(#(Int, Reading)) {
  dict.to_list(all.months)
  |> list.filter_map(fn(entry) {
    case entry {
      #(#(home, month), Known(reading, _))
        if home == household && month < before
      -> Ok(#(month, reading))
      _ -> Error(Nil)
    }
  })
  |> list.sort(fn(a, b) { int.compare(b.0, a.0) })
  |> list.take(12)
}
