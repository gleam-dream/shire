//// Poisoned payloads and records stop only the work that depends on them.
////
//// A relay forwards credits through the outbox to a credit workflow that a
//// running poller delivers. Into that flow we inject: an undecodable queued
//// payload, a non-canonical queued payload, a corrupt domain record behind
//// one key, an effect whose payload cannot be encoded, a corrupt receipt
//// and a corrupt trace. Each must stop only its own command while 200 other
//// deliveries complete exactly once.

import adversity_support as s
import check
import folio
import folio/codec
import folio/data
import folio/error
import folio/runtime
import gleam/int
import gleam/io
import gleam/list
import gleam/option.{None, Some}
import gleam/string
import pog

@external(erlang, "folio_ffi", "child_id")
fn child_id(parent: String, index: Int) -> String

const good = 200

// Encodes only the magnitude, so a negative amount fails verification.
const lossy = codec.Codec("lossy-int", encode_lossy, int.parse)

fn encode_lossy(n: Int) -> String {
  int.to_string(int.absolute_value(n))
}

type App {
  App(
    program: folio.Program,
    relay: folio.Endpoint(#(String, Int), Nil, Nil),
    credit: folio.Endpoint(#(String, Int), Int, Nil),
    totals: data.Table(String, Int),
  )
}

fn app(name: String) -> App {
  let ctx = folio.rooted(name, codec.text)
  let totals = data.table(folio.space(ctx), "totals", codec.text, codec.integer)
  let relay =
    folio.at(
      ctx,
      "relay",
      fn(c: #(String, Int)) { c.0 },
      codec.pair(codec.text, codec.integer),
      codec.unit,
      codec.unit,
    )
  let credit =
    folio.at(
      ctx,
      "credit",
      fn(c: #(String, Int)) { c.0 },
      codec.pair(codec.text, lossy),
      codec.integer,
      codec.unit,
    )
  let forwarding =
    folio.member(
      relay,
      fn(_) { data.yield(#(Nil, Nil)) },
      folio.rule(
        fn(_, _, c, _) { folio.Accept(Nil, c) },
        fn(_, _) { Nil },
        fn(_, c, _) { [folio.send(credit, c)] },
      ),
      fn(_, _, _) { [] },
    )
  let crediting =
    folio.single(
      credit,
      fn(c) { data.get(totals, c.0) },
      0,
      folio.rule(
        fn(n, _, c: #(String, Int), _) { folio.Accept(n + c.1, c.1) },
        fn(n, d) { n + d },
        fn(_, _, _) { [] },
      ),
    )
  let assert Ok(program) =
    folio.build(ctx, [data.define(totals)], [forwarding, crediting])
  App(program, relay, credit, totals)
}

fn quarantine(db) -> List(#(String, String)) {
  let assert Ok(items) = runtime.quarantined(db, 100)
  list.map(items, fn(q) { #(q.id, q.reason) })
  |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
}

pub fn main() -> Nil {
  let pool = check.connect()
  let admin = pog.named_connection(pool)
  let app = app("adv_poison")
  let assert Ok(_) = runtime.migrate(app.program, pool)
  let assert Ok(db) = runtime.open(app.program, pool)
  // A corrupt record behind one key, and two queued payloads no decoder
  // accepts: one undecodable, one decodable but not canonical ("+5").
  s.sql(admin, "INSERT INTO adv_poison.totals VALUES ('','sick','bad')")
  s.sql(
    admin,
    "INSERT INTO adv_poison.folio_pending(id,due,machine,command) VALUES ('work:poison-garbage',0,'credit','garbage'),('work:poison-canon',0,'credit','aw.KzU')",
  )
  let assert Ok(#(_, folio.Accepted(Nil))) =
    runtime.submit(db, "relay-sick", 0, app.relay, #("sick", 3))
  // An effect whose payload cannot be encoded aborts its whole turn.
  let assert Error(error.Invalid("credit")) =
    runtime.submit(db, "negative", 0, app.relay, #("neg", -5))
  let assert Ok(None) = folio.audit(db, "negative")
  let assert Error(error.Invalid("credit")) =
    runtime.submit(db, "negative", 1, app.relay, #("neg", -5))
  s.check(
    s.scalar(admin, "SELECT count(*) FROM adv_poison.folio_pending") == 3,
    "the failed effect queued nothing",
  )
  let assert Ok(runner) = runtime.start(db, 5)
  // Valid work keeps flowing around the poison, submitted concurrently.
  let replies =
    s.concurrent(
      s.repeat(good, fn(i) {
        fn() {
          let key = "k" <> int.to_string(i % 20)
          s.settle(
            fn() {
              runtime.submit(db, "relay-" <> int.to_string(i), 2, app.relay, #(
                key,
                1,
              ))
            },
            40,
          )
        }
      }),
      60_000,
    )
  list.each(replies, fn(r) {
    let assert Ok(#(_, folio.Accepted(Nil))) = r
  })
  // A direct command on the corrupt key fails; others do not.
  let assert Error(error.Corrupt("totals")) =
    runtime.submit(db, "direct-sick", 3, app.credit, #("sick", 1))
  let assert Ok(None) = folio.audit(db, "direct-sick")
  let sick = child_id("input:relay-sick", 0)
  let poisoned =
    list.sort(
      [
        #("work:poison-canon", "corrupt"),
        #("work:poison-garbage", "corrupt"),
        #(sick, "corrupt"),
      ],
      fn(a, b) { string.compare(a.0, b.0) },
    )
  s.until(
    fn() {
      quarantine(db) == poisoned
      && runtime.backlog(db)
      == Ok(runtime.Backlog(pending: 3, due: 0, paused: 3, oldest_due: None))
    },
    20_000,
    "poison was not isolated while other work drained",
  )
  // A whole-table read depends on the corrupt row; point reads do not.
  let assert Error(error.Corrupt("totals")) =
    runtime.inspect(db, data.all(app.totals))
  list.each(s.range(0, 19), fn(i) {
    s.check(
      runtime.inspect(db, data.reader(app.totals)("k" <> int.to_string(i)))
        == Ok(Some(good / 20)),
      "each healthy key credited exactly once per relay",
    )
  })
  s.check(
    s.scalar(
      admin,
      "SELECT count(*) FROM adv_poison.folio_journal WHERE machine='credit'",
    )
      == good,
    "one delivery receipt per healthy relay",
  )
  // Repairing the record and resuming delivers it once. A payload no
  // decoder accepts is quarantined again on resume, never applied.
  s.sql(admin, "UPDATE adv_poison.totals SET value='0' WHERE item='sick'")
  let assert Ok(_) = runtime.resume(db, sick)
  let assert Ok(_) = runtime.resume(db, "work:poison-canon")
  s.until(
    fn() {
      runtime.inspect(db, data.reader(app.totals)("sick")) == Ok(Some(3))
      && quarantine(db)
      == [
        #("work:poison-canon", "corrupt"),
        #("work:poison-garbage", "corrupt"),
      ]
    },
    20_000,
    "repaired item was not delivered or poison was not re-quarantined",
  )
  let assert Ok(_) = runtime.stop(runner)
  s.check(
    runtime.inspect(db, data.reader(app.totals)("k")) == Ok(None),
    "the non-canonical payload never applied",
  )
  // A corrupt receipt stops only resubmission of that ID; a corrupt trace
  // stops only its replay, and the receipt still deduplicates.
  s.sql(
    admin,
    "UPDATE adv_poison.folio_journal SET result='bogus' WHERE id='input:relay-0'",
  )
  s.sql(
    admin,
    "UPDATE adv_poison.folio_journal SET trace='{\"reads\":7}'::json WHERE id='input:relay-1'",
  )
  let assert Error(error.Corrupt(_)) =
    runtime.submit(db, "relay-0", 9, app.relay, #("k0", 1))
  let assert Error(error.Corrupt("journal")) = folio.replay(db, "relay-1")
  let assert Ok(#(_, folio.Accepted(Nil))) =
    runtime.submit(db, "relay-1", 9, app.relay, #("k1", 1))
  let assert Ok(#(_, folio.Accepted(Nil))) =
    runtime.submit(db, "relay-2", 9, app.relay, #("k2", 1))
  let assert Ok(folio.Reproduced) = folio.replay(db, "relay-2")
  let assert Ok([]) = runtime.ready(db, 1_000_000_000_000_000, 10)
  s.check(
    s.scalar(admin, "SELECT count(*) FROM adv_poison.folio_pending") == 2,
    "nothing new was queued by the poisoned receipts",
  )
  io.println(
    "Poison isolation: undecodable and non-canonical queued payloads and a corrupt record were quarantined while "
    <> int.to_string(good)
    <> " concurrent relays delivered once; an unencodable effect aborted its turn with no receipt or outbox row; corrupt receipt and trace stopped only their own ID",
  )
}
