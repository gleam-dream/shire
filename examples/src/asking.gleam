//// A payment is made by an outside service, and the workflow records what the
//// service said. The answer comes back from the receiver's call, or later by a
//// webhook, or both ways, or never. The service here is a table that pays once
//// for each key.

import check
import folio/codec.{type Codec}
import folio/context
import folio/error.{
  type Declined, Busy, Rejected, RetryLater, SchemaChanged, Standby, Storage,
  Uncertain,
}
import folio/port.{type Postgres}
import folio/runtime.{type Store, Accepted, Refused}
import folio/workflow.{type Address, type Outlet, Accept, Refuse}
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string
import gleam/time/duration.{type Duration}
import gleam/time/timestamp.{type Timestamp}
import pog
import releases

// --- the context -----------------------------------------------------------

type Order {
  Order(payment: String, amount: Int)
}

type Answer {
  Paid(reference: String)
  NotPaid(reason: String)
}

type Command {
  Pay(order: Order)
  /// What the service said, from the receiver or from the webhook.
  Answered(payment: String, answer: Answer)
  /// The deadline: nobody has said anything.
  GiveUp(payment: String)
}

type Status {
  Asked
  /// Somebody has to ask the service. An answer that comes after all still
  /// counts.
  Unknown
  Known(Answer)
}

type Problem {
  NoSuchPayment
  AlreadyAsked
  AlreadyKnown
}

type Payments {
  Payments(
    definition: context.Definition(Postgres),
    payments: Address(Command, Status, Problem),
    bank: Outlet(Order),
  )
}

/// `patience` is how long a payment waits for its answer. It is a parameter so
/// that a test does not wait for days.
fn new(patience: Duration) -> Payments {
  let ctx = context.rooted("asking", codec.text)
  let #(ctx, payments) =
    workflow.at(
      ctx,
      "payments",
      command: codec.initial("payment", commands()),
      key:,
      answer: codec.initial("status", statuses()),
      refusal: codec.initial(
        "problem",
        codec.enum([
          #("no such payment", NoSuchPayment),
          #("already asked", AlreadyAsked),
          #("already known", AlreadyKnown),
        ]),
      ),
    )
  let #(ctx, limit) =
    workflow.deadline(ctx, "limit", of: payments, to: payments)
  let #(ctx, bank) =
    workflow.outlet(ctx, "bank", codec.initial("order", orders()))
  let assert Ok(definition) =
    ctx
    |> context.workflow(workflow.define(
      payments,
      port.postgres(load: load, save: fn(db, step) {
        save(db, key(step.command), step.change)
      }),
      decide: fn(status, _, command, _) {
        case command, status {
          Pay(_), None -> Accept(Asked, Asked)
          Pay(_), Some(_) -> Refuse(AlreadyAsked)
          _, None -> Refuse(NoSuchPayment)
          // The receiver and the webhook may both bring the answer.
          _, Some(Known(_)) -> Refuse(AlreadyKnown)
          Answered(answer:, ..), Some(_) -> Accept(Known(answer), Known(answer))
          GiveUp(_), Some(_) -> Accept(Unknown, Unknown)
        }
      },
      evolve: fn(_, status) { Some(status) },
      react: fn(step, now) {
        case step.command {
          Pay(order) -> [
            workflow.publish(bank, order),
            workflow.arm(
              limit,
              GiveUp(order.payment),
              due: timestamp.add(now, patience),
            ),
          ]
          Answered(..) -> [workflow.disarm(limit)]
          GiveUp(_) -> []
        }
      },
    ))
    |> context.build
  Payments(definition, payments, bank)
}

fn key(command: Command) -> String {
  case command {
    Pay(order) -> order.payment
    Answered(payment:, ..) | GiveUp(payment:) -> payment
  }
}

// --- the answer ------------------------------------------------------------

type Reply {
  Now(Answer)
  /// It took the order, and its webhook brings the answer.
  Later
}

/// The service pays once for each key, and says the same again when it is asked
/// again. `Error` is no answer: the connection broke, or it took more than the
/// 3 seconds that the HTTP client gives it.
type Service =
  fn(String, Order) -> Result(Reply, String)

/// Ask the service, and record what it said before the delivery ends.
fn receiver(
  service: Service,
  store: Store(Postgres),
  payments: Address(Command, Status, Problem),
) -> fn(String, Order, Timestamp) -> Result(Nil, Declined) {
  // The whole call has 5 seconds: 3 for the service, and 1.5 for this turn.
  let store = runtime.within(store, duration.milliseconds(1500))
  fn(id, order: Order, _now) {
    case service(id, order) {
      // Perhaps it paid. The next call has the same key.
      Error(reason) -> Error(RetryLater(reason))
      Ok(Later) -> Ok(Nil)
      Ok(Now(answer)) -> {
        let answered = Answered(order.payment, answer)
        case runtime.submit(store, id <> ":answer", payments, answered) {
          // Refused is recorded too: the webhook was first.
          Ok(_) -> Ok(Nil)
          Error(Busy)
          | Error(Uncertain)
          | Error(Standby)
          | Error(SchemaChanged)
          | Error(Storage("53" <> _)) ->
            Error(RetryLater("the answer is not recorded"))
          // Somebody has to look. The third time pauses the item.
          Error(fault) -> Error(Rejected(string.inspect(fault)))
        }
      }
    }
  }
}

