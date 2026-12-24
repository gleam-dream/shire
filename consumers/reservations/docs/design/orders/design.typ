#import "../.render/designlib.typ": *
#let title = [Orders]

#let order = workflow(
  id: "order", title: "Order", key: (at: "order"),
  overview: [Takes an order of several lines. It asks for a hold of each, confirms them all once every one is held, and gives all of them back if one fails.],
  commands: (
    (id: "place-order", from: "customer", answer: [complete, or unavailable with the line that failed; owed until then]),
    (id: "reply", from: "inventory", answer: [the state]),
    (id: "remove-order", from: "clerk", answer: [the state it was in]),
  ),
  states: ("none", "pending", "confirming", "complete", "failed"), initial: "none", ends: (),
  rules: (
    (from: "none", on: "place-order", when: [it has lines, and every one is valid], change: [the order, and its lines as requested], to: "pending", react: ("place",)),
    (from: "pending", on: "reply", when: [a hold is placed, and another line still waits], change: [the line, held], to: "pending"),
    (from: "pending", on: "reply", when: [a hold is placed, and it was the last], change: [the line, held], to: "confirming", react: ("confirm",)),
    (from: "pending", on: "reply", when: [a hold is refused], change: [the line, refused; the held ones, releasing], to: "failed", react: ("cancel",)),
    (from: "confirming", on: "reply", when: [a line is confirmed, and another still waits], change: [the line, confirmed], to: "confirming"),
    (from: "confirming", on: "reply", when: [a line is confirmed, and it was the last], change: [the line, confirmed; the customer is told], to: "complete"),
    (from: "confirming", on: "reply", when: [a confirmation is refused], change: [the line, lapsed; every other, releasing], to: "failed", react: ("cancel",)),
    (from: "failed", on: "reply", when: [a hold is placed late], change: [the line, releasing], to: "failed", react: ("cancel",)),
    (from: "failed", on: "reply", when: [a hold is refused late], change: [the line, refused], to: "failed"),
    (from: "failed", on: "reply", when: [a hold is released], change: [the line, released], to: "failed"),
    (from: "failed", on: "remove-order", when: [inventory owes no reply], change: [the order and its lines, deleted], to: "none", react: ("remove",)),
    (from: "complete", on: "remove-order", change: [the order and its lines, deleted], to: "none", react: ("remove",)),
  ),
  refusals: (
    (id: "order-exists", when: [the ID is taken]),
    (id: "empty-order", when: [it has no lines]),
    (id: "invalid-line", when: [a line names no SKU, its quantity is zero, negative, or too large, or the expiry is negative or too large]),
    (id: "duplicate-line", when: [two lines name one SKU]),
    (id: "unavailable", when: [the order was taken and then failed: inventory refused to hold or to confirm this line]),
    (id: "unknown-order", when: [it was never placed, or was removed]),
    (id: "stale", when: [the reply changes nothing: it is about no line of the order, was heard before, or came after a later fact]),
    (id: "unfinished", when: [the order is to be removed, and inventory still owes a reply about a line]),
  ),
  saves: ("orders", "lines"), facts: (),
  effects: (
    (publish: "place", to: "inventory"),
    (publish: "confirm", to: "inventory"),
    (publish: "cancel", to: "inventory"),
    (publish: "remove", to: "inventory"),
  ),
  invariants: (
    [Each command to inventory is about one line. All go through one outlet, `hold_commands`.],
    [An order that fails cancels each other line that is held or confirmed, and sends nothing if there is none. An order that is removed has the hold of each line removed, but a refused line has none.],
    [The customer is owed one answer, and has it when the order completes or fails, not when the last hold is given back.],
  ),
  verification: [`reservations_memory`: 500 schedules over the link, and two wrong decisions that it finds], paths: (),
)

#let body = [
  #bounded-context(
    id: "orders", title: "Orders context",
    overview: [Knows what a customer ordered, and brings every order to complete or failed.],
    root: "order",
    outside: (
      (id: "customer", role: [Places an order, with the time until which its goods are to be held.]),
      (id: "inventory", role: [Holds goods, and answers or refuses each command.]),
      (id: "clerk", role: [Removes the orders of a customer who is to be forgotten.]),
    ),
    data: (
      (id: "orders", key: ("order",), holds: [The customer, the expiry of its holds, and the state]),
      (id: "lines", key: ("order", "sku"), holds: [The quantity, and what became of the hold],
        refers: ((to: "orders", cardinality: "n : 1", on: ("order",), by: "foreign-key"),)),
    ),
    shared-rules: (
      (rule: [A SKU stands in an order once.], over: ("lines",), enforcement: "mechanism", by: [the primary key; `order` refuses first]),
    ),
    workflows: (order,),
    verification: [`consumers/reservations/run.sh`, which compares the two stores and explores schedules over the link], paths: ("src/reservations",),
  )[
    The keys are named by what they mean. In the tables an order is `order_id`. A
    SKU belongs to inventory, which has another database, so no foreign key leads
    there.
  ]
]
