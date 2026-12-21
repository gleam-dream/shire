//// One set of rules. Two projections of shared invoices plus a title editor.
//// No codec for Billing, Collections, Line or Status is required in memory.

import folio
import folio/codec
import folio/columns
import folio/data
import folio/mapping
import folio/simulation
import gleam/dynamic/decode
import gleam/io
import gleam/json
import gleam/list
import gleam/option.{type Option, None, Some}
import gleam/result
import gleam/string

pub type Status {
  Open
  Paid
}

pub type Line {
  Line(title: String, cents: Int, status: Status)
}

type Billing {
  Billing(balance: Int, invoices: List(#(String, Line)))
}

type Collections {
  Collections(balance: Int, invoice: Option(Line))
}

type Portfolio {
  Portfolio(customers: List(#(String, Billing)))
}

pub type Issue =
  #(String, #(String, #(String, Int)))

pub type Payment =
  #(String, String)

pub type Rename =
  #(String, #(String, String))

pub type App {
  App(
    issue: folio.Endpoint(Issue, Int, String),
    pay: folio.Endpoint(Payment, #(String, Int), String),
    rename: folio.Endpoint(Rename, Bool, String),
    program: folio.Program,
    documents: folio.Program,
    initial: folio.Store(folio.Memory),
    balances: data.Table(String, Int),
    invoices: data.Groups(String, String, Line),
  )
}

fn lookup(items: List(#(String, a)), key: String) -> Option(a) {
  list.key_find(items, key) |> option.from_result
}

fn replace(
  items: List(#(String, a)),
  key: String,
  value: a,
) -> List(#(String, a)) {
  [#(key, value), ..list.filter(items, fn(pair) { pair.0 != key })]
  |> list.sort(fn(a, b) { string.compare(a.0, b.0) })
}

fn issue_rule() -> folio.Rule(Issue, Billing, Nil, #(String, Line), Int, String) {
  folio.rule(
    decide: fn(b: Billing, _, cmd: Issue, _) {
      let #(_, #(id, #(title, amount))) = cmd
      case lookup(b.invoices, id) {
        Some(_) -> folio.Refuse("duplicate")
        None if amount <= 0 -> folio.Refuse("invalid amount")
        None ->
          folio.Accept(b.balance + amount, #(id, Line(title, amount, Open)))
      }
    },
    evolve: fn(b, change) {
      Billing(
        b.balance + change.1.cents,
        replace(b.invoices, change.0, change.1),
      )
    },
    react: fn(_, _, _) { [] },
  )
}

fn pay_rule() -> folio.Rule(
  Payment,
  Collections,
  Nil,
  Line,
  #(String, Int),
  String,
) {
  folio.rule(
    decide: fn(s: Collections, _, _, _) {
      case s.invoice {
        None -> folio.Refuse("missing")
        Some(Line(_, _, Paid)) -> folio.Refuse("already paid")
        Some(line) ->
          folio.Accept(
            #(line.title, s.balance - line.cents),
            Line(..line, status: Paid),
          )
      }
    },
    evolve: fn(s, line) { Collections(s.balance - line.cents, Some(line)) },
    react: fn(_, _, _) { [] },
  )
}

fn rename_rule() -> folio.Rule(Rename, Option(Line), Nil, Line, Bool, String) {
  folio.rule(
    decide: fn(line: Option(Line), _, cmd: Rename, _) {
      case line {
        None -> folio.Refuse("missing")
        Some(v) -> folio.Accept(v.status == Paid, Line(..v, title: cmd.1.1))
      }
    },
    evolve: fn(_, v) { Some(v) },
    react: fn(_, _, _) { [] },
  )
}

// A mapping for one customer's Billing value can be reused inside any
// larger model. The portfolio here is an ordinary list-based ADT.
fn customer(
  view: mapping.Native(Billing, c, s, f, d),
  key: fn(c) -> String,
) -> mapping.Native(Portfolio, c, s, f, d) {
  mapping.focus(
    view,
    key,
    get: fn(p: Portfolio, id) {
      option.unwrap(lookup(p.customers, id), Billing(0, []))
    },
    put: fn(p, id, b) { Portfolio(replace(p.customers, id, b)) },
  )
}

fn fields() -> columns.Fields(Line) {
  columns.pair(
    columns.text("title"),
    columns.pair(columns.integer("cents"), columns.boolean("paid")),
  )
  |> columns.map(
    fn(parts) {
      let #(title, #(n, paid)) = parts
      Ok(
        Line(title, n, case paid {
          True -> Paid
          False -> Open
        }),
      )
    },
    fn(line: Line) { #(line.title, #(line.cents, line.status == Paid)) },
  )
}

// Only the document mapping needs a codec for the whole aggregate.
fn document_codec() -> codec.Codec(Billing) {
  let entry = {
    use id <- decode.field("id", decode.string)
    use title <- decode.field("title", decode.string)
    use amount <- decode.field("cents", decode.int)
    use paid <- decode.field("paid", decode.bool)
    decode.success(#(
      id,
      Line(title, amount, case paid {
        True -> Paid
        False -> Open
      }),
    ))
  }
  let billing = {
    use balance <- decode.field("balance", decode.int)
    use invoices <- decode.field("invoices", decode.list(entry))
    decode.success(Billing(balance, invoices))
  }
  codec.Codec(
    "billing-json-v1",
    fn(b: Billing) {
      json.object([
        #("balance", json.int(b.balance)),
        #(
          "invoices",
          json.array(b.invoices, fn(pair) {
            json.object([
              #("id", json.string(pair.0)),
              #("title", json.string(pair.1.title)),
              #("cents", json.int(pair.1.cents)),
              #("paid", json.bool(pair.1.status == Paid)),
            ])
          }),
        ),
      ])
      |> json.to_string
    },
    fn(text) { json.parse(text, billing) |> result.replace_error(Nil) },
  )
}

pub fn app(name: String) -> App {
  let ctx = folio.rooted(name, codec.text)
  let pair = codec.pair(codec.text, codec.text)
  let amount = codec.pair(codec.text, codec.integer)
  let issue =
    folio.at(
      ctx,
      "issue",
      fn(c: Issue) { c.0 },
      codec.pair(codec.text, codec.pair(codec.text, amount)),
      codec.integer,
      codec.text,
    )
  let pay =
    folio.under(
      ctx,
      "collect",
      codec.text,
      fn(c: Payment) { c },
      pair,
      amount,
      codec.text,
    )
  let boolean =
    codec.Codec(
      "paid-v1",
      fn(b) {
        case b {
          True -> "yes"
          False -> "no"
        }
      },
      fn(s) {
        case s {
          "yes" -> Ok(True)
          "no" -> Ok(False)
          _ -> Error(Nil)
        }
      },
    )
  let rename =
    folio.under(
      ctx,
      "edit",
      codec.text,
      fn(c: Rename) { #(c.0, c.1.0) },
      codec.pair(codec.text, pair),
      boolean,
      codec.text,
    )

  let issue_mem = mapping.whole()
  let pay_mem =
    mapping.native(
      project: fn(b: Billing, c: Payment) {
        #(Collections(b.balance, lookup(b.invoices, c.1)), Nil)
      },
      save: fn(b, c, next: Collections, line) {
        Billing(next.balance, replace(b.invoices, c.1, line))
      },
    )

  let edit_mem =
    mapping.native(
      project: fn(b: Billing, c: Rename) { #(lookup(b.invoices, c.1.0), Nil) },
      save: fn(b, c, _, line) {
        Billing(..b, invoices: replace(b.invoices, c.1.0, line))
      },
    )

  let assert Ok(initial) =
    folio.native(ctx, Portfolio([]), [
      folio.projected(
        issue,
        issue_rule(),
        customer(issue_mem, fn(c: Issue) { c.0 }),
      ),
      folio.projected(
        pay,
        pay_rule(),
        customer(pay_mem, fn(c: Payment) { c.0 }),
      ),
      folio.projected(
        rename,
        rename_rule(),
        customer(edit_mem, fn(c: Rename) { c.0 }),
      ),
    ])

  let space = folio.space(ctx)
  let docs = data.table(space, "accounts", codec.text, document_codec())
  let empty = Billing(0, [])
  let assert Ok(documents) =
    folio.build(ctx, [data.define(docs)], [
      folio.mapped(
        issue,
        issue_rule(),
        mapping.document(issue_mem, docs, fn(c: Issue) { c.0 }, empty),
      ),
      folio.mapped(
        pay,
        pay_rule(),
        mapping.document(pay_mem, docs, fn(c: Payment) { c.0 }, empty),
      ),
      folio.mapped(
        rename,
        rename_rule(),
        mapping.document(edit_mem, docs, fn(c: Rename) { c.0 }, empty),
      ),
    ])
  let balances =
    data.records(
      space,
      "customers",
      "customer_id",
      columns.integer("balance_cents"),
    )
  let invoices =
    data.children(
      space,
      "invoices",
      "customer_id",
      balances,
      "invoice_id",
      fields(),
    )
  let billing =
    mapping.rows(
      load: fn(c: Issue) {
        let group = data.within(invoices, c.0)
        use balance <- data.read(data.get(balances, c.0))
        use all <- data.read(data.all(group))
        use point <- data.read(data.get(group, c.1.0))
        data.yield(#(balance, all, point))
      },
      project: fn(rows) {
        #(Billing(option.unwrap(data.value(rows.0), 0), rows.1), Nil)
      },
      save: fn(rows, next: Billing, change: #(String, Line)) {
        [data.put(rows.0, next.balance), data.put(rows.2, change.1)]
      },
    )
  let collections =
    mapping.rows(
      load: fn(c: Payment) {
        use balance <- data.read(data.get(balances, c.0))
        use invoice <- data.read(data.get(data.within(invoices, c.0), c.1))
        data.yield(#(balance, invoice))
      },
      project: fn(rows) {
        #(
          Collections(option.unwrap(data.value(rows.0), 0), data.value(rows.1)),
          Nil,
        )
      },
      save: fn(rows, next: Collections, line) {
        [data.put(rows.0, next.balance), data.put(rows.1, line)]
      },
    )
  let edit =
    mapping.rows(
      load: fn(c: Rename) { data.get(data.within(invoices, c.0), c.1.0) },
      project: fn(row) { #(data.value(row), Nil) },
      save: fn(row, _, line) { [data.put(row, line)] },
    )
  let assert Ok(program) =
    folio.build(ctx, [data.define(balances), data.grouped(invoices)], [
      folio.mapped(issue, issue_rule(), billing),
      folio.mapped(pay, pay_rule(), collections),
      folio.mapped(rename, rename_rule(), edit),
    ])
  App(issue, pay, rename, program, documents, initial, balances, invoices)
}

pub fn scenario(start: folio.Store(m), a: App) -> folio.Store(m) {
  let cmd = #("acme", #("one", #("first", 120)))
  let assert Ok(#(s, folio.Refused("missing"))) =
    folio.submit(start, "absent", 0, a.pay, #("acme", "one"))
  let assert Ok(#(s, folio.Accepted(120))) =
    folio.submit(s, "first", 1, a.issue, cmd)
  let assert Ok(#(s, folio.Accepted(150))) =
    folio.submit(s, "second", 2, a.issue, #("acme", #("two", #("next", 30))))
  let assert Ok(#(s, folio.Accepted(5))) =
    folio.submit(s, "other", 2, a.issue, #(
      "other",
      #("one", #("independent", 5)),
    ))
  let assert Ok(#(s, folio.Refused("duplicate"))) =
    folio.submit(s, "dupe", 3, a.issue, cmd)
  let assert Ok(#(s, folio.Accepted(False))) =
    folio.submit(s, "title", 4, a.rename, #("acme", #("one", "Fatura 'α'")))
  let assert Ok(#(s, folio.Accepted(#("Fatura 'α'", 30)))) =
    folio.submit(s, "payment", 5, a.pay, #("acme", "one"))
  let assert Ok(#(s, folio.Refused("already paid"))) =
    folio.submit(s, "later", 6, a.pay, #("acme", "one"))
  let assert Ok(#(s, folio.Accepted(True))) =
    folio.submit(s, "change", 7, a.rename, #("acme", #("one", "amended")))
  let assert Ok(#(s, folio.Accepted(#("Fatura 'α'", 30)))) =
    folio.submit(s, "payment", 8, a.pay, #("acme", "one"))
  let assert Ok(#(s, folio.Accepted(#("independent", 0)))) =
    folio.submit(s, "other_pay", 9, a.pay, #("other", "one"))
  let assert Ok(#(s, folio.Refused("missing"))) =
    folio.submit(s, "absent", 10, a.pay, #("acme", "one"))
  list.each(["absent", "first", "payment", "change", "dupe"], fn(id) {
    let assert Ok(folio.Reproduced) = folio.replay(s, id)
    Nil
  })
  s
}

pub fn main() -> Nil {
  let a = app("demo")
  let _ = scenario(a.initial, a)
  let _ = scenario(folio.memory(a.documents), a)
  let _ = scenario(folio.memory(a.program), a)
  let calls = [
    simulation.request("issue", a.issue, #("c", #("1", #("a", 50)))),
    simulation.request("issue2", a.issue, #("c", #("2", #("b", 70)))),
    simulation.request("pay", a.pay, #("c", "1")),
    simulation.request("rename", a.rename, #("c", #("1", "updated"))),
    simulation.request("again", a.pay, #("c", "1")),
  ]
  list.each(list.index_map(list.repeat(Nil, 200), fn(_, i) { i }), fn(seed) {
    let assert Ok(run) = simulation.explore(a.initial, calls, seed, 60)
    let assert Ok(other) = simulation.run(folio.memory(a.program), run.schedule)
    let assert Ok(doc) = simulation.run(folio.memory(a.documents), run.schedule)
    let assert True = run.trace == doc.trace
    let assert True = run.trace == other.trace
    Nil
  })
  io.println(
    "Native ADTs, JSON documents and row mappings agreed across 200 schedules",
  )
}
