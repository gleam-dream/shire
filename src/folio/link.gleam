//// A link joins an outlet of one context to an address of another. It is
//// written once, as pure functions between the two contexts' types:
//// `runtime.link` runs it on PostgreSQL and `folio/simulation` in memory.
////
//// A delivery over a link is several transactions, each in one context. It can
//// stop after any of them and is then done again from the start, under the
//// same message IDs, so that a step already done returns its receipt.

import folio/internal/engine
import folio/workflow.{type Address, type Outlet}

pub type Link =
  engine.Link

/// Submit what the outlet publishes to `to`. A refusal there is recorded there
/// and ends the delivery, whose receipt here says that it was refused, and not
/// why.
pub fn forward(
  from outlet: Outlet(c),
  to address: Address(d, a, r),
  command command: fn(c) -> d,
) -> Link {
  engine.onward(outlet, address, command)
}

/// Submit what the outlet publishes to `to`, and submit what came of it, an
/// answer or a refusal, to `reply` in the context that asked. If the answer is
/// owed, the reply comes when it is settled: the worker of the context that
/// asked fetches it. The receipt of the delivery says whether `to` refused it.
pub fn request(
  from outlet: Outlet(c),
  to address: Address(d, a, r),
  command command: fn(c) -> d,
  reply reply: Address(e, x, y),
  with with: fn(c, Result(a, r)) -> e,
) -> Link {
  engine.request(outlet, address, command, reply, with)
}
