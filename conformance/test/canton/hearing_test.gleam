//// Hearing facts on the memory backend only: a fact whose first signal's
//// turn committed with its reply lost, under the simulation's faults, and
//// a position read back from its text.

import canton
import canton/contract
import canton/memory
import canton/simulation.{LoseReply}
import canton/system.{Retrying, Settled}
import canton_conformance/rig
import canton_conformance/support/listing
import canton_conformance/support/split.{added, heard, send, t0, world}
import canton_conformance/support/tabs
import gleam/time/duration

pub fn a_fact_whose_first_signal_committed_with_its_reply_lost_is_delivered_again_test() {
  let clock = memory.clock(at: t0())
  let #(backend, faulty) = simulation.faulty(memory.backend(clock))
  let world = world(rig.memory(), backend, canton.FromBeginning, fn() { False })
  send(world, "o", tabs.Open("t1"))
  send(world, "a", tabs.Add("t1", 5))
  // The first turn commits and its reply is lost: whether it committed is
  // not known, and the line is delivered again.
  simulation.inject(faulty, [LoseReply])
  let assert Retrying(_, _) = listing.perform(world.system, added(2))
  assert simulation.injected(faulty) == [LoseReply]
  memory.advance(clock, by: duration.hours(1))
  assert listing.perform(world.system, added(2)) == Settled
  assert heard(world, "t1") == [#("t1", 5)]
  assert heard(world, "all") == [#("t1", 5)]
}

pub fn a_position_reads_back_from_its_text_and_no_other_text_test() {
  let position = contract.beginning()
  assert contract.position_from_text(contract.position_text(position))
    == Ok(position)
  assert contract.position_from_text("") == Error(Nil)
  assert contract.position_from_text("1:x:a") == Error(Nil)
  assert contract.position_from_text("-1:0:a") == Error(Nil)
}
