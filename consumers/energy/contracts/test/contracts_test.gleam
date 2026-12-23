import contracts.{Ports}
import contracts/formats.{Row}
import contracts/memory
import contracts/month
import contracts/offer
import gleam/list
import gleam/option.{None, Some}
import gleeunit
import scenario
import shire/codec
import shire/port
import shire/runtime

pub fn main() -> Nil {
  gleeunit.main()
}

/// `contracts_postgres` does the same to the tables.
pub fn the_constraints_refuse_for_a_port_that_forgets_to_look_test() {
  let ports =
    Ports(
      ..memory.ports(),
      contract: port.memory(
          load: fn(books, c) { #(None, memory.load_contract(books, c).1) },
          save: memory.save_contract,
        )
        |> memory.constrained,
      offer: port.memory(
          load: fn(books, c) {
            let #(offer, facts) = memory.load_offer(books, c)
            #(offer, offer.Facts(..facts, next_switch: Some(1)))
          },
          save: memory.save_offer,
        )
        |> memory.constrained,
    )
  let assert Ok(app) = contracts.new(ports, contracts.waits())
  let store = runtime.memory(app.definition, memory.empty())
  let assert Ok(store) = runtime.at(store, month.start(scenario.february))
  scenario.careless(app, store)
}

pub fn a_stage_is_written_and_read_again_test() {
  use stage <- list.each(scenario.stages())
  assert formats.row_stage(formats.stage_row(stage)) == Ok(stage)
  let assert Ok(text) = codec.encode(formats.stage(), stage)
  assert codec.decode(formats.stage(), text) == Ok(stage)
}

pub fn two_stages_have_no_row_in_common_test() {
  let rows = list.map(scenario.stages(), formats.stage_row)
  assert list.unique(rows) == rows
}

pub fn a_row_that_is_no_stage_is_not_read_test() {
  assert formats.row_stage(Row("active", None, None, None)) == Error(Nil)
  assert formats.row_stage(Row("asking", Some(1), None, None)) == Error(Nil)
  assert formats.row_stage(Row("paused", None, None, None)) == Error(Nil)
}
