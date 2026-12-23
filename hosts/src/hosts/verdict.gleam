//// What must hold once every command was settled, read from the database and
//// from what the nodes said. A verdict is the list of what does not hold. A
//// scenario expects none, and its control, which lacks a protection, some.

import gleam/dict
import gleam/dynamic/decode
import gleam/erlang/process
import gleam/int
import gleam/list
import gleam/option
import gleam/result
import gleam/string
import hosts/host
import hosts/install.{type Place}
import pog

pub fn number(db: pog.Connection, query: String) -> Int {
  let assert Ok(pog.Returned(rows: [n], ..)) =
    pog.query(query)
    |> pog.returning(decode.at([0], decode.int))
    |> pog.execute(db)
    as query
  n
}

pub fn expect(what: String, found: Int, wanted: Int) -> List(String) {
  case found == wanted {
    True -> []
    False -> [
      what <> ": " <> int.to_string(found) <> ", not " <> int.to_string(wanted),
    ]
  }
}

/// `count` commands of 1 were settled, each once, with the balances kept as
/// `unit` for one.
pub fn credited(at: Place, count: Int, unit: Int) -> List(String) {
  expect(
    "the balances",
    number(at.db, "SELECT coalesce(sum(balance), 0)::bigint FROM desk.accounts"),
    count * unit,
  )
}

/// And each left one receipt, one reminder and one payment, and nothing waits.
pub fn settled(at: Place, count: Int, unit: Int) -> List(String) {
  let holds = fn(what, query) { expect(what, number(at.db, query), count) }
  list.flatten([
    credited(at, count, unit),
    holds(
      "receipts",
      "SELECT count(*) FROM desk.shire_journal WHERE machine = 'add'",
    ),
    holds(
      "reminders",
      "SELECT coalesce(sum(count), 0)::bigint FROM desk.reminders",
    ),
    expect(
      "payments",
      number(at.other, "SELECT count(*) FROM outside.payments"),
      count,
    ),
    expect(
      "pending",
      number(at.db, "SELECT count(*) FROM desk.shire_pending"),
      0,
    ),
  ])
}

/// Counts the receipt of a message ID.
pub fn receipt(id: String) -> String {
  "SELECT count(*) FROM desk.shire_journal WHERE id = 'input:" <> id <> "'"
}

/// Wait until the workers have done everything, or for `ms`.
pub fn idle(at: Place, ms: Int) -> Nil {
  waits(at.db, "SELECT count(*) FROM desk.shire_pending", 0, ms)
}

/// Wait until the query gives this number, or for `ms`: what was waited for is
/// then for the verdict to say.
pub fn waits(db: pog.Connection, query: String, wanted: Int, ms: Int) -> Nil {
  let by = host.millis() + ms
  wait(fn() { number(db, query) == wanted }, by)
}

fn wait(holds: fn() -> Bool, by: Int) -> Nil {
  case holds() || host.millis() > by {
    True -> Nil
    False -> {
      process.sleep(20)
      wait(holds, by)
    }
  }
}

/// The answers in what a node said, by ID.
pub fn answers(said: List(String)) -> dict.Dict(String, Int) {
  list.filter_map(said, fn(line) {
    case string.split(line, " ") {
      ["settled", id, answer] -> {
        use answer <- result.map(int.parse(answer))
        #(id, answer)
      }
      _ -> Error(Nil)
    }
  })
  |> dict.from_list
}

/// Two nodes were given the same IDs. For each that both settled they must
/// have the same answer.
pub fn agree(one: List(String), other: List(String)) -> List(String) {
  let other = answers(other)
  let apart =
    dict.filter(answers(one), fn(id, answer) {
      case dict.get(other, id) {
        Ok(theirs) -> theirs != answer
        Error(Nil) -> False
      }
    })
  expect("IDs with two answers", dict.size(apart), 0)
}

/// The answers for the IDs `<prefix>0` and on, which were spread over
/// `accounts`, must be each account's balances from 1, in some order.
pub fn serial(
  said: List(String),
  prefix: String,
  accounts: Int,
) -> List(String) {
  let wrong =
    dict.fold(answers(said), dict.new(), fn(by_account, id, answer) {
      let assert Ok(n) = int.parse(string.drop_start(id, string.length(prefix)))
      dict.upsert(by_account, n % accounts, fn(found) {
        [answer, ..option.unwrap(found, [])]
      })
    })
    |> dict.filter(fn(_, answers) {
      list.sort(answers, int.compare)
      != list.index_map(answers, fn(_, i) { i + 1 })
    })
  expect("accounts whose answers are not serial", dict.size(wrong), 0)
}

/// How many IDs a newer release refused, by the last line of each `load`.
pub fn refused(said: List(String)) -> Int {
  list.fold(said, 0, fn(sum, line) {
    case string.split_once(line, "SchemaChanged=") {
      Ok(#(_, n)) -> sum + result.unwrap(int.parse(n), 0)
      Error(Nil) -> sum
    }
  })
}

/// Unix milliseconds, by the first server.
pub const server_clock =
  "SELECT (extract(epoch FROM clock_timestamp()) * 1000)::bigint"

/// Each turn has the time of the server, and in that time an account's balances
/// follow each other, and its nth reminder comes 50 ms or more after its nth
/// `add`. The accounts are `a0` to `a9`.
pub fn stamped(at: Place) -> List(String) {
  list.flatten([
    expect(
      "turns with another time than the server's",
      number(
        at.db,
        "SELECT count(*) FROM desk.shire_journal
          WHERE abs(moment - extract(epoch FROM recorded_at) * 1000) > 5000",
      ),
      0,
    ),
    expect(
      "turns with an earlier time than the one before",
      number(
        at.db,
        "SELECT count(*) FROM (SELECT moment - lag(moment)
            OVER (PARTITION BY owner ORDER BY detail::bigint) AS later
          FROM desk.shire_journal WHERE machine = 'add') AS turns WHERE later < 0",
      ),
      0,
    ),
    expect(
      "reminders before they were due",
      number(
        at.db,
        "WITH turns AS (SELECT machine, right(owner, 2) AS account, moment,
            row_number() OVER (PARTITION BY owner ORDER BY moment) AS n
          FROM desk.shire_journal)
        SELECT count(*) FROM turns AS a JOIN turns AS r USING (account, n)
          WHERE a.machine = 'add' AND r.machine = 'remind' AND r.moment < a.moment + 50",
      ),
      0,
    ),
  ])
}
