//// What a changed command, answer, refusal or key format does to the
//// receipts and pending work already stored, each changed on its own, and
//// how `open` and `runtime.unreadable` see it (`STORAGE.md` 5.3 and 8).

import check
import folio/codec.{type Codec, Current, Previous}
import folio/context
import folio/error.{type Fault}
import folio/port.{type Postgres}
import folio/runtime.{type Outcome, Accepted, Refused}
import folio/workflow.{type Address}
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/option.{Some}
import gleam/result
import pog
import releases

pub fn main() -> Nil {
  let pool = check.connect()
  recorded(pool)
  commands(pool)
  replies(pool)
  keys(pool)
  unread(pool)
}

/// Who pays, and how much.
type Payment =
  #(String, Int)

type Pay(c) {
  Pay(definition: context.Definition(Postgres), pay: Address(c, Int, String))
}

/// Every format of the one workflow.
type Formats(c) {
  Formats(
    key: Codec(String),
    command: Codec(c),
    payment: fn(c) -> Payment,
    answer: Codec(Int),
    refusal: Codec(String),
  )
}

/// Answers the amount, or refuses a negative one. An accepted payment arms
/// the same command again, due at `due`, in the slot `timer`.
fn pay(schema: String, revision: Int, due: Int, formats: Formats(c)) -> Pay(c) {
  let ctx = context.new(schema) |> context.revision(revision)
  let #(ctx, pay) =
    workflow.apart(
      ctx,
      "pay",
      identity: formats.key,
      key: fn(c) { formats.payment(c).0 },
      command: formats.command,
      answer: formats.answer,
      refusal: formats.refusal,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        pay,
        port.postgres(load: fn(_, _) { Ok(#(Nil, Nil)) }, save: fn(_, _) {
          Ok(Nil)
        }),
        decide: fn(_, _, c, _) {
          case formats.payment(c).1 {
            amount if amount < 0 -> workflow.Refuse("negative")
            amount -> workflow.Accept(amount, Nil)
          }
        },
        evolve: fn(_, _) { Nil },
        react: fn(s, _) { [workflow.arm(pay, s.command, slot: "timer", due:)] },
      ),
    )
    |> context.build
  Pay(definition, pay)
}

fn same(payment: Payment) -> Payment {
  payment
}

fn plain() -> Codec(Payment) {
  codec.pair(codec.text, codec.integer)
}

fn first() -> Formats(Payment) {
  Formats(codec.text, plain(), same, codec.integer, codec.text)
}

fn with_command(command: Codec(c), payment: fn(c) -> Payment) -> Formats(c) {
  Formats(codec.text, command, payment, codec.integer, codec.text)
}

/// Another format, which reads nothing of the old one.
fn tagged(format: String, inner: Codec(a)) -> Codec(a) {
  codec.custom(
    format:,
    encode: fn(value) {
      let assert Ok(text) = codec.encode(inner, value)
      "new:" <> text
    },
    decode: fn(text) {
      case text {
        "new:" <> rest -> codec.decode(inner, rest) |> result.replace_error(Nil)
        _ -> Error(Nil)
      }
    },
  )
}

const past = 1

const never = 9_000_000_000_000_000

