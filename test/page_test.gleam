//// A page of a worker's loop, without a database: the test answers each look
//// at the queue and ends each delivery, so nothing depends on how fast the
//// machine is. `test/lanes_check.gleam` has the same on PostgreSQL.

import folio/internal/page.{
  type Next, type Poll, Continue, Poll, Rules, Stop, fresh,
}
import gleam/bool
import gleam/erlang/process.{type Pid, type Subject}
import gleam/int
import gleam/list
import gleam/option.{type Option, None, Some}

/// An instance, and a number in due order.
type Item =
  #(String, Int)

type Fault {
  Moved
  Died
}

/// A look for the items after this one, which waits for its answer.
type Look {
  Look(after: Option(Item), answer: Subject(Result(List(Item), Fault)))
}

/// A delivery that has begun, which waits for how it ends.
type Held {
  Held(item: Item, answer: Subject(Result(Next, Fault)))
}

/// What a page does. A look and a delivery may come in either order.
type Loop {
  Loop(
    pid: Pid,
    looks: Subject(Look),
    deliveries: Subject(Held),
    ends: Subject(Result(#(Poll(Item), Int), Fault)),
  )
}

/// No loop here looks again by itself within the time of a test.
const idle = 600_000

/// `scripts/planted` runs one of these tests by its name.
pub fn main() -> Nil {
  one("page_test")
}

@external(erlang, "folio_test_ffi", "one")
fn one(module: String) -> Nil

@external(erlang, "folio_test_ffi", "wake")
fn wake(page: Pid) -> Nil

fn page(batch: List(Item), idle: Int, halted: fn() -> Bool) -> Loop {
  let looks = process.new_subject()
  let deliveries = process.new_subject()
  let ends = process.new_subject()
  let rules =
    Rules(
      look: fn(after) { ask(looks, Look(after, _)) },
      lane: fn(item: Item) { item.0 },
      deliver: fn(item) {
        case item.0 {
          "raises" -> panic as "raised"
          _ -> ask(deliveries, Held(item, _))
        }
      },
      raised: Died,
      halted:,
      idle:,
    )
  let cursor = option.from_result(list.last(batch))
  let pid =
    process.spawn(fn() {
      page.step(rules, Poll(..fresh, cursor:, batch:)) |> process.send(ends, _)
    })
  Loop(pid, looks, deliveries, ends)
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
  let assert Error(Nil) = process.receive(loop.ends, 0)
  Nil
}

/// The deliveries that begin now, in due order: lanes begin in any.
fn begun(loop: Loop, many: Int) -> List(Held) {
  list.repeat(Nil, many)
  |> list.map(fn(_) { next(loop.deliveries) })
  |> list.sort(fn(a, b) { int.compare(a.item.1, b.item.1) })
}

fn end(held: Held, with: Result(Next, Fault)) -> Nil {
  process.send(held.answer, with)
}

/// The next look, which this answers. Gives after which item it was.
fn looked(loop: Loop, with: Result(List(Item), Fault)) -> Option(Item) {
  let look = next(loop.looks)
  process.send(look.answer, with)
  look.after
}

/// Answer looks at the oldest items with these until none comes. Gives how many.
fn settled(loop: Loop, with: List(Item), looks: Int) -> Int {
  case process.receive(loop.looks, 50) {
    Ok(look) -> {
      let assert None = look.after
      process.send(look.answer, Ok(with))
      settled(loop, with, looks + 1)
    }
    Error(Nil) -> looks
  }
}

/// Items of instances that have only one, from this number on.
fn others(from: Int, many: Int) -> List(Item) {
  use _, i <- list.index_map(list.repeat(Nil, many))
  #("other" <> int.to_string(from + i), from + i)
}

pub fn free_lanes_take_the_next_items_test() {
  let loop = page([#("slow", 1), ..others(2, 15)], idle, never)
  let assert [slow, ..rest] = begun(loop, 16)
  // It asks for work in portions, once half of the lanes are free.
  let #(first, last) = list.split(rest, 7)
  list.each(first, end(_, Ok(Continue)))
  nothing(loop)
  let assert [eighth, ..last] = last
  end(eighth, Ok(Continue))
  let assert Some(#(_, 16)) = looked(loop, Ok(others(17, 3)))
  let more = begun(loop, 3)
  list.each(list.append(last, more), end(_, Ok(Continue)))
  // Nothing more is due, and what ended may have left something: from the start.
  let assert True = settled(loop, [#("slow", 1)], 0) > 0
  // Without a lane the page ends, and the loop looks again at once.
  end(slow, Ok(Continue))
  let assert Ok(#(Poll(cursor: None, batch: [], ..), 0)) = next(loop.ends)
  Nil
}

pub fn an_instance_has_one_lane_test() {
  let loop = page([#("k", 1)], idle, never)
  let assert [first] = begun(loop, 1)
  wake(loop.pid)
  let assert Some(#("k", 1)) =
    looked(loop, Ok([#("k", 2), #("other", 3), #("k", 4)]))
  let assert [Held(#("other", 3), _)] = begun(loop, 1)
  // That was the end of the queue, and the page waits there.
  nothing(loop)
  end(first, Ok(Continue))
  // One of its items was passed over, so the look begins with the oldest.
  let assert None = looked(loop, Ok([#("k", 2), #("other", 3), #("k", 4)]))
  let assert [second] = begun(loop, 1)
  let assert #("k", 2) = second.item
  end(second, Ok(Continue))
  let assert [Held(#("k", 4), _)] = begun(loop, 1)
  Nil
}

pub fn an_item_that_was_passed_over_is_next_for_its_instance_test() {
  let loop = page([#("k", 1)], idle, never)
  let assert [first] = begun(loop, 1)
  wake(loop.pid)
  let assert Some(#("k", 1)) = looked(loop, Ok([#("k", 2), ..others(3, 15)]))
  let more = begun(loop, 15)
  end(first, Ok(Continue))
  list.each(list.take(more, 7), end(_, Ok(Continue)))
  // There is another one of it behind the cursor's place, but not before this.
  let assert None = looked(loop, Ok([#("k", 2), #("k", 18)]))
  let assert [Held(#("k", 2), _)] = begun(loop, 1)
  Nil
}

/// Otherwise the first items of a busy instance are all that a page sees.
pub fn a_page_looks_through_what_a_busy_instance_has_test() {
  let loop = page([#("k", 1)], idle, never)
  let assert [_] = begun(loop, 1)
  wake(loop.pid)
  // Nothing of it can begin, and the next look does not wait for that.
  let assert Some(#("k", 1)) = looked(loop, Ok(of_k(2)))
  let assert Some(#("k", 17)) = looked(loop, Ok(of_k(18)))
  let assert Some(#("k", 33)) = looked(loop, Ok([#("other", 34)]))
  let assert [other] = begun(loop, 1)
  let assert #("other", 34) = other.item
  // It has seen all, and stays at the end for a while. The end of a lane whose
  // instance has nothing behind that is no reason to begin again.
  nothing(loop)
  end(other, Ok(Continue))
  let assert Some(#("other", 34)) = looked(loop, Ok([]))
  nothing(loop)
  // What wakes it may be anywhere.
  wake(loop.pid)
  let assert Some(#("other", 34)) = looked(loop, Ok([]))
  let assert None = looked(loop, Ok(of_k(2)))
  Nil
}

pub fn a_page_with_few_free_lanes_does_not_wait_either_test() {
  let loop = page([#("k", 1), ..others(2, 14)], idle, never)
  let assert [_, ..] = begun(loop, 15)
  wake(loop.pid)
  let assert Some(#(_, 15)) = looked(loop, Ok(of_k(16)))
  let assert Some(#("k", 31)) = looked(loop, Ok([]))
  Nil
}

pub fn few_free_lanes_do_not_delay_a_wake_or_what_is_next_test() {
  let loop = page([#("k", 1), ..others(2, 14)], idle, never)
  let assert [k, ..] = begun(loop, 15)
  wake(loop.pid)
  let assert Some(#(_, 15)) = looked(loop, Ok([]))
  let assert None = looked(loop, Ok([#("k", 16)]))
  nothing(loop)
  end(k, Ok(Continue))
  let assert None = looked(loop, Ok([#("k", 16)]))
  let assert [Held(#("k", 16), _)] = begun(loop, 1)
  // It is not taken for one that still has something behind the cursor.
  nothing(loop)
}

pub fn the_end_of_a_busy_instance_leaves_the_cursor_test() {
  let loop = page([#("k", 1)], idle, never)
  let assert [first] = begun(loop, 1)
  wake(loop.pid)
  let assert Some(#("k", 1)) = looked(loop, Ok(of_k(2)))
  let look = next(loop.looks)
  let assert Some(#("k", 17)) = look.after
  end(first, Ok(Continue))
  process.send(look.answer, Ok(of_k(18)))
  // One look for its next, and then on from where the page was.
  let assert None = looked(loop, Ok(of_k(2)))
  let assert [Held(#("k", 2), _)] = begun(loop, 1)
  let assert Some(#("k", 33)) = looked(loop, Ok(of_k(34)))
  let assert Some(#("k", 49)) = looked(loop, Ok([]))
  nothing(loop)
}

pub fn a_later_item_does_not_begin_before_one_passed_over_test() {
  let loop = page([#("k", 1), #("z", 2)], idle, never)
  let assert [k, _] = begun(loop, 2)
  wake(loop.pid)
  let assert Some(#("z", 2)) = looked(loop, Ok(of_k(3)))
  let look = next(loop.looks)
  end(k, Ok(Continue))
  process.send(look.answer, Ok([]))
  // The oldest are all of another busy one, so the next of `k` is not among
  // them. What comes at the cursor is later than that.
  let of_z = list.map(others(1, 16), fn(item) { #("z", item.1) })
  let assert None = looked(loop, Ok(of_z))
  let assert Some(_) = looked(loop, Ok([#("k", 40)]))
  // It is found when the page goes through the queue again, which is at once.
  let assert None = looked(loop, Ok(of_z))
  let assert Some(#("z", 16)) = looked(loop, Ok(of_k(17)))
  let assert [Held(#("k", 17), _)] = begun(loop, 1)
  Nil
}

/// Else instances that fail and are due again at once keep every lane.
pub fn a_look_from_the_cursor_is_between_two_at_the_oldest_test() {
  let loop = page([#("k", 1), ..others(2, 14)], idle, never)
  let assert [k, other, ..] = begun(loop, 15)
  wake(loop.pid)
  let assert Some(#(_, 15)) = looked(loop, Ok([#("k", 16), #("new", 17)]))
  let assert [_] = begun(loop, 1)
  end(k, Ok(Continue))
  let assert None = looked(loop, Ok(of_k(1)))
  // Now all lanes are taken again, by what is always the oldest.
  end(first_of(begun(loop, 1)), Ok(Stop(0)))
  let assert Some(#("new", 17)) = looked(loop, Ok(others(18, 16)))
  let assert [Held(#(_, 18), _)] = begun(loop, 1)
  // Its turn comes with the next lane, though that is of another instance.
  end(other, Ok(Continue))
  let assert None = looked(loop, Ok(of_k(1)))
  let assert [Held(#("k", 1), _)] = begun(loop, 1)
  Nil
}

fn first_of(held: List(Held)) -> Held {
  let assert [first, ..] = held
  first
}

pub fn a_page_goes_through_the_queue_again_after_a_pause_test() {
  let loop = page([#("k", 1)], 20, never)
  let assert [_] = begun(loop, 1)
  let assert Some(#("k", 1)) = looked(loop, Ok(of_k(2)))
  let assert Some(#("k", 17)) = looked(loop, Ok([]))
  // One at the end after the pause, for what is new, and then from the oldest.
  let assert Some(#("k", 17)) = looked(loop, Ok([]))
  let assert None = looked(loop, Ok([#("k", 2), #("back", 3)]))
  let assert [Held(#("back", 3), _)] = begun(loop, 1)
  Nil
}

/// 16 items of `k` from this number on.
fn of_k(from: Int) -> List(Item) {
  list.map(others(from, 16), fn(item) { #("k", item.1) })
}

/// A look that began before a lane ended may show the item that the lane had.
pub fn an_item_is_not_taken_twice_test() {
  let loop = page([#("k", 1), #("slow", 2)], idle, never)
  let assert [k, _] = begun(loop, 2)
  wake(loop.pid)
  let look = next(loop.looks)
  end(k, Ok(Continue))
  process.send(look.answer, Ok([#("k", 1)]))
  let assert None = looked(loop, Ok([]))
  nothing(loop)
}

pub fn there_are_never_more_lanes_than_items_in_a_page_test() {
  let loop = page(others(1, 16), idle, never)
  let running = begun(loop, 16)
  list.each(list.take(running, 8), end(_, Ok(Continue)))
  let assert Some(#(_, 16)) = looked(loop, Ok(others(17, 16)))
  let more = begun(loop, 8)
  nothing(loop)
  let assert [Held(#(_, 17), _), ..] = more
  list.each(more, end(_, Ok(Continue)))
  // It goes on behind the last one that it took.
  let assert Some(#(_, 24)) = looked(loop, Ok([]))
  Nil
}

pub fn the_oldest_come_round_again_test() {
  let loop = page([#("slow", 1), ..others(2, 15)], idle, never)
  let assert [_, ..rest] = begun(loop, 16)
  list.each(list.take(rest, 8), end(_, Ok(Continue)))
  // 16 deliveries, and 8 more after each look.
  let assert 1 =
    list.count(rounds(loop, 17, 12, []), fn(after) { after == None })
  Nil
}

/// Answer so many looks with a full page, and end what they begin. Gives after
/// which item each was.
fn rounds(loop: Loop, from: Int, left: Int, seen: List(Option(Item))) {
  use <- bool.guard(left == 0, seen)
  let found = others(from, 16)
  let after = looked(loop, Ok(found))
  // As many as lanes were free.
  list.each(begun(loop, 8), end(_, Ok(Continue)))
  rounds(loop, from + 8, left - 1, [after, ..seen])
}

pub fn a_fault_ends_the_page_with_its_last_lane_test() {
  let loop = page([#("bad", 1), #("slow", 2)], idle, never)
  let assert [bad, slow] = begun(loop, 2)
  end(bad, Error(Moved))
  nothing(loop)
  end(slow, Ok(Continue))
  let assert Error(Moved) = next(loop.ends)
  Nil
}

pub fn a_failed_look_ends_the_page_with_its_last_lane_test() {
  let loop = page([#("slow", 1)], 1, never)
  let assert [slow] = begun(loop, 1)
  let assert Some(#("slow", 1)) = looked(loop, Error(Moved))
  nothing(loop)
  end(slow, Ok(Continue))
  let assert Error(Moved) = next(loop.ends)
  Nil
}

pub fn a_lane_that_raises_ends_the_page_test() {
  let loop = page([#("raises", 1), #("slow", 2)], idle, never)
  let assert [slow] = begun(loop, 1)
  nothing(loop)
  end(slow, Ok(Continue))
  let assert Error(Died) = next(loop.ends)
  Nil
}

pub fn a_lane_that_asks_for_a_pause_gets_it_test() {
  let loop = page([#("a", 1), #("slow", 2)], idle, never)
  let assert [a, slow] = begun(loop, 2)
  end(a, Ok(Stop(idle)))
  nothing(loop)
  end(slow, Ok(Continue))
  let assert Ok(#(_, pause)) = next(loop.ends)
  let assert True = pause > 0
  Nil
}

pub fn a_stopping_worker_takes_nothing_more_test() {
  let runs = process.spawn_unlinked(process.sleep_forever)
  let halted = fn() { !process.is_alive(runs) }
  let loop = page([#("a", 1), #("a", 2), #("slow", 3)], idle, halted)
  let assert [a, slow] = begun(loop, 2)
  process.kill(runs)
  until(halted)
  end(a, Ok(Continue))
  wake(loop.pid)
  nothing(loop)
  end(slow, Ok(Continue))
  let assert Ok(_) = next(loop.ends)
  Nil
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

/// What a delivered item let go may be anywhere in the queue.
pub fn a_woken_page_looks_at_once_and_at_all_test() {
  let loop = page([#("slow", 1)], idle, never)
  let assert [_] = begun(loop, 1)
  nothing(loop)
  wake(loop.pid)
  let assert Some(#("slow", 1)) = looked(loop, Ok([]))
  let assert None = looked(loop, Ok([#("slow", 1), #("next", 2)]))
  let assert [Held(#("next", 2), _)] = begun(loop, 1)
  Nil
}
