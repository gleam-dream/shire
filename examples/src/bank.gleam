//// The bank: a rootless context whose workflows reach their data through
//// written ports, one set for each backend. Credits and transfers have
//// independent identities; a transfer reads both balances before it decides
//// and writes both together. PostgreSQL keeps the data in two tables of the
//// application's own: `priv/migrations` creates them, and each query is a
//// file in `bank/sql/`, from which Squirrel generates `bank/sql.gleam`.

import bank/sql
import folio/codec
import folio/context
import folio/port.{type Failure, type Memory, type Port, type Postgres}
import folio/runtime
import folio/workflow.{type Address, Accept, Refuse}
import gleam/dict.{type Dict}
import gleam/erlang/process
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/order
import gleam/result
import gleam/string
import pog

/// An account and an amount to add.
pub type Credit =
  #(String, Int)

/// The account to take from, and the one to credit.
pub type Move =
  #(String, Credit)

/// An alias and the account it names.
pub type Assign =
  #(String, String)

pub type Bank(mode) {
  Bank(
    program: context.Definition(mode),
    credit: Address(Credit, Int, String),
    move: Address(Move, Int, String),
    assign: Address(Assign, Nil, String),
  )
}

/// One port per workflow, all for one backend. A port's type reads: backend,
/// command, state, facts, change.
pub type Ports(mode) {
  Ports(
    credit: Port(mode, Credit, Int, Nil, Int),
    move: Port(mode, Move, #(Int, Int), Nil, Int),
    /// The state is the alias's owner; the fact is that the account exists.
    assign: Port(mode, Assign, Option(String), Bool, String),
  )
}

/// The same rules for either backend. Transfers and aliases keep evidence
/// for replay; credits do not.
pub fn new(ports: Ports(mode)) -> Result(Bank(mode), context.Problem) {
  let ctx = context.new("bank") |> context.revision(1)
  let amount = codec.pair(codec.text, codec.integer)
  let #(ctx, credit) =
    workflow.apart(
      ctx,
      "credit",
      identity: codec.text,
      key: fn(c: Credit) { c.0 },
      command: amount,
      answer: codec.integer,
      refusal: codec.text,
    )
  let #(ctx, move) =
    workflow.apart(
      ctx,
      "move",
      identity: codec.text,
      key: fn(c: Move) { c.0 },
      command: codec.pair(codec.text, amount),
      answer: codec.integer,
      refusal: codec.text,
    )
  let #(ctx, assign) =
    workflow.apart(
      ctx,
      "assign",
      identity: codec.text,
      key: fn(c: Assign) { c.1 },
      command: codec.pair(codec.text, codec.text),
      answer: codec.unit,
      refusal: codec.text,
    )
  let deposit =
    workflow.define(
      credit,
      ports.credit,
      decide: fn(balance, _, c: Credit, _) {
        case c.1 > 0 {
          True -> Accept(balance + c.1, c.1)
          False -> Refuse("nonpositive")
        }
      },
      evolve: fn(balance, amount) { balance + amount },
      react: fn(_, _, _) { [] },
    )
  let transfer =
    workflow.define(
      move,
      ports.move
        |> port.recorded(
          state: codec.pair(codec.integer, codec.integer),
          facts: codec.unit,
        ),
      decide: fn(balances: #(Int, Int), _, c: Move, _) {
        let #(from, #(to, amount)) = c
        case from == to, amount > 0, amount <= balances.0 {
          True, _, _ -> Refuse("same account")
          _, False, _ -> Refuse("nonpositive")
          _, _, False -> Refuse("insufficient funds")
          _, _, _ -> Accept(balances.0 - amount, amount)
        }
      },
      evolve: fn(balances: #(Int, Int), amount) {
        #(balances.0 - amount, balances.1 + amount)
      },
      react: fn(_, _, _) { [] },
    )
  let alias =
    workflow.define(
      assign,
      ports.assign
        |> port.recorded(state: codec.option(codec.text), facts: codec.boolean),
      decide: fn(owner, account_exists, c: Assign, _) {
        case owner, account_exists {
          Some(_), _ -> Refuse("taken")
          None, False -> Refuse("unknown account")
          None, True -> Accept(Nil, c.1)
        }
      },
      evolve: fn(_, owner) { Some(owner) },
      react: fn(_, _, _) { [] },
    )
  use program <- result.map(
    ctx
    |> context.workflow(deposit)
    |> context.workflow(transfer)
    |> context.workflow(alias)
    |> context.build,
  )
  Bank(program, credit, move, assign)
}

// --- memory ----------------------------------------------------------------

pub type Books {
  Books(balances: Dict(String, Int), aliases: Dict(String, String))
}

pub fn no_books() -> Books {
  Books(balances: dict.new(), aliases: dict.new())
}

fn balance(books: Books, id: String) -> Int {
  dict.get(books.balances, id) |> result.unwrap(0)
}

fn put_balance(books: Books, id: String, balance: Int) -> Books {
  Books(..books, balances: dict.insert(books.balances, id, balance))
}

pub fn memory() -> Ports(Memory(Books)) {
  Ports(
    credit: port.memory(
      load: fn(books, c: Credit) { #(balance(books, c.0), Nil) },
      save: fn(books, s) { put_balance(books, s.command.0, s.after) },
    ),
    move: port.memory(
      load: fn(books, c: Move) {
        #(#(balance(books, c.0), balance(books, c.1.0)), Nil)
      },
      save: fn(books, s) {
        books
        |> put_balance(s.command.0, s.after.0)
        |> put_balance(s.command.1.0, s.after.1)
      },
    ),
    assign: port.memory(
      load: fn(books: Books, c: Assign) {
        #(
          dict.get(books.aliases, c.0) |> option.from_result,
          dict.has_key(books.balances, c.1),
        )
      },
      save: fn(books, s) {
        Books(
          ..books,
          aliases: dict.insert(books.aliases, s.command.0, s.change),
        )
      },
    ),
  )
}

// --- PostgreSQL ------------------------------------------------------------

fn read(db: pog.Connection, id: String) -> Result(Int, Failure) {
  use row <- result.map(port.optional(sql.balance(db, id)))
  case row {
    Some(row) -> row.balance
    None -> 0
  }
}

fn write(db: pog.Connection, id: String, balance: Int) -> Result(Nil, Failure) {
  use balance <- result.try(port.bigint(balance))
  port.wrote(sql.put_balance(db, id, balance), rows: 1)
}

pub fn postgres() -> Ports(Postgres) {
  Ports(
    credit: port.postgres(
      load: fn(db, c: Credit) {
        use balance <- result.map(read(db, c.0))
        #(balance, Nil)
      },
      save: fn(db, s) { write(db, s.command.0, s.after) },
    ),
    move: port.postgres(
      load: fn(db, c: Move) {
        use from <- result.try(read(db, c.0))
        use to <- result.map(read(db, c.1.0))
        #(#(from, to), Nil)
      },
      // In the order of the accounts' names: two transfers that cross would
      // otherwise each hold the row the other waits for.
      save: fn(db, s) {
        let from = #(s.command.0, s.after.0)
        let to = #(s.command.1.0, s.after.1)
        let #(first, second) = case string.compare(from.0, to.0) {
          order.Gt -> #(to, from)
          order.Lt | order.Eq -> #(from, to)
        }
        use _ <- result.try(write(db, first.0, first.1))
        write(db, second.0, second.1)
      },
    ),
    assign: port.postgres(
      load: fn(db, c: Assign) {
        use owner <- result.try(port.optional(sql.alias(db, c.0)))
        use account <- result.map(port.one(sql.account_exists(db, c.1)))
        #(option.map(owner, fn(row) { row.account }), account.found)
      },
      save: fn(db, s) {
        port.wrote(sql.put_alias(db, s.command.0, s.change), rows: 1)
      },
    ),
  )
}

