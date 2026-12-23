//// A command and a refusal get one case more under a new revision, and then
//// another. What the older release recorded and queued stays as it was: a
//// retry gets its outcome, and a message, a deadline and a request to another
//// system arrive in the form they were written in.

import check
import gleam/erlang/process
import gleam/io
import gleam/list
import gleam/result
import gleam/string
import gleam/time/duration
import gleam/time/timestamp
import pog
import releases
import shire/codec.{type Codec}
import shire/context
import shire/error.{type Fault}
import shire/port.{type Postgres}
import shire/runtime.{type Outcome, type Store, Accepted, Refused}
import shire/workflow.{type Address}

type Command {
  Submit(claim: String, amount: Int)
  Check(claim: String)
  Remind(claim: String)
  /// Since revision 1.
  SubmitFor(claim: String, amount: Int, purpose: String)
  /// Since revision 2.
  Withdraw(claim: String)
}

type Problem {
  NoAmount
  /// Since revision 1.
  NoPurpose
}

fn command(revision: Int) -> Codec(Command) {
  let submit =
    codec.variant("submit", codec.pair(codec.text, codec.integer), fn(c) {
      Submit(c.0, c.1)
    })
  let check = codec.variant("check", codec.text, Check)
  let remind = codec.variant("remind", codec.text, Remind)
  let submit_for =
    codec.variant(
      "submit for",
      codec.pair(codec.text, codec.pair(codec.integer, codec.text)),
      fn(c) {
        let #(claim, #(amount, purpose)) = c
        SubmitFor(claim, amount, purpose)
      },
    )
  let withdraw = codec.variant("withdraw", codec.text, Withdraw)
  let first = [
    codec.case_of(submit),
    codec.case_of(check),
    codec.case_of(remind),
  ]
  let cases = case revision {
    0 -> first
    1 -> list.append(first, [codec.case_of(submit_for)])
    _ ->
      list.append(first, [codec.case_of(submit_for), codec.case_of(withdraw)])
  }
  codec.initial(
    "claim",
    codec.variants(cases, fn(command) {
      case command {
        Submit(claim, amount) -> codec.tag(submit, #(claim, amount))
        Check(claim) -> codec.tag(check, claim)
        Remind(claim) -> codec.tag(remind, claim)
        SubmitFor(claim, amount, purpose) ->
          codec.tag(submit_for, #(claim, #(amount, purpose)))
        Withdraw(claim) -> codec.tag(withdraw, claim)
      }
    }),
  )
}

fn problem(revision: Int) -> Codec(Problem) {
  let first = [#("no amount", NoAmount)]
  codec.initial(
    "problem",
    codec.enum(case revision {
      0 -> first
      _ -> list.append(first, [#("no purpose", NoPurpose)])
    }),
  )
}

type Claims {
  Claims(
    definition: context.Definition(Postgres),
    claims: Address(Command, String, Problem),
    books: workflow.Outlet(Command),
  )
}

const schema = "new_case"

/// Whoever submits a claim has it checked and is reminded, and another system
/// gets the command as it came.
fn claims(revision: Int, formats: Int) -> Claims {
  let ctx = context.rooted(schema, codec.text) |> context.revision(revision)
  let #(ctx, claims) =
    workflow.at(
      ctx,
      "claims",
      command: command(formats),
      key: fn(c: Command) { c.claim },
      answer: codec.text,
      refusal: problem(formats),
    )
  let #(ctx, reminder) =
    workflow.deadline(ctx, "reminder", of: claims, to: claims)
  let #(ctx, books) = workflow.outlet(ctx, "books", command(formats))
  let assert Ok(definition) =
    ctx
    |> context.workflow(
      workflow.define(
        claims,
        port.none(),
        decide: fn(_, _, command, _) {
          case command {
            Submit(amount:, ..) | SubmitFor(amount:, ..) if amount <= 0 ->
              workflow.Refuse(NoAmount)
            SubmitFor(purpose: "", ..) -> workflow.Refuse(NoPurpose)
            Submit(..) -> workflow.Accept("submitted", Nil)
            SubmitFor(purpose:, ..) ->
              workflow.Accept("submitted for " <> purpose, Nil)
            Check(_) -> workflow.Accept("checked", Nil)
            Remind(_) -> workflow.Accept("reminded", Nil)
            Withdraw(_) -> workflow.Accept("withdrawn", Nil)
          }
        },
        evolve: fn(_, _) { Nil },
        react: fn(step, now) {
          let soon = timestamp.add(now, duration.milliseconds(1))
          case step.command {
            Submit(claim:, ..) | SubmitFor(claim:, ..) -> [
              workflow.send(claims, Check(claim)),
              workflow.arm(reminder, Remind(claim), due: soon),
              workflow.publish(books, step.command),
            ]
            _ -> []
          }
        },
      ),
    )
    |> context.build
  Claims(definition, claims, books)
}

/// A browser's claim, perhaps sent again after the release.
fn submitted(
  store: Store(Postgres),
  id: String,
  to: Address(Command, String, Problem),
  claim: String,
  amount: Int,
  purpose: String,
) -> Result(Outcome(String, Problem), Fault) {
  let submit = fn(command) {
    runtime.submit(store, id, to, command)
    |> result.map(fn(done) { done.1 })
  }
  case submit(SubmitFor(claim, amount, purpose)) {
    // The older release may have taken this ID, with the command it knew.
    Error(error.ReusedId) -> submit(Submit(claim, amount))
    done -> done
  }
}

pub fn main() -> Nil {
  let pool = check.connect()
  let db = pog.named_connection(pool)
  releases.install(db, schema, [])
  let told = process.new_subject()

  let old = claims(0, 0)
  let store = opened(old, pool, told)
  let assert Ok(Accepted("submitted")) =
    sent(store, "a", old, Submit("lunch", 700))
  let assert Ok(Refused(NoAmount)) = sent(store, "b", old, Submit("taxi", 0))

  // Three items wait: a message, a deadline and one for another system.
  let new = released(db, pool, 1)
  let store = opened(new, pool, told)
  let assert Ok(Accepted("submitted")) =
    sent(store, "a", new, Submit("lunch", 700))
  let assert Ok(Refused(NoAmount)) = sent(store, "b", new, Submit("taxi", 0))
  delivered(store, told, Submit("lunch", 700))

  // The new case, and a server that knows only the new form of a request.
  let claim = fn(id, claim, amount, purpose) {
    submitted(store, id, new.claims, claim, amount, purpose)
  }
  let assert Ok(Accepted("submitted")) = claim("a", "lunch", 700, "")
  let assert Error(error.ReusedId) = claim("a", "lunch", 800, "")
  let assert Ok(Refused(NoPurpose)) = claim("c", "train", 90, "")
  let assert Ok(Accepted("submitted for a visit")) =
    claim("d", "train", 90, "a visit")
  let assert Ok(Accepted("submitted for a visit")) =
    claim("d", "train", 90, "a visit")

  // A third form, over what both releases before it left.
  let newest = released(db, pool, 2)
  let store = opened(newest, pool, told)
  let assert Ok(Accepted("submitted")) =
    sent(store, "a", newest, Submit("lunch", 700))
  let assert Ok(Refused(NoPurpose)) =
    sent(store, "c", newest, SubmitFor("train", 90, ""))
  delivered(store, told, SubmitFor("train", 90, "a visit"))
  let assert Ok(Accepted("withdrawn")) =
    sent(store, "e", newest, Withdraw("train"))
  io.println(
    "New case: over two releases with a case more, old IDs kept their outcomes, and old messages, deadlines and requests arrived as they were written",
  )
}

fn sent(
  store: Store(Postgres),
  id: String,
  app: Claims,
  command: Command,
) -> Result(Outcome(String, Problem), Fault) {
  runtime.submit(store, id, app.claims, command)
  |> result.map(fn(done) { done.1 })
}

fn opened(
  app: Claims,
  pool: process.Name(pog.Message),
  told: process.Subject(Command),
) -> Store(Postgres) {
  let assert Ok(store) = runtime.open(app.definition, pool)
  let assert Ok(store) =
    runtime.connect(
      store,
      app.books,
      one_at_a_time_by: fn(command: Command) { command.claim },
      to: fn(_, command, _) {
        process.send(told, command)
        Ok(Nil)
      },
    )
  store
}

/// Release the next revision. Under the old number the case more is refused,
/// and the new code can read all that waits.
fn released(
  db: pog.Connection,
  pool: process.Name(pog.Message),
  revision: Int,
) -> Claims {
  let compared = fn(app: Claims) {
    let assert Ok(runtime.Comparison(differences, _)) =
      runtime.compare(app.definition, pool, turns: 100)
    differences
  }
  let forgotten = claims(revision - 1, revision)
  let assert Error(error.SchemaChanged) =
    runtime.open(forgotten.definition, pool)
  let assert [runtime.Formats("books"), runtime.Formats("claims")] =
    compared(forgotten)
  let new = claims(revision, revision)
  let assert [runtime.Revision(_)] = compared(new)
  releases.release(db, schema, revision - 1, revision, [])
  let assert [] = compared(new)
  new
}

/// What the older release queued arrives, each once.
fn delivered(
  store: Store(Postgres),
  told: process.Subject(Command),
  expected: Command,
) -> Nil {
  process.sleep(5)
  let assert Ok(tickets) = runtime.ready(store, 10)
  let outcomes =
    list.map(tickets, fn(ticket) {
      let assert Ok(#(_, runtime.Recorded(workflow:, outcome:))) =
        runtime.deliver(store, ticket)
      workflow <> " " <> string.inspect(outcome)
    })
    |> list.sort(string.compare)
  let assert [
    "books " <> _,
    "claims Accepted(\"checked\")",
    "claims Accepted(\"reminded\")",
  ] = outcomes
  let assert Ok(command) = process.receive(told, 0)
  let assert True = command == expected
  let assert Ok(runtime.Backlog(pending: 0, ..)) = runtime.backlog(store)
  Nil
}