/// What the web server does with a webhook after it has checked the signature,
/// and the HTTP status that it answers. `event` is the service's ID of the
/// message, which is the same when it is sent again.
fn webhook(
  store: Store(Postgres),
  payments: Address(Command, Status, Problem),
  event: String,
  payment: String,
  answer: Answer,
) -> Int {
  let answered = Answered(payment, answer)
  case runtime.submit(store, "bank:" <> event, payments, answered) {
    // Refused is recorded too, and the service need not send it again.
    Ok(_) -> 200
    Error(_) -> 503
  }
}

// --- the check -------------------------------------------------------------

pub fn main() -> Nil {
  let pool = check.connect()
  let db = pog.named_connection(pool)
  releases.install(db, "asking", [
    "CREATE TABLE $s.payments (id text PRIMARY KEY, status text NOT NULL)",
    "CREATE TABLE $s.service (key text PRIMARY KEY, payment text NOT NULL, calls int NOT NULL)",
  ])
  let app = new(duration.seconds(30))
  let assert Ok(store) = runtime.open(app.definition, pool)
  let assert Ok(serving) =
    runtime.connect(
      store,
      app.bank,
      one_at_a_time_by: fn(order: Order) { order.payment },
      to: receiver(service(db), store, app.payments),
    )
  let assert Ok(worker) = runtime.start(serving, duration.milliseconds(20))
  let pay = fn(payment) {
    let assert Ok(#(_, Accepted(Asked))) =
      runtime.submit(
        store,
        "pay " <> payment,
        app.payments,
        Pay(Order(payment, 5)),
      )
    Nil
  }
  let told = fn(event, payment, answer) {
    webhook(store, app.payments, event, payment, answer)
  }

  // One call hangs, and the others are answered beside it.
  list.each(["slow", "prompt", "refused", "broken", "hook", "both"], pay)
  until(db, "prompt", Known(Paid("prompt")), 100)
  until(db, "refused", Known(NotPaid("no funds")), 100)
  until(db, "broken", Known(Paid("broken")), 200)
  until(db, "both", Known(Paid("both")), 100)
  let assert Some(Asked) = status(db, "slow")

  // The webhook brings the only answer, and is sent again.
  until_called(db, "hook", 100)
  let assert Some(Asked) = status(db, "hook")
  let assert 200 = told("e1", "hook", Paid("hook"))
  let assert 200 = told("e1", "hook", Paid("hook"))
  let assert Some(Known(Paid("hook"))) = status(db, "hook")
  // It comes after the receiver's answer, and changes nothing.
  let assert 200 = told("e2", "both", NotPaid("too late"))
  let assert Some(Known(Paid("both"))) = status(db, "both")
  let assert Ok(#(_, Refused(NoSuchPayment))) =
    runtime.submit(store, "bank:e3", app.payments, Answered("none", Paid("x")))

  // The call that hung was ended after its 5 seconds and made again.
  until(db, "slow", Known(Paid("slow")), 500)
  let assert Ok([]) = runtime.quarantined(store, 5)
  let assert Ok(Nil) = runtime.stop(worker.data)
  let assert Ok(runtime.Backlog(pending: 0, ..)) = runtime.backlog(store)
  let assert [#("broken", 2), #("slow", 2)] =
    calls(db) |> list.filter(fn(one) { one.1 > 1 })

  // No answer at all until the limit, and one after it.
  let hasty = new(duration.milliseconds(1))
  let assert Ok(store) = runtime.open(hasty.definition, pool)
  let assert Ok(#(_, Accepted(Asked))) =
    runtime.submit(store, "pay hook 2", hasty.payments, Pay(Order("hook 2", 5)))
  let assert Ok(serving) =
    runtime.connect(
      store,
      hasty.bank,
      one_at_a_time_by: fn(order: Order) { order.payment },
      to: receiver(service(db), store, hasty.payments),
    )
  let assert Ok(worker) = runtime.start(serving, duration.milliseconds(20))
  until(db, "hook 2", Unknown, 200)
  let assert 200 = told("e4", "hook 2", Paid("late"))
  let assert Some(Known(Paid("late"))) = status(db, "hook 2")
  let assert Ok(Nil) = runtime.stop(worker.data)
  io.println(
    "Asking: a service's answer was recorded once, from the receiver, after a lost and a late one, by a webhook that came twice, and after the limit",
  )
}

/// It pays when it is called first, whatever becomes of its answer.
fn service(db: pog.Connection) -> Service {
  fn(key, order: Order) {
    let first = called(db, key, order.payment) == 1
    case order.payment {
      "slow" if first -> {
        process.sleep(6000)
        Ok(Now(Paid("slow")))
      }
      "broken" if first -> Error("the connection was closed")
      "refused" -> Ok(Now(NotPaid("no funds")))
      "hook" <> _ -> Ok(Later)
      payment -> Ok(Now(Paid(payment)))
    }
  }
}

fn called(db: pog.Connection, key: String, payment: String) -> Int {
  let assert Ok(pog.Returned(_, [calls])) =
    pog.query(
      "INSERT INTO asking.service VALUES ($1, $2, 1)
       ON CONFLICT (key) DO UPDATE SET calls = service.calls + 1 RETURNING calls",
    )
    |> pog.parameter(pog.text(key))
    |> pog.parameter(pog.text(payment))
    |> pog.returning(decode.at([0], decode.int))
    |> pog.execute(db)
  calls
}

fn calls(db: pog.Connection) -> List(#(String, Int)) {
  let assert Ok(pog.Returned(_, rows)) =
    pog.query("SELECT payment, calls FROM asking.service ORDER BY payment")
    |> pog.returning({
      use payment <- decode.field(0, decode.string)
      use calls <- decode.field(1, decode.int)
      decode.success(#(payment, calls))
    })
    |> pog.execute(db)
  rows
}

fn until_called(db: pog.Connection, payment: String, tries: Int) -> Nil {
  case list.key_find(calls(db), payment) {
    Ok(_) -> Nil
    Error(Nil) -> {
      let assert True = tries > 0 as { payment <> " was not asked for" }
      process.sleep(20)
      until_called(db, payment, tries - 1)
    }
  }
}

fn until(
  db: pog.Connection,
  payment: String,
  expected: Status,
  tries: Int,
) -> Nil {
  case status(db, payment) {
    Some(found) if found == expected -> Nil
    found -> {
      let assert True = tries > 0
        as { payment <> " is " <> string.inspect(found) }
      process.sleep(20)
      until(db, payment, expected, tries - 1)
    }
  }
}

fn status(db: pog.Connection, payment: String) -> Option(Status) {
  let assert Ok(pog.Returned(_, rows)) = stored(db, payment)
  let assert Ok(found) = list.try_map(rows, codec.decode(statuses(), _))
  list.first(found) |> option.from_result
}

// --- the port --------------------------------------------------------------

fn stored(
  db: pog.Connection,
  payment: String,
) -> Result(pog.Returned(String), pog.QueryError) {
  pog.query("SELECT status FROM asking.payments WHERE id = $1")
  |> pog.parameter(pog.text(payment))
  |> pog.returning(decode.at([0], decode.string))
  |> pog.execute(db)
}

fn load(db, command: Command) {
  use row <- result.try(port.optional(db, stored(_, key(command))))
  case row {
    None -> Ok(#(None, Nil))
    Some(text) ->
      codec.decode(statuses(), text)
      |> result.map(fn(status) { #(Some(status), Nil) })
      |> result.replace_error(port.unexpected("status"))
  }
}

fn save(db, payment: String, status: Status) {
  let assert Ok(text) = codec.encode(statuses(), status)
  port.wrote(
    db,
    fn(connection) {
      pog.query(
        "INSERT INTO asking.payments VALUES ($1, $2)
         ON CONFLICT (id) DO UPDATE SET status = excluded.status",
      )
      |> pog.parameter(pog.text(payment))
      |> pog.parameter(pog.text(text))
      |> pog.execute(connection)
    },
    rows: 1,
  )
}

// --- the codecs ------------------------------------------------------------

fn orders() -> Codec(Order) {
  codec.pair(codec.text, codec.integer)
  |> codec.map(
    format: "order",
    into: fn(order: Order) { #(order.payment, order.amount) },
    from: fn(pair) { Ok(Order(pair.0, pair.1)) },
  )
}

fn answers() -> Codec(Answer) {
  let paid = codec.variant("paid", codec.text, Paid)
  let not_paid = codec.variant("not paid", codec.text, NotPaid)
  codec.variants([codec.case_of(paid), codec.case_of(not_paid)], fn(answer) {
    case answer {
      Paid(reference) -> codec.tag(paid, reference)
      NotPaid(reason) -> codec.tag(not_paid, reason)
    }
  })
}

fn statuses() -> Codec(Status) {
  let asked = codec.constant("asked", Asked)
  let unknown = codec.constant("unknown", Unknown)
  let known = codec.variant("known", answers(), Known)
  codec.variants(
    [codec.case_of(asked), codec.case_of(unknown), codec.case_of(known)],
    fn(status) {
      case status {
        Asked -> codec.tag(asked, Nil)
        Unknown -> codec.tag(unknown, Nil)
        Known(answer) -> codec.tag(known, answer)
      }
    },
  )
}

fn commands() -> Codec(Command) {
  let pay = codec.variant("pay", orders(), Pay)
  let answered =
    codec.variant("answered", codec.pair(codec.text, answers()), fn(c) {
      Answered(c.0, c.1)
    })
  let give_up = codec.variant("give up", codec.text, GiveUp)
  codec.variants(
    [codec.case_of(pay), codec.case_of(answered), codec.case_of(give_up)],
    fn(command) {
      case command {
        Pay(order) -> codec.tag(pay, order)
        Answered(payment, answer) -> codec.tag(answered, #(payment, answer))
        GiveUp(payment) -> codec.tag(give_up, payment)
      }
    },
  )
}
