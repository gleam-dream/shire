# Acceptance findings

> The Postgres tests, the chaos run and the benches named below are in the
> Postgres package, under `postgres/test/`.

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

| Module                       | Kind                                                                  | Partition  |
| ---------------------------- | --------------------------------------------------------------------- | ---------- |
| `test/flow/numbers.gleam`    | decider                                                               | a series   |
| `test/flow/credit.gleam`     | decider                                                               | a customer |
| `test/flow/payment.gleam`    | decider                                                               | a customer |
| `test/flow/order.gleam`      | workflow                                                              | an order   |
| `test/flow/ledger.gleam`     | decider (facts)                                                       | a customer |
| `test/flow/notifier.gleam`   | workflow                                                              | an order   |
| `test/flow/points.gleam`     | decider (facts)                                                       | a customer |
| `test/flow/outside.gleam`    | the outside systems' contracts and fakes                              |            |
| `test/flow/switch.gleam`     | a storage wrapper: a state machine down, broken, stalled, or tampered |            |
| `test/flow/invariants.gleam` | the business invariants as reconciliation checks                      |            |
| `test/flow/app.gleam`        | the plan, the verbs a test drives it by                               |            |

**Why `test/` and not `examples/`.** The flow is held to the same cases on
both backends, and the rig that runs one body on memory and then on
Postgres (`test/support/rig.gleam`) lives in the test tree. An `examples/`
package would need its own copy of the rig, its own Postgres wiring and its
own gleam project, and would not run in the pre-commit `gleam test`, so it
would rot. Nothing in `test/flow/` reaches into the library's internals:
it uses only the public modules, as an application would, so it reads as
an example all the same.

## The 54 cases

All 54 cases are ported under `test/acceptance/`, run on both backends
through the rig unless marked Postgres, driven by `settle`, `pending` and
`perform` and the manual clock. Real time appears only where the case is
about real processes (a copy killed mid-turn, a pool killed, two copies at
once). A case the library cannot pass is a `pending` test
(`test/flow/expect.gleam`): it passes while its body fails, and fails the
day the body passes. 49 pass (eight of them where shire deliberately
answers otherwise than the reference, noted), 4 are pending, and one passes
in part with its remainder pending.

| #   | Case                                       | Test                                                                                             | Result                                                                                                                                                                                         |
| --- | ------------------------------------------ | ------------------------------------------------------------------------------------------------ | ---------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| 1   | the policy approves                        | `act_test.the_policy_approves_and_the_order_is_issued_test`                                      | passes                                                                                                                                                                                         |
| 2   | a person approves above the policy         | `a_person_approves_above_the_policy_test`                                                        | passes                                                                                                                                                                                         |
| 3   | a person approves through a model outage   | `a_person_approves_through_a_model_outage_test`                                                  | passes                                                                                                                                                                                         |
| 4   | a refusal before the verdict               | `a_refusal_before_the_verdict_ends_the_order_refused_test`                                       | passes                                                                                                                                                                                         |
| 5   | two orders racing for the last credit      | `two_orders_racing_for_the_last_credit_test`, `two_orders_racing_leave_the_numbers_gapless_test` | passes; which order holds number 1 depends on the order the takes ran in, so it is asserted as "the gap is reused", not as `Issued(1)`                                                         |
| 6   | a start that asks for nothing              | `a_start_that_asks_for_nothing_is_refused_test`                                                  | passes                                                                                                                                                                                         |
| 7   | a person declines                          | `a_person_declines_and_every_hold_is_released_test`                                              | passes                                                                                                                                                                                         |
| 8   | a hold expiring during the person's wait   | `a_hold_expiring_during_the_persons_wait_lapses_the_verdict_test`                                | passes                                                                                                                                                                                         |
| 9   | a receiver down past a deadline            | `a_receiver_down_past_a_deadline_lapses_the_decision_test`                                       | passes                                                                                                                                                                                         |
| 10  | a hold ended before the policy approves    | `a_hold_ended_before_the_policy_approves_lapses_the_decision_test`                               | passes                                                                                                                                                                                         |
| 11  | a limit lowered mid-order                  | `a_limit_lowered_mid_order_lapses_the_decision_test`                                             | passes                                                                                                                                                                                         |
| 12  | a confirm refused, retried                 | `a_confirm_refused_after_approval_is_retried_by_a_person_test`                                   | passes                                                                                                                                                                                         |
| 13  | a confirm refused, abandoned               | `a_confirm_refused_after_approval_is_abandoned_by_a_person_test`                                 | passes                                                                                                                                                                                         |
| 14  | the same word at two waits                 | `the_same_word_at_two_waits_is_two_answers_test`                                                 | passes                                                                                                                                                                                         |
| 15  | the number stays held                      | `the_number_stays_held_while_its_order_lives_test`                                               | passes; the reference ends every hold first, so the credit's expiry is performed before its confirm by hand (`pending` then `perform`)                                                         |
| 16  | an uncertain issue asked again             | `an_uncertain_issue_is_asked_again_under_its_key_test`                                           | passes                                                                                                                                                                                         |
| 17  | an uncertain issue asked again by a person | `an_uncertain_issue_asked_again_by_a_person_is_issued_once_test`                                 | passes                                                                                                                                                                                         |
| 18  | an uncertain issue recorded issued         | `an_uncertain_issue_recorded_issued_ends_issued_test`                                            | passes                                                                                                                                                                                         |
| 19  | an uncertain issue recorded never issued   | `an_uncertain_issue_recorded_never_issued_is_abandoned_test`                                     | passes                                                                                                                                                                                         |
| 20  | an abandon while uncertain is refused      | `an_abandon_while_the_issue_is_uncertain_is_refused_test`                                        | passes                                                                                                                                                                                         |
| 21  | a refused issue abandoned                  | `a_refused_issue_is_abandoned_by_a_person_test`                                                  | passes                                                                                                                                                                                         |
| 22  | a refused issue retried                    | `a_refused_issue_retried_by_a_person_is_issued_test`                                             | passes                                                                                                                                                                                         |
| 23  | notify down for long                       | `notify_down_for_long_never_undoes_the_order_test`                                               | passes                                                                                                                                                                                         |
| 24  | a duplicate command                        | `delivery_test.a_duplicate_command_is_one_order_test`                                            | passes; differs: the same id with other content answers `Conflict`, not a refusal                                                                                                              |
| 25  | the same id, other content                 | `the_same_id_with_other_content_is_a_conflict_test`                                              | passes; `Conflict`, as above                                                                                                                                                                   |
| 26  | a fact said again; a changed one set aside | `a_fact_said_again_is_heard_once_and_a_changed_one_parked_test`                                  | passes; differs: the listener sets the changed fact aside (`SetAside`, not a library conflict), and a person's retry is taken (`Ok`) and parks it again, where the reference refuses the retry |
| 27  | a fact set aside holds its identity        | `a_fact_parked_holds_the_later_lines_behind_it_test`                                             | passes; differs by design: the later line waits behind the parked one (per-partition order), never parked itself                                                                               |
| 28  | content that does not match its id         | `a_line_whose_content_does_not_match_its_id_is_parked_test` (Postgres)                           | **pending**: no line carries a digest of its content; a line changed in the table is delivered as it now reads (asserted)                                                                      |
| 29  | a lost commit                              | `a_lost_commit_is_unknown_and_asking_again_is_one_order_test`                                    | passes, for a lost reply and a lost commit, through `simulation.faulty` on both backends                                                                                                       |
| 30  | the database down                          | `the_store_down_is_never_a_no_test`                                                              | passes; differs: `NotWritten(Unavailable)` (certain), where the reference says unknown or not yet                                                                                              |
| 31  | a crash before the commit                  | `a_crash_before_the_commit_keeps_nothing_test`                                                   | passes: the caller is killed while its turn hangs in its storage's load                                                                                                                        |
| 32  | a crash after the commit                   | `a_crash_after_the_commit_loses_nothing_test`                                                    | passes                                                                                                                                                                                         |
| 33  | a crash mid-flight                         | `a_crash_mid_flight_loses_and_doubles_nothing_test`                                              | passes: the driving process is killed mid-delivery                                                                                                                                             |
| 34  | a repeated failure set aside and retried   | `a_repeated_failure_is_parked_after_its_tries_and_retried_test`                                  | passes; differs: a command on the broken state answers `NotWritten(Undecodable)` (certain), where the reference says unknown                                                                   |
| 35  | skipping an ask answers its sender         | `skipping_an_ask_answers_its_sender_with_a_refusal_test`                                         | passes (closed by the revision: a skip answers the asker `PassedOver`)                                                                                                                         |
| 36  | a reply nobody asked for                   | `a_reply_nobody_asked_for_is_parked_test`                                                        | passes (closed by the revision: a skipped answer counts as having its ask)                                                                                                                     |
| 37  | a receiver that is down                    | `a_receiver_that_is_down_is_waited_for_never_parked_test`                                        | passes; differs: listed as work being tried again, not a violation past a grace                                                                                                                |
| 38  | whatever delivers is killed                | `whatever_delivers_comes_back_however_often_it_is_killed_test`                                   | passes: shire has no deliverer; the application's loop is killed mid-turn twelve times in turn in every state machine                                                                          |
| 39  | the pools die                              | `the_flow_recovers_after_its_pool_dies_test` (Postgres)                                          | passes when the application supervises its pool under a name; shire holds no pool                                                                                                              |
| 40  | two copies                                 | `two_copies_lose_no_update_test`                                                                 | passes                                                                                                                                                                                         |
| 41  | a new listener catches up                  | `listener_test.a_new_listener_catches_up_test`                                                   | passes                                                                                                                                                                                         |
| 42  | books off                                  | `reconcile_test.books_other_than_the_charge_are_caught_test`                                     | passes                                                                                                                                                                                         |
| 43  | credit off                                 | `credit_used_other_than_its_holds_is_caught_test`                                                | passes; "used other than its holds" cannot exist (used is the sum of its holds), so a hold's amount is changed instead                                                                         |
| 44  | a number off                               | `a_number_not_its_holds_is_caught_test`                                                          | passes                                                                                                                                                                                         |
| 45  | a hold outliving its order                 | `a_hold_outliving_its_order_is_caught_test`                                                      | passes                                                                                                                                                                                         |
| 46  | a second authorization outside             | `a_second_authorization_outside_is_caught_test`                                                  | passes                                                                                                                                                                                         |
| 47  | waiting with no deadline                   | `an_order_waiting_with_no_deadline_is_caught_test`                                               | passes (the deadline disarmed by an injected turn)                                                                                                                                             |
| 48  | issued by no order                         | `an_order_issued_by_no_order_is_caught_test`                                                     | passes                                                                                                                                                                                         |
| 49  | a line to nobody                           | `a_line_to_a_state_machine_nobody_runs_is_caught_test`                                           | passes                                                                                                                                                                                         |
| 50  | a fact of an undeclared kind               | `a_fact_of_an_undeclared_kind_is_caught_test`                                                    | **pending, cannot be expressed**: a state machine declares what it hears, never what it announces                                                                                              |
| 51  | within its grace, not judged               | `an_order_within_its_grace_is_not_judged_test`                                                   | **pending, cannot be expressed**: the grace covers the library's lines and timers; an application invariant is judged at once                                                                  |
| 52  | a timer fired twice                        | `timer_test.a_timer_fired_twice_applies_once_test`                                               | passes; the second firing is `Stale`. The person's wait is a quarter hour, inside the holds' half hour, as the reference's milliseconds are                                                    |
| 53  | a timer fired late                         | `a_timer_fired_late_changes_nothing_test`                                                        | passes                                                                                                                                                                                         |
| 54  | a timer whose turn cannot run              | `a_timer_whose_turn_cannot_run_goes_to_a_person_test`                                            | passes                                                                                                                                                                                         |

