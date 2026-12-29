//// A page of a worker's loop, without a database: the test answers each look
//// at the queue and ends each delivery, so nothing depends on how fast the
//// machine is. `test/lanes_check.gleam` has the same on PostgreSQL.

import gleam/bool
import gleam/dict
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/otp/actor
import gleam/result
import gleam/string
import shire/internal/page.{
  type Failure, type Next, Continue, Died, Endless, Fault, Rules, Stop,
}

/// An instance, and a number in due order.
type Item =
  #(String, Int)

type Broken {
  Moved
  Refused
  Lost
}

/// A look for the items after this one, which waits for its answer.
type Look {
  Look(after: Option(Item), answer: Subject(Result(List(Item), Broken)))
}

/// A delivery that has begun, which waits for how it ends.
type Held {
  Held(item: Item, pid: Pid, answer: Subject(Result(Nil, Broken)))
}

/// An item that was not delivered, which waits for what is recorded.
type Count {
  Count(item: Item, why: Failure(Broken), answer: Subject(Result(Next, Broken)))
}

/// What a page does. A look and a delivery may come in either order.
type Loop {
  Loop(
    pid: Pid,
    looks: Subject(Look),
    deliveries: Subject(Held),
    counts: Subject(Count),
    ends: Subject(Result(Int, Broken)),
  )
}

/// No loop here looks again by itself within the time of a test.
const idle = 600_000

/// `scripts/planted` runs one of these tests by its name.
pub fn main() -> Nil {
  one("page_test")
}

@external(erlang, "shire_test_ffi", "one")
fn one(module: String) -> Nil

@external(erlang, "shire_test_ffi", "wake")
fn wake(page: Pid) -> Nil

/// A page that has found these.
fn page(batch: List(Item), idle: Int, halted: fn() -> Bool) -> Loop {
  let loop = limited(idle, 60_000, halted)
  let assert None = looked(loop, Ok(batch))
  loop
}

fn limited(idle: Int, limit: Int, halted: fn() -> Bool) -> Loop {
  use loop, rules <- looping(idle, limit)
  let rules = Rules(..rules, halted:)
  let pid =
    process.spawn_unlinked(fn() { process.send(loop.ends, page.step(rules)) })
  Loop(..loop, pid:)
}

