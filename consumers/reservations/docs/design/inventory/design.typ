#import "../.render/designlib.typ": *
#let title = [Inventory]

#let stock = workflow(
  id: "stock", title: "Stock", key: (at: "sku"),
  overview: [Sets the stock of a SKU, or adds to it. The first of either makes the SKU known.],
  commands: (
    (id: "restock", from: "clerk", answer: [the new stock]),
    (id: "set-stock", from: "clerk", answer: [the new stock]),
  ),
  states: (),
  rules: (
    (on: "restock", when: [the quantity is positive, and the stock does not become too large], change: [the stock, raised by the quantity]),
    (on: "set-stock", when: [it is no less than what the holds take], change: [the stock]),
  ),
  refusals: (
    (id: "invalid-stock", when: [a restock adds nothing or less, or the stock would be negative or too large]),
    (id: "below-confirmed", when: [the confirmed holds alone take more]),
    (id: "below-committed", when: [the held and the confirmed holds together take more]),
  ),
  saves: ("skus",), facts: ("holds",), effects: (),
  invariants: ([A change of the stock leaves every hold as it is.],),
  verification: [`reservations/scenario`, on both stores: each refusal, and the largest numbers], paths: (),
)

#let hold = workflow(
  id: "hold", title: "Hold", key: (under: ("sku", "hold")),
  overview: [Sets a quantity of a SKU aside until it is confirmed, cancelled, or expires.],
  commands: (
    (id: "place", from: "orders", answer: [what is still available]),
    (id: "confirm", from: "orders", answer: [confirmed]),
    (id: "cancel", from: "orders", answer: [released]),
    (id: "expire", from: "hold", answer: [expired]),
    (id: "remove", from: "orders", answer: [the state it was in]),
  ),
  states: ("none", "held", "confirmed", "released", "expired"), initial: "none", ends: (),
  rules: (
    (from: "none", on: "place", when: [the expiry is ahead, and enough is available], change: [the hold, and its quantity as taken], to: "held", react: ("expiry",)),
    (from: "held", on: "confirm", when: [before its expiry], to: "confirmed"),
    (from: "held", on: "expire", when: [its expiry has come], change: [its quantity, no longer taken], to: "expired"),
    (from: ("held", "confirmed"), on: "cancel", change: [its quantity, no longer taken], to: "released"),
    (from: "held", on: "remove", change: [the hold, deleted; its quantity, no longer taken], to: "none"),
    (from: "confirmed", on: "remove", change: [the hold, deleted; its quantity leaves the stock], to: "none"),
    (from: ("released", "expired"), on: "remove", change: [the hold, deleted], to: "none"),
  ),
  refusals: (
    (id: "invalid-quantity", when: [it is zero, negative, or too large, or the expiry is too large]),
    (id: "already-expired", when: [the expiry of a new hold is not ahead]),
    (id: "hold-exists", when: [the SKU has a hold with this ID, whatever became of it]),
    (id: "unknown-sku", when: [no stock was ever set for it]),
    (id: "oversubscribed", when: [less is available than the hold asks for]),
    (id: "unknown-hold", when: [it was never placed, or was removed]),
    (id: "not-held", when: [it is released or expired; confirmed too, unless it is to be cancelled]),
    (id: "lapsed", when: [the confirmation comes at the expiry or later, and the deadline has not run yet]),
    (id: "not-yet-due", when: [it is to expire before its time]),
  ),
  saves: ("skus", "holds"), facts: (),
  effects: ((arm: "expiry", command: "expire", due: [at the expiry that the hold was placed with]),),
  invariants: (
    [A hold takes stock until it has expired by its deadline, and not only until the time has come.],
    [A confirmation, a cancellation, and a removal take the deadline back.],
  ),
  verification: [`reservations_postgres`: 96 holds are placed at once on a stock of 40, and confirmations race the expiry], paths: (),
)

#let body = [
  #bounded-context(
    id: "inventory", title: "Inventory context",
    overview: [Knows the stock of each SKU, and what is held of it. It does not know what an order is.],
    root: "sku",
    outside: (
      (id: "clerk", role: [Sets the stock, and adds to it.]),
      (id: "orders", role: [Places holds, and confirms, cancels, or removes them.]),
    ),
    data: (
      (id: "skus", key: ("sku",), holds: [The stock, and what the holds take of it]),
      (id: "holds", key: ("sku", "hold"), holds: [The quantity, the expiry, and the status],
        refers: ((to: "skus", cardinality: "0..n : 1", on: ("sku",), by: "foreign-key"),)),
    ),
    shared-rules: (
      (rule: [The held and the confirmed holds of a SKU take no more than its stock.], over: ("skus", "holds"), enforcement: "mechanism", by: [constraint `skus_not_oversold` on what is taken; both workflows refuse first, by one function, `admit`]),
      (rule: [What is taken is the sum of the held and the confirmed holds.], over: ("skus", "holds"), enforcement: "partial", by: [`hold` alone moves both, in one turn; the query `audit` finds a difference]),
      (rule: [A hold is of a SKU that is known.], over: ("skus", "holds"), enforcement: "mechanism", by: [a foreign key]),
    ),
    workflows: (stock, hold),
    verification: [`consumers/reservations/run.sh`, which compares the two stores and runs the audit], paths: ("src/reservations",),
  )[
    The keys are named by what they mean. In the table `holds` the ID of a hold is
    `hold_id`.
  ]
]
