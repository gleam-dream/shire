#import ".render/designlib.typ": *

#let title = [Energy supplier]

#let body = [
  A household has a meter, a tariff, and a bill each month. It can try another
  tariff on its own past months, and switch to it. Three contexts do this, and
  the application `supplier` joins them on one database.

  #section(title: "Foundation", lead: "What the supplier promises a household.", body: [
    #goal(title: "Change tariffs without a gap")[
      A household always has one tariff, and is billed by it.
    ]
    #no-goal(title: "A product")[
      The post and the grid operator are stand-ins, nobody signs in, and there
      are no web pages.
    ]
    #invariant(title: "Contexts meet only in messages", enforcement: "mechanism")[
      No package imports another or reads its tables. `supplier/links` puts what
      one says into the words of the other.
    ]
    #principle(title: "A person decides what a rule cannot")[
      A small debt or a silent grid operator goes to a clerk.
    ]
  ])

  #section(title: "Contexts", lead: "Who tells whom.", visual: diagram(
    altitude: "L2",
    viewpoint: "context-ownership",
    title: "What passes between the contexts",
    caption: [An event goes to whoever listens. A question gets an answer, which
      may be owed for weeks.],
    nodes: (
      (id: "metering", label: "Metering", sub: "what was used", kind: "bounded-context"),
      (id: "contracts", label: "Contracts", sub: "which tariff", kind: "bounded-context"),
      (id: "billing", label: "Billing", sub: "what is owed", kind: "bounded-context"),
      (id: "grid", label: "Grid operator", kind: "external-system"),
      (id: "post", label: "Post", kind: "external-system"),
    ),
    edges: (
      (from: "metering", to: "contracts", relation: "pubsub", label: "use known"),
      (from: "metering", to: "billing", relation: "pubsub", label: "use known"),
      (from: "contracts", to: "billing", relation: "pubsub", label: "tariff started"),
      (from: "billing", to: "contracts", relation: "pubsub", label: "payment overdue"),
      (from: "contracts", to: "billing", relation: "call", label: "a debt?"),
      (from: "contracts", to: "metering", relation: "call", label: "night prices?"),
      (from: "billing", to: "metering", relation: "call", label: "month right?"),
      (from: "contracts", to: "grid", relation: "call", label: "switch, or undo"),
      (from: "billing", to: "post", relation: "call", label: "letters"),
    ),
  ), body: [
    #ctx("metering") knows what a household used, and whether its meter counts
    the night apart. #ctx("contracts") decides which tariff it has, and how it
    changes to another one. #ctx("billing") knows what it owes.

    Every context is rooted on the household, and each can delete one.
  ])

  #section(title: "Application", lead: "What joins the contexts.", body: [
    #unit(
      id: "supplier",
      title: "Supplier",
      overview: [Joins the three contexts on one database. It decides nothing
        about a tariff, a reading, or a bill.],
      interface: (
        [`supplier.open` joins the contexts to the database and to each other.
          `supplier.start` runs a worker for each.],
        [`expect_month` asks for a reading of each household when a month
          begins, and may be repeated.],
        [`supplier/simulate` prices a tariff on a household's past months and
          saves nothing.],
        [`supplier/erasure` deletes a household from all three contexts.],
      ),
      invariants: (
        [`supplier/links` is the one list of what passes between the contexts.],
        [A letter or an order may be delivered again, under the same ID.],
      ),
      side-effects: (
        [Delivers letters to the post, one at a time for a household.],
        [Delivers orders to the grid operator, whose answer may come at once or
          days later.],
      ),
      verification: [`consumers/energy/run.sh`: eleven households, races, killed
        workers, a late listener, an erasure, and a next release.],
      paths: ("supplier",),
    )
  ])
]
