#import ".render/designlib.typ": *

#let title = [Reservations]

#let body = [
  A customer orders several goods at once and gets all of them or none. Orders
  knows the order, inventory knows the stock, and each has a database of its own.
  So no transaction spans both: orders asks for a hold of each line, confirms
  when every line is held, and gives back what it has when one is refused.

  #section(title: "Foundation", lead: "What a customer is promised.", body: [
    #goal(title: "All of an order, or none of it")[
      An order completes when every line is confirmed. If one line fails, the
      stock of the others is given back.
    ]
    #no-goal(title: "A product")[
      Nothing is paid or delivered, and nobody signs in. The code does not say
      who changes the stock or removes an order: clerk is the word of this
      design.
    ]
    #invariant(title: "Nothing is promised twice", enforcement: "mechanism")[
      What is held and confirmed of a SKU never adds up to more than its stock. A
      constraint on the row of the SKU holds it.
    ]
    #principle(title: "Messages may come late, twice, or out of order")[
      Each side decides from what it has stored, and refuses a message that says
      nothing new.
    ]
  ])

  #section(title: "Contexts", lead: "Who asks whom.", visual: diagram(
    altitude: "L2",
    viewpoint: "context-ownership",
    title: "What passes between the contexts",
    caption: [Each command gets one answer or refusal, which comes back to orders
      as a reply.],
    nodes: (
      (id: "orders", label: "Orders", sub: "all or none", kind: "bounded-context"),
      (id: "inventory", label: "Inventory", sub: "what is held", kind: "bounded-context"),
    ),
    edges: (
      (from: "orders", to: "inventory", relation: "call", label: "place, confirm, cancel, remove"),
    ),
  ), body: [
    #ctx("orders") is rooted on the order and #ctx("inventory") on the SKU. A
    line of an order and its hold meet in both: the hold has the ID of the order.

    Inventory sends nothing of its own. A hold that expires is not announced:
    orders hears of it when its confirmation is refused.
  ])

  #section(title: "Application", lead: "What joins the contexts.", body: [
    #unit(
      id: "link",
      title: "Link",
      overview: [Carries the commands of orders to inventory, and what came of
        each back. It decides nothing about an order or a hold.],
      interface: (
        [`reservations/contract` has the commands, answers, and refusals of
          inventory. It is all that the contexts share.],
        [`bridge.commands` is the link. It turns the answer or the refusal of a
          command into the `reply` of an order.],
      ),
      invariants: (
        [Every outcome of a cancellation or a removal means released: nothing is
          held any more.],
        [A command may be delivered again, under the same ID, and has the outcome
          that was first recorded.],
      ),
      side-effects: (
        [Submits each hold command to inventory.],
        [Submits each reply to the order that asked. An order that was removed
          refuses it.],
      ),
      verification: [`consumers/reservations/run.sh`: explored schedules of both
        contexts, races, lost acknowledgements, and an erasure across the link.],
      paths: ("src/reservations",),
    )
  ])
]
