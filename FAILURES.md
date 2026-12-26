# Failure matrix

For a reviewer who asks "what if". Each row names something that goes wrong,
the property it threatens, the test that forces it, and what that test leaves
out. The tests read the stored rows, not only the returned values.
`scripts/check` runs all of them but those of [several nodes](#several-nodes).
[DESIGN.md](DESIGN.md) states the guarantees; [RESULTS.md](RESULTS.md) lists the
rest of the gate.

## What still needs a recovery drill

The matrix describes tests that run in the repository. These additional
scenarios require separate checks before a deployment. Follow the
[recovery checklist](OPERATIONS.md#recovery-checklist).

| Scenario | Risk | Check before proceeding |
| --- | --- | --- |
| Sender restored from before its first open | New deployment ID and duplicate effects | Compare the stored deployment ID with the original before opening. |
| Receiver restored after a subscription moved | Old work reaches today's listener | Verify the original recipient for each candidate receipt. |
| Receiver loses the head of an ordered sequence | A later command runs first | Hold sender workers while recovering predecessors across outlets. |
| Manual receiver replaced with a request link, or database clock moves backward | An obligation disappears from the asker's list | Reconcile both stores before erasing or removing the link. |
| An answer arrives during erasure | A domain row reappears after deletion | Check the application tables after the last delivery. |

## Properties

| | Property |
| --- | --- |
| P1 | Two decisions that together would break a rule cannot both commit, even if they touch different rows or rows that do not exist yet. |
| P2 | One message ID has one committed outcome. Duplicates, retries and a crash after commit return it. The same ID with another command is `ReusedId`, and over a link the same ID with another text of its sender. |
| P3 | A refusal is durable. Contention is `Busy`, never a recorded refusal. |
| P4 | A failed attempt leaves no state, message or deadline. |
| P5 | Unreadable data stops only what depends on it. |
| P6 | Delivery to another system is at least once, with a stable ID. |

## Load, crashes and damaged data

Modules are in `examples/src/`.

| Scenario | At risk | Evidence | Not covered |
| --- | --- | --- | --- |
| Two VMs submit the same IDs at the same moment | P1, P2 | `adversity_twin`: with the same command both get the identical outcome; with another amount, instance or workflow exactly one commits and the other gets `ReusedId`. 96 guests from both VMs take exactly the 7 places of one event. `worker` repeats shared IDs without a barrier. | More than two VMs, clocks that differ, a real network between them |
| Many instances share one capacity; many callers share one instance | P1, P2, P3 | `adversity_capacity`: 160 guests and 4 events of 7 places give 7 winners each, and durable refusals for the rest. 960 calls on one key, most of them duplicates, give each distinct ID one serial answer. A claim overtaken after its count runs again and is refused; the control, which counts on another connection, lets an eighth guest in. | A rule over several tables under this load |
| Two turns that each fit but together break a rule | P1 | `faults`: the last person on duty stays, and one of two bookings of an empty room wins. A control that counts the people outside the turn lets both leave. | |
| A deadline is replaced, cancelled and delivered at once; tickets arrive late or out of order | P2, P4 | `adversity_deadlines`: 32 races of 3 deliveries, a replacement and a cancellation. A version fires once or never, and a cancelled slot does not come back. An old ticket is `Obsolete`, a delivered one returns its receipt. `test/clock_check.gleam`: a ticket before its time is `TooEarly` and stays pending. | The same race driven by workers on several VMs |
| PostgreSQL stops at once and restarts under load | P1, P2, P4, P6 | `adversity_restart`: every acknowledged answer equals its receipt, every fault is `Busy` or `Uncertain`, and each ID settles once when sent again. Transfers keep their total and every deadline fires once. | A full disk, `synchronous_commit = off`. For a failover and a lost network see [several nodes](#several-nodes) |
| A connection is lost before or during COMMIT | P2, P4 | `boundary_faults`, `network`, `faults`: before COMMIT the turn is tried again; during COMMIT it is `Uncertain`, and the same ID settles it once. An exception in the driver is treated the same. | |
| PostgreSQL refuses the COMMIT itself | P4 | `faults`: ten forced failures leave no row, receipt or work, and end in `Busy`. | |
| The admission process is killed under load | P2, P3 | `adversity_admission`: up to 20 kills during 768 calls. Waiting callers get `Busy` and nothing else, and every request settles once when sent again. | Throughput during repeated kills |
| A receiver's reason that PostgreSQL cannot store, or a failure that cannot be recorded for another cause | P4, P5 | `test/held_check.gleam`: with a NUL, or bytes that are no UTF-8, the item is paused at the third refusal like any other. If the record itself is refused, the item is postponed. Each time forty items behind it are delivered once. | |
| An item that changes while a worker holds an older page, or a quarantined deadline that is renewed | P2, P5 | `held_check`: a paused or postponed item does not run from the older page; the renewed deadline runs. | |
| Queued commands, rows, receipts or traces that cannot be read | P4, P5 | `adversity_poison`: each stops only its own command while 200 deliveries complete. A repaired row's item is delivered once after `resume`. An effect that cannot be encoded leaves nothing behind. `runtime_checks` does the same under a growing backlog. | There is no call to discard an item that can never be read |
| A port fails, or tries to end the turn's transaction | P4 | `test/port_check.gleam`: every failure leaves no receipt, claim or work, and the same ID works afterwards on the same connection. 14 statements that are not queries, such as `COMMIT` and `SET`, end the turn, leave no row, and leave the session as it was. | A query function that commits on its raw connection and writes again keeps that write, unless the pool is read-only by default. Nothing stops a port from using another connection |
| A codec, key function or receiver fails inside a delivery | P5, P6 | `delivery_isolation`, `delivery_pages`, `delivery_faults`: healthy items beside it are delivered. A busy receiver is called again and never paused; a rejection is paused at the third. A receiver call past 5 s is ended, told as `unanswered` and not as a COMMIT without an answer, and repeated under the same ID. | |
| Such code ends the process of its delivery, through a link or a kill, or does not return | P4, P5 | `test/lanes_check.gleam` (`dying`): in a key function, a rule, a receiver and the name of its lane it is three failures of the item, which is paused with the reason `died`, beside 40 items that are done; the instance, every place and every connection are there again. (`endless`): a turn that never returns is ended after 13 s and counted as `did not return`, and a stop ends its next run, though it traps exits. Controls: without the count it goes on for good, and without the limit it is never ended. `test/page_test.gleam`: so it is for what names an item's lane, and a receiver whose code traps exits ends with its delivery, at the limit, at a kill of it and at a kill of the worker. | Processes that a receiver starts itself and that trap exits. A caller's process: Shire ends none |
| A delivery over a link stops after any of its commits | P2, P6 | `reservations_memory` in the consumer: 500 schedules of two contexts, 494 of which repeat a step already done; stock, holds and orders still agree. `reservations_postgres`: a trigger refuses the commit that follows the other side's, five times, and each redelivery finds the receipt first recorded. | A lost network between two real hosts; see `linked` [below](#several-nodes) |
| The other context of a link is busy, broken, being released, or shares the pool | P5, P6 | `test/link_check.gleam`: passing faults and `SchemaChanged` are postponed, five times in a row without pausing the item; lasting ones are counted. A mapping that raises fails its own delivery. One pool of one connection serves both contexts. A turn there ends with the delivery's limit, as `Busy`. | A release of both contexts at the same moment |
| An answer is owed, and approval, cancellation and deadline race to settle it | P1, P2 | `test/owing_check.gleam`: 110 cases, of which 77 race and 33 have an end that is certain, once calm and once with the server stopped at once in the middle; each has one end, in the obligation, the row and the receipt, and the asker was told it once. Control: a decision that does not look has 40 of 80 turns refused by the obligation's row. `owing_test` explores 400 schedules in memory, with the same control. | |
| The request, its settlement or its reply stops at a commit | P2, P6 | `test/owing_check.gleam` refuses each of the six transactions once. `named_check`: of 40 settlements at once under a constraint for one, 39 settle nothing and queue nothing. | |
| The context that asked has lost its request, or does not take the reply | P5, P6 | `test/reply_check.gleam`: the reply is paused at the third try and holds no other back; the request, sent again, brings the answer. So it does for a desk restored to before it asked, also when its original had taken the reply, and in memory in both orders (`owing_test`). `reply_wait` measures what waits meanwhile. | A lost network between two real hosts; see `linked` [below](#several-nodes) |
| A release changes what a link makes of a message or of its answer, while some are on their way | P2, P6 | `test/sent_check.gleam` (`changed`), and `sent_test` in memory: what had been taken before is a repeat, for a message, a request, an answer at once and one from the queue. Control: by the mapped command it is refused as another message. | A mapping that cannot read the old text any more |
| A restored context gives the ID of a lost request to another one | P2, P6 | `test/sent_check.gleam` (`another`), and `sent_test` in memory: the other context refuses it, also if the link makes the same command of both, and the asker does not take the answer to the lost one. Controls in `scripts/planted links`: without the digest the second counts as done, and has the first one's answer. | |
| A release links an outlet to another address, or no longer asks for the answer | P2, P6 | `test/sent_check.gleam` (`fixed`, `raced`), and `sent_test` in memory: it is refused at the start, also in a copy and in a restored database that has linked once. Of two processes that begin at once with different links one is refused. Control in `scripts/planted links`. | A receiver written by hand, which is not recorded |
| Two deployments of one context send to one receiver | P2, P6 | `test/link_check.gleam`: with one message ID, equal commands and different ones are all taken. | |
| A database is restored, or copied beside its original | P2, P6 | `test/copy_check.gleam`: a restored one sends under the IDs that its original had used. A detached copy pauses what waited and sends new work under IDs of its own; a detach that was stopped leaves nothing. `reply_check`: it gives nobody a reply that its original owes. What a restored one had received since the backup is lost until an operator has it sent again, as [OPERATIONS.md](OPERATIONS.md#backup-and-restore) says: a lost request is owed again and its asker hears of the end, a lost reply comes back, and a second time changes nothing. | **Not held** for a copy that nobody detached: the test shows it sending its original's message. |
| A message comes again after its receipt was erased: from a caller, a worker, a link, a restored sender, or as a late reply | P2, P5 | `test/erase_check.gleam`: nothing runs, it is `Erased`, and what cannot go on is paused with that reason beside items that do. Control: after `runtime.forget` it runs again. | A lost network between two real hosts; see `linked` [below](#several-nodes) |
| A receipt changes between its judgement by `about` and its deletion | P2 | `test/erase_check.gleam`: another command, another workflow and another time under the ID stay, also when the clock had been set back to the same millisecond. The same text again, open now, is listed as waiting. The same while the deleting statement runs. Controls in `scripts/planted erasure`, for each thing compared. | |
| The ID of a turn that settled a request is erased, forgotten, and settles another | P2 | `test/erase_check.gleam`: each request has a reply of its own, and the erasure of one, in either order, leaves the receipt of the other's byte for byte. Controls in `scripts/planted erasure`. | |
| A message is decided while its earlier receipt is erased | P1, P2 | `test/erase_check.gleam` holds the repeat between its look and its claim: it runs again and hears `Erased`. Control: with reads that are not tracked it runs twice. | |
| An erasure beside turns that have nothing to do with it | | `test/erase_check.gleam` holds two turns still while it runs: neither runs again. Controls: a serializable erasure made both run again, and digests kept among the receipts gave both one page to share. | Many turns at once |
| An erasure ends between two pages | P5 | `test/erase_check.gleam`: the first page is erased, the second whole, and the next call finishes. | The server stopped inside a page |
| A request stays without an answer: the asker or the other context was restored, has erased or forgotten it, or is gone | P5, P6 | `test/reply_check.gleam` (`bereft`, `forgotten`) and `test/erase_check.gleam` (`orphaned`, `given`, `coupled`): `runtime.unanswered` lists it, an erasure keeps it, and `send_again` or an answer given by hand ends it. A late answer that differs from that is paused. Controls in `scripts/planted erasure`. | |
| One person's data after an erasure | | `test/erase_check.gleam` and both consumers search every table of the database, also inside base64, and find the person before and not after. So after a real dump from before the erasure is restored and the list is run again. | Files, WAL, statistics and backups keep bytes; `consumers/ledger/run.sh` counts them |
| A worker is stopped or killed during a turn or a receiver's call | P4, P6 | `adversity_shutdown`: a stop finishes the item once. A kill leaves it pending, and the receiver is called again with the same ID. No open transaction is left. | A whole VM that is killed: see `killed` [below](#several-nodes) |
| Something holds a call up at any stage: another turn, a place, the pool, a lock, conflicts, a slow statement, COMMIT, a silent server | P2, P3 | `patience`: with a limit of 1 s each call ended within it, `Busy` with nothing committed and `Uncertain` only for COMMIT, which went through afterwards. Each ID settled once. The control, a late deadline of the driver, lets COMMIT pass the limit. | A port that computes without a query. A real network. For lost packets between containers see `cut` [below](#several-nodes) |
| A host vanishes in a turn and closes nothing | P3, P5 | `adversity_vanished`: a second program is stopped by a signal, so its connection stays open. With a limit of 1 s for its turn, another went on with the same instance before 2 s had passed, and so did a release. The same when a statement was running; a COMMIT went through first. The stopped program came back and heard `Busy`. Control: without Shire's limit for a silent session, `Busy` for 3 s, and a release failed on its lock. `test/idle_check.gleam`: every kind of transaction has the limit, and no session keeps it. | A host lost while PostgreSQL sends it a large answer: **nothing of Shire's ends that**, and the locks were still there after 20 s. See [OPERATIONS.md](OPERATIONS.md#when-a-host-vanishes). A host that is only paused, for longer than the 5 s of an attempt, hears `Storage("57014")` like any turn that takes too long, and a worker counts one failure |
| A host vanishes while it applies a migration | P3 | `adversity_vanished`: a program is stopped inside a release's file. With the file's limit set to 1 s, turns went on before 2 s had passed. Control: without it every turn is `Busy` for 3 s. | A statement of the file that sends a large answer |
| PostgreSQL ends a session under a host that lives | P4, P5 | `adversity_vanished`: a port sets a shorter limit and is silent. The turn runs again, or is `Busy` with nothing committed. A worker delivers the item later and counts no failure. | |
| One listener of a sender is stopped with 2,000 events waiting, takes a second for each turn, or fails 20 events over and over | P5, P6 | `test/apart_check.gleam`: 100 events for each of two other listeners, their replies, the sender's own deadlines and its callers are never 4.5 s late, and measured tens of ms. Nothing is paused, and the listener has each event once when it is back. Control: with one loop for all, none of the 100 arrive while it is stopped. | More than a few seconds of load; many listeners in trouble at once |
| The address of a listener's database leads to a standby | P5, P6 | `test/standby_check.gleam`, with a real standby that is promoted after 4 s: 200 events wait, none is paused, and each arrives once. Every kind of call says `Standby`. The same codes from a port's own query are counted and pause at the third. Controls: without the rule all 200 are paused; a rule by the code alone retries the port's fault for ever. | A proxy that leads to several servers |
| A sender starts while a listener is away, a release ahead, or has a damaged schema | P5, P6 | `test/behind_check.gleam`: it serves the other listener, and `runtime.queues` says why the first waits. Nothing runs in a schema that `open` refuses. Beside a node with old code a node with the new one delivers everything. Control: without the check the damaged schema is written to. | |
| A listener is added, sent the past, and removed | P6 | `test/past_check.gleam`: 240 sales that it had missed are sent twice and taken once, beside new ones. An outlet that is removed too early leaves its items under its name (`behind_check`). | A past of millions of rows |
| A listener more, while nodes of the older release go on | P6 | `scripts/event_race`: two programs, one of which does not know the listener, announce and copy for 15 s and are killed ten times each. The listener has every order that was announced after its subscription, once, and with an import all of them. Control: a copying that goes by its own links loses what the older release copied. | More than one host |
| A program is killed while an event is on its way | P2, P6 | `test/event_crash.gleam` kills it at five points: in the announcing turn, before and after the first copy, in the listeners' turns, and between their commits and the sender's. Afterwards each listener has the event once, or nobody knows of the order. | |
| One subscriber is stopped, or takes a second for each turn | P5, P6 | `test/event_check.gleam` (`slow`): the third gets 60 orders at once, and announcing goes on. Control: with one loop for all it waits. | |
| A subscription is ended, linked under another name, or served by nobody | P6 | `test/event_check.gleam`: an old process does not bring an ended one back; another name for its listener is refused, with the one to keep; a copy that nobody takes is shown with since when. | |
| A link to another address than the subscription's, by mistake or because the listener moved | P6 | `test/event_check.gleam` (`moved`, `together`): it is refused at the start. After `event.retarget` both releases serve, and the old one may start again. Of two processes that begin at once with different code, one is refused, 40 times. Controls: without the check one listener has each order twice and the other none. | A copy under way during the move can reach both addresses |
| A subscription begins again while a discard is at work | P6 | `test/event_check.gleam` (`restarted`): with a page held open, the restart waits, or the page stops; the listener has all 33 orders. A first discard deletes nothing after a second ending. Controls: a page that does not look at the ending, or does not lock it, loses copies. | |
| A person is erased beside an import or a copying | | `test/event_check.gleam` holds an import that has read them: the erasure waits, finds what was queued, and nothing brings them back. Controls: without either half of the lock they are back. After `runtime.forget` only the application's own table keeps them out. | |
| A sender's database is replaced by an older backup while its processes run | P6 | `test/event_check.gleam` (`replaced`): a process that had linked a subscriber which is gone copies nothing and says why, and goes on once a process links again. A subscriber that has ended keeps nobody back. Control in `scripts/planted events`: the event is copied for nobody and lost. | Subscribers that no running process has linked |
| Two events with one key | P2, P6 | `test/event_check.gleam` (`keys`): the second fails its turn, or its copying is quarantined. It is never taken for the first. | |
| One item of a worker's page cannot go on | P5 | `test/lanes_check.gleam` (`free`): 80 items of others are done beside a turn that is held. Control: without free lanes that take new work, none comes while it is. `blocked_page` measures how late they are; its control waits for a page by a caller's rule and holds them for 10 s with each. (`backlog`): what is due behind 40 items of the held instance is done without a wait, and each instance sees its own in order. A run in which an item was put back does not show the first, and is repeated twice at most. Controls: with a pause after a look that begins nothing, it is not; with a lane that begins with its last item, they are out of order. (`starved`): the next item of a free instance is found after a few looks, with 1,600 items of another one behind it. Control: without a look of its own it waits for all of them. | 16 such items at once, which take every lane |
| A receiver of another system does not answer for one item | P5 | `test/lanes_check.gleam` (`letters`): 40 items of other names are taken beside the call, and the next one of the same name only after it. An item whose name raises is paused and never offered. Controls: with one lane for all the others wait; with one for each item two of a name go at once. | Several workers, which do not know of each other's calls |
| An outside service answers late, not at all, twice, or by two ways | P2, P6 | `examples/src/asking.gleam`: the call past 5 s and the one without an answer are made again under the same key, and the answer is recorded once. A webhook that comes twice, or after the receiver's answer, changes nothing. After the deadline an answer still counts. | A real service, and one that answers a repeat with something else |
| More callers than a context takes | P5, P6 | `test/lanes_check.gleam` (`crowd`): beside 256 callers one more is told `Busy`, and the worker has its place before half of them are through. Control: in one queue with them it is refused. | More than a few seconds of it |
| A save breaks a constraint that the decision names, while others wait for a place | P5 | `test/lanes_check.gleam` (`broken`): the second run has the next place, before 39 that waited longer. Control: without that it waits behind them. | |
| A worker stops, or cannot read its queue, while work keeps coming | P5 | `test/lanes_check.gleam` (`stopped`, `failing`): it stops in a page that would not have ended, and nothing is taken afterwards. A failed look ends the page and is repeated with the pauses of any failed poll. `test/page_test.gleam`: a stop does not wait for a look. | |
| An observer is slow, raises, hangs or is gone | P6 | `adversity_observers`, `delivery_pages`: every item is delivered once and on time. `observed_cost`: turns and deliveries take as long as without one; the control runs the handler in the caller. `test/telemetry_check.gleam`: events are handled late, or lost and counted. | |
| A secret in a command, an answer, an ID, a key, or a text of a port or a receiver | | `test/telemetry_check.gleam`: no event has it, however the call ended. The control finds it in the journal, the faults and the quarantine. | What the application logs |
| Messages of one turn overtake each other | P2 | `test/chains_check.gleam`: three workers took the steps of 240 turns. Of 80 turns that sent them without an order most came out of it (the control); of 160 that asked for one none did, over a link or not. Behind a paused, discarded or postponed message only what follows it waits. A ticket for a later one is refused before anything runs. | Workers on several hosts |
| Programs are killed while messages keep their order | P2, P6 | `test/chains_crash.gleam`: killed after the receiver took the first and before its receipt, and in the turn of the second. And two programs, one of which is killed whenever 40 more steps are done, 14 times: 600 steps came once and in order. | The server stopped as well |
| A workflow sends to itself, or two to each other, without an end | P5 | `test/chains_check.gleam`: it is paused after 101 turns, also when the chain goes over links, answers, late answers and events. A resume lets it go on for as many. A chain that waits at each turn is not paused. | A circle through a receiver written by hand |
| A receiver refuses, and the sender is not told | P6 | `test/chains_check.gleam` (`told`, `elsewhere`): the receipt and the event of the delivery say `Refused`, for a message, a link, a copy and a late reply, also if the first delivery stopped before its receipt. No text of the refusal is there. A receipt from before says `ok` and replays. | |
| A chain of 1,000 turns that wait a millisecond at each; a read of 50,000 rows | P2 | `adversity_memory`: each hop runs once, one is pending at a time, and memory stays bounded. A port that counts first refuses the large read before it decodes a row. | Runs of hours; traces of megabytes |

## Releases

What a release does to nodes that still run the older one. "Without" names the
part of [the fence](DESIGN.md#the-release-fence) whose removal, alone, made
that case fail in a copy of the engine.

| Scenario | At risk | Evidence | Without |
| --- | --- | --- | --- |
| Open stores, a worker and tickets of the older release, up and down | P2, P4 | `upgrade_safety`: every call is `SchemaChanged`, IDs and tickets stay unused, no receiver is called and no failure is counted. The other release then takes the same IDs and tickets once. A release that fails part way changes nothing. | the names |
| A turn in flight when the release starts | P4 | `upgrade_safety`: the rename waits, and the copied table holds the turn's row. | the names |
| A turn that meets a release not yet committed | P3 | `upgrade_safety`: served after a rollback, `Busy` during a stall, `SchemaChanged` after a commit. | the names; also with the names read before the lock limit is set |
| A release that commits between a turn's snapshot and its check | P1 | `release_fence`: held at exactly that point, the turn runs again on the release's data. 12 callers on two revisions, while the name changes for 3 s, are never served on the other's data. | the names; the snapshot check |
| A name held for 7 s, with 2 pools, 64 callers and a worker | P3, P5 | `release_fence`: only `Busy`, no connection left behind, no failure counted, and the item is delivered afterwards. | the names; also with the names read before the lock limit is set |
| Two releases to one number | P4 | `release_fence`: the second fails whole. | nothing: the rename itself fails |
| A release that fails, or whose program is killed inside its file | P4 | `scripts/rehearsal`: the old code serves, the new code is refused, and the repaired file applies. | |
| Old code beside a file with a false reason, or a rule that changed without a number | P1 | `scripts/rehearsal`: a renamed or required column fails the old code, and `runtime.compare` names the turn. A column with a default passes. | |
| A release undone from the older package, or a file undone under the code that needs it | P4 | `scripts/rehearsal`: Cigogne refuses the first. After the second the new code fails with `Storage("42703")`, and the old code serves. | |
| A changed message format | P2, P5 | `new_case`, `formats`, `replies`: see the table in [STORAGE.md](STORAGE.md#when-a-message-format-changes). | |

Everything ran on one host.

## Several nodes

`scripts/hosts [scenario]` starts each node and each PostgreSQL server in a
container of its own and does them harm. `scripts/check` only compiles it.
Nodes are killed with SIGKILL. A cut loses every packet in both directions, on
open connections too, and tells nobody. For `clocks` each node has a wrong clock.

**All of it ran on one machine, under one Linux kernel.** So it does not show a
real network with its delays, loss of some packets and changes of address, a
host that loses its power, disks that fail apart, clocks that drift or step, or a
managed PostgreSQL. With `--processes` the scenarios except `clocks` run as
programs without Docker. Their network is a relay that holds back what passes.

Each scenario must find its control wrong. How long an answer took is judged
only on a calm machine: beside each call a process does nothing but sleep, and
if it was woken more than 0.1 s late, the run ends as not judged.

| Scenario | At risk | Evidence | Control |
| --- | --- | --- | --- |
| `shared`: two nodes get the same 400 IDs, and both deliver | P1, P2, P6 | Each ID has one receipt, one reminder and one payment. Both nodes get the same answers, which are the balances in a serial order. | The same work in statements of their own: wrong balances, or two answers for one ID |
| `killed`: SIGKILL in a turn, in a receiver's call and at work | P2, P4, P6 | Nothing of the turn stays, and the other node settles its ID. The receiver is called again with the same ID. | A write outside the transaction, and a receiver that does not look at the ID: twice each |
| `release`: a release commits while two old nodes are at work | P1, P2, P4 | Every later submission of the old nodes is `SchemaChanged`. The new node settles all IDs once and gives the old answers. With a release that only adds, both serve, and the new workflow's work waits for a new node. Old and new are two definitions in one program. | The same change under the old number: wrong balances |
| `cut`: no packet passes, before a turn, in it, and during COMMIT | P2, P4 | `Busy` with nothing committed before COMMIT, `Uncertain` during it, each at the call's limit. One such COMMIT went through and one was refused. Every ID settled once when sent again. | A new ID after `Uncertain`: credited twice |
| `vanished`: a host is lost in a turn and closes nothing | P3 | PostgreSQL has its own defaults. The other node went on with the same account within 6 s, and a release went through. | Shire's limit for a silent session taken out: `Busy` for that account during the 20 s of the test, and a release failed on its lock |
| `linked`: two contexts on two servers, cut off at each step of a delivery, and while an owed answer is settled | P2, P6 | Each case is opened once and told once. | A new ID at each call: opened twice |
| `clocks`: one node is 7 minutes ahead and one 5 minutes behind, and both serve and deliver | P1, P2 | The server stamps each turn, so an account's turns follow each other in time. No reminder comes before it is due, and none is left after 10 s. | A deadline that counts from the host's clock: about half of the reminders still wait |
| `failover`: the server is lost and a streaming standby takes its place | P2, P6 | Synchronous, with two nodes at work: nothing that was answered is missing. Asynchronous: the last 20 turns were lost, as [OPERATIONS.md](OPERATIONS.md#backup-and-restore) says. Sent again under their IDs they settled once, and the receiver knew their payments. | The asynchronous standby itself |

## The driver after a restart of PostgreSQL

When PostgreSQL stops at once, each idle connection of `pgo` 0.20 crashes on the
closed socket, and the pool connects again with a pause of 1 to 10 seconds.
Work went on 4 to 6 seconds after the restart in the gate. Until then Shire
returns `Busy`, and plain `pog` queries fail or raise. A client that sends
again without a pause turns this, or a killed admission process, into load.

`pgo` keeps the closed connections in its pool. It takes one back after each
failure, and tests them only while the pool rests. Without a cure eight dead
connections stayed beside eight good ones for as long as four callers went on: a
third of the turns were left, and half of the application's own queries failed.
Shire throws a dead connection away when its checkout meets one, so 5 seconds
after the same restart the turns were at full speed and no query failed. `driver_check`
holds this for connections that the server ended, and `adversity_restart` for a
restart under load. A pool that Shire does not use keeps the fault.