## Friction log

Each item: what I wanted to write, what I had to write, and what it costs
(an invalid state the types allow, or boilerplate). No helper layer hides
any of it in `test/flow/`; where a helper belongs in the library, the item
says so. The ten that cost the most come first.

1. **A workflow that ends swallows the answers still owed to it.**
   (Closed by the revision: `after`.) I wanted the order to end the
   moment a part refused. An ended run accepted every command with no
   change, so an answer still in flight (a hold granted after the refusal)
   was taken and dropped, and the hold leaked for good (numbers never
   expire). I had to keep the run in `Holding` until all three answers
   were in (`Got`/`Asked`/`Denied` per part), and only then end. Invalid
   state allowed: `End` with asks outstanding. I proposed that the library
   refuse `End` while asks are outstanding, or keep the run open to them.
   The revision does neither: every wait has a deadline, so a run may
   always end with an ask in flight, and the library does not count the
   answers owed. Instead a workflow writes `after`, which every command
   to an ended run reaches: it gives effects or a refusal, which parks
   what came late or answers a caller refused, and the run never changes.
   The order now ends at the first refusal or lapse of a part, lets every
   part go, and its `after` lets go a number or hold granted late. With
   the simulation and the acceptance tests, `after`'s own letting go is
   not load-bearing: the release the end tells each part reaches it after
   the ask it follows, since a reader takes one source partition's lines
   in order, so a late grant is already let go when its answer arrives.
2. **Every wait needs a deadline, even one that means nothing.** Waiting
   for an answer from a receiver that is down, or for a person, has no
   business deadline. I had to give each such wait a heartbeat (a minute,
   a day) whose firing restates the same wait. The simulation cannot then
   bring an insisting person to rest: `wakes` never returns nothing while
   any heartbeat is armed, so a scripted person who insists is never
   answered (`NeverAnswered`) and I had to script a person as three spaced
   visits instead. A `Wait` with no deadline, or a deadline the run marks
   as a heartbeat that `wakes` and the quiescence skip, would remove both.
3. **"Nothing changes" has no name.** (Closed by the revision: `Keep`.) About a third of `order.step` is
   `stay(state)`: restating `Wait(state, within, timeout, [])` with the
   stage's own deadline, which I had to recompute per stage (`wait/2`). A
   `Keep` in `Next` that keeps the armed deadline would remove it, and the
   chance of restating it wrong.
4. **An answer cannot read the state.** (Closed by the revision: `answer`
   is given the state after the changes.) `answer(command, changes)`: a
   numbers take asked again changes nothing, so its answer cannot say
   which number the order already holds. I had to emit the same `Taken`
   change again and make `evolve` treat it as a no-op. Invalid state
   allowed: an answer that differs between the first ask and its repeat.
   `answer` should be given the state after the changes.
5. **An outside call's id is per line, not per request.** The issuer
   needs one idempotency key across the tries of one request, and a new
   one for a person's retry. Each `call` gets a fresh id, so I carry the
   key (`order#attempt`) and the try number in the input, and match the
   result on both to tell a stale try's answer from the current one.
   `call` could take a key, and `on_result` could say which try answered.
   Later (calls performed at most once, below): this is now the only way
   to repeat a call. The library performs each call id at most once, and
   the flow's tries under one key are exactly the rules' own retries.
6. **No decision point.** The model's recommendation, the policy, the
   person, the lapse, the record of what was decided: all are hand-written
   states of the order (`Deciding`, `Approving`), and "what was decided"
   is read back from the order's state (`app.decision`). This is by
   design outside the core; it is the largest block of hand-written code
   in the flow, and the one most likely to be written differently by each
   application.
7. **Answers from one inbox come back as one command.** `on_answer` is
   one hearing per inbox, so the hold, the confirm and the take all come
   back as `CreditCame(asked, came)` and the step dispatches on `asked`.
   Every clause has to restate which ask it expects
   (`CreditCame(asked: credit.Confirm(..), ..)`), and a clause that forgets
   takes another ask's answer.
8. **A listener dedupes facts itself.** The library delivers each line
   once; the same fact on two lines is two deliveries. The ledger and the
   points keep the order id and amount they posted and set a changed
   repeat aside, which parks it. Every listener of every fact needs this. A
   topic could declare the fact's identity (`about` already names its
   partition) and the library dedupe by it.
9. **Three codecs per inbox, one per topic, two per outside.** Every
   contract repeats `rig.term()` (a test shortcut) six or seven times;
   a real application writes each by hand. No derived codec exists.
