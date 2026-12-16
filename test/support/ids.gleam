//// Test support: the ids the library derives for the turns of its work.

import canton/contract.{type Id}
import canton/work.{type Work, Deliver, Fire}

/// The id the turn of a delivery runs under, in the reader's partition
/// `into`; of a firing, the id of its instance.
pub fn of(work: Work, into into: String) -> Id {
  case work {
    work.Call(line) ->
      contract.delivery_id(
        reader: line.of,
        of: line.of,
        partition: line.partition,
        seq: line.seq,
        into: contract.partition(into),
      )
    Deliver(reader, line) ->
      contract.delivery_id(
        reader:,
        of: line.of,
        partition: line.partition,
        seq: line.seq,
        into: contract.partition(into),
      )
    Fire(timer) ->
      contract.firing_id(
        of: timer.of,
        partition: timer.partition,
        signal: timer.signal,
        generation: timer.generation,
      )
  }
}
