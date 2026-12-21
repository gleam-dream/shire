//// Two BEAM VMs submit the same message IDs at the same moment.
////
//// Run as FOLIO_ROLE=setup, then a and b concurrently, then verify. A
//// database barrier releases both VMs together. For every ID:
//// - same payload: both VMs must get the identical original outcome;
//// - different destination instance (split) or different amount on the
////   same instance: exactly one VM commits and the other gets ReusedId.
//// The verifier checks the journal, balances and serial answers.

import adversity_support as s
import bank
import check
import folio
import folio/data
import folio/error
import gleam/erlang/process
import gleam/int
import gleam/io
import gleam/list
import gleam/string
import pog

const ids = 48

fn requests(role: String) -> List(#(String, #(String, Int))) {
  let amount = case role {
    "a" -> 1
    _ -> 2
  }
  list.flatten(
    s.repeat(ids, fn(i) {
      let n = int.to_string(i)
      [
        #("same-" <> n, #("same", 1)),
        #("split-" <> n, #("k" <> role, 1)),
        #("amount-" <> n, #("amount", amount)),
      ]
    }),
  )
}

fn setup(pool) -> Nil {
  let admin = pog.named_connection(pool)
  let app = bank.bank("adv_twin")
  let assert Ok(_) = folio.postgres(app.program, pool)
  s.sql(admin, "CREATE SCHEMA adv_twin_obs")
  s.sql(admin, "CREATE TABLE adv_twin_obs.barrier (role text PRIMARY KEY)")
  s.sql(
    admin,
    "CREATE TABLE adv_twin_obs.results (role text, id text, outcome text, PRIMARY KEY(role,id))",
  )
  io.println("Twin setup ready")
}

fn describe(result: Result(#(a, folio.Outcome(Int, String)), error.Fault)) {
  case result {
    Ok(#(_, folio.Accepted(n))) -> "ok:" <> int.to_string(n)
    Error(error.ReusedId) -> "reused"
    other -> "other:" <> string.inspect(other)
  }
}

fn contend(pool, role: String) -> Nil {
  let admin = pog.named_connection(pool)
  let app = bank.bank("adv_twin")
  let assert Ok(store) = folio.postgres(app.program, pool)
  s.sql(admin, "INSERT INTO adv_twin_obs.barrier VALUES ('" <> role <> "')")
  s.until(
    fn() { s.scalar(admin, "SELECT count(*) FROM adv_twin_obs.barrier") == 2 },
    30_000,
    "the other VM never arrived",
  )
  let outcomes =
    s.concurrent(
      list.map(requests(role), fn(r) {
        fn() {
          #(
            r.0,
            describe(s.settle(
              fn() { folio.submit(store, r.0, 1, app.credit, r.1) },
              60,
            )),
          )
        }
      }),
      120_000,
    )
  list.each(outcomes, fn(pair) {
    let assert Ok(_) =
      pog.query("INSERT INTO adv_twin_obs.results VALUES ($1,$2,$3)")
      |> pog.parameter(pog.text(role))
      |> pog.parameter(pog.text(pair.0))
      |> pog.parameter(pog.text(pair.1))
      |> pog.execute(admin)
    Nil
  })
  process.sleep(10)
}

fn outcome(rows: List(#(String, String)), role: String, id: String) -> String {
  let assert Ok(o) = list.key_find(rows, role <> "|" <> id)
  o
}

fn answer(o: String) -> Int {
  let assert "ok:" <> n = o
  let assert Ok(n) = int.parse(n)
  n
}

fn verify(pool) -> Nil {
  let admin = pog.named_connection(pool)
  let app = bank.bank("adv_twin")
  let assert Ok(store) = folio.postgres(app.program, pool)
  let rows =
    s.pairs(admin, "SELECT role||'|'||id, outcome FROM adv_twin_obs.results")
  s.check(list.length(rows) == 2 * 3 * ids, "both VMs reported every ID")
  let numbered = s.repeat(ids, int.to_string)
  // Same payload: both VMs got the identical original outcome.
  let same =
    list.map(numbered, fn(n) {
      let a = outcome(rows, "a", "same-" <> n)
      let b = outcome(rows, "b", "same-" <> n)
      s.check(a == b, "same-" <> n <> " diverged: " <> a <> " / " <> b)
      answer(a)
    })
  s.check(
    list.sort(same, int.compare) == s.range(1, ids),
    "same-payload answers are the serial balances",
  )
  // Different payload: exactly one winner, the loser got ReusedId.
  let winners = fn(prefix: String) {
    list.map(numbered, fn(n) {
      let a = outcome(rows, "a", prefix <> n)
      let b = outcome(rows, "b", prefix <> n)
      case a, b {
        "ok:" <> _, "reused" -> #("a", answer(a))
        "reused", "ok:" <> _ -> #("b", answer(b))
        _, _ ->
          panic as {
            prefix <> n <> " was not decided once: " <> a <> " / " <> b
          }
      }
    })
  }
  let split = winners("split-")
  let amount = winners("amount-")
  let wins = fn(list: List(#(String, Int)), role) {
    list.count(list, fn(w) { w.0 == role })
  }
  let assert Ok(balances) = folio.inspect(store, data.all(app.balances))
  let balance = fn(k) {
    case list.key_find(balances, k) {
      Ok(n) -> n
      Error(_) -> 0
    }
  }
  s.check(balance("same") == ids, "same credited once per ID")
  s.check(balance("ka") == wins(split, "a"), "ka holds a's wins")
  s.check(balance("kb") == wins(split, "b"), "kb holds b's wins")
  s.check(
    balance("amount") == wins(amount, "a") + 2 * wins(amount, "b"),
    "amount holds exactly the winners' amounts",
  )
  // The journal recorded the winning payload, once per ID.
  s.check(
    s.scalar(admin, "SELECT count(*) FROM adv_twin.folio_journal") == 3 * ids,
    "one receipt per ID",
  )
  list.each(list.zip(numbered, split), fn(pair) {
    let #(n, #(role, _)) = pair
    let assert Ok(#(_, folio.Accepted(_))) =
      folio.submit(store, "split-" <> n, 9, app.credit, #("k" <> role, 1))
    let other = case role {
      "a" -> "kb"
      _ -> "ka"
    }
    let assert Error(error.ReusedId) =
      folio.submit(store, "split-" <> n, 9, app.credit, #(other, 1))
  })
  io.println(
    "Two VMs submitted "
    <> int.to_string(3 * ids)
    <> " IDs each at once: same-payload duplicates returned identical outcomes; split instances won a="
    <> int.to_string(wins(split, "a"))
    <> "/b="
    <> int.to_string(wins(split, "b"))
    <> " and amounts a="
    <> int.to_string(wins(amount, "a"))
    <> "/b="
    <> int.to_string(wins(amount, "b"))
    <> " with every loser ReusedId and one receipt per ID",
  )
}

pub fn main() -> Nil {
  let pool = check.connect()
  case s.env("FOLIO_ROLE") {
    "setup" -> setup(pool)
    "a" -> contend(pool, "a")
    "b" -> contend(pool, "b")
    "verify" -> verify(pool)
    _ -> panic as "run via scripts/check with FOLIO_ROLE"
  }
}
