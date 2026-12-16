//// What the types of the deadlines' contexts rule out.

import canton
import canton/contract
import canton/system.{type Context}

pub fn a_signal_cannot_be_sent_test() {
  // `send` takes the context's commands, and no inbox carries a signal:
  // these annotations hold only while no signal can be sent.
  let _send: fn(
    Context(state, command, signal, answer, refusal, origin),
    contract.Id,
    origin,
    command,
  ) -> canton.Answer(answer, refusal) = system.send
  let _tell: fn(contract.Inbox(command, answer, refusal), command) ->
    canton.Effect(signal) = canton.tell
  let _ask: fn(contract.Inbox(command, answer, refusal), command) ->
    canton.Effect(signal) = canton.ask
  Nil
}
