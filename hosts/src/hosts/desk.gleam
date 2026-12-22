//// The context that the nodes serve. An `add` puts an amount on an account
//// and answers the new balance, has a `wait` of its own that arms a reminder due
//// soon, and publishes a payment to a receiver outside. So one command that was
//// settled once leaves one receipt, one reminder and one payment, and the
//// answers of an account are its balances in a serial order.
////
//// Three releases of it exist, and a node is told which one it is.

import folio/codec
import folio/context
import folio/port.{type Postgres}
import folio/workflow.{type Address, type Outlet}
import gleam/dynamic/decode
import gleam/option
import gleam/result
import gleam/time/duration
import gleam/time/timestamp
import pog

@external(erlang, "hosts_ffi", "host_clock")
pub fn host_clock() -> Int

/// An account and an amount to add.
pub type Add =
  #(String, Int)

pub type Desk {
  Desk(
    definition: context.Definition(Postgres),
    add: Address(Add, Int, String),
    pay: Outlet(Add),
  )
}

pub type Release {
  Release(
    revision: Int,
    /// How the balance is kept: this many for one.
    unit: Int,
    /// Whether an `add` also sends thanks, to a workflow and a table that the
    /// first release does not know.
    thanks: Bool,
    /// Whether a reminder counts from the clock of the database, as Folio
    /// gives it, or from that of its own host.
    stamped: Bool,
  )
}

/// `first` is the one that serves. `beside` only adds a workflow, so it may
/// run beside the first. `second` keeps the balance in hundredths, which the
/// first would read wrong by a factor of a hundred, silently, so it raises the
/// revision. `unfenced` is WRONG ON PURPOSE, for a control: the same change
/// under the old number. So is `unstamped`, which reads the clock of its host.
pub fn release(name: String) -> Release {
  case name {
    "first" -> Release(1, 1, False, True)
    "beside" -> Release(1, 1, True, True)
    "second" -> Release(2, 100, False, True)
    "unfenced" -> Release(1, 100, False, True)
    "unstamped" -> Release(1, 1, False, False)
    _ -> panic as { "no release " <> name }
  }
}