10. **Waiting for parts in parallel is bookkeeping.** `Holding` carries
    what each part granted so far and `gathered` waits for all three (a
    refusal ends it at once). A join ("ask these
    three, step when all have answered, with what each said") is the
    commonest orchestration and has no help.
11. **`system.armed` hides the generation.** To check that a firing that
    comes twice arms the deadline once, I had to read `backend.contents`
    for the timer rows.
12. **An invariant over an outside system needs a state machine to hang on.**
    `system.view` takes a state machine; the issuer's record is not one, so the
    view is over the orders' state machine with a read that ignores it.
13. **The deadlines-armed invariant is test support.** Every workflow
    needs "a run that waits has its deadline armed"; it lives in
    `test/support/flows.gleam`. It belongs in `shire/workflow`.
14. **No hook to stop a turn mid-way.** To kill a copy mid-turn I wrapped
    each storage (`flow/switch.gleam`) so a load can hang and tell the
    test. The simulation's faults act on the backend's operations only.
15. **The simulation's clock jumps are fixed.** Ticks go up to fifty
    hours, so a flow whose holds last half an hour lapses nearly every
    order before its verdict (99% at first). I had to give the scenario
    three-day holds. Ticks scaled to the scenario would keep its real
    durations.
16. **`NotWritten(Unavailable)` carries no reason.** A store that does not
    answer says nothing about why; `Crashed` and `Undecodable` do.
17. **Starting on a dead pool takes the pool's checkout timeout per
    state machine.** `system.start` checks each state machine's installation
    through the pool: with seven state machines on a dead pool it waits well
    past five seconds before it answers.
18. **pog exits on a pool whose name is not registered.** Shire rescues
    it; an application querying the same pool must too.

## Bugs found

1. **Reading a Postgres store's contents was quadratic** (fixed). Every
   partition re-sorted and filtered every line of the store, so
   `backend.contents`, which reconciliation reads for every state machine, took
   49 s at 10,000 partitions and would have taken over an hour at 100,000.
   Failing test first: `postgres_test.contents_of_many_partitions_is_read_in_time_linear_in_its_lines_test`
   (2,000 partitions: 1.7 s, over its 1 s bound); fix: group the lines and
   timers once per read (`src/shire/postgres.gleam`, `contents`). Now
   76 ms at 10,000 and 1 s at 100,000.
2. **Skipping an ask leaves its asker waiting for ever** (closed by the
   revision; was pending:
   `delivery_test.skipping_an_ask_answers_its_sender_with_a_refusal_test`).
   `system.skip` on an ask writes no answer; the asking run waits until its
   own deadline, if it has one, and the library's reconciliation reports
   nothing. Not fixed: what answer a skip should write (a refusal the
   asker's inbox can decode) is a design decision.
3. **A reply nobody asked for stays a violation after a person skips it**
   (closed by the revision; was pending: `delivery_test.a_reply_nobody_asked_for_is_parked_test`).
   Reconciliation keeps naming the skipped answer `AnswerWithoutAsk`, so
   the system cannot be reconciled clean again without editing the table.
4. **Copies duplicate each other's turns** (closed by the driving
   slice: `pending` claims what it offers, so copies divide the work;
   `driving_test.two_copies_divide_the_work_test`, and the flow bench
   settles 18 turns per order at 1, 2 and 4 copies). Not a correctness
   defect (the record dedupes), but with N copies each order cost N
   times the turns, and throughput fell as copies were added.
5. **No line carries a digest of its content** (pending:
   `delivery_test.a_line_whose_content_does_not_match_its_id_is_parked_test`,
   Postgres). A line altered in the table is delivered as it now reads.
6. **pgo 0.20 does not heal connections the server closed while idle**
   (a dependency; measured under Chaos; partly closed by the driving
   slice). Every other query on them fails, for as long as measured.
   pgo 0.20 and pog 4.1.0 are still the latest releases. A turn that
   meets a closed connection at BEGIN or at its lock has sent nothing of
   itself and is now tried once more on the next checkout
   (`postgres_test.a_store_whose_idle_connection_the_server_closed_heals_test`:
   five sends after the server closed the pool's one connection were all
   `NotWritten(Unavailable)`, and are now all `Applied`). Reads outside a
   turn are not cured: retrying one on the next checkout fails again, as
   the pool keeps handing out the dead connection; a driver backs off and
   reads again.
7. **A copy that cannot finish its work held it for ever** (closed:
   a claim is never extended; `driving_test`'s two
   `..._loses_its_claims_within_a_lease_test`, both backends, and the
   simulation's copy that cannot write). Listing claimed work again
   renewed its lease, so a process that listed and never finished, or a
   copy whose every turn failed, kept the work from the other copies.
   Chaos seeds 2 and 6 stalled on it; see below.

## Where shire answers otherwise, by design

The reference and shire disagree on these, and shire's answer follows
its own design (`docs/design.md`); the tests assert shire's:

- the same command id with other content is `Conflict`, not a refusal;
- the database down is `NotWritten(Unavailable)`, certain, not unknown;
- a command on state that does not decode is `NotWritten(Undecodable)`,
  certain, not unknown;
- a fact changed and said again is set aside by the listener, parked,
  and a person's retry is taken and parks it again, where the reference
  refuses the retry;
- a line behind a parked one waits behind it (per-partition order), and
  is never parked itself;
- a receiver that is down shows as work being tried again, not as a
  violation past a grace.

## The flow under simulation

`test/flow/scenario.gleam` is the flow as a `shire/simulation` scenario:
seven orders from two customers racing for credit and for numbers of one
series, a limit lowered while they run, a payment method declined and
honoured again a minute later, and a person who comes by three times, five
minutes apart, to decline one order, approve another above the policy,
retry or abandon every confirm that was refused and ask the issuer again
about every uncertain issue; then the parked work is retried. Holds last
three days, because the scheduler's clock jumps reach fifty hours (friction
15).

Checked after every step: credit never over its limit, an issued number is
its order's, what is confirmed is never undone but by a person, the issuer
authorized each order at most once, every waiting run has its deadline
armed, and an order that ended stays ended. Checked at the end, after
quiescence: all of those, plus every number used once or released, every
order holding its money where its outcome says, posted equals charged
equals credit used per customer (over orders that ended), each listener
applied each order once, and the library's own reconciliation clean.

The default `gleam test` runs eight seeds
(`simulation_test.the_flow_holds_under_every_fault_test`;
`SHIRE_FLOW_SEEDS=n` for more). The long run is
`FIRST=1 SEEDS=1250 gleam run -m flow_simulate`, four batches side by side:

| Seeds                                                           | Faults          | Failed | Orders |
| --------------------------------------------------------------- | --------------- | ------ | ------ |
| 1–5000                                                          | `every_fault()` | 0      | 35,000 |
| 1–2000 (again, with the listener and several-series invariants) | `every_fault()` | 0      | 14,000 |

How the 35,000 orders ended, which shows the run reaches every branch the
faults can reach:

| Outcome                                    | Orders |
| ------------------------------------------ | -----: |
| issued                                     |  7,053 |
| refused by credit                          |  8,747 |
| refused by payment                         |  1,271 |
| declined by the person                     |  1,151 |
| lapsed: a hold expired                     |  7,167 |
| lapsed: the method was declined            |  3,294 |
| lapsed: the limit was lowered              |    772 |
| left with a person after a refused confirm |  5,545 |

No order was left in flight, with the issuer uncertain, or with a refused
issue: uncertain answers (injected under `outside`) were all settled by the
order's own tries under its key or by the person's "ask again". (Later:
the fault that performed a call twice is gone, since a call is performed
at most once; performing one twice now fails the run as `CalledTwice`.) Before the
holds were lengthened, 4,000 seeds also passed, with nearly every order
lapsed; that run says little, and is why the hold length matters.

## Chaos on real Postgres

`test/flow_chaos.gleam`, run as

    CHAOS_SEED=2 gleam run -m flow_chaos

starts three copies of the flow, each its own OS process (`erl` with
`CHAOS_ROLE=copy`) with a pool of four through the repository's test proxy,
looping over `pending` and `perform` on the wall clock. A caller in the
coordinator opens 120 orders through the proxy while a fault plan drawn
from the seed runs for 40 seconds and logs each fault as it injects it:

| Fault      | What it does                                                                    |
| ---------- | ------------------------------------------------------------------------------- |
| KillCopy   | `kill -9` one copy, wherever it is (mid-turn, mid-delivery), and start it again |
| KillAll    | `kill -9` every copy, and start them again                                      |
| Terminate  | `pg_terminate_backend` on 30% of the run's backends                             |
| DropAll    | `pg_terminate_backend` on every backend of the run                              |
| Stall      | lock the orders' and the credit's records for 1.5 s                             |
| LoseReply  | the next commit through the proxy reaches the server; its reply is lost         |
| LoseCommit | the next commit through the proxy never reaches the server                      |

Then every copy is restarted, the run waits until nothing is pending for
two seconds, the copies are stopped, and the audit reads straight from the
database: reconciliation with every business invariant (settled), each
caller's answer against what is visible, and each `Unknown` asked again
with the same content. The order of faults is the seed's; their timing
against the copies' turns is the host's, so a seed is a plan, not a
replay.

| Seed | Faults (kill copy / kill all / terminate / drop all / stall / lose reply / lose commit) | Applied | Not written | Unknown | Violations | Parked | Applied but not visible | Not written but visible |
| ---- | --------------------------------------------------------------------------------------- | ------: | ----------: | ------: | ---------: | -----: | ----------------------: | ----------------------: |
| 2    | 11 / 5 / 7 / 4 / 6 / 4 / 4                                                              |     109 |           9 |       2 |          0 |      0 |                       0 |                       0 |
| 3    | 13 / 7 / 9 / 3 / 4 / 8 / 8                                                              |     101 |          16 |       3 |          0 |      0 |                       0 |                       0 |
| 4    | 11 / 7 / 9 / 5 / 4 / 4 / 6                                                              |     109 |           9 |       2 |          0 |      0 |                       0 |                       0 |
| 5    | 3 / 8 / 14 / 4 / 5 / 4 / 8                                                              |      79 |          38 |       3 |          0 |      0 |                       0 |                       0 |
| 6    | 7 / 2 / 10 / 4 / 7 / 5 / 3                                                              |     114 |           6 |       0 |          0 |      0 |                       0 |                       0 |

Every `Unknown` resolved when asked again: in seed 5, o16 had been written
and asking again answered `Applied` from its record; o52 and o62 had not,
and asking again applied them. (Seeds 2 to 4 asked again with other
content, before the audit was corrected: the written ones answered
`Conflict`, the others a refusal of the content, which also tells them
apart.) Every `NotWritten` was certain: none of those orders is visible.
Seed 5's row is its second run, which printed the ids; its first gave 75
applied, 41 not written, 4 unknown, and was as clean. Seed 1 (40 orders, 15 s, a smoke run) was also clean.

**What the copy loop needed.**

- _Backoff._ `pending` and `perform` fail with `StoreFailed` while the
  database drops connections; the loop sleeps 10 ms doubling to 500 ms on
  failure and resets on success. 71 failure streaks over five seeds lasted
  2 to 9 ms (p50 2 ms, p99 9 ms), 2.5 failures on average: a busy copy
  sees each dead connection once.
- _Starting._ `system.start` checks every state machine's tables through the
  pool and fails when the database is dropping connections; a copy must
  retry its own start. It is the only call whose failure is a crash of the
  driver rather than a value.
- _Wake-ups._ Nothing wakes a copy: no notification of a new line, a timer
  coming due or a retry's pause ending. The loop polls `pending` every
  5 ms, slowing to 200 ms while idle. Each poll costs the full `pending`
  (below, about 30 ms of database time at 10,000 partitions, and growing).
- _Knowing a timer is due._ `pending` lists a timer only when it is due by
  the backend's clock, so a copy on the wall clock needs no clock of its
  own, but it finds out only by polling. `system.wakes` says when the next
  timer or retry comes due, so a copy could sleep until then, but it reads
  every state machine's whole contents and every reader's heads: 10.8 s with
  100,000 armed timers (benchmark 6). The copies poll instead.
- _Sharing the work._ Every copy gets the same list from `pending` and
  performs all of it. See the flow benchmark: copies duplicate each
  other's turns.

**The pgo dead-connection problem, measured.** After the server closes a
pool's idle connections (`CHAOS_ROLE=probe gleam run -m flow_chaos`), pgo
0.20 fails every other query on them, and never heals while measured:

| Pool | Queries (100 ms apart) |                                   Failed | Last failure |
| ---: | ---------------------- | ---------------------------------------: | -----------: |
|    1 | 120                    |                                       60 |    at 11.9 s |
|    4 | 120                    | 60 (four failed, four passed, repeating) |    at 11.6 s |

This is why, in seed 5, the caller's mostly idle pool answered 38 of 120
sends `NotWritten(Unavailable)` scattered over the whole run, while the
busy copies' streaks lasted milliseconds. Shire answers it correctly (a
certain "not written"), but an application must retry a send, and a pool
that saw the server close its connections must be replaced, not trusted
to heal. The cheapest cure is outside shire: a pgo that reconnects on
`tcp_closed` in every state, or a pool restarted by the application on the
first `ConnectionUnavailable`.

