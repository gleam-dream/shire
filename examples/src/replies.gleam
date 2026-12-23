//// An answer and a refusal, each upgraded with `codec.upgrade` in a release:
//// what the old and the new code get for the receipts of the other.
//// `formats` changes them without it. `STORAGE.md` says how to change one.

import check
import gleam/erlang/process
import gleam/io
import pog
import releases
import shire/codec.{type Codec, Current, Previous}
import shire/context
import shire/error
import shire/port.{type Postgres}
import shire/runtime.{Accepted, Refused}
import shire/workflow.{type Address}

type App(a, r) {
  App(definition: context.Definition(Postgres), pay: Address(Int, a, r))
}

/// Answers the amount, or refuses a negative one.
fn app(
  schema: String,
  revision: Int,
  answer: #(Codec(a), fn(Int) -> a),
  refusal: #(Codec(r), fn(Int) -> r),
) -> App(a, r) {
  let ctx = context.new(schema) |> context.revision(revision)
  let #(ctx, pay) =
    workflow.apart(
      ctx,
      "pay",
      identity: codec.unit,
      command: codec.initial("payment", codec.integer),
      key: fn(_) { Nil },
      answer: answer.0,
      refusal: refusal.0,
    )
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        pay,
        port.none(),
        decide: fn(_, _, amount, _) {
          case amount < 0 {
            True -> workflow.Refuse(refusal.1(amount))
            False -> workflow.Accept(answer.1(amount), Nil)
          }
        },
        evolve: fn(_, _) { Nil },
        react: fn(_, _) { [] },
      ),
    )
    |> context.build
  App(definition, pay)
}

pub fn main() -> Nil {
  let pool = check.connect()
  upgraded(pool)
}

fn upgraded(pool: process.Name(pog.Message)) -> Nil {
  let db = pog.named_connection(pool)
  let schema = "replies"
  // The first release answers an amount and refuses with a text. The next one
  // answers the amount with a currency, and refuses with the amount missing.
  let amount = #(codec.initial("paid", codec.integer), fn(n) { n })
  let priced = #(
    codec.upgrade("paid", codec.integer, codec.pair(codec.integer, codec.text)),
    fn(n) { Current(#(n, "EUR")) },
  )
  let reason = #(codec.initial("unpaid", codec.text), fn(_) { "negative" })
  let missing = #(codec.upgrade("unpaid", codec.text, codec.integer), fn(n) {
    Current(-n)
  })
  releases.install(db, schema, [])
  let old = app(schema, 0, amount, reason)
  let assert Ok(before) = runtime.open(old.definition, pool)
  let assert Ok(#(_, Accepted(700))) =
    runtime.submit(before, "accepted", old.pay, 700)
  let assert Ok(#(_, Refused("negative"))) =
    runtime.submit(before, "refused", old.pay, -1)
  // With the number forgotten, either one alone does not open.
  let opens = fn(definition) { runtime.open(definition, pool) }
  let assert Error(error.SchemaChanged) =
    opens(app(schema, 0, priced, reason).definition)
  let assert Error(error.SchemaChanged) =
    opens(app(schema, 0, amount, missing).definition)

  releases.release(db, schema, 0, 1, [])
  let new = app(schema, 1, priced, missing)
  let assert Ok(after) = opens(new.definition)
  let send = fn(id, amount) {
    let assert Ok(#(_, outcome)) = runtime.submit(after, id, new.pay, amount)
    outcome
  }
  // An old ID gets its old outcome, in the old form.
  let assert Accepted(Previous(700)) = send("accepted", 700)
  let assert Refused(Previous("negative")) = send("refused", -1)
  // A new ID gets the new form, when decided and from its receipt.
  let assert Accepted(Current(#(5, "EUR"))) = send("accepted 2", 5)
  let assert Accepted(Current(#(5, "EUR"))) = send("accepted 2", 5)
  let assert Refused(Current(3)) = send("refused 2", -3)
  let assert Refused(Current(3)) = send("refused 2", -3)
  let assert Error(error.SchemaChanged) =
    runtime.submit(before, "accepted", old.pay, 700)

  // After the down, the old code reads its own receipts and not the new ones.
  releases.release(db, schema, 1, 0, [])
  let assert Ok(#(_, Accepted(700))) =
    runtime.submit(before, "accepted", old.pay, 700)
  let assert Error(error.Corrupt(_)) =
    runtime.submit(before, "accepted 2", old.pay, 5)
  let assert Error(error.Corrupt(_)) =
    runtime.submit(before, "refused 2", old.pay, -3)
  io.println(
    "Upgraded replies: an old ID got its old answer or refusal in the old form and a new ID the new form; with the number forgotten neither opened, and after the down the old code could not read the new receipts",
  )
}
