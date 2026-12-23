import gleam/dict
import gleam/erlang/process
import gleam/option.{Some}
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import gleeunit
import shire/codec
import shire/context
import shire/error
import shire/internal/moment
import shire/port.{type Memory}
import shire/runtime
import shire/workflow

pub fn main() -> Nil {
  gleeunit.main()
}

fn quiet(_, _) {
  []
}

pub fn transactional_memory_test() -> Nil {
  let ctx = context.rooted("stockroom", codec.text)
  let #(ctx, add) =
    workflow.at(
      ctx,
      "add",
      command: codec.text,
      key: fn(k) { k },
      answer: codec.integer,
      refusal: codec.unit,
    )
  let stock =
    port.memory(
      load: fn(stock, key) { #(dict.get(stock, key) |> result.unwrap(0), Nil) },
      save: fn(stock, s) { dict.insert(stock, s.command, s.after) },
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(workflow.define(
      add,
      stock,
      decide: fn(s, _, _, _) { workflow.Accept(s + 1, 1) },
      evolve: fn(s, d) { s + d },
      react: quiet,
    ))
    |> context.build
  let initial = runtime.memory(definition, dict.new())
  let assert Ok(#(store, runtime.Accepted(1))) =
    runtime.submit(initial, "a", add, "shoe")
  let assert Ok(#(store, runtime.Accepted(1))) =
    runtime.submit(store, "a", add, "shoe")
  let assert Error(error.ReusedId) = runtime.submit(store, "a", add, "sock")
  let assert Ok(#(store, runtime.Accepted(2))) =
    runtime.submit(store, "b", add, "shoe")
  assert runtime.data(store) == dict.from_list([#("shoe", 2)])
  assert runtime.data(initial) == dict.new()
  Nil
}

pub fn journal_test() -> Nil {
  let ctx = context.new("audit")
  let #(ctx, ep) =
    workflow.apart(
      ctx,
      "timer",
      identity: codec.integer,
      command: codec.integer,
      key: fn(i) { i },
      answer: codec.integer,
      refusal: codec.unit,
    )
  let #(ctx, due) = workflow.deadline(ctx, "due", of: ep, to: ep)
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        ep,
        port.memory(load: fn(_, _) { #(0, Nil) }, save: fn(db, _) { db })
          |> port.recorded(state: codec.integer, facts: codec.unit),
        decide: fn(_, _, i, now) { workflow.Accept(i + moment.unix(now), i) },
        evolve: fn(_, i) { i },
        react: fn(s, t) {
          [
            workflow.arm(
              due,
              s.after + 1,
              due: timestamp.add(t, duration.milliseconds(1)),
            ),
          ]
        },
      ),
    )
    |> context.build
  let assert Ok(s) =
    runtime.at(runtime.memory(definition, Nil), moment.timestamp(3))
  let assert Ok(#(s, runtime.Accepted(8))) = runtime.submit(s, "job", ep, 5)
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "job")
  let assert Ok([]) = runtime.ready(s, 1)
  let assert Ok(s) = runtime.at(s, moment.timestamp(4))
  let assert Ok([ticket]) = runtime.ready(s, 1)
  let assert Ok(#(s, runtime.Recorded("timer", runtime.Accepted("10")))) =
    runtime.deliver(s, ticket)
  // A redelivery returns the receipt; deciding again would answer 11.
  let assert Ok(s) = runtime.at(s, moment.timestamp(5))
  let assert Ok(#(s, runtime.Recorded("timer", runtime.Accepted("10")))) =
    runtime.deliver(s, ticket)
  let assert Ok([_]) = runtime.ready(s, 5)
  Nil
}

pub fn cross_context_and_slot_test() -> Nil {
  let ctx = context.new("labels")
  let other = context.new("labels")
  let #(other, target) =
    workflow.apart(
      other,
      "post",
      identity: codec.text,
      command: codec.text,
      key: fn(s) { s },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, local) =
    workflow.apart(
      ctx,
      "post",
      identity: codec.text,
      command: codec.text,
      key: fn(s) { s },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, alarm) = workflow.deadline(ctx, "alarm", of: local, to: local)
  let member =
    workflow.define(
      local,
      port.none() |> port.recorded(state: codec.unit, facts: codec.unit),
      decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react: fn(s, _) {
        case s.command {
          "foreign" -> [workflow.send(target, "message")]
          "conflict" -> [
            workflow.disarm(alarm),
            workflow.arm(alarm, "later", due: moment.timestamp(5)),
          ]
          _ -> [workflow.send(local, "another")]
        }
      },
    )
  let assert Error(context.ForeignDeclaration("post")) =
    other |> context.workflow(member) |> context.build
  let assert Ok(p) = ctx |> context.workflow(member) |> context.build
  let store = runtime.memory(p, Nil)
  let assert Error(error.Mismatch("post")) =
    runtime.submit(store, "id", target, "x")
  let assert Error(error.Mismatch("post")) =
    runtime.submit(store, "id", local, "foreign")
  let assert Error(error.DuplicateDeadline("alarm")) =
    runtime.submit(store, "id", local, "conflict")
  let assert Ok(#(s, _)) = runtime.submit(store, "id", local, "ok")
  let assert Ok([w]) = runtime.ready(s, 1)
  let assert Error(error.Mismatch("labels")) =
    runtime.deliver(runtime.memory(p, Nil), w)
  let assert Ok(#(s, runtime.Recorded("post", runtime.Accepted("")))) =
    runtime.deliver(s, w)
  let assert Ok(runtime.Reproduced) = runtime.replay_delivery(s, runtime.id(w))
  let assert Ok([_]) = runtime.ready(s, 5)
  Nil
}

pub fn absent_pool_test() -> Nil {
  let ctx = context.new("unstarted")
  let #(ctx, inbox) =
    workflow.apart(
      ctx,
      "inbox",
      identity: codec.text,
      command: codec.text,
      key: fn(s) { s },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(workflow.define(
      inbox,
      port.none(),
      decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react: quiet,
    ))
    |> context.build
  let assert Error(error.Busy) =
    runtime.open(definition, process.new_name("absent_pool"))
  Nil
}

pub fn names_and_ids_test() -> Nil {
  let assert Error(context.InvalidName(_)) =
    context.build(context.new("x;drop"))
  let #(definition, ep) = stamped()
  let start = runtime.memory(definition, Nil)
  let assert Error(error.Invalid(_)) =
    runtime.submit(start, "a\u{0000}b", ep, 0)
  Nil
}

pub fn lossy_codec_test() -> Nil {
  let lossy =
    codec.custom(format: "lossy", encode: fn(_: Int) { "1" }, decode: fn(_) {
      Ok(1)
    })
  let #(ctx, bad) =
    workflow.apart(
      context.new("safe"),
      "bad",
      identity: codec.integer,
      command: lossy,
      key: fn(n) { n },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(workflow.define(
      bad,
      port.none(),
      decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react: quiet,
    ))
    |> context.build
  let assert Error(error.Invalid("command of bad")) =
    runtime.submit(runtime.memory(definition, Nil), "bad", bad, 2)
  Nil
}

/// A part of a key is written in base64, which hides a NUL from who reads the
/// whole. It is refused as in any other value.
pub fn a_key_with_a_nul_in_a_part_test() -> Nil {
  let ctx = context.rooted("shelves", codec.text)
  let #(ctx, put) =
    workflow.under(
      ctx,
      "put",
      part: codec.text,
      command: codec.boolean,
      key: fn(whole) {
        case whole {
          True -> #("shelf", "left")
          False -> #("shelf", "le\u{0000}ft")
        }
      },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(workflow.define(
      put,
      port.none(),
      decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react: quiet,
    ))
    |> context.build
  let store = runtime.memory(definition, Nil)
  let assert Ok(#(_, runtime.Accepted(Nil))) =
    runtime.submit(store, "a", put, True)
  let assert Error(error.Invalid("key of put")) =
    runtime.submit(store, "b", put, False)
  Nil
}

fn stamped() -> #(
  context.Definition(Memory(Nil)),
  workflow.Address(Int, Int, Nil),
) {
  let ctx = context.new("stamps")
  let #(ctx, ep) =
    workflow.apart(
      ctx,
      "stamp",
      identity: codec.text,
      command: codec.integer,
      key: fn(_) { "one" },
      answer: codec.integer,
      refusal: codec.unit,
    )
  let #(ctx, later) = workflow.deadline(ctx, "later", of: ep, to: ep)
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        ep,
        port.none(),
        decide: fn(_, _, _, now) { workflow.Accept(moment.unix(now), Nil) },
        evolve: fn(_, _) { Nil },
        react: fn(s, now) {
          case s.command > 0 {
            True -> [
              workflow.arm(
                later,
                0,
                due: timestamp.add(now, duration.milliseconds(s.command)),
              ),
            ]
            False -> []
          }
        },
      ),
    )
    |> context.build
  #(definition, ep)
}

pub fn memory_clock_moves_only_forward_test() -> Nil {
  let #(definition, _) = stamped()
  let store = runtime.memory(definition, Nil)
  assert runtime.now(store) == Ok(moment.timestamp(0))
  let assert Ok(store) = runtime.at(store, moment.timestamp(50))
  let assert Ok(store) = runtime.at(store, moment.timestamp(50))
  assert runtime.now(store) == Ok(moment.timestamp(50))
  let assert Error(error.Invalid("time")) =
    runtime.at(store, moment.timestamp(49))
  let assert Error(error.Invalid("time")) =
    runtime.at(store, moment.timestamp(-1))
  let assert Error(error.Invalid("time")) =
    runtime.at(runtime.memory(definition, Nil), moment.timestamp(-1))
  let assert Ok(_) =
    runtime.at(
      runtime.memory(definition, Nil),
      moment.timestamp(9_223_372_036_854_775_807),
    )
  let assert Error(error.Invalid("time")) =
    runtime.at(
      runtime.memory(definition, Nil),
      moment.timestamp(9_223_372_036_854_775_808),
    )
  // A refused time leaves the clock where it was.
  assert runtime.now(store) == Ok(moment.timestamp(50))
  Nil
}

pub fn turns_see_the_set_clock_test() -> Nil {
  let #(definition, ep) = stamped()
  let assert Ok(store) =
    runtime.at(runtime.memory(definition, Nil), moment.timestamp(1000))
  let assert Ok(#(store, runtime.Accepted(1000))) =
    runtime.submit(store, "first", ep, 5)
  let assert Ok(Some(entry)) = runtime.audit(store, "first")
  assert entry.time == moment.timestamp(1000)
  let assert Ok([]) = runtime.ready(store, 10)
  let assert Ok(store) = runtime.at(store, moment.timestamp(1004))
  let assert Ok([]) = runtime.ready(store, 10)
  let assert Ok(store) = runtime.at(store, moment.timestamp(1005))
  let assert Ok([ticket]) = runtime.ready(store, 10)
  assert runtime.due(ticket) == moment.timestamp(1005)
  let assert Ok(store) = runtime.at(store, moment.timestamp(1007))
  let assert Ok(#(store, runtime.Recorded("stamp", runtime.Accepted("1007")))) =
    runtime.deliver(store, ticket)
  let assert Ok(Some(audit)) = runtime.audit_delivery(store, runtime.id(ticket))
  assert audit.time == moment.timestamp(1007)
  Nil
}

pub fn early_delivery_is_too_early_test() -> Nil {
  let #(definition, ep) = stamped()
  let assert Ok(#(store, _)) =
    runtime.submit(runtime.memory(definition, Nil), "first", ep, 5)
  let assert Ok(later) = runtime.at(store, moment.timestamp(5))
  let assert Ok([ticket]) = runtime.ready(later, 10)
  // The same ticket, delivered from the store whose clock is still 0.
  let assert Error(error.TooEarly) = runtime.deliver(store, ticket)
  let assert Ok(at_four) = runtime.at(store, moment.timestamp(4))
  let assert Error(error.TooEarly) = runtime.deliver(at_four, ticket)
  let assert Ok(#(_, runtime.Recorded(_, runtime.Accepted("5")))) =
    runtime.deliver(later, ticket)
  Nil
}

pub fn every_address_needs_a_workflow_test() -> Nil {
  let ctx = context.new("registry")
  let #(ctx, first) =
    workflow.apart(
      ctx,
      "first",
      identity: codec.text,
      command: codec.text,
      key: fn(k) { k },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, second) =
    workflow.apart(
      ctx,
      "second",
      identity: codec.text,
      command: codec.text,
      key: fn(k) { k },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let define = fn(address) {
    workflow.define(
      address,
      port.none(),
      decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react: fn(_, _) { [] },
    )
  }
  // An address sent to but never defined would fail every turn.
  let assert Error(context.Undefined("second")) =
    ctx |> context.workflow(define(first)) |> context.build
  let assert Error(context.Undefined("first")) = context.build(ctx)
  let assert Ok(_) =
    ctx
    |> context.workflow(define(first))
    |> context.workflow(define(second))
    |> context.build
  // An address declared on a dropped builder is not this context's.
  let #(_, dropped) =
    workflow.apart(
      ctx,
      "third",
      identity: codec.text,
      command: codec.text,
      key: fn(k) { k },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let assert Error(context.ForeignDeclaration("third")) =
    ctx
    |> context.workflow(define(first))
    |> context.workflow(define(second))
    |> context.workflow(define(dropped))
    |> context.build
  // Two declarations of one name are a duplicate, defined or not.
  let #(twice, _) =
    workflow.apart(
      ctx,
      "first",
      identity: codec.text,
      command: codec.text,
      key: fn(k) { k },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let assert Error(context.Duplicate("first")) =
    twice
    |> context.workflow(define(first))
    |> context.workflow(define(second))
    |> context.build
  Nil
}

type Draft {
  Editing(List(String))
  Locked(List(String))
}

fn draft_codec() -> codec.Codec(Draft) {
  let editing = codec.variant("editing", codec.list(codec.text), Editing)
  let locked = codec.variant("locked", codec.list(codec.text), Locked)
  codec.variants([codec.case_of(editing), codec.case_of(locked)], fn(draft) {
    case draft {
      Editing(lines) -> codec.tag(editing, lines)
      Locked(lines) -> codec.tag(locked, lines)
    }
  })
}

// One draft as a single document. The timer runs through the normal
// delivery path, and branching from an older snapshot keeps it editable.
pub fn document_timer_test() -> Nil {
  let ctx = context.new("editor")
  let #(ctx, edit) =
    workflow.apart(
      ctx,
      "edit",
      identity: codec.unit,
      command: codec.text,
      key: fn(_) { Nil },
      answer: codec.integer,
      refusal: codec.text,
    )
  let #(ctx, lock) = workflow.deadline(ctx, "lock", of: edit, to: edit)
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        edit,
        port.memory(load: fn(draft, _) { #(draft, Nil) }, save: fn(_, s) {
          s.after
        })
          |> port.recorded(state: draft_codec(), facts: codec.unit),
        decide: fn(draft, _, text, _) {
          case draft, text {
            Locked(_), _ -> workflow.Refuse("locked")
            Editing(lines), "" -> workflow.Accept(0, Locked(lines))
            Editing(lines), _ -> workflow.Accept(1, Editing([text, ..lines]))
          }
        },
        evolve: fn(_, next) { next },
        react: fn(s, now) {
          case s.after {
            Locked(_) -> []
            Editing(_) -> [
              workflow.arm(
                lock,
                "",
                due: timestamp.add(now, duration.milliseconds(5)),
              ),
            ]
          }
        },
      ),
    )
    |> context.build
  let assert Ok(start) =
    runtime.at(runtime.memory(definition, Editing([])), moment.timestamp(1))
  let assert Ok(#(s, runtime.Accepted(1))) =
    runtime.submit(start, "one", edit, "first")
  let assert Ok([]) = runtime.ready(s, 10)
  let assert Ok(at_six) = runtime.at(s, moment.timestamp(6))
  let assert Ok([ticket]) = runtime.ready(at_six, 10)
  let assert Ok(#(done, _)) = runtime.deliver(at_six, ticket)
  let assert Ok(done) = runtime.at(done, moment.timestamp(7))
  let assert Ok(#(done, _)) = runtime.deliver(done, ticket)
  let assert Ok(done) = runtime.at(done, moment.timestamp(100))
  let assert Ok([]) = runtime.ready(done, 10)
  let assert Ok(#(done, runtime.Refused("locked"))) =
    runtime.submit(done, "two", edit, "second")
  let assert Ok(#(_, runtime.Accepted(1))) =
    runtime.submit(s, "two", edit, "second")
  let assert Ok(#(_, runtime.Accepted(1))) =
    runtime.submit(done, "one", edit, "first")
  assert runtime.data(done) == Locked(["first"])
  let assert Ok(runtime.Reproduced) =
    runtime.replay_delivery(done, runtime.id(ticket))
  let assert Ok(runtime.Reproduced) = runtime.replay(done, "one")
  let assert Ok(runtime.Reproduced) = runtime.replay(done, "two")
  // A receipt of a submission is not one of a delivery, whatever the ID.
  let assert Ok(runtime.NotRecorded) =
    runtime.replay_delivery(done, "input:one")
  Nil
}

/// `react` sees what `save` sees, and the turn's time.
pub fn react_is_given_the_whole_step_test() -> Nil {
  let #(ctx, note) =
    workflow.apart(
      context.new("steps"),
      "note",
      identity: codec.text,
      command: codec.text,
      key: fn(k) { k },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, ep) =
    workflow.apart(
      ctx,
      "add",
      identity: codec.unit,
      command: codec.integer,
      key: fn(_) { Nil },
      answer: codec.unit,
      refusal: codec.unit,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        ep,
        port.memory(load: fn(n, _) { #(n, Nil) }, save: fn(_, s) { s.after }),
        decide: fn(_, _, n, _) { workflow.Accept(Nil, n * 10) },
        evolve: fn(n, change) { n + change },
        react: fn(s, now) {
          let seen = [s.command, s.before, s.change, s.after, moment.unix(now)]
          [workflow.send(note, string.inspect(seen))]
        },
      ),
    )
    |> context.workflow(workflow.define(
      note,
      port.none(),
      decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react: quiet,
    ))
    |> context.build
  let assert Ok(s) =
    runtime.at(runtime.memory(definition, 7), moment.timestamp(3))
  let assert Ok(#(s, runtime.Accepted(Nil))) = runtime.submit(s, "a", ep, 2)
  let assert Ok([ticket]) = runtime.ready(s, 2)
  let assert Ok(#(s, _)) = runtime.deliver(s, ticket)
  let assert Ok(Some(audit)) = runtime.audit_delivery(s, runtime.id(ticket))
  assert audit.command == "[2, 7, 20, 27, 3]"
}
