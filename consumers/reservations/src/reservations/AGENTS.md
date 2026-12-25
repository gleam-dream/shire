Run the commands of this file that name `docs/design` in `consumers/reservations`,
and `run.sh` at the root of the repository.

<!-- design-units:begin -->
<!-- Generated from the design layer by design-units. Do not edit between these markers: change the unit in its Typst source and regenerate. -->
<!-- prettier-ignore-start -->

## Design unit: Link

Overview: Carries the commands of orders to inventory, and what came of each back. It decides nothing about an order or a hold.

Interface:

- `reservations/contract` has the commands, answers, and refusals of inventory. It is all that the contexts share.
- `bridge.commands` is the link. It turns the answer or the refusal of a command into the `reply` of an order.

Invariants:

- Every outcome of a cancellation or a removal means released: nothing is held any more.
- A command may be delivered again, under the same ID, and has the outcome that was first recorded.

Side effects:

- Submits each hold command to inventory.
- Submits each reply to the order that asked. An order that was removed refuses it.

Verification: `consumers/reservations/run.sh`: explored schedules of both contexts, races, lost acknowledgements, and an erasure across the link.

Source: [docs/design/design.typ#unit-link](../../docs/design/design.typ#unit-link)

Full unit: `nix run github:lostbean/design-layer#context -- docs/design --unit link`

## Design unit: Inventory context

Overview: Knows the stock of each SKU, and what is held of it. It does not know what an order is.

Interface:

- `stock` takes `restock`, from clerk
- `stock` takes `set-stock`, from clerk
- `hold` takes `place`, from orders
- `hold` takes `confirm`, from orders
- `hold` takes `cancel`, from orders
- `hold` takes `remove`, from orders

Invariants:

- The held and the confirmed holds of a SKU take no more than its stock. Over skus, holds, held by mechanism: constraint `skus_not_oversold` on what is taken; both workflows refuse first, by one function, `admit`
- What is taken is the sum of the held and the confirmed holds. Over skus, holds, held by partial: `hold` alone moves both, in one turn; the query `audit` finds a difference
- A hold is of a SKU that is known. Over skus, holds, held by mechanism: a foreign key

Side effects: None

Verification: `consumers/reservations/run.sh`, which compares the two stores and runs the audit

Source: [docs/design/inventory/design.typ#unit-inventory](../../docs/design/inventory/design.typ#unit-inventory)

Full unit: `nix run github:lostbean/design-layer#context -- docs/design --unit inventory`

## Design unit: Orders context

Overview: Knows what a customer ordered, and brings every order to complete or failed.

Interface:

- `order` takes `place-order`, from customer
- `order` takes `reply`, from inventory
- `order` takes `remove-order`, from clerk

Invariants:

- A SKU stands in an order once. Over lines, held by mechanism: the primary key; `order` refuses first

Side effects:

- `order` publishes `place` to inventory
- `order` publishes `confirm` to inventory
- `order` publishes `cancel` to inventory
- `order` publishes `remove` to inventory

Verification: `consumers/reservations/run.sh`, which compares the two stores and explores schedules over the link

Source: [docs/design/orders/design.typ#unit-orders](../../docs/design/orders/design.typ#unit-orders)

Full unit: `nix run github:lostbean/design-layer#context -- docs/design --unit orders`

<!-- prettier-ignore-end -->
<!-- design-units:end -->
