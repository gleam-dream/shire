// Arming a timer in a workflow's move, which says what it waits on in
// `until:` alone.
import gleam/time/timestamp.{type Timestamp}
import shire
import shire/workflow

pub type Ping {
  Ping
}

pub fn proof() {
  workflow.reacting(fn(state: Int, at: Timestamp, _: Nil) {
    Ok(
      workflow.Wait(
        state:,
        until: workflow.deadline(at:, fires: Ping),
        effects: [shire.arm(at:, timer: Ping)],
      ),
    )
  })
}