/// `saved` runs in the turn of an `add`, after it wrote its row and before
/// COMMIT. A `bare` one first takes out the limit that Folio gave the session,
/// for a control.
pub fn new(
  release: Release,
  bare bare: fn() -> Bool,
  saved saved: fn(String) -> Nil,
) -> Desk {
  let Release(revision:, unit:, thanks:, stamped:) = release
  let ctx = context.new("desk") |> context.revision(revision)
  let amount = codec.pair(codec.text, codec.integer)
  let #(ctx, pay) = workflow.outlet(ctx, "pay", amount)
  let by_account = fn(ctx, name) {
    workflow.apart(
      ctx,
      name,
      identity: codec.text,
      key: fn(account) { account },
      command: codec.text,
      answer: codec.unit,
      refusal: codec.unit,
    )
  }
  let #(ctx, remind) = by_account(ctx, "remind")
  let #(with, thank) = by_account(ctx, "thank")
  let ctx = case thanks {
    True -> with
    False -> ctx
  }
  let #(ctx, add) =
    workflow.apart(
      ctx,
      "add",
      identity: codec.text,
      key: fn(c: Add) { c.0 },
      command: amount,
      answer: codec.integer,
      refusal: codec.text,
    )
  let #(ctx, wait) =
    workflow.apart(
      ctx,
      "wait",
      identity: amount,
      key: fn(nth) { nth },
      command: amount,
      answer: codec.unit,
      refusal: codec.unit,
    )
  let #(ctx, due) = workflow.deadline(ctx, "due", of: wait, to: remind)
  let adding =
    workflow.define(
      add,
      port.postgres(
        load: fn(db, c: Add) {
          use row <- result.map(port.optional(db, balance(_, c.0)))
          #(option.unwrap(row, 0), Nil)
        },
        save: fn(db, s) {
          use _ <- result.try(port.wrote(
            db,
            put_balance(_, s.command.0, s.after),
            rows: 1,
          ))
          use _ <- result.map(case bare() {
            True -> port.one(db, unlimited)
            False -> Ok(Nil)
          })
          saved(s.command.0)
        },
      ),
      decide: fn(balance, _, c: Add, _) {
        let amount = c.1 * unit
        workflow.Accept({ balance + amount } / unit, amount)
      },
      evolve: fn(balance, amount) { balance + amount },
      react: fn(s, _) {
        let after = [
          workflow.publish(pay, s.command),
          workflow.send(wait, #(s.command.0, s.after / unit)),
        ]
        case thanks {
          True -> [workflow.send(thank, s.command.0), ..after]
          False -> after
        }
      },
    )
  let waiting =
    workflow.define(
      wait,
      port.none(),
      decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react: fn(s, now) {
        let now = case stamped {
          True -> now
          False ->
            timestamp.add(
              timestamp.unix_epoch,
              duration.milliseconds(host_clock()),
            )
        }
        [
          workflow.arm(
            due,
            s.command.0,
            due: timestamp.add(now, duration.milliseconds(50)),
          ),
        ]
      },
    )
  let reminding =
    workflow.define(
      remind,
      port.postgres(load: fn(_, _) { Ok(#(Nil, Nil)) }, save: fn(db, s) {
        port.wrote(db, reminded(_, s.command), rows: 1)
      }),
      decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react: fn(_, _) { [] },
    )
  let thanking =
    workflow.define(
      thank,
      port.postgres(load: fn(_, _) { Ok(#(Nil, Nil)) }, save: fn(db, s) {
        port.wrote(db, thanked(_, s.command), rows: 1)
      }),
      decide: fn(_, _, _, _) { workflow.Accept(Nil, Nil) },
      evolve: fn(_, _) { Nil },
      react: fn(_, _) { [] },
    )
  let ctx =
    ctx
    |> context.workflow(adding)
    |> context.workflow(waiting)
    |> context.workflow(reminding)
  let assert Ok(definition) =
    context.build(case thanks {
      True -> context.workflow(ctx, thanking)
      False -> ctx
    })
  Desk(definition:, add:, pay:)
}

/// The tables of revision 1, for `install`.
pub const tables = [
  "CREATE TABLE desk.accounts (id text PRIMARY KEY, balance bigint NOT NULL)",
  "CREATE TABLE desk.reminders (account text PRIMARY KEY, count bigint NOT NULL)",
]

/// What the release `beside` adds to them.
pub const thanks_table =
  "CREATE TABLE desk.thanks (account text PRIMARY KEY, count bigint NOT NULL)"

/// What the release `second` does to them.
pub const to_hundredths = "UPDATE desk.accounts SET balance = balance * 100"

/// From now on COMMIT takes two seconds after a balance was written, and that of
/// the account `z` then fails, as one that meets a conflict does.
pub const slow_commit = [
  "CREATE FUNCTION desk.slow() RETURNS trigger LANGUAGE plpgsql AS $$
    BEGIN
      PERFORM pg_sleep(2);
      IF NEW.id = 'z' THEN RAISE serialization_failure; END IF;
      RETURN NULL;
    END $$",
  "CREATE CONSTRAINT TRIGGER slow AFTER INSERT OR UPDATE ON desk.accounts
    DEFERRABLE INITIALLY DEFERRED FOR EACH ROW EXECUTE FUNCTION desk.slow()",
]

/// The tables of a receiver that no turn writes. It remembers the IDs, and
/// `calls` holds how often it was called.
pub const outside = [
  "CREATE SCHEMA outside",
  "CREATE TABLE outside.payments (id text PRIMARY KEY, account text NOT NULL, amount bigint NOT NULL)",
  "CREATE TABLE outside.calls (n bigint GENERATED ALWAYS AS IDENTITY, id text NOT NULL, node text NOT NULL)",
]

/// For `plain`.
pub const plain_tables = [
  "CREATE SCHEMA plain",
  "CREATE TABLE plain.done (id text PRIMARY KEY, answer bigint NOT NULL)",
]

fn balance(db: pog.Connection, account: String) {
  pog.query("SELECT balance FROM desk.accounts WHERE id = $1")
  |> pog.parameter(pog.text(account))
  |> pog.returning(decode.at([0], decode.int))
  |> pog.execute(db)
}

fn put_balance(db: pog.Connection, account: String, balance: Int) {
  pog.query(
    "INSERT INTO desk.accounts VALUES ($1, $2)
      ON CONFLICT (id) DO UPDATE SET balance = excluded.balance",
  )
  |> pog.parameter(pog.text(account))
  |> pog.parameter(pog.int(balance))
  |> pog.execute(db)
}

fn reminded(db: pog.Connection, account: String) {
  pog.query(
    "INSERT INTO desk.reminders VALUES ($1, 1)
      ON CONFLICT (account) DO UPDATE SET count = reminders.count + 1",
  )
  |> pog.parameter(pog.text(account))
  |> pog.execute(db)
}

fn thanked(db: pog.Connection, account: String) {
  pog.query(
    "INSERT INTO desk.thanks VALUES ($1, 1)
      ON CONFLICT (account) DO UPDATE SET count = thanks.count + 1",
  )
  |> pog.parameter(pog.text(account))
  |> pog.execute(db)
}

/// The receiver: it notes the call, then takes the payment once for its ID.
/// `called` runs between the two, while the sender waits.
pub fn receive(
  db: pog.Connection,
  node: String,
  id: String,
  payment: Add,
  called: fn(String) -> Nil,
) -> Result(Nil, pog.QueryError) {
  use _ <- result.try(
    pog.query("INSERT INTO outside.calls (id, node) VALUES ($1, $2)")
    |> pog.parameter(pog.text(id))
    |> pog.parameter(pog.text(node))
    |> pog.execute(db),
  )
  called(id)
  pog.query(
    "INSERT INTO outside.payments VALUES ($1, $2, $3) ON CONFLICT DO NOTHING",
  )
  |> pog.parameter(pog.text(id))
  |> pog.parameter(pog.text(payment.0))
  |> pog.parameter(pog.int(payment.1))
  |> pog.execute(db)
  |> result.replace(Nil)
}

/// WRONG ON PURPOSE: PostgreSQL waits for this session without end.
fn unlimited(db: pog.Connection) {
  pog.query(
    "SELECT set_config('idle_in_transaction_session_timeout', '0', true)",
  )
  |> pog.returning(decode.success(Nil))
  |> pog.execute(db)
}

/// WRONG ON PURPOSE, for the controls: the same work without Folio. It looks
/// its ID up, adds, and notes the ID, each as a statement of its own.
pub fn plain(
  db: pog.Connection,
  id: String,
  command: Add,
  saved: fn(String) -> Nil,
) -> Result(Int, pog.QueryError) {
  use done <- result.try(
    pog.query("SELECT answer FROM plain.done WHERE id = $1")
    |> pog.parameter(pog.text(id))
    |> pog.returning(decode.at([0], decode.int))
    |> pog.execute(db),
  )
  case done.rows {
    [answer, ..] -> Ok(answer)
    [] -> {
      use before <- result.try(balance(db, command.0))
      let after = case before.rows {
        [balance, ..] -> balance + command.1
        [] -> command.1
      }
      use _ <- result.try(put_balance(db, command.0, after))
      saved(command.0)
      use _ <- result.map(
        pog.query(
          "INSERT INTO plain.done VALUES ($1, $2) ON CONFLICT DO NOTHING",
        )
        |> pog.parameter(pog.text(id))
        |> pog.parameter(pog.int(after))
        |> pog.execute(db),
      )
      after
    }
  }
}
