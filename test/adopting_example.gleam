//// The worked example of `docs/adopting.md`: a person approves a run on an
//// existing screen, and the approval is the command, sent under the
//// screen's own id for it. A listing that existing code reads hears each
//// approval announced. Every gleam block of the guide is word for word in
//// this file or in the Postgres package's `test/postgres/adopting_*.gleam`
//// (`test/adopting_test.gleam`).

import gleam/list
import gleam/string
import gleam/time/timestamp
import shire.{Accept, Reaction}
import shire/contract.{Codec, DecodeError}
import shire/memory
import shire/system

pub type Approve {
  Approve(run: String, by: String)
}

fn approvals_codec() {
  Codec(
    encode: fn(approve: Approve) { approve.run <> "|" <> approve.by },
    decode: fn(text) {
      case string.split_once(text, "|") {
        Ok(#(run, by)) -> Ok(Approve(run:, by:))
        Error(Nil) -> Error(DecodeError("not an approval: " <> text))
      }
    },
  )
}

pub fn approved() {
  contract.topic(
    of: contract.name("approvals"),
    kind: "approved",
    codec: approvals_codec(),
  )
}

// Who approved each run, in order; each approval announced.
pub fn approvals() {
  let inbox =
    contract.inbox(
      of: contract.name("approvals"),
      commands: approvals_codec(),
      key: fn(approve: Approve) { contract.partition(approve.run) },
    )
  shire.state_machine(
    named: contract.inbox_name(inbox),
    storage: memory.storage(fn(_) { [] }),
    evolve: fn(approvers, by) { list.append(approvers, [by]) },
  )
  |> shire.accepts(inbox, decide: fn(_approvers, _at, approve: Approve) {
    Accept([approve.by], [shire.announce(approved(), approve)])
  })
}

// The listing existing code reads: who approved each run, as heard.
pub fn listing() {
  shire.state_machine(
    named: contract.name("listing"),
    storage: memory.storage(fn(_) { [] }),
    evolve: fn(approvers, by) { list.append(approvers, [by]) },
  )
  |> shire.hears(
    [
      shire.on_fact(approved(), from: shire.FromBeginning, as_heard: fn(heard) {
        let approve = heard.fact
        [#(contract.partition(approve.run), approve.by)]
      }),
    ],
    react: fn(_approvers, _at, by) { Reaction([by], []) },
  )
}

pub fn run() -> #(List(shire.Answer(Nil, Nil)), List(String)) {
  let origins = Codec(encode: fn(by: String) { by }, decode: Ok)
  let #(plan, approvals_handle) =
    system.plan(origins:) |> system.add(approvals())
  let #(plan, listing_handle) = system.add(plan, listing())
  let clock = memory.clock(at: timestamp.from_unix_seconds(0))
  let assert Ok(running) = system.start(plan, on: memory.backend(clock))
  let assert Ok(approvals) = system.get(running, approvals_handle)
  let assert Ok(listing) = system.get(running, listing_handle)

  // The screen's own id for the approval is the command's id.
  let approve = fn() {
    system.send(
      approvals,
      contract.id("screen-approval-17"),
      "ana",
      Approve(run: "r1", by: "ana"),
    )
  }
  let first = approve()
  // The screen never heard the answer, and sends again: applied once.
  let again = approve()
  let assert Ok(_) = system.settle(running)
  let assert Ok(listed) = system.read(listing, contract.partition("r1"))
  #([first, again], listed.state)
}