/// Everything the tables hold, outside any turn.
pub fn stored(pool: process.Name(pog.Message)) -> Books {
  let db = pog.named_connection(pool)
  let assert Ok(accounts) = sql.accounts(db)
  let assert Ok(aliases) = sql.aliases(db)
  Books(
    balances: dict.from_list(
      list.map(accounts.rows, fn(row) { #(row.id, row.balance) }),
    ),
    aliases: dict.from_list(
      list.map(aliases.rows, fn(row) { #(row.alias, row.account) }),
    ),
  )
}

// --- one scenario for both -------------------------------------------------

/// `books` reads what the store's backend holds. The store is checked: each
/// save must load again as the evolved state.
pub fn scenario(
  start: runtime.Store(m),
  app: Bank(m),
  books: fn(runtime.Store(m)) -> Books,
) -> runtime.Store(m) {
  let start = runtime.checked(start)
  let alias = #("merchant", "a")
  let assert Ok(#(s, runtime.Refused("unknown account"))) =
    runtime.submit(start, "early", app.assign, alias)
  let assert True = dict.is_empty(books(s).aliases)
  let assert Ok(#(s, runtime.Accepted(100))) =
    runtime.submit(s, "credit", app.credit, #("a", 100))
  let assert Ok(#(s, runtime.Refused("unknown account"))) =
    runtime.submit(s, "early", app.assign, alias)
  let assert Ok(#(s, runtime.Accepted(Nil))) =
    runtime.submit(s, "new", app.assign, alias)
  let assert Ok(#(s, runtime.Refused("taken"))) =
    runtime.submit(s, "other", app.assign, #("merchant", "b"))
  let assert Ok(#(s, runtime.Accepted(20))) =
    runtime.submit(s, "debit", app.move, #("a", #("b", 80)))
  let assert Ok(#(s, runtime.Refused("insufficient funds"))) =
    runtime.submit(s, "again", app.move, #("a", #("b", 80)))
  let assert Ok(#(s, runtime.Refused("same account"))) =
    runtime.submit(s, "self", app.move, #("b", #("b", 1)))
  let assert True =
    books(s)
    == Books(
      balances: dict.from_list([#("a", 20), #("b", 80)]),
      aliases: dict.from_list([alias]),
    )
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "early")
  let assert Ok(runtime.Reproduced) = runtime.replay(s, "debit")
  let assert Ok(runtime.InsufficientEvidence) = runtime.replay(s, "credit")
  s
}
