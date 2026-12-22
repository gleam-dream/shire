//// Obligations in memory.

import folio/error
import folio/runtime.{type Store, Accepted, Owed, Refused, Reproduced, Settled}
import gleam/dict
import gleam/option.{None, Some}
import owing.{type Rule, Cancel, Expire, Open}

fn office(rule: Rule) {
  let office = owing.office(owing.case_memory(), rule)
  #(office, runtime.checked(runtime.memory(office.definition, dict.new())))
}

pub fn direct_test() {
  let #(app, s) = office(owing.rule)
  let submit = fn(s, id, command) {
    let assert Ok(#(s, outcome)) = runtime.submit(s, id, app.cases, command)
    #(s, outcome)
  }
  let settlement = fn(s: Store(_), id) {
    let assert Ok(found) = runtime.settlement(s, id, app.cases)
    found
  }
  let #(s, first) = submit(s, "open", Open("a", 10))
  assert first == Owed
  assert settlement(s, "open") == Some(runtime.Open)
  assert settlement(s, "nothing") == None
  let #(s, ended) = submit(s, "no", Cancel("a"))
  assert ended == Accepted("cancelled")
  assert settlement(s, "open") == Some(Settled(Error("cancelled")))
  assert settlement(s, "no") == None
  // The receipt is what it was, and so is a second settlement.
  assert submit(s, "open", Open("a", 10)).1 == Owed
  let #(s, late) = submit(s, "late", Expire("a"))
  assert late == Refused("closed")
  assert settlement(s, "open") == Some(Settled(Error("cancelled")))
  assert runtime.replay(s, "open") == Ok(Reproduced)
  assert runtime.replay(s, "no") == Ok(Reproduced)
}

/// The control: a decision that settles without looking ends in a fault, and
/// the first settlement stands.
pub fn blind_test() {
  let #(app, s) = office(owing.blind)
  let assert Ok(#(s, Owed)) =
    runtime.submit(s, "open", app.cases, Open("a", 10))
  let assert Ok(#(s, _)) = runtime.submit(s, "yes", app.cases, Cancel("a"))
  assert runtime.submit(s, "late", app.cases, Expire("a"))
    == Error(error.Invalid("settlement"))
  assert runtime.settlement(s, "open", app.cases)
    == Ok(Some(Settled(Error("cancelled"))))
}

/// One settlement ends every obligation of its instance, and only its own.
pub fn several_test() {
  let #(app, s) = office(owing.shared)
  let assert Ok(#(s, Owed)) = runtime.submit(s, "1", app.cases, Open("a", 10))
  let assert Ok(#(s, Owed)) = runtime.submit(s, "2", app.cases, Open("a", 10))
  let assert Ok(#(s, Owed)) = runtime.submit(s, "3", app.cases, Open("b", 10))
  let assert Ok(#(s, _)) = runtime.submit(s, "end", app.cases, Expire("a"))
  let ended = Ok(Some(Settled(Error("expired"))))
  assert runtime.settlement(s, "1", app.cases) == ended
  assert runtime.settlement(s, "2", app.cases) == ended
  assert runtime.settlement(s, "3", app.cases) == Ok(Some(runtime.Open))
}