/// The first release's receipts, one accepted and one refused, and its timer
/// on `x`, already due.
fn before(
  pool: process.Name(pog.Message),
  schema: String,
  formats: Formats(c),
  command: fn(Payment) -> c,
) -> Nil {
  let db = pog.named_connection(pool)
  releases.install(db, schema, [])
  let app = pay(schema, 0, past, formats)
  let assert Ok(s) = runtime.open(app.definition, pool)
  let assert Ok(#(_, Accepted(700))) =
    runtime.submit(s, "accepted", app.pay, command(#("x", 700)))
  let assert Ok(#(_, Refused("negative"))) =
    runtime.submit(s, "refused", app.pay, command(#("y", -1)))
  Nil
}

/// What the second release finds.
type Found(c) {
  Found(
    app: Pay(c),
    store: runtime.Store(Postgres),
    /// The first release's timer, and what the second could not read of it
    /// before the release.
    timer: runtime.Ticket,
    unreadable: Bool,
    accepted: Result(Outcome(Int, String), Fault),
    refused: Result(Outcome(Int, String), Fault),
  )
}

fn after(
  pool: process.Name(pog.Message),
  schema: String,
  formats: Formats(c),
  command: fn(Payment) -> c,
) -> Found(c) {
  let app = pay(schema, 1, never, formats)
  // The new code asks before the release, when it cannot open yet.
  let assert Error(error.SchemaChanged) = runtime.open(app.definition, pool)
  let assert Ok(unreadable) = runtime.unreadable(app.definition, pool)
  releases.release(pog.named_connection(pool), schema, 0, 1, [])
  // `open` succeeds whatever is pending.
  let assert Ok(store) = runtime.open(app.definition, pool)
  let assert Ok([timer]) = runtime.ready(store, 5)
  let unreadable = case unreadable {
    [] -> False
    found -> {
      let assert True = found == [#(runtime.id(timer), "pay")]
      True
    }
  }
  let assert Ok(again) = runtime.unreadable(app.definition, pool)
  let assert True = unreadable == { again != [] }
  // Every old receipt still audits, whatever its formats.
  let assert Ok(Some(_)) = runtime.audit(store, "accepted")
  let assert Ok(Some(_)) = runtime.audit(store, "refused")
  let send = fn(id, payment) {
    runtime.submit(store, id, app.pay, command(payment))
    |> result.map(fn(done) { done.1 })
  }
  Found(
    app,
    store,
    timer,
    unreadable,
    send("accepted", #("x", 700)),
    send("refused", #("y", -1)),
  )
}

fn delivered(found: Found(c)) -> Result(runtime.Recorded, Fault) {
  runtime.deliver(found.store, found.timer)
  |> result.map(fn(done) { done.1 })
}

// --- the recorded formats --------------------------------------------------

fn recorded(pool: process.Name(pog.Message)) -> Nil {
  let db = pog.named_connection(pool)
  let schema = "formats_recorded"
  releases.install(db, schema, [])
  let base = fn(revision) { pay(schema, revision, never, first()).definition }
  let other = fn(revision) {
    pay(
      schema,
      revision,
      never,
      Formats(..first(), answer: tagged("money", codec.integer)),
    ).definition
  }
  let opens = fn(definition) {
    runtime.open(definition, pool) |> result.replace(Nil)
  }
  // Many nodes open a new release at once.
  let assert True =
    list.repeat(Nil, 12)
    |> list.map(fn(_) { releases.spawn(fn() { opens(base(0)) }) })
    |> list.map(releases.answer)
    |> list.all(fn(opened) { opened == Ok(Nil) })
  let assert Error(error.SchemaChanged) = opens(other(0))
  // The same formats at a new revision, then others without a new number.
  releases.release(db, schema, 0, 1, [])
  let assert Ok(Nil) = opens(base(1))
  let assert Error(error.SchemaChanged) = opens(other(1))
  let assert Ok(Nil) = opens(base(1))
  releases.release(db, schema, 1, 2, [])
  let assert Ok(Nil) = opens(other(2))
  let assert 2 =
    releases.number(
      db,
      "SELECT revision::bigint FROM formats_recorded.folio_formats",
    )
  // After the down the old code opens again.
  releases.release(db, schema, 2, 1, [])
  let assert Ok(Nil) = opens(base(1))
  let assert Error(error.SchemaChanged) = opens(other(1))
  io.println(
    "Formats: other formats at the same revision did not open; a new revision recorded them, and the down restored the old ones",
  )
}

// --- commands --------------------------------------------------------------

/// The second form of a payment puts the amount first.
fn turned(form: codec.Revision(Payment, #(Int, String))) -> Payment {
  case form {
    Previous(payment) -> payment
    Current(#(amount, who)) -> #(who, amount)
  }
}

fn swapped() -> Codec(#(Int, String)) {
  codec.pair(codec.integer, codec.text)
}

/// For a command that was never wrapped: a codec whose type remembers which
/// form it read, and writes that form back.
fn remembering() -> Codec(codec.Revision(Payment, #(Int, String))) {
  codec.custom(
    format: "payment 2",
    encode: fn(form) {
      let encoded = case form {
        Previous(payment) -> codec.encode(plain(), payment)
        Current(payment) ->
          codec.encode(swapped(), payment)
          |> result.map(fn(text) { "2:" <> text })
      }
      let assert Ok(text) = encoded
      text
    },
    decode: fn(text) {
      case text {
        "2:" <> rest -> codec.decode(swapped(), rest) |> result.map(Current)
        _ -> codec.decode(plain(), text) |> result.map(Previous)
      }
      |> result.replace_error(Nil)
    },
  )
}

/// A codec that turns the old form into the new one instead.
fn converting() -> Codec(Payment) {
  codec.custom(
    format: "payment 2",
    encode: fn(payment: Payment) {
      let assert Ok(text) = codec.encode(swapped(), #(payment.1, payment.0))
      "2:" <> text
    },
    decode: fn(text) {
      case text {
        "2:" <> rest ->
          codec.decode(swapped(), rest)
          |> result.map(fn(payment) { #(payment.1, payment.0) })
        _ -> codec.decode(plain(), text)
      }
      |> result.replace_error(Nil)
    },
  )
}

fn commands(pool: process.Name(pog.Message)) -> Nil {
  let kept = fn(schema, command) {
    after(pool, schema, with_command(command, turned), Previous)
  }
  let as_before = fn(found: Found(c)) {
    let assert Ok(Accepted(700)) = found.accepted
    let assert Ok(Refused("negative")) = found.refused
    let assert False = found.unreadable
    let assert Ok(runtime.Recorded("pay", Accepted("700"))) = delivered(found)
    Nil
  }
  // Wrapped from the first release, then upgraded.
  let wrapped = Formats(..first(), command: codec.initial("payment", plain()))
  before(pool, "formats_wrapped", wrapped, same)
  let upgraded = codec.upgrade("payment", plain(), swapped())
  // It keeps the format's name, so `open` cannot see the change by itself.
  let assert Ok(_) =
    runtime.open(
      pay("formats_wrapped", 0, never, with_command(upgraded, turned)).definition,
      pool,
    )
  as_before(kept("formats_wrapped", upgraded))
  // Never wrapped, with a codec that remembers the form.
  before(pool, "formats_remembered", first(), same)
  as_before(kept("formats_remembered", remembering()))
  // Never wrapped, with a codec that converts the old form, or does not
  // read it.
  list.each(
    [
      #("formats_converted", converting()),
      #("formats_replaced", tagged("payment 2", plain())),
    ],
    fn(changed) {
      let #(schema, command) = changed
      before(pool, schema, first(), same)
      let found = after(pool, schema, Formats(..first(), command:), same)
      let assert Error(error.ReusedId) = found.accepted
      let assert Error(error.ReusedId) = found.refused
      let assert True = found.unreadable
      let assert Error(error.Corrupt(_)) = delivered(found)
      let assert Ok(runtime.Backlog(pending: 1, paused: 0, ..)) =
        runtime.backlog(found.store)
      // A worker pauses the item at its third fault.
      let assert Ok(worker) = runtime.start(found.store, 10)
      let assert [
        runtime.Quarantined(workflow: "pay", failures: 3, reason: "corrupt", ..),
      ] = quarantined(found.store, 200)
      let assert Ok(Nil) = runtime.stop(worker.data)
    },
  )
  io.println(
    "Commands: a wrapped or remembering codec kept old IDs and timers; one that converts or replaces answered ReusedId, and its timer was listed as unreadable, counted and paused",
  )
}

fn quarantined(
  store: runtime.Store(Postgres),
  tries: Int,
) -> List(runtime.Quarantined) {
  let assert Ok(found) = runtime.quarantined(store, 5)
  case found, tries {
    [], 0 -> panic as "nothing was paused"
    [], _ -> {
      process.sleep(20)
      quarantined(store, tries - 1)
    }
    _, _ -> found
  }
}

// --- answers and refusals --------------------------------------------------

fn replies(pool: process.Name(pog.Message)) -> Nil {
  let changed = fn(schema, formats) {
    before(pool, schema, first(), same)
    let found = after(pool, schema, formats, same)
    // Pending work holds no answer or refusal.
    let assert False = found.unreadable
    let assert Ok(runtime.Recorded("pay", Accepted(_))) = delivered(found)
    found
  }
  let unread =
    changed(
      "formats_answer",
      Formats(..first(), answer: tagged("money", codec.integer)),
    )
  let assert Error(error.Corrupt(_)) = unread.accepted
  let assert Ok(Refused("negative")) = unread.refused
  let unread =
    changed(
      "formats_refusal",
      Formats(..first(), refusal: tagged("why", codec.text)),
    )
  let assert Ok(Accepted(700)) = unread.accepted
  let assert Error(error.Corrupt(_)) = unread.refused
  // The old text reads as something else: units became cents, and nothing
  // can tell.
  let cents =
    codec.map(
      codec.integer,
      format: "cents",
      into: fn(units) { units * 100 },
      from: fn(cents) { Ok(cents / 100) },
    )
  let misread = changed("formats_misread", Formats(..first(), answer: cents))
  let assert Ok(Accepted(7)) = misread.accepted
  io.println(
    "Replies: an old answer or refusal the new codec does not read was Corrupt, and one it misreads was a wrong answer",
  )
}

// --- keys ------------------------------------------------------------------

fn keys(pool: process.Name(pog.Message)) -> Nil {
  let timers = fn(found: Found(Payment)) {
    // The next payment of x arms the same slot.
    let assert Ok(_) =
      runtime.submit(found.store, "next", found.app.pay, #("x", 1))
    let assert Ok(runtime.Backlog(pending:, ..)) = runtime.backlog(found.store)
    pending
  }
  // Control: under the same key the new timer replaces the old one.
  before(pool, "formats_key", first(), same)
  let assert 1 = timers(after(pool, "formats_key", first(), same))
  before(pool, "formats_rekeyed", first(), same)
  let found =
    after(
      pool,
      "formats_rekeyed",
      Formats(..first(), key: tagged("who", codec.text)),
      same,
    )
  let assert Error(error.ReusedId) = found.accepted
  let assert Error(error.ReusedId) = found.refused
  let assert False = found.unreadable
  let assert 2 = timers(found)
  let assert Ok(runtime.Recorded("pay", Accepted("700"))) = delivered(found)
  io.println(
    "Keys: under a changed key an old ID answered ReusedId, and the old timer was delivered but no longer replaced",
  )
}

// --- unreadable ------------------------------------------------------------

/// The old code asks before a down, about work it cannot read, does not
/// declare, or whose codec raises, over more than one page.
fn unread(pool: process.Name(pog.Message)) -> Nil {
  let db = pog.named_connection(pool)
  let schema = "formats_down"
  releases.install(db, schema, [])
  let old =
    pay(schema, 0, never, with_command(codec.initial("payment", plain()), same))
  let new =
    pay(
      schema,
      1,
      never,
      with_command(codec.upgrade("payment", plain(), swapped()), turned),
    )
  let assert Error(error.SchemaChanged) =
    runtime.unreadable(
      pay("formats_absent", 0, never, first()).definition,
      pool,
    )
  releases.release(db, schema, 0, 1, [])
  let assert Ok(s) = runtime.open(new.definition, pool)
  let assert Ok(_) = runtime.submit(s, "old form", new.pay, Previous(#("a", 1)))
  let assert Ok([]) = runtime.unreadable(old.definition, pool)
  // A thousand timers the old code reads, then one it does not.
  releases.execute(
    db,
    "INSERT INTO formats_down.folio_pending (id,due,machine,command)
      SELECT 'work:'||lpad(i::text,5,'0'),due,machine,command
      FROM formats_down.folio_pending CROSS JOIN generate_series(1,1200) AS i",
  )
  let assert Ok(_) = runtime.submit(s, "new form", new.pay, Current(#(5, "z")))
  let assert Error(error.SchemaChanged) = runtime.open(old.definition, pool)
  let assert Ok([#(item, "pay")]) = runtime.unreadable(old.definition, pool)
  let assert True =
    releases.number(
      db,
      "SELECT count(*) FROM formats_down.folio_pending WHERE slot IS NOT NULL AND id='"
        <> item
        <> "'",
    )
    == 1
  let assert Ok([]) = runtime.unreadable(new.definition, pool)
  releases.execute(
    db,
    "INSERT INTO formats_down.folio_pending (id,due,machine,command) VALUES ('work:zz',1,'later','x')",
  )
  let assert Ok([#("work:zz", "later")]) =
    runtime.unreadable(new.definition, pool)
  releases.execute(
    db,
    "DELETE FROM formats_down.folio_pending WHERE id<>'work:zz' AND slot IS NULL",
  )
  let raising =
    codec.custom(
      format: "raising",
      encode: fn(_: Payment) { "" },
      decode: fn(_) { panic as "cannot read" },
    )
  let assert Ok([_, _, _]) =
    runtime.unreadable(
      pay(schema, 0, never, with_command(raising, same)).definition,
      pool,
    )
  io.println(
    "Unreadable: old and new code listed exactly the pending items they cannot take, at a revision neither could open",
  )
}
