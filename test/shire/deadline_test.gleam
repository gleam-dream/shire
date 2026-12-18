//// What the types of the deadlines' state machines rule out.

import shire
import shire/contract
import shire/system.{type StateMachine}

pub fn a_signal_cannot_be_sent_test() {
  // `send` takes the state machine's commands, and no inbox carries a signal:
  // these annotations hold only while no signal can be sent.
  let _send: fn(
    StateMachine(state, command, signal, answer, refusal, origin),
    contract.Id,
    origin,
    command,
  ) -> shire.Answer(answer, refusal) = system.send
  let _tell: fn(contract.Inbox(command, answer, refusal), command) ->
    shire.Effect(signal) = shire.tell
  let _ask: fn(contract.Inbox(command, answer, refusal), command) ->
    shire.Effect(signal) = shire.ask
  Nil
}
