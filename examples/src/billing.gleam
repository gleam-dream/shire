//// One set of rules over two storage mappings of shared invoices plus a
//// title editor: one JSON document per customer, and typed rows.

import folio/codec
import folio/columns
import folio/context
import folio/data
import folio/port.{type Port}
import folio/runtime
import folio/simulation
import folio/storage
import folio/workflow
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

pub type Issue =
  #(String, #(String, #(String, Int)))

pub type Payment =
  #(String, String)

pub type Rename =
  #(String, #(String, String))

pub type App(mode) {
  App(
    issue: workflow.Address(Issue, Int, String),
    pay: workflow.Address(Payment, #(String, Int), String),
    rename: workflow.Address(Rename, Bool, String),
    program: context.Definition(mode),
    documents: context.Definition(mode),
    balances: storage.Table(storage.Whole(storage.Record), String, Int),
    invoices: storage.Groups(String, String, Line),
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

/// A workflow's pure rules, shared by both mappings.
type Rules(c, s, d, a, r) {
  Rules(
    decide: fn(s, Nil, c, Int) -> workflow.Decision(a, d, r),
    evolve: fn(s, d) -> s,
    react: fn(s, d, Int) -> List(workflow.Effect),
  )
}

fn define(
  address: workflow.Address(c, a, r),
  mapping: Port(mode, c, s, Nil, d),
  rules: Rules(c, s, d, a, r),
) -> workflow.Workflow(mode) {
  workflow.define(
    address,
    mapping,
    decide: rules.decide,
    evolve: rules.evolve,
    react: rules.react,
  )
}

fn issue_rule() -> Rules(Issue, Billing, #(String, Line), Int, String) {
  Rules(
    decide: fn(b: Billing, _, cmd: Issue, _) {
      let #(_, #(id, #(title, amount))) = cmd
      case lookup(b.invoices, id) {
        Some(_) -> workflow.Refuse("duplicate")
        None if amount <= 0 -> workflow.Refuse("invalid amount")
        None ->
          workflow.Accept(b.balance + amount, #(id, Line(title, amount, Open)))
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

fn pay_rule() -> Rules(Payment, Collections, Line, #(String, Int), String) {
  Rules(
    decide: fn(s: Collections, _, _, _) {
      case s.invoice {
        None -> workflow.Refuse("missing")
        Some(Line(_, _, Paid)) -> workflow.Refuse("already paid")
        Some(line) ->
          workflow.Accept(
            #(line.title, s.balance - line.cents),
            Line(..line, status: Paid),
          )
      }
    },
    evolve: fn(s, line) { Collections(s.balance - line.cents, Some(line)) },
    react: fn(_, _, _) { [] },
  )
}

fn rename_rule() -> Rules(Rename, Option(Line), Line, Bool, String) {
  Rules(
    decide: fn(line: Option(Line), _, cmd: Rename, _) {
      case line {
        None -> workflow.Refuse("missing")
        Some(v) -> workflow.Accept(v.status == Paid, Line(..v, title: cmd.1.1))
      }
    },
    evolve: fn(_, v) { Some(v) },
    react: fn(_, _, _) { [] },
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
  codec.custom(
    format: "billing-json-v1",
    encode: fn(b: Billing) {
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
    decode: fn(text) { json.parse(text, billing) |> result.replace_error(Nil) },
  )
}

pub fn app(name: String) -> App(mode) {
  let ctx = context.rooted(name, codec.text)
  let pair = codec.pair(codec.text, codec.text)
  let amount = codec.pair(codec.text, codec.integer)
  let #(ctx, issue) =
    workflow.at(
      ctx,
      "issue",
      key: fn(c: Issue) { c.0 },
      command: codec.pair(codec.text, codec.pair(codec.text, amount)),
      answer: codec.integer,
      refusal: codec.text,
    )
  let #(ctx, pay) =
    workflow.under(
      ctx,
      "collect",
      part: codec.text,
      key: fn(c: Payment) { c },
      command: pair,
      answer: amount,
      refusal: codec.text,
    )
  let boolean =
    codec.custom(
      format: "paid-v1",
      encode: fn(b) {
        case b {
          True -> "yes"
          False -> "no"
        }
      },
      decode: fn(s) {
        case s {
          "yes" -> Ok(True)
          "no" -> Ok(False)
          _ -> Error(Nil)
        }
      },
    )
  let #(ctx, rename) =
    workflow.under(
      ctx,
      "edit",
      part: codec.text,
      key: fn(c: Rename) { #(c.0, c.1.0) },
      command: codec.pair(codec.text, pair),
      answer: boolean,
      refusal: codec.text,
    )

  // The addresses are registered on `ctx`; each mapping declares its own
  // tables on a builder derived from it.
  let #(docs_ctx, docs) =
    storage.table(ctx, "accounts", codec.text, document_codec())
  let empty = Billing(0, [])
  let assert Ok(documents) =
    docs_ctx
    |> context.workflow(define(
      issue,
      storage.document(
        docs,
        key: fn(c: Issue) { c.0 },
        initial: empty,
        project: fn(b, _) { #(b, Nil) },
        save: fn(_, _, next, _) { next },
      ),
      issue_rule(),
    ))
    |> context.workflow(define(
      pay,
      storage.document(
        docs,
        key: fn(c: Payment) { c.0 },
        initial: empty,
        project: fn(b: Billing, c: Payment) {
          #(Collections(b.balance, lookup(b.invoices, c.1)), Nil)
        },
        save: fn(b, c, next: Collections, line) {
          Billing(next.balance, replace(b.invoices, c.1, line))
        },
      ),
      pay_rule(),
    ))
    |> context.workflow(define(
      rename,
      storage.document(
        docs,
        key: fn(c: Rename) { c.0 },
        initial: empty,
        project: fn(b: Billing, c: Rename) { #(lookup(b.invoices, c.1.0), Nil) },
        save: fn(b, c, _, line) {
          Billing(..b, invoices: replace(b.invoices, c.1.0, line))
        },
      ),
      rename_rule(),
    ))
    |> context.build
  let #(ctx, balances) =
    storage.records(
      ctx,
      "customers",
      key_column: "customer_id",
      fields: columns.integer("balance_cents"),
    )
  let #(ctx, invoices) =
    storage.children(
      ctx,
      "invoices",
      group_column: "customer_id",
      parent: balances,
      key_column: "invoice_id",
      fields: fields(),
    )
  let billing =
    storage.rows(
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
    storage.rows(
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
    storage.rows(
      load: fn(c: Rename) { data.get(data.within(invoices, c.0), c.1.0) },
      project: fn(row) { #(data.value(row), Nil) },
      save: fn(row, _, line) { [data.put(row, line)] },
    )
  let assert Ok(program) =
    ctx
    |> context.workflow(define(issue, billing, issue_rule()))
    |> context.workflow(define(pay, collections, pay_rule()))
    |> context.workflow(define(rename, edit, rename_rule()))
    |> context.build
  App(issue, pay, rename, program, documents, balances, invoices)
}

pub fn scenario(start: runtime.Store(m), a: App(mode)) -> runtime.Store(m) {
  let cmd = #("acme", #("one", #("first", 120)))
  let assert Ok(#(s, runtime.Refused("missing"))) =
    runtime.submit(start, "absent", a.pay, #("acme", "one"))
  let assert Ok(#(s, runtime.Accepted(120))) =
    runtime.submit(s, "first", a.issue, cmd)
  let assert Ok(#(s, runtime.Accepted(150))) =
    runtime.submit(s, "second", a.issue, #("acme", #("two", #("next", 30))))
  let assert Ok(#(s, runtime.Accepted(5))) =
    runtime.submit(s, "other", a.issue, #(
      "other",
      #("one", #("independent", 5)),
    ))
  let assert Ok(#(s, runtime.Refused("duplicate"))) =
    runtime.submit(s, "dupe", a.issue, cmd)
  let assert Ok(#(s, runtime.Accepted(False))) =
    runtime.submit(s, "title", a.rename, #("acme", #("one", "Fatura 'α'")))
  let assert Ok(#(s, runtime.Accepted(#("Fatura 'α'", 30)))) =
    runtime.submit(s, "payment", a.pay, #("acme", "one"))
  let assert Ok(#(s, runtime.Refused("already paid"))) =
    runtime.submit(s, "later", a.pay, #("acme", "one"))
  let assert Ok(#(s, runtime.Accepted(True))) =
    runtime.submit(s, "change", a.rename, #("acme", #("one", "amended")))
  let assert Ok(#(s, runtime.Accepted(#("Fatura 'α'", 30)))) =
    runtime.submit(s, "payment", a.pay, #("acme", "one"))
  let assert Ok(#(s, runtime.Accepted(#("independent", 0)))) =
    runtime.submit(s, "other_pay", a.pay, #("other", "one"))
  let assert Ok(#(s, runtime.Refused("missing"))) =
    runtime.submit(s, "absent", a.pay, #("acme", "one"))
  list.each(["absent", "first", "payment", "change", "dupe"], fn(id) {
    let assert Ok(runtime.Reproduced) = runtime.replay(s, id)
    Nil
  })
  s
}

pub fn main() -> Nil {
  let a = app("demo")
  let _ = scenario(runtime.memory(a.documents, Nil), a)
  let _ = scenario(runtime.memory(a.program, Nil), a)
  let calls = [
    simulation.request("issue", a.issue, #("c", #("1", #("a", 50)))),
    simulation.request("issue2", a.issue, #("c", #("2", #("b", 70)))),
    simulation.request("pay", a.pay, #("c", "1")),
    simulation.request("rename", a.rename, #("c", #("1", "updated"))),
    simulation.request("again", a.pay, #("c", "1")),
  ]
  list.each(list.index_map(list.repeat(Nil, 200), fn(_, i) { i }), fn(seed) {
    let assert Ok(run) =
      simulation.explore(runtime.memory(a.documents, Nil), calls, seed, 60)
    let assert Ok(other) =
      simulation.run(runtime.memory(a.program, Nil), run.schedule)
    let assert True = run.trace == other.trace
    Nil
  })
  io.println("JSON documents and row mappings agreed across 200 schedules")
}