## Benchmarks

`test/flow_bench.gleam`, on the private test cluster (Postgres 17, a
laptop, everything local), each benchmark three runs, reported as the mean
and the low–high spread over the runs:

    BENCH=flow|hot|grow|fanout|timers|million gleam run -m flow_bench

Round trips are counted by the test proxy that the copies' pools go
through (one per message a connection sends, as pgo waits for each
answer). Every benchmark works in fresh schemas and drops them at the end.

### 1. The full flow with 1, 2 and 4 copies

300 orders per run from ten customers, each with a series of its own; the
policy approves every order (all under its limit), so each order runs the
whole happy path: a number, a credit hold and a payment hold asked in
parallel, the model asked, three confirms, the issuer called, and the fact
`issued` heard by the ledger, the notifier and the points. A feeder opens
orders as fast as one caller can while the copies drive; an order is done
when the ledger has posted it. Each copy has a pool of five.

As the library is today, every copy performs everything `pending` lists:

| Copies | Orders/s         | Open p50 / p99 | Open to posted p50 / p99 | Round trips per order | Turns settled per order | Stale performs per order |
| -----: | ---------------- | -------------- | ------------------------ | --------------------- | ----------------------- | ------------------------ |
|      1 | 19.7 (15.8–22.2) | 1.6 / 4.1 ms   | 11.6 / 15.4 s            | 296 (292–303)         | 18.0                    | 0.0                      |
|      2 | 17.7 (17.1–18.5) | 1.8 / 4.0 ms   | 12.8 / 16.8 s            | 462 (459–467)         | 33.6 (32.9–34.4)        | 1.9                      |
|      4 | 11.3 (10.0–13.4) | 2.2 / 21.9 ms  | 20.2 / 26.5 s            | 814 (807–818)         | 66.9 (66.6–67.5)        | 4.4                      |

With each copy performing only the work of the partitions that hash to it
(`SHARD=1`, a filter in the driver over what `pending` lists):

| Copies | Orders/s         | Open to posted p50 / p99 | Round trips per order | Turns settled per order | `pending` p50 |
| -----: | ---------------- | ------------------------ | --------------------- | ----------------------- | ------------- |
|      1 | 24.1 (23.7–24.7) | 9.2 / 12.3 s             | 290 (289–291)         | 18.0                    | 28.9 ms       |
|      2 | 30.4 (25.4–33.0) | 7.2 / 9.5 s              | 314 (312–319)         | 18.0                    | 34.3 ms       |
|      4 | 38.0 (37.2–38.5) | 5.6 / 7.2 s              | 377 (376–377)         | 18.0                    | 42.6 ms       |

(The "open to posted" latency is queueing: the feeder opens 300 orders in
a few hundred milliseconds, far faster than they are worked. Connections:
five per copy by construction; the bench's server count includes pools of
earlier runs in the same process, which it does not close, so it is not
reported.)

