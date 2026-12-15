# Acceptance findings

What the library did when a full reference flow was built on it, held to an
independent specification of 54 cases, run under every simulated fault, on
real Postgres under faults, and under load. This file records what was
found; it is not part of the design (`docs/design.md`), which it does not
change.

## The reference flow

An order that needs a number, a credit hold and a payment hold; a decision
point (a model recommends, a policy proceeds at or below 100 or asks a
person); confirms in order after the verdict; an outside issuer whose answer
can be lost; and three listeners of the fact `issued`: a ledger, a notifier
that retries and then waits on a person, and points.

| Module                       | Kind                                                            | Partition  |
| ---------------------------- | --------------------------------------------------------------- | ---------- |
| `test/flow/numbers.gleam`    | decider                                                         | a series   |
| `test/flow/credit.gleam`     | decider                                                         | a customer |
| `test/flow/payment.gleam`    | decider                                                         | a customer |
| `test/flow/order.gleam`      | workflow                                                        | an order   |
| `test/flow/ledger.gleam`     | decider (facts)                                                 | a customer |
| `test/flow/notifier.gleam`   | workflow                                                        | an order   |
| `test/flow/points.gleam`     | decider (facts)                                                 | a customer |
| `test/flow/outside.gleam`    | the outside systems' contracts and fakes                        |            |
| `test/flow/switch.gleam`     | a storage wrapper: a context down, broken, stalled, or tampered |            |
| `test/flow/invariants.gleam` | the business invariants as reconciliation checks                |            |
| `test/flow/app.gleam`        | the plan, the verbs a test drives it by                         |            |

**Why `test/` and not `examples/`.** The flow is held to the same cases on
both backends, and the rig that runs one body on memory and then on
Postgres (`test/support/rig.gleam`) lives in the test tree. An `examples/`
package would need its own copy of the rig, its own Postgres wiring and its
own gleam project, and would not run in the pre-commit `gleam test`, so it
would rot. Nothing in `test/flow/` reaches into the library's internals:
it uses only the public modules, as an application would, so it reads as
an example all the same.
