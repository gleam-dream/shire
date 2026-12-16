//// Test support: the ids the library derives for the turns of its work.

import canton/contract.{type Id}
import canton/work.{type Work, Deliver, Fire}

/// The id the turn of a delivery runs under, in the reader's partition
/// `into`; of a firing, the id of its instance; of a call, its own.
pub fn of(work: Work, into into: String) -> Id {
  case work {
    work.Call(line) ->
      contract.call_id(of: line.of, partition: line.partition, seq: line.seq)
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