**Against the reference's ~75 acts/s.** Reading an act as one order run
end to end, shire does about a third of it with one copy, and half with
four sharded copies. The difference is
round trips. One copy settles 18 turns per order at about 290–296 round
trips. A trivial turn is seven round trips (`gleam run -m shire_bench`:
7.0; 4.0 for a repeated command answered from its record), so the turns
themselves are about 126. The rest is driving. `perform` reads the head of
its partition again before it acts (one `heads` per piece of work). It
advances the reader's place after the turn in a round trip of its own.
And `pending` sends the reader's places as arrays and scans every source's
outbox, at 29–43 ms a call here, growing with the copies and with the
table (see 3). One copy at 24 orders/s is about 7,000 round trips a
second. To reach 75 orders/s at this cost would take about 22,000 a
second; the cheaper route is fewer round trips per turn (one statement
for the record check, the outbox and the timers) and a `perform` that
trusts the `pending` it came from.

**Bottleneck: copies duplicate each other's work.** Evidence: unsharded,
turns settled per order grow with the copies (18.0, 33.6, 66.9) while the
orders are the same; throughput falls (19.7, 17.7, 11.3). Cause: `pending`
returns the same list to every copy, and `perform` checks the head before
acting but takes no claim, so two copies that read the same head both
deliver; the second is answered from the receiver's record (`Settled`,
not `Stale`), after a whole turn's round trips. Smallest change: give
`pending` the driver's share (`pending(system, share: #(index, of))`,
filtering partitions by a stable hash inside the backend's `heads` and
`due` queries), which the sharded run above shows scales (24.1, 30.4,
38.0 with 1, 2, 4 copies, 18 turns per order throughout). A claim per
partition (`FOR UPDATE SKIP LOCKED` on the reader's place) would also fix
it without a fixed share, at one more round trip per piece of work.

### 2. A hot partition against the lock budget

50 processes each sending 40 commands to one partition, no retry:

| Lock budget | Busy rate         | Applied turns/s | Turn p50 / p99 |
| ----------: | ----------------- | --------------- | -------------- |
|        5 ms | 31.4% (19.1–50.3) | 659 (490–802)   | 46 / 120 ms    |
|       50 ms | 0.0%              | 544 (487–578)   | 77 / 251 ms    |
|     1000 ms | 0.0%              | 894 (659–1049)  | 48 / 166 ms    |

One partition serializes at roughly 550–900 turns a second, about a
millisecond a turn. With 50 waiters, a 5 ms budget refuses a third of the
turns as `Busy` (certain, not written); from 50 ms nothing is refused, and
the waiting shows in p99 instead. The spread between runs is wide (a
laptop). Not a defect: the budget does what it says. A driver retrying
`Busy` needs its own backoff; the library offers none for `send`.

### 3. 10,000 and 100,000 partitions

A source with one line in each of N partitions (`fact` lines filled by raw
backend turns from 20 processes) and one listener. Times are the mean of
three calls (spread in brackets) unless one call is shown:

| Read                                                                  |        10,000 |          100,000 | Grows  |
| --------------------------------------------------------------------- | ------------: | ---------------: | ------ |
| `pending`, the listener all behind (one call; lists N pieces of work) |         70 ms |           758 ms | with N |
| `heads`, all behind                                                   | 60 ms (58–64) | 675 ms (662–697) | with N |
| `pending`, caught up (lists nothing)                                  | 32 ms (31–33) | 351 ms (342–358) | with N |
| `heads`, caught up (returns nothing)                                  | 28 ms (26–28) | 320 ms (310–329) | with N |
| `due`                                                                 |        0.4 ms |           0.3 ms | flat   |
| `parked`                                                              |        0.6 ms |           0.8 ms | flat   |
| `contents` of the source (what reconciliation reads)                  |         76 ms |         1,023 ms | with N |

**The query that degrades first is `heads`**, and with it `pending`,
which calls it for every reader and source; it costs as much when the
reader is caught up as when it is all behind. `heads` makes two round
trips: it reads all the reader's places for the source into the client
(N rows), then sends them back as two arrays and joins them against the
source's whole outbox, keeping the first line at or after each place
(`DISTINCT ON (o.partition)`). The plan of the same query with the places
joined in the database instead of shipped (at 100,000, caught up):

```
Unique (actual time=43.687..43.689 rows=0)
  -> Sort  Sort Key: o.partition, o.seq
    -> Hash Left Join  Hash Cond: (o.partition = shire_places.partition)
         Filter: (o.seq >= COALESCE(shire_places.next, 1))
         Rows Removed by Filter: 100000
       -> Seq Scan on shire_outbox o (rows=100000)
       -> Hash -> Seq Scan on shire_places (rows=100000)
Execution Time: 43.731 ms
```

Every line of the source and every place is read to find that nothing is
new; the 44 ms of the plan grows to 320 ms with the N places shipped out
and back. Cause: a reader's progress is kept per partition, and nothing
says which partitions have lines past their place. Smallest change: number
the outbox's lines with one sequence per store (a `bigserial`, indexed),
and keep per reader and source the highest number it has scanned; `heads`
then reads only lines above that mark, plus the partitions the reader has
not finished (kept in its places, a partial index on `behind`). Caught up
costs one index probe; behind costs what is behind. With it, the places
need not leave the database, removing the second round trip and the
arrays: the reader's places and the source's outbox are in different
schemas only by convention, and in one database the join can be done
there (stores on different pools would keep today's path).

`contents` was quadratic before this work: at 10,000 partitions it took
49 s (every partition re-sorted and filtered every line of the store), so
reconciliation of a modest store took minutes. Fixed, test first (see Bugs
found); it now grows with the lines.

### 4. A listener 100,000 lines behind

Caught up by one driver looping over `pending` and `perform` (on the
100,000-partition source above, one line each): 100,000 deliveries in
122.5 s, **816 deliveries a second** (779 at 10,000). Each delivery is a
`perform`: a `heads` of its one partition, the listener's turn, and the
place advanced.

`pending` returns an unbounded list: all 100,000 pieces of work, in 758
ms, as one Gleam list. There is no limit and no page; a driver that can
only perform a thousand before `pending` is worth calling again pays for
the whole list each time, and while far behind each call costs more than
a second of work at this rate. See Backpressure below.

### Backpressure

A driver cannot bound what it takes from `pending`: `system.pending`
takes no limit, `backend.heads` takes none, and the SQL has no `LIMIT`.
Far behind, `pending` costs O(lines behind + partitions + places) and
returns one piece of work per partition behind, all of them (758 ms and
100,000 items at 100,000 behind). Slicing the list afterwards saves
nothing of the cost.

Smallest port change: `heads(reading, partition, at_most: Int, after:
Option(Partition))`, a `LIMIT` and a keyset cursor on the partition the
`DISTINCT ON` already orders by, so a driver takes at most n heads and
resumes after the last partition it saw; and `pending(system, at_most:)`
dividing n across its readers and sources (round robin, so one far-behind
reader does not starve the rest), with `due` given the same limit
(`ORDER BY due LIMIT n`). Combined with the share of benchmark 1, a copy
asks for only as much of its own share as it can perform before asking
again.

### Operational reads

**Lag per reader per source.** Obtained today only by counting the
`Deliver` work `pending` lists per reader and source. That counts
partitions behind, not lines behind (a partition 1,000 lines behind
counts once), and costs a full `pending`: 351 ms caught up, 758 ms behind,
at 100,000. The exact lag needs `contents` of the source (1 s at 100,000
lines, everything read) against the reader's places, which no public read
returns (`backend.contents` gives lines and timers, not places). A cheap
read is missing: per reader and source, `count(*)` of the outbox lines at
or past their places (or, with the per-store sequence above, the source's
highest number minus the reader's mark, one row read).

**Count of parked work.** `system.parked` lists every parked piece of work
with why, tries and since: 0.6–0.8 ms at 10,000 and 100,000 partitions,
flat, as it reads only the parked rows. Cheap enough; no dedicated count
is needed while parked work is rare. The count of work _being retried_
(`trying`) comes only from `reconcile`, which reads every state machine's
contents: seconds at 100,000 lines.

### Two versions side by side

Not built; judged against what exists.

- **A topic.** Expressible. A hearing names the topic's kind and version
  (`on_fact` with a contract at a version), and the start check keys
  `HeardTwice` by owner, kind and version, so a listener may hear version
  1 and version 2 of one topic through two hearings during an upgrade,
  and the announcer may announce either. The memory backend can test it:
  announce both, assert the listener applied each once.
- **An inbox.** Not expressible. A state machine has one inbox at one version
  (`definition_version`); a tell or an ask written at another version is
  taken as `NotWritten(Undecodable("a line at version 1 for an inbox at
version 2"))` and so parks after its tries. An upgrade must drain the
  inbox first, or run the new version as another state machine. The answers
  side is versioned (`on_answer` keys by inbox and version), so an asker
  can hear answers of both versions; the inbox itself cannot take both.
  A test can show the parking; it cannot show both versions taken.

**Since then:** a contract has no version. An inbox has one command type
and a topic one fact type; the codec reads every format ever written and
writes the latest, and copies are upgraded readers first, so two formats
in flight need no second hearing and no drain. `definition_version`, the
version check on a line and the version in hearings, edges and lines are
gone. `test/shire/upgrade_test.gleam` shows old-format lines in flight
applied by a system restarted with a codec that reads both, and a reader
that cannot read a body answering `Undecodable` until one that can takes
the same line.

**And then:** identity is the value, not its text. A record keeps its
command (no digest), and a resend under the same id is compared with it
decoded; a turn that arms or disarms reads its partition's armed timers
decoded, so the same command reaches a timer armed in an older format.
A codec may write an existing value anew. `upgrade_test` shows a resend
across formats answered from its record, another value under that id a
`Conflict`, an old-format timer disarmed and replaced by the new
format's command, a workflow's wait left with no stray deadline, and a
record or a timer the codec cannot read answering `Undecodable` with
nothing written. A turn that arms or disarms costs one round trip more
(9.0, from 8.0); other turns are unchanged. The tables are at version 3,
with no step from 2.

### 5. One fact to 1, 5 and 20 listeners

200 facts, each heard by every listener, delivered by one driver:

| Listeners | Deliveries/s  | Time per fact, all listeners |
| --------: | ------------- | ---------------------------- |
|         1 | 678 (641–725) | 1.5 ms (1.4–1.6)             |
|         5 | 720 (707–733) | 7.0 ms (6.8–7.1)             |
|        20 | 591 (574–608) | 33.9 ms (32.9–34.9)          |

Fan-out costs one delivery (a turn of the listener) per listener, as it
should; the per-delivery rate holds to 5 listeners and drops by a fifth at 20. Cause of the drop: `pending` makes one `heads` per reader and source,
so its cost grows with the listeners while each call lists the same
facts. Not a bottleneck at this size; it joins benchmark 3's: `heads` per
pair is the unit of cost.

### 6. 100,000 armed timers, 1% due

100,000 sends each arming a timer between 1 and 6,000 seconds ahead; the
clock moved 60 s, so 1,019 are due:

| Read                                            |                 Time |
| ----------------------------------------------- | -------------------: |
| `due` (1,019 due)                               |     6.0 ms (5.1–7.7) |
| `pending`                                       |     6.0 ms (6.0–6.1) |
| firing the 1,019 (one driver)                   | 1.1 s, ~915 a second |
| `system.wakes` (when the next is due; one call) |           **10.8 s** |

`due` is indexed and cheap. **Bottleneck: `wakes`.** It reads every
state machine's whole contents (every line and every timer) and every reader's
heads to find one timestamp. A driver that wants to sleep until the next
timer cannot afford it, and the simulation's quiescence calls it every
round. Smallest change: a backend read `next_wake(name)` = the least `due`
of the armed timers (an index on `(status, due)` makes it one probe) and
the least `retry_at` of the open tracks; `wakes` takes the least of those
over the state machines.

### 7. Growth past 1,000,000 lines

One source and one listener, caught up; lines the listener does not hear
added straight into the source's outbox over 1,000 partitions (as a long
life of turns would leave them), then 50 commands sent to one partition
and delivered. One run (the fill takes the time; the probes are 50 turns
and 5 `pending` calls each):

| Outbox lines | Turn p50 / p99 | `pending` p50 / p99 | Delivering the 50 new lines |
| -----------: | -------------- | ------------------- | --------------------------- |
|           ~0 | 0.9 / 18.9 ms  | 1.3 / 1.3 ms        | 0.19 s                      |
|      100,000 | 1.0 / 1.4 ms   | 31.4 / 31.8 ms      | 1.68 s                      |
|      500,000 | 1.1 / 10.5 ms  | 60.9 / 65.4 ms      | 3.35 s                      |
|    1,000,000 | 0.9 / 1.8 ms   | 108.1 / 112.5 ms    | 5.58 s                      |

**Turns stay flat; reading does not.** A turn touches only its partition
(indexed), so its latency does not move with the table. `pending` grows
linearly with every line the source ever wrote, including lines the
reader does not hear and lines it read long ago, because `heads` scans the
whole outbox (benchmark 3). Delivering 50 lines of one partition takes 50
rounds of `pending` (it lists one head per partition), so it grows the
same way: 30 times slower at a million lines. (That was before the
driving slice: a caught-up reader now costs one probe, and `pending` stays
flat, 0.9 / 0.8 / 0.8 ms at 0 / 100k / 1M lines, as the table under
"After the driving slice" shows.)

**What retention would delete**, and what blocks each:

| Rows                               | Deletable when                                                            | Blocked today by                                                                                                                                                                                                                                                                                                     |
| ---------------------------------- | ------------------------------------------------------------------------- | -------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------------- |
| Fact lines                         | every reader of the topic has passed them                                 | a new listener catches up from the first line (`listener_test.a_new_listener_catches_up_test`): deleting facts changes what it hears. A topic needs a declared horizon ("listeners start from now, or from a snapshot") before facts can go. A reader that is parked or far behind holds everything after its place. |
| Tell, ask and call lines           | delivered or performed and their place passed                             | an answer is delivered by reading its ask line (`perform` of an `Answer` reads `backend.line(ask)`), so an ask must outlive its answer's delivery; reconciliation's `AnswerWithoutAsk` and `NobodyReads` judge lines, and would report deleted asks as missing.                                                      |
| Answer lines                       | delivered                                                                 | nothing in the library; the asker's run has already taken it.                                                                                                                                                                                                                                                        |
| Records (the dedupe by command id) | never safely: a command re-sent after its record is gone is applied again | a sender that may resend has no stated window; a retention window for ids would have to be a declared part of the contract ("ids are unique within N days").                                                                                                                                                         |
| Fired and disarmed timers          | once fired or disarmed and their generation passed                        | nothing, but `contents` and `wakes` read them, so they cost until deleted.                                                                                                                                                                                                                                           |
| Tracks (retries, parks)            | settled or skipped                                                        | parked work must stay until a person acts; skipped work is the record of that act.                                                                                                                                                                                                                                   |

Decided since (see "What is kept" in the design): history (records,
lines, timers, the tracks of parked and skipped work) is kept; an answer
owed, a call's row and an open track are deleted when their work closes;
counters, timer rows, states and reading positions are never deleted.

Smallest change: a per-store sequence on the outbox (as in benchmark 3)
gives each reader's progress as one number per source; the least of
those over a topic's readers is the line below which facts may go, once a
topic declares that new listeners do not start from the beginning. Until
then retention cannot be built for facts at all, and reading cost grows
with history.

## After the driving slice

The same benchmarks after `pending` claims what it offers, a caught-up
reader costs one probe, `shire/driver` runs each copy, and a delivery's
place moves in its record's statement. Three runs each, mean and spread.
The laptop was shared with other work throughout (load average 6 to 20),
so throughput moves by a third between runs; round trips and turns do
not.

| Measure                                   | Before                 | After                                               |
| ----------------------------------------- | ---------------------- | --------------------------------------------------- |
| Flow, 1 copy: orders/s                    | 29.5 (29.1–29.9)       | 26.1 (20.5–32.4); 38.2 (34.2–43.1) on a quieter run |
| Flow, 2 copies: orders/s                  | 19.9 (16.8–23.1)       | 42.9 (37.8–52.8); 55.6 (49.7–60.3) on a quieter run |
| Flow, 4 copies: orders/s                  | 21.0 (20.1–22.1)       | 22.3 (15.1–29.1), each run alone, load 20           |
| Flow, round trips per order (1 / 2 / 4)   | 285 / 457 / 772        | 216 / 216 / 246                                     |
| Flow, turns settled per order (1 / 2 / 4) | 18.0 / 33.6 / 66.9     | 18.0 / 18.05 / 18.1                                 |
| `pending`, 10k partitions, all behind     | 72.2 ms                | take of 100: 21.6 ms                                |
| `pending`, 100k partitions, all behind    | 871.8 ms               | take of 100: 13.7 ms                                |
| `pending`, 10k partitions, caught up      | 30.9 ms                | 2.4 ms                                              |
| `pending`, 100k partitions, caught up     | 368.2 ms               | 1.1 ms                                              |
| Listener 100,000 behind: caught up        | not measured whole     | 87.5 s, 1,142 deliveries/s, one driver              |
| Fan-out 1 / 5 / 20: deliveries/s          | 550 / 931 / 859        | 1,121 / 1,267 / 1,172                               |
| Next wake with 100,000 timers             | 9,465 ms (`wakes`)     | 0.97 ms (`next_wake`, an index probe)               |
| `pending` p50 at 0 / 100k / 1M lines      | 1.1 / 25.4 / 98.6 ms   | 0.9 / 0.8 / 0.8 ms                                  |
| Delivering 50 new lines at 0 / 100k / 1M  | 139 / 1,431 / 5,203 ms | 208 / 111 / 142 ms                                  |
| Round trips: trivial turn / repeated      | 7.0 / 4.0              | 7.0 / 4.0                                           |
| Round trips: a delivery that commits      | 9                      | 8                                                   |

(The million bench's last step is 1,000,000 lines in all, reported as
"after 500,000" added.) The plan of a caught-up survey at 100,000
partitions is an index probe on the marks and the partial index of
places behind (0.03 ms); before, it was a sequential scan of the outbox.

Copies now divide the work: turns per order stay at 18 with 1, 2 and 4
copies, and stale performs (a piece of work another copy took first)
are under a tenth of a turn per order. Two copies beat one. Four do not
beat two, and the numbers say why. Run again after the claim fix below:
three runs each of 1, 2 and 4 copies in one process, then three more of
4 copies (load average 13 to 17 on 12 cores); the 4-copy row is the
second set.

| Copies | orders/s         | Round trips per order | Round trips/s, all copies | `pending` calls per order | Stale per order | Busy server connections waiting on a lock |
| -----: | ---------------- | --------------------: | ------------------------: | ------------------------: | --------------: | ----------------------------------------: |
|      1 | 33.5 (29.4–37.3) |                   212 |                     7,100 |                      0.23 |               0 |                                         0 |
|      2 | 45.6 (40.5–54.3) |                   214 |                     9,760 |                      0.55 |            0.01 |                                 0 to 0.27 |
|      4 | 41.4 (34.9–47.2) |                   235 |                     9,720 |                      1.26 |            0.06 |                                0.5 to 1.4 |

Each copy is one driver doing one thing at a time, so a copy's speed is
its round trip time; the store's work per order hardly moves (212, 214,
235 round trips). What stops growing is round trips per second: 9,760
with two copies, 9,720 with four. Two things share the blame.

- The design: every copy's `pending` writes the same rows. Sampling the
  server every 20 ms puts the lock waits (`transactionid`) on three
  statements, all on one reader's bookkeeping: the note that upserts the
  reader's mark (one row per reader and source) and its places, the
  claim that updates those places, and the advance that moves a place
  past a delivery. Four copies listing the same new work queue behind
  each other's transactions on those rows, then find it claimed: 12 to
  33 percent of each copy's time in the three runs, and `pending` calls
  per order rise fivefold. The hot partition is not an application's:
  it is the reader's place and mark for a busy source, which every copy
  writes to discover work.
- The host: the copies, the proxy and the server share 12 cores that
  other work already loaded past their count. Only 0.5 to 0.9 server
  connections were on a CPU on average; the rest of a copy's round trip
  is spent in its own BEAM. The best run of four (67 orders/s in an
  earlier run in this process, with almost no lock waits) and the worst
  (34) differ by more than four copies differ from two.

What an application author should know: copies divide work and survive
each other, but on one store they do not multiply throughput past two
for short turns, because discovering work is serialized per reader.
Copies pay off when a piece of work is long (outside calls) beside its
bookkeeping. Not tuned here: a note that skips a mark another copy is
writing would remove the queue.

### Chaos with the driver

The chaos run with each copy a `shire/driver` (seeds 2 to 6, the same
plans as above; timing is the host's):

| Seed | Faults injected | Applied | Not written | Unknown | Came to rest | Violations | Applied but not visible | Not written but visible |
| ---- | --------------: | ------: | ----------: | ------: | ------------ | ---------: | ----------------------: | ----------------------: |
| 2    |              40 |     107 |          10 |       3 | no           |         40 |                       0 |                       0 |
| 3    |              52 |      91 |          22 |       7 | yes          |          0 |                       0 |                       0 |
| 4    |              46 |     111 |           4 |       5 | yes          |          0 |                       0 |                       0 |
| 5    |              46 |      75 |          37 |       8 | yes          |          0 |                       0 |                       0 |
| 6    |              38 |     112 |           6 |       2 | no           |        107 |                       0 |                       0 |

Every answer was true: nothing answered as applied is missing, nothing
answered as not written is there, and every `Unknown` asked again was
applied once. Seeds 3 to 5 came to rest and reconciled clean. Seeds 2
and 6 did not come to rest within the audit's 180 s.

**Why.** In a stuck run of seed 2 the store was dumped every 15 s while
the audit waited. Every place and timer row left (orders o117 to o120 in
`numbers`, `credit` and `payment`, and the orders' timers) had one
holder, and its lease moved forward at each dump (20:33:34 → 20:33:49 →
20:34:04), while open tracks were due again from 20:32:36. That holder
was none of the copies, whose holders each copy logged at start: it was
the audit itself, which waited for rest by calling `pending` every
250 ms. `pending` claims what it lists, and a holder listing its own
claimed work again was offered it and renewed the lease. So a process
that lists and never finishes held work from every copy for ever. The
same holds for a copy whose pool hands out dead connections: its reads
succeed, its turns fail, and its claims never lapsed. Seed 2 also lost
every copy at its last restart: a copy whose first probe failed
(`ConnectionUnavailable`, or pog's `einval` crash) died and was never
started again.

**The rule now.** A claim is never extended. Once its lease lapses the
work is offered to every other copy at once, and to the holder that let
it lapse only one lease later; `next_wake` says when that is. So work
claimed by a copy that cannot finish it is offered to others after at
most one lease, whatever that copy does
(`driving_test.a_copy_that_lists_and_never_performs_loses_its_claims_within_a_lease_test`,
`driving_test.a_copy_whose_every_turn_fails_loses_its_claims_within_a_lease_test`,
both backends; both failed before). The simulation now runs, beside the
system, a copy that dies with what it took and a copy whose every write
fails and which keeps taking work; a run that leaves work in that copy's
hands for two of its leases fails. With claims renewed as before, the
first failing seeds of the five scenarios are 4, 1, 3, 1 and 2; with
the rule, 2,000 seeds of each pass (`SHIRE_SEEDS=2000 gleam test`). That
variable sets only the five scenarios of `test/shire/simulation_test.gleam`:
the flow's simulation in the tests reads `SHIRE_FLOW_SEEDS` (8 by default),
and its long sweep `FIRST` and `SEEDS` (`gleam run -m flow_simulate`), so
the flow did not run 2,000 seeds then; when it did, four failed (below). A store
call that crashes is now a store failure, never a crash of the caller or
the driver (`driving_test.a_store_call_that_crashes_is_a_store_failure_test`,
with a panicking backend; pog's own `einval` was not reproduced). The
chaos audit now waits for rest by reading `watch` and a reconciliation,
and a copy that finds no database at boot tries again.

After, seeds 1 to 6:

| Seed | Faults injected | Applied | Not written | Unknown | Came to rest | Quiet after faults | Violations |
| ---- | --------------: | ------: | ----------: | ------: | ------------ | -----------------: | ---------: |
| 1    |              44 |     102 |          14 |       4 | yes          |              3.9 s |          0 |
| 2    |              41 |     111 |           7 |       2 | yes          |              3.9 s |          0 |
| 3    |              52 |     113 |           3 |       4 | yes          |              4.0 s |          0 |
| 4    |              46 |     108 |           8 |       4 | yes          |              4.2 s |          0 |
| 5    |              46 |      93 |          21 |       6 | yes          |              3.9 s |          0 |
| 6    |              38 |     114 |           6 |       0 | yes          |              3.9 s |          0 |

"Quiet after faults" includes the two seconds at rest the audit waits
for. Nothing applied was missing and nothing not written was there, in
every seed. With the old audit put back (calling `pending` while it waits),
seeds 2 and 6 still came to rest, in 3.0 s and 3.3 s: under the new rule
a process that lists and never finishes delays work by one lease at
most.

## The scan mark as a hint, and one way to a connection

**The mark.** A reader's scan mark only saves walking a source again:
what is done is decided by each line's place and the id its delivery runs
under. A walk from a mark left behind notes lines already noted, which
changes nothing (`upto` only grows; a line before `next` is never
behind), so a stale or missing mark costs a walk again, never work skipped
or repeated. The mark now moves only forward, and a copy that finds its
row held by another copy, or its first row being inserted by one, leaves
it and goes on (`port_test.a_mark_only_moves_forward_test`, both
backends; `postgres_test.a_mark_another_copy_holds_is_skipped_and_never_waited_for_test`
and `a_first_mark_another_copy_is_writing_is_never_waited_for_test`, which
hold the row in another session and waited 4 s before).

The flow bench, 1, 2 and 4 copies, in one session on a shared laptop (12
cores, load average 8 to 17 throughout, another agent running tests).
First three sets back to back, four runs each: before, after the mark
alone. Then three rounds alternating the code before and the code after
both changes, two runs each per round, six runs in all per cell: mean and
range.

| Copies | Before (4 runs)  | Mark only (4 runs) | Before, alternated (6) | After both, alternated (6) |
| -----: | ---------------- | ------------------ | ---------------------- | -------------------------- |
|      1 | 36.4 (30.2–41.0) | 26.6 (22.6–31.7)   | 23.3 (17.0–30.9)       | 24.6 (15.1–32.7)           |
|      2 | 38.5 (36.6–40.5) | 37.8 (30.6–48.1)   | 37.6 (28.8–45.5)       | 32.6 (26.1–49.0)           |
|      4 | 44.8 (17.9–67.0) | 35.4 (33.3–38.0)   | 36.7 (16.3–58.1)       | 33.9 (16.2–58.8)           |

Orders per second. One copy, whose path the change does not touch, moved
from 36 to 23 between sets: the host, not the code. No cell differs
from its neighbour by more than the runs of one cell differ from each
other, so the numbers show no gain and no loss. Turns per order stay at
18.0 to 18.1 and stale performs at 0 to 0.2 throughout.

What the samples of the server (every 20 ms) say, with four copies: before,
the lock waits were on the claim (`WITH pl AS (UPDATE ... places`, 0 to
0.8 busy connections) and on the note (none in the first set, 0 to 0.9
in the alternated runs). After, no copy waits on a mark, but the note still waits (0 to 0.5)
on the reader's places it upserts, the same rows every copy notes, and the
claim's waits are unchanged (0 to 1.7). The mark was one of three queues,
not the one that stops four copies beating two.

Round trips per order: 222, 217, 239 before; 216, 216, 235 with the mark
alone; 265, 253, 275 after both. The rise is the bench's own watcher,
which reads the ledger of ten customers every 10 ms through the copies'
pools: a `system.read` now runs in a transaction of its own (3 round trips,
was 1). A turn is unchanged: 7.0 round trips for a trivial turn, 4.0 for a
repeated command.

**The connection.** pgo 0.20 keeps a connection the server closed in its
pool for good, beside the one it reopened, and answers each statement on
it at once with a closed socket. Seen on a pool of one: queries 250 ms
apart alternate failed and answered for as long as watched (40 queries);
back to back, every query after the first success fails, because the pool
hands out the idle connection checked in earliest by the millisecond, and
of two within the same millisecond the older, dead one. Every operation
now gets its connection one way: one that found it closed before anything
of the operation reached the database (at BEGIN or its first statement,
or a one-statement read or idempotent write) is tried again on another
checkout a millisecond later, three attempts at most. Tried once at once,
as the turn's cure did, the reads test failed 4 runs in 6; once a
millisecond later, 3 in 8; three attempts, 0 in 10
(`postgres_test.reads_on_a_connection_the_server_closed_heal_test`: read,
armed, watch, parked, next_wake and pending, twice over, back to back,
after the server closed the pool's one connection).

The flow's simulation over seeds 1 to 2,000, every fault on: 1,996 pass;
seeds 667, 1327, 1582 and 1782 end with work held back
(`HeldBack`), and fail the same way, at the same step, on the code before
both changes.

**The check was wrong, not the library.** The simulation notes when the
copy whose writes fail was first offered a piece of work, and forgot it
only when that copy's own listing missed the work. In seed 667 that copy
listed 1,000 pieces at once and performed one; its leases lapsed, the
healthy copy was offered the work and took it, and the failing copy, a
lease later, was offered it back: the check counted from the first offer,
as if the work had been held all along. The promise is that once a lease
lapses the work is offered to every other copy at once, so the check now
forgets the work whenever another copy's listing includes it (the healthy
copy's, while the run is scheduled and while it drains, and the dying
copy's). The four seeds pass
(`acceptance/simulation_test.work_offered_to_another_copy_is_not_held_back_test`,
which failed before), and so do seeds 1 to 2,000 of the flow
(`FIRST=1 SEEDS=2000 gleam run -m flow_simulate`). The corrected check
still catches the defect it was written for: with the old lease renewal
put back in the memory backend (a holder offered its own live claim again,
and its lease renewed on each claim), 34 of seeds 1 to 40 fail
with `HeldBack`.

Chaos with the driver after both changes, seeds 1 to 6: 43, 41, 52, 46,
47 and 37 faults; every seed came to rest 4.6 to 4.9 s after its faults,
reconciled with no violation, nothing parked, nothing answered applied
missing and nothing answered not written present, and every `Unknown`
asked again was applied once.

## Calls performed at most once

Before this change a call was performed again whenever what performed it
crashed, or a copy died after performing and before its result was
stored, or a claim lapsed while the call was out: always under the same
id, and the outside had to take a repeated id as the same call. Now each
call id is performed at most once, and every outside declares its
patience.

A copy reads a call's input, then begins the call: one write on the
reading state machine's place, which claims the call until the patience lapses
and marks it begun. Only once that write is known committed is the
performer invoked. Mark and claim are one column on the place (`begun`,
tables version 4) and one statement, which replaced the `offered` read
the call took before: an outside call costs 6.04 round trips in the
bench before and after. A crash of the performer, a lapsed patience, and
a crash between the mark and the invocation all store `Refused(Uncertain
(reason))`; a store failure while writing the mark invokes nothing; an
answer that comes after another result was stored is `Dropped(came)`,
counted by the driver.

The tests, written first on both backends: a copy that stops after the
outside performed, a lost reply of the result's commit, a call slower
than a claim with a rival copy, a call past its patience with its late
answer dropped, a crashing performer, a beginning whose commit is
unknown or failed, the bound (the call's result is stored by the first
look at or after its begin plus its patience, the time `next_wake`
names), and rules that call again on an uncertain result, under a new
id. With the mark taken out (every beginning answered as begun), 11 of
321 tests fail, and the flow's simulation fails 23 of seeds 1 to 40 with
`CalledTwice`. With it, all pass, as do seeds 1 to 2,000 of every
scenario and of the flow (`FIRST=1 SEEDS=2000 gleam run -m
flow_simulate`).

The flow already stated its retries in its rules: an uncertain issue is
asked again as a new call under the same issuer key, four times, then a
person decides; an uncertain recommendation goes to a person. So the
change cost it nothing but the patience of each outside.

Chaos, seeds 1 to 6 (44, 41, 52, 46 and 46 faults in seeds 1 to 5):
every seed reconciled with no violation, nothing parked, and every
`Unknown` asked again was applied once. Seed 1 took 112 s to come to
rest, not 4 to 5 s: a copy killed while it called the model holds the
call for its patience (two minutes), as the bound says. Once, seed 4 did
not come to rest within the run's three minutes and reconciled with one
violation; its rerun, with the wait extended by the issuer's patience
(five minutes), came to rest in 3.8 s with none. The violation was not
kept, and the run did not repeat it.