/// A page as a worker runs it. `pid` is the worker.
fn worker(limit: Int) -> Loop {
  use loop, rules <- looping(idle, limit)
  let tick = fn(errors, halted, _) {
    let _ = page.step(Rules(..rules, halted:))
    #(errors, idle)
  }
  let assert Ok(started) = start(0, fn() { #(fn() { Nil }, [tick], []) })
  Loop(..loop, pid: started.pid)
}

@external(erlang, "shire_poller", "start")
fn start(
  errors: Int,
  work: fn() -> #(fn() -> Nil, List(Loops), List(Loops)),
) -> actor.StartResult(Nil)

type Loops =
  fn(Int, fn() -> Bool, fn() -> Nil) -> #(Int, Int)

@external(erlang, "shire_poller", "stop")
fn stop(worker: Pid) -> Result(Nil, Nil)

/// A receiver's call, as a delivery makes it.
@external(erlang, "shire_poller", "call_within")
fn call_within(
  receiver: fn() -> Result(Nil, Broken),
  ms: Int,
) -> Result(Result(Nil, Broken), Nil)

fn looping(
  idle: Int,
  limit: Int,
  run: fn(Loop, page.Rules(Item, String, Broken)) -> Loop,
) -> Loop {
  let looks = process.new_subject()
  let deliveries = process.new_subject()
  let counts = process.new_subject()
  let ends = process.new_subject()
  let rules =
    Rules(
      look: fn(after) { ask(looks, Look(after, _)) },
      order: fn(a: Item, b: Item) { int.compare(a.1, b.1) },
      lane: fn(item: Item) {
        case item.0 {
          "kills" -> process.kill(process.self())
          "hangs" -> process.sleep_forever()
          "traps" -> {
            process.trap_exits(True)
            ask(deliveries, Held(item, process.self(), _)) |> result.unwrap(Nil)
          }
          _ -> Nil
        }
        item.0
      },
      deliver: fn(item) {
        let hold = fn() {
          process.trap_exits(item.0 == "stubborn" || item.0 == "receiver")
          ask(deliveries, Held(item, process.self(), _))
        }
        case item.0 {
          "receiver" -> call_within(hold, 60_000) |> result.unwrap(Error(Lost))
          _ -> hold()
        }
      },
      limit:,
      failed: fn(item, why) { ask(counts, Count(item, why, _)) },
      lost: Lost,
      halted: never,
      idle:,
    )
  run(Loop(process.self(), looks, deliveries, counts, ends), rules)
}

fn ask(of: Subject(question), question: fn(Subject(a)) -> question) -> a {
  let answer = process.new_subject()
  process.send(of, question(answer))
  process.receive_forever(answer)
}

fn never() -> Bool {
  False
}

fn next(from: Subject(a)) -> a {
  let assert Ok(one) = process.receive(from, 20_000) as "nothing came"
  one
}

fn nothing(loop: Loop) -> Nil {
  let assert Error(Nil) = process.receive(loop.looks, 50)
  let assert Error(Nil) = process.receive(loop.deliveries, 0)
  let assert Error(Nil) = process.receive(loop.counts, 0)
  let assert Error(Nil) = process.receive(loop.ends, 0)
  Nil
}

/// The deliveries that begin now, in due order: lanes begin in any.
fn begun(loop: Loop, many: Int) -> List(Held) {
  list.repeat(Nil, many)
  |> list.map(fn(_) { next(loop.deliveries) })
  |> list.sort(fn(a, b) { int.compare(a.item.1, b.item.1) })
}

fn end(held: Held) -> Nil {
  process.send(held.answer, Ok(Nil))
}

/// The item is refused, and the lane does this then.
fn fail(loop: Loop, held: Held, then: Result(Next, Broken)) -> Nil {
  process.send(held.answer, Error(Refused))
  let assert Fault(Refused) = counted(loop, held.item, then)
  Nil
}

/// The next failure is this item's. Gives why.
fn counted(
  loop: Loop,
  item: Item,
  then: Result(Next, Broken),
) -> Failure(Broken) {
  let count = next(loop.counts)
  let assert True = count.item == item
  process.send(count.answer, then)
  count.why
}

/// The next look, which this answers. Gives after which item it was.
fn looked(loop: Loop, with: Result(List(Item), Broken)) -> Option(Item) {
  let look = next(loop.looks)
  process.send(look.answer, with)
  look.after
}

/// Items of instances that have only one, from this number on.
fn others(from: Int, many: Int) -> List(Item) {
  use _, i <- list.index_map(list.repeat(Nil, many))
  #("other" <> int.to_string(from + i), from + i)
}

/// 16 items of `k` from this number on.
fn of_k(from: Int) -> List(Item) {
  list.map(others(from, 16), fn(item) { #("k", item.1) })
}

// --- lanes -------------------------------------------------------------------

pub fn free_lanes_take_the_next_items_test() {
  let loop = page([#("slow", 1), ..others(2, 15)], idle, never)
  let assert [slow, first, ..rest] = begun(loop, 16)
  nothing(loop)
  end(first)
  let assert Some(#(_, 16)) = looked(loop, Ok(others(17, 3)))
  let assert [_] = begun(loop, 1)
  // It keeps the other two until there is a place, and looks for no more.
  nothing(loop)
  list.each(list.take(rest, 2), end)
  let assert [_, _] = begun(loop, 2)
  nothing(loop)
  end(slow)
}

pub fn there_are_never_more_than_sixteen_lanes_test() {
  let loop = page(others(1, 16), idle, never)
  let running = begun(loop, 16)
  list.each(list.take(running, 8), end)
  let assert Some(#(_, 16)) = looked(loop, Ok(others(17, 16)))
  let assert [Held(item: #(_, 17), ..), ..] = begun(loop, 8)
  nothing(loop)
  let assert True = process.is_alive(loop.pid)
  Nil
}

pub fn an_instance_has_one_lane_test() {
  let loop = page([#("k", 1), #("k", 2)], idle, never)
  let assert [first] = begun(loop, 1)
  wake(loop.pid)
  // That was the end of the queue, so the page begins with the oldest again.
  let queue = [#("k", 1), #("k", 2), #("k", 3), #("other", 4), #("k", 5)]
  let assert None = looked(loop, Ok(queue))
  let assert [Held(item: #("other", 4), ..)] = begun(loop, 1)
  // It has seen all, and stays there because of what it passed over.
  nothing(loop)
  end(first)
  let assert [Held(item: #("k", 2), ..) as second] = begun(loop, 1)
  end(second)
  // It goes on behind what it had, and takes all that is there.
  let assert Some(#("k", 2)) =
    looked(loop, Ok([#("k", 3), #("other", 4), #("k", 5)]))
  let assert [Held(item: #("k", 3), ..) as third] = begun(loop, 1)
  end(third)
  let assert [Held(item: #("k", 5), ..)] = begun(loop, 1)
  Nil
}

/// Otherwise the first items of a busy instance are all that a page sees.
pub fn a_page_looks_through_what_a_busy_instance_has_test() {
  let loop = page(of_k(1), idle, never)
  let assert [_] = begun(loop, 1)
  // Nothing of it can begin, and the next look does not wait for that.
  let assert Some(#("k", 16)) = looked(loop, Ok(of_k(17)))
  let assert Some(#("k", 32)) = looked(loop, Ok(of_k(33)))
  let assert Some(#("k", 48)) = looked(loop, Ok([#("other", 49)]))
  let assert [Held(item: #("other", 49), ..)] = begun(loop, 1)
  // It has seen all, and stays at the end for a while.
  nothing(loop)
  let assert True = process.is_alive(loop.pid)
  Nil
}

/// However much another instance has in between: `k` goes on with the first of
/// its items that was passed over, and not from the oldest of all.
pub fn an_instance_goes_on_with_what_was_passed_over_test() {
  let slow = fn(from) { list.map(of_k(from), fn(item) { #("slow", item.1) }) }
  let loop = page(slow(1), idle, never)
  let assert [_] = begun(loop, 1)
  let assert Some(_) = looked(loop, Ok(slow(17)))
  let assert Some(_) = looked(loop, Ok([#("k", 33), ..list.drop(slow(33), 1)]))
  let assert [k] = begun(loop, 1)
  let assert Some(_) =
    looked(loop, Ok([#("slow", 49), #("k", 50), ..list.drop(slow(49), 2)]))
  let assert Some(#(_, 64)) = looked(loop, Ok(slow(65)))
  let look = next(loop.looks)
  let assert Some(#(_, 80)) = look.after
  end(k)
  process.send(look.answer, Ok(slow(81)))
  let assert Some(#("slow", 49)) =
    looked(loop, Ok([#("k", 50), ..list.drop(slow(50), 1)]))
  let assert [Held(item: #("k", 50), ..)] = begun(loop, 1)
  Nil
}

pub fn a_stopped_lane_leaves_the_rest_to_its_instance_test() {
  let loop = page(of_k(1), idle, never)
  let assert [first] = begun(loop, 1)
  let assert Some(#("k", 16)) = looked(loop, Ok(of_k(17)))
  let assert Some(#("k", 32)) = looked(loop, Ok([]))
  fail(loop, first, Ok(Stop(0)))
  let assert Some(#("k", 1)) = looked(loop, Ok(list.drop(of_k(1), 1)))
  let assert [Held(item: #("k", 2), ..)] = begun(loop, 1)
  Nil
}

/// A lane may stop during a look that still shows what it left. The instance goes
/// on right behind the failure, and nothing of it is overtaken.
pub fn a_look_does_not_move_the_place_of_a_lane_test() {
  let of_z = fn(from) { list.map(of_k(from), fn(item) { #("z", item.1) }) }
  let first = [#("z", 1), #("k", 2), #("k", 3), ..list.drop(of_z(1), 3)]
  let loop = page(first, idle, never)
  let assert [z, k] = begun(loop, 2)
  fail(loop, z, Ok(Stop(0)))
  process.sleep(20)
  let front = next(loop.looks)
  let assert Some(#("z", 16)) = front.after
  process.send(front.answer, Ok(of_k(17)))
  let look = next(loop.looks)
  let assert Some(#("z", 1)) = look.after
  fail(loop, k, Ok(Stop(0)))
  process.sleep(20)
  process.send(look.answer, Ok(list.drop(first, 2)))
  let assert [Held(item: #("z", 4), ..)] = begun(loop, 1)
  let assert Some(#("k", 32)) = looked(loop, Ok([]))
  let assert Some(#("k", 2)) = looked(loop, Ok(list.drop(first, 2)))
  let assert [Held(item: #("k", 3), ..)] = begun(loop, 1)
  Nil
}

/// Two instances are free, and much of both was passed over. The first look is
/// for one of them. The next one is the front's, else instances whose items fail
/// and are due again at once keep every lane. And what it finds of the other
/// instance does not overtake what was passed over.
pub fn the_front_has_every_second_look_test() {
  let of_z = fn(from) { list.map(of_k(from), fn(item) { #("z", item.1) }) }
  let loop = page([#("k", 1), #("z", 2), ..list.drop(of_k(1), 2)], idle, never)
  let assert [k, z] = begun(loop, 2)
  let assert Some(#(_, 16)) = looked(loop, Ok(of_k(17)))
  let assert Some(#(_, 32)) = looked(loop, Ok(of_z(33)))
  let look = next(loop.looks)
  let assert Some(#(_, 48)) = look.after
  fail(loop, k, Ok(Stop(0)))
  process.sleep(20)
  process.send(look.answer, Ok(of_z(49)))
  let look = next(loop.looks)
  let assert Some(#("k", 1)) = look.after
  end(z)
  process.sleep(20)
  process.send(look.answer, Ok(list.drop(of_k(1), 2)))
  let assert [Held(item: #("k", 3), ..)] = begun(loop, 1)
  let assert Some(#("z", 64)) = looked(loop, Ok(of_z(65)))
  let assert Some(#("k", 32)) = looked(loop, Ok(of_z(33)))
  let assert [Held(item: #("z", 33), ..)] = begun(loop, 1)
  Nil
}

/// An instance that never runs out of work comes back to what failed. Then it
/// goes on where it was, though much of others is in between.
pub fn an_item_due_again_is_next_for_its_busy_instance_test() {
  let loop = page([#("k", 1), ..others(2, 15)], idle, never)
  let assert [k, ..rest] = begun(loop, 16)
  fail(loop, k, Ok(Stop(0)))
  let assert Some(#(_, 16)) = looked(loop, Ok(of_k(17)))
  let assert [k] = begun(loop, 1)
  let assert [other, ..] = rest
  end(other)
  let assert Some(#("k", 32)) = looked(loop, Ok(of_k(33)))
  let assert Some(#("k", 48)) = looked(loop, Ok([]))
  // Now the first one is due again, and a walk meets it.
  wake(loop.pid)
  let walk = fn() {
    let look = next(loop.looks)
    let found = case look.after {
      None -> [#("k", 1)]
      Some(_) -> []
    }
    process.send(look.answer, Ok(found))
    look.after
  }
  let assert True = list.contains([walk(), walk()], None)
  fail(loop, k, Ok(Stop(0)))
  // Sixteen, so there is more behind them.
  let from_oldest = [#("k", 1), ..others(3, 14)] |> list.append(others(16, 1))
  let assert None = looked(loop, Ok(from_oldest))
  let assert [Held(item: #("k", 1), ..) as again] = begun(loop, 1)
  end(again)
  let assert Some(#("k", 17)) = looked(loop, Ok(list.drop(of_k(17), 1)))
  let assert [Held(item: #("k", 18), ..)] = begun(loop, 1)
  Nil
}

pub fn a_page_goes_through_the_queue_again_after_a_pause_test() {
  let loop = page(of_k(1), 20, never)
  let assert [_] = begun(loop, 1)
  let assert Some(#("k", 16)) = looked(loop, Ok(list.drop(of_k(17), 1)))
  // From the oldest for what is due again, and at the end for what is new.
  let from = [looked(loop, Ok([])), looked(loop, Ok([]))]
  let assert True = list.contains(from, None)
  let assert True = list.contains(from, Some(#("k", 32)))
  Nil
}

/// A look that began before a lane ended may show the item that the lane had.
pub fn an_item_is_not_taken_twice_test() {
  let loop = page([#("k", 1), #("slow", 2)], idle, never)
  let assert [k, _] = begun(loop, 2)
  wake(loop.pid)
  let look = next(loop.looks)
  end(k)
  process.sleep(20)
  process.send(look.answer, Ok([#("k", 1), #("slow", 2)]))
  // Now it has ended for the page, and it is not there any more.
  let assert None = looked(loop, Ok([#("slow", 2)]))
  nothing(loop)
  let assert True = process.is_alive(loop.pid)
  Nil
}

/// What a delivered item let go may be anywhere in the queue.
pub fn a_woken_page_looks_at_once_and_at_all_test() {
  let loop = page(of_k(1), idle, never)
  let assert [_] = begun(loop, 1)
  let assert Some(#("k", 16)) = looked(loop, Ok([#("k", 17)]))
  nothing(loop)
  wake(loop.pid)
  let after = [
    looked(loop, Ok([#("next", 18)])),
    looked(loop, Ok([#("next", 18)])),
  ]
  let assert True = list.contains(after, None)
  let assert True = list.contains(after, Some(#("k", 17)))
  let assert [Held(item: #("next", 18), ..)] = begun(loop, 1)
  nothing(loop)
}

// --- how a page ends ----------------------------------------------------------

pub fn a_page_ends_when_nothing_is_left_test() {
  let loop = page([#("a", 1)], idle, never)
  let assert [a] = begun(loop, 1)
  end(a)
  let assert None = looked(loop, Ok([]))
  let assert Ok(_) = next(loop.ends)
  Nil
}

pub fn a_fault_ends_the_page_with_its_last_lane_test() {
  let loop = page([#("bad", 1), #("slow", 2)], idle, never)
  let assert [bad, slow] = begun(loop, 2)
  fail(loop, bad, Error(Moved))
  nothing(loop)
  end(slow)
  let assert Error(Moved) = next(loop.ends)
  Nil
}

pub fn a_failed_look_ends_the_page_with_its_last_lane_test() {
  let loop = page([#("slow", 1)], 1, never)
  let assert [slow] = begun(loop, 1)
  let assert None = looked(loop, Error(Moved))
  nothing(loop)
  end(slow)
  let assert Error(Moved) = next(loop.ends)
  Nil
}

pub fn a_look_without_an_answer_ends_the_page_test() {
  let loop = limited(idle, 60_000, never)
  let look = next(loop.looks)
  let assert Ok(looker) = process.subject_owner(look.answer)
  process.kill(looker)
  let assert Error(Lost) = next(loop.ends)
  Nil
}

pub fn a_lane_that_asks_for_a_pause_gets_it_test() {
  let loop = page([#("a", 1), #("slow", 2)], idle, never)
  let assert [a, slow] = begun(loop, 2)
  fail(loop, a, Ok(Stop(idle)))
  nothing(loop)
  wake(loop.pid)
  nothing(loop)
  end(slow)
  let assert Ok(pause) = next(loop.ends)
  let assert True = pause > idle / 2
  Nil
}

pub fn a_stopping_worker_takes_nothing_more_test() {
  let runs = process.spawn_unlinked(process.sleep_forever)
  let halted = fn() { !process.is_alive(runs) }
  let loop = page([#("a", 1), #("a", 2), #("slow", 3)], idle, halted)
  let assert [a, slow] = begun(loop, 2)
  process.kill(runs)
  until(halted)
  end(a)
  wake(loop.pid)
  nothing(loop)
  end(slow)
  let assert Ok(_) = next(loop.ends)
  Nil
}

/// A look may take long, and a stop does not wait for it.
pub fn a_stop_does_not_wait_for_a_look_test() {
  let loop = worker(60_000)
  let look = next(loop.looks)
  let assert Ok(looker) = process.subject_owner(look.answer)
  let from = clock()
  let assert Ok(Nil) = stop(loop.pid)
  let assert True = clock() - from < 4000 as "it waited for the look"
  let assert False = process.is_alive(looker)
  Nil
}

/// A receiver is ended with its delivery, though its code traps exits: when the
/// delivery is over its limit, when the worker is killed, and when the delivery
/// is.
pub fn a_receiver_does_not_outlive_its_delivery_test() {
  let begin = fn(limit) {
    let loop = worker(limit)
    let assert None = looked(loop, Ok([#("receiver", 1)]))
    let assert [held] = begun(loop, 1)
    #(loop, held.pid)
  }
  let gone = fn(receiver) { until(fn() { !process.is_alive(receiver) }) }
  let #(loop, receiver) = begin(100)
  gone(receiver)
  let assert Endless = counted(loop, #("receiver", 1), Ok(Stop(idle)))
  let assert Ok(Nil) = stop(loop.pid)
  let #(loop, receiver) = begin(60_000)
  process.unlink(loop.pid)
  process.kill(loop.pid)
  gone(receiver)
  // The delivery is the one that the receiver is linked to.
  let #(loop, receiver) = begin(60_000)
  list.each(linked(receiver), process.kill)
  gone(receiver)
  let assert Died = counted(loop, #("receiver", 1), Ok(Stop(idle)))
  let assert Ok(Nil) = stop(loop.pid)
  Nil
}

@external(erlang, "shire_test_ffi", "linked")
fn linked(pid: Pid) -> List(Pid)

@external(erlang, "shire_ffi", "clock")
fn clock() -> Int

pub fn nor_one_that_names_a_lane_test() {
  let loop = page([#("traps", 1)], idle, never)
  let assert [naming] = begun(loop, 1)
  process.send_abnormal_exit(loop.pid, "shutdown")
  until(fn() { !process.is_alive(loop.pid) })
  let assert False = process.is_alive(naming.pid)
  Nil
}

/// The worker ends a page that takes too long, and nothing of it is left, though
/// the application's code may trap exits.
pub fn a_page_that_is_given_up_leaves_no_process_test() {
  let loop = page([#("stubborn", 1), ..others(2, 2)], idle, never)
  let held = begun(loop, 3)
  wake(loop.pid)
  let look = next(loop.looks)
  let assert Ok(looker) = process.subject_owner(look.answer)
  process.send_abnormal_exit(loop.pid, "shutdown")
  until(fn() { !process.is_alive(loop.pid) })
  let assert False =
    list.any(
      [looker, ..list.map(held, fn(held) { held.pid })],
      process.is_alive,
    )
  Nil
}

// --- the application's code ---------------------------------------------------

pub fn a_delivery_that_dies_is_a_failure_of_its_item_test() {
  let loop = page([#("a", 1), #("a", 2), #("slow", 3)], idle, never)
  let assert [a, slow] = begun(loop, 2)
  process.kill(a.pid)
  let assert Died = counted(loop, #("a", 1), Ok(Stop(0)))
  // Its instance goes on with what follows, and nobody else noticed.
  let assert Some(#("a", 1)) = looked(loop, Ok([#("a", 2), #("slow", 3)]))
  let assert [Held(item: #("a", 2), ..)] = begun(loop, 1)
  end(slow)
  let assert True = process.is_alive(loop.pid)
  Nil
}

pub fn a_delivery_that_does_not_return_is_ended_test() {
  let loop = limited(idle, 100, never)
  let assert None = looked(loop, Ok([#("a", 1)]))
  let assert [a] = begun(loop, 1)
  // Only once it is gone may its instance have another delivery.
  let count = next(loop.counts)
  let assert #(#("a", 1), Endless) = #(count.item, count.why)
  let assert False = process.is_alive(a.pid)
  Nil
}

/// The item is not delivered, since nobody knows whom it would overtake.
pub fn an_item_whose_lane_cannot_be_named_is_a_failure_test() {
  let loop = page([#("kills", 1), #("a", 2), #("kills", 3)], idle, never)
  let assert [Held(item: #("a", 2), ..)] = begun(loop, 1)
  let counts = [next(loop.counts), next(loop.counts)]
  let assert [Died, Died] = list.map(counts, fn(count) { count.why })
  Nil
}

pub fn naming_a_lane_that_does_not_return_is_a_failure_test() {
  let loop = page([#("hangs", 1), #("a", 2)], idle, never)
  let assert [Held(item: #("a", 2), ..)] = begun(loop, 1)
  let assert Endless = counted(loop, #("hangs", 1), Ok(Stop(0)))
  Nil
}

/// Someone else has settled the item, so there is nothing to wait for.
pub fn a_lane_goes_on_after_an_item_that_is_gone_test() {
  let loop = page([#("a", 1), #("a", 2)], idle, never)
  let assert [a] = begun(loop, 1)
  fail(loop, a, Ok(Continue))
  let assert [Held(item: #("a", 2), ..)] = begun(loop, 1)
  Nil
}

pub fn a_failure_that_could_not_be_recorded_does_not_end_the_page_test() {
  let loop = page([#("a", 1), #("slow", 2)], idle, never)
  let assert [a, slow] = begun(loop, 2)
  process.send(a.answer, Error(Refused))
  let count = next(loop.counts)
  let assert Ok(recorder) = process.subject_owner(count.answer)
  process.kill(recorder)
  nothing(loop)
  end(slow)
  let assert Ok(_) = next(loop.ends)
  Nil
}

// --- a whole queue --------------------------------------------------------------

/// A queue that answers by itself. Deliveries end in any order.
type Queue {
  Queue(
    waiting: List(Item),
    running: List(Held),
    looks: Int,
    /// The number of looks before each delivery.
    at: dict.Dict(Item, Int),
    most: Int,
  )
}

/// Drive a page until all is delivered but what `slow` has, whose first delivery
/// never ends, and what `bad` has, which always fails and is due again. Checks the order inside each instance, and that no two of one
/// instance run at once.
fn drive(loop: Loop, queue: Queue, seed: Int) -> Queue {
  let left = {
    use item <- list.any(queue.waiting)
    item.0 != "slow" && !string.starts_with(item.0, "bad")
  }
  use <- bool.guard(!left, queue)
  let queue = answered(loop, queue, 1)
  let free = list.filter(queue.running, fn(held) { held.item.0 != "slow" })
  let seed = { seed * 1_103_515_245 + 12_345 } % 2_147_483_648
  case list.drop(free, { seed / 65_536 } % int.max(1, list.length(free))) {
    [Held(item: #("bad" <> _, _), ..) as held, ..] -> {
      let running = list.filter(queue.running, fn(one) { one != held })
      process.send(held.answer, Error(Refused))
      let count = next(loop.counts)
      process.send(count.answer, Ok(Stop(0)))
      drive(loop, Queue(..queue, running:), seed)
    }
    [held, ..] -> {
      let waiting = list.filter(queue.waiting, fn(item) { item != held.item })
      let running = list.filter(queue.running, fn(one) { one != held })
      end(held)
      drive(loop, Queue(..queue, waiting:, running:), seed)
    }
    [] -> drive(loop, queue, seed)
  }
}

/// Until the page is quiet for so many milliseconds.
fn answered(loop: Loop, queue: Queue, quiet: Int) -> Queue {
  let queue = case process.receive(loop.deliveries, 0) {
    Error(Nil) -> queue
    Ok(held) -> {
      let #(who, number) = held.item
      let same = fn(item: Item) { item.0 == who }
      let assert False = list.any(queue.running, fn(one) { same(one.item) })
      let assert Ok(#(_, first)) = list.find(queue.waiting, same)
      let bad = string.starts_with(who, "bad")
      let assert True = bad || first == number as "out of order"
      let running = [held, ..queue.running]
      let at = dict.insert(queue.at, held.item, queue.looks)
      let most = int.max(queue.most, list.length(running))
      answered(loop, Queue(..queue, running:, at:, most:), quiet)
    }
  }
  case process.receive(loop.looks, quiet) {
    Error(Nil) -> queue
    Ok(look) -> {
      let from = case look.after {
        None -> 0
        Some(#(_, number)) -> number
      }
      list.filter(queue.waiting, fn(item) { item.1 > from })
      |> list.take(page.size)
      |> Ok
      |> process.send(look.answer, _)
      answered(loop, Queue(..queue, looks: queue.looks + 1), quiet)
    }
  }
}

fn queue(items: List(Item)) -> Queue {
  Queue(items, [], 0, dict.new(), 0)
}

/// Every item of a few instances is delivered in order, in any order of ends.
pub fn a_queue_is_delivered_in_order_test() {
  use seed <- list.each([1, 2, 3, 4, 5, 6])
  let items = {
    use _, i <- list.index_map(list.repeat(Nil, 400))
    let who = { i * 7919 + seed * i * i } % { 3 * seed * seed }
    #("k" <> int.to_string(who), i + 1)
  }
  let done = drive(limited(idle, 60_000, never), queue(items), seed)
  let assert True = done.most <= page.size
  let assert 400 = dict.size(done.at)
}

/// Many instances whose items fail and are due again at once hold nobody up.
pub fn failing_instances_do_not_keep_every_lane_test() {
  let bad = {
    use _, i <- list.index_map(list.repeat(Nil, 120))
    #("bad" <> int.to_string(i % 40), i + 1)
  }
  let done =
    limited(1, 60_000, never)
    |> drive(queue(list.append(bad, others(121, 200))), 5)
  let good =
    list.filter(dict.keys(done.at), fn(item) {
      string.starts_with(item.0, "other")
    })
  let assert 200 = list.length(good)
  Nil
}

/// In the calm case each look brings sixteen deliveries.
pub fn a_look_is_worth_sixteen_deliveries_test() {
  let done = drive(limited(idle, 60_000, never), queue(others(1, 800)), 1)
  // One more finds the end. Then what ended may have queued work, so there is one
  // for each of the last lanes.
  let assert True = done.looks <= 800 / 16 + 1 + page.size / 2
  Nil
}

/// The wait of a free instance's item in looks, with a slow instance that has so
/// many items behind it.
fn wait_beside(slow: Int) -> Int {
  let behind = fn(from, many) {
    list.map(others(from, many), fn(item) { #("slow", item.1) })
  }
  // The second item of `k` is passed over behind sixty others.
  let items =
    list.flatten([
      [#("k", 1)],
      behind(2, 60),
      [#("k", 62)],
      behind(63, slow),
    ])
  let loop = limited(idle, 60_000, never)
  let queue = answered(loop, queue(items), 50)
  // The front has gone to the end, and the first item of `k` ends only now.
  let assert Ok(k) = list.find(queue.running, fn(held) { held.item.0 == "k" })
  let before = queue.looks
  end(k)
  let waiting = list.filter(queue.waiting, fn(item) { item != #("k", 1) })
  let running = list.filter(queue.running, fn(held) { held != k })
  let queue = answered(loop, Queue(..queue, waiting:, running:), 50)
  let assert Ok(at) = dict.get(queue.at, #("k", 62)) as "it was not found"
  at - before
}

pub fn a_wait_does_not_depend_on_what_others_have_behind_it_test() {
  let assert True = wait_beside(16) <= 3
  let assert True = wait_beside(3200) <= 3
  Nil
}

/// So many items for each of several instances, spread through what a slow one
/// has. The front has seen all of it, and nothing has ended yet.
fn sparse(many: Int, each: Int, gap: Int) -> #(Loop, Queue) {
  let items = {
    use _, i <- list.index_map(list.repeat(Nil, each * gap))
    let apart = gap / many
    case i % apart {
      0 -> #("k" <> int.to_string(i % gap / apart), i + 1)
      _ -> #("slow", i + 1)
    }
  }
  let loop = limited(idle, 60_000, never)
  #(loop, answered(loop, queue(items), 100))
}

/// Several instances that are free go through what lies between their items
/// together. The looks for the oldest place take one pass for all of them, and one
/// for each item at most, and the looks by turn are no more than those.
pub fn instances_share_the_way_to_their_next_items_test() {
  let #(loop, queue) = sparse(14, 5, 1120)
  let looks = together(loop, queue).looks - queue.looks
  let assert True = looks <= 2 * { 5 * 1120 / page.size + 5 * 14 }
    as { int.to_string(looks) <> " looks" }
  Nil
}

/// Like `drive`, but all deliveries take the same time.
fn together(loop: Loop, queue: Queue) -> Queue {
  let slow = fn(item: Item) { item.0 == "slow" }
  use <- bool.guard(list.all(queue.waiting, slow), queue)
  let #(held, running) =
    list.partition(queue.running, fn(held) { !slow(held.item) })
  list.each(held, end)
  let done = list.map(held, fn(held) { held.item })
  let waiting =
    list.filter(queue.waiting, fn(item) { !list.contains(done, item) })
  together(loop, answered(loop, Queue(..queue, waiting:, running:), 100))
}

/// An instance with many older items that all fail is free before every look, at
/// the oldest place. Another one goes on beside it, while the front still has a
/// long way to go.
pub fn failing_older_items_do_not_stop_that_way_test() {
  let items = {
    use at <- list.map(list.flat_map([1, 17, 33, 49, 65, 81], of_k))
    case at.1 {
      2 | 60 | 90 -> at
      older if older <= 48 -> #("bad", older)
      _ -> #("slow", at.1)
    }
  }
  let loop = limited(60_000, 60_000, never)
  let looks = beside_failures(loop, items, [], 0)
  let assert True = looks <= 40 as { int.to_string(looks) <> " looks" }
  Nil
}

/// How many looks it takes until all of "k" is done, 100 at most.
fn beside_failures(
  loop: Loop,
  items: List(Item),
  running: List(Held),
  looks: Int,
) -> Int {
  let left = list.any(items, fn(item) { item.0 == "k" })
  use <- bool.guard(!left || looks == 100, looks)
  let look = next(loop.looks)
  let items = {
    use items, held <- list.fold(running, items)
    case held.item.0 {
      "slow" -> items
      // The front goes past the rest of it first.
      "k" if looks < 20 -> items
      "k" -> {
        end(held)
        list.filter(items, fn(item) { item != held.item })
      }
      _ -> {
        fail(loop, held, Ok(Stop(0)))
        items
      }
    }
  }
  process.sleep(10)
  let from = case look.after {
    Some(#(_, at)) -> at
    None -> 0
  }
  let more = {
    use item <- list.map(of_k(int.max(from, 96) + 1))
    #("slow", item.1)
  }
  let found = list.filter(items, fn(item) { item.1 > from })
  process.send(look.answer, Ok(list.take(list.append(found, more), page.size)))
  let kept = list.filter(running, fn(held) { held.item.0 == "k" && looks < 20 })
  beside_failures(loop, items, started(loop, kept), looks + 1)
}

fn started(loop: Loop, before: List(Held)) -> List(Held) {
  case process.receive(loop.deliveries, 10) {
    Ok(held) -> started(loop, [held, ..before])
    Error(Nil) -> before
  }
}

/// Of two free instances the one with the older place comes first, and then the
/// one whose turn it is, though the older one is free again by then.
pub fn the_oldest_place_comes_first_and_then_by_turn_test() {
  let of = fn(who, from) { list.map(of_k(from), fn(item) { #(who, item.1) }) }
  let first = [#("k", 1), #("z", 2), #("w", 3), ..list.drop(of_k(1), 3)]
  let loop = page(first, idle, never)
  let assert [k, z, _] = begun(loop, 3)
  let assert Some(#(_, 16)) = looked(loop, Ok(of("w", 17)))
  let assert Some(#(_, 32)) = looked(loop, Ok(of("z", 33)))
  let look = next(loop.looks)
  end(z)
  process.sleep(20)
  fail(loop, k, Ok(Stop(0)))
  process.sleep(20)
  process.send(look.answer, Ok([]))
  let left = list.append(list.drop(of_k(1), 3), list.take(of("w", 17), 3))
  let assert Some(#("k", 1)) = looked(loop, Ok(left))
  let assert [Held(item: #("k", 4), ..) as k] = begun(loop, 1)
  // The front's, at the end.
  let look = next(loop.looks)
  let assert Some(#("z", 48)) = look.after
  fail(loop, k, Ok(Stop(0)))
  process.sleep(20)
  process.send(look.answer, Ok([]))
  let assert Some(#("w", 32)) = looked(loop, Ok(of("z", 33)))
  let assert [Held(item: #("z", 33), ..)] = begun(loop, 1)
  Nil
}

/// What a page remembers of instances that it passed over stays bounded: at the
/// bound the front stays where it is, and goes on when a lane is free.
pub fn a_page_remembers_a_bounded_number_of_instances_test() {
  let each = 600
  let first = others(1, each)
  let second = list.map(first, fn(item) { #(item.0, item.1 + each) })
  let done =
    drive(limited(idle, 60_000, never), queue(list.append(first, second)), 7)
  let assert True = dict.size(done.at) == 2 * each
  Nil
}

@external(erlang, "shire_test_ffi", "heap")
fn heap() -> Int

@external(erlang, "shire_test_ffi", "shared")
fn shared(worker: Pid) -> Bool

/// A worker starts a process for each look and several for each delivery. None
/// of them gets a copy of the store, however large that is.
pub fn a_process_of_a_worker_gets_no_copy_of_the_store_test() {
  let store = list.repeat("part", 1_000_000)
  let sizes = process.new_subject()
  let tell = fn(what) {
    let assert ["part", ..] = store
    process.send(sizes, #(what, heap()))
  }
  let worker = {
    use loop, rules <- looping(idle, 60_000)
    let deliver = fn(_) {
      tell("delivery")
      let assert Ok(_) = call_within(fn() { Ok(tell("receiver")) }, 1000)
      Ok(Nil)
    }
    let look = fn(after) {
      tell("look")
      case after {
        None -> Ok([#("one", 1)])
        Some(_) -> Ok([])
      }
    }
    let tick = fn(errors, halted, _) {
      tell("page")
      let _ = page.step(Rules(..rules, look:, deliver:, halted:))
      #(errors, idle)
    }
    let assert Ok(started) = start(0, fn() { #(fn() { Nil }, [tick], []) })
    Loop(..loop, pid: started.pid)
  }
  list.each(["page", "look", "delivery", "receiver"], fn(what) {
    let words = told(sizes, what)
    assert words < 200_000
  })
  assert shared(worker.pid)
  let assert Ok(Nil) = stop(worker.pid)
  until(fn() { !shared(worker.pid) })
}

@external(erlang, "shire_test_ffi", "kept")
fn kept(worker: Pid) -> Int

@external(erlang, "shire_test_ffi", "copied")
fn copied(term: a) -> Int

/// A worker has a loop for each queue, and each of them holds the store. It is
/// kept once, however many they are.
pub fn a_worker_keeps_its_store_once_test() {
  let store = list.repeat("part", 100_000)
  let loop = fn(errors, _, _) {
    let assert ["part", ..] = store
    #(errors, 60_000)
  }
  let assert Ok(started) =
    start(0, fn() {
      #(fn() { Nil }, list.repeat(loop, 5), list.repeat(loop, 5))
    })
  assert kept(started.pid) < copied(store) * 2
  let assert Ok(Nil) = stop(started.pid)
}

/// What the store takes is given back when a worker is killed, too.
pub fn a_killed_worker_leaves_nothing_behind_test() {
  let worker = worker(60_000)
  assert shared(worker.pid)
  process.unlink(worker.pid)
  process.kill(worker.pid)
  until(fn() { !shared(worker.pid) })
}

fn told(sizes: Subject(#(String, Int)), what: String) -> Int {
  let #(said, words) = next(sizes)
  case said == what {
    True -> words
    False -> told(sizes, what)
  }
}

fn until(holds: fn() -> Bool) -> Nil {
  looking(holds, 2000)
}

fn looking(holds: fn() -> Bool, times: Int) -> Nil {
  let assert True = times > 0 as "it did not come to that"
  case holds() {
    True -> Nil
    False -> {
      process.sleep(1)
      looking(holds, times - 1)
    }
  }
}
