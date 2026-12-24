Run the command at the end of this file in `consumers/energy`.

<!-- design-units:begin -->
<!-- Generated from the design layer by design-units. Do not edit between these markers: change the unit in its Typst source and regenerate. -->
<!-- prettier-ignore-start -->

## Design unit: Contracts context

Overview: Decides which tariff a household has, and how it changes to another one.

Interface:

- `switch` takes `debt-answered`, from billing
- `switch` takes `meter-answered`, from metering
- `switch` takes `reviewed`, from clerk
- `switch` takes `grid-answered`, from grid, clerk
- `switch` takes `withdraw`, from household
- `switch` takes `payment-overdue`, from billing
- `contract` takes `begin`, from clerk
- `use` takes `use-known`, from metering
- `closing` takes `close-household`, from clerk
- `offer` takes `save`, from household
- `offer` takes `accept`, from household
- `offer` takes `discard`, from household
- `tariff` takes `open`, from clerk
- `tariff` takes `close`, from clerk

Invariants:

- A household has one tariff in a month. Over periods, held by mechanism: primary key `one_tariff_a_month`
- An accepted offer starts one switch of its own number. Over offers, switches, held by partial: `offer` sends `start` when it is accepted; unique constraint `one_offer_a_switch` and a foreign key hold the number
- A household has at most one open switch. Over switches, held by mechanism: one row per household
- A household with a switch under way is not deleted. Over offers, offer_months, switches, periods, uses, held by partial: `closing` loads the switch and the offers, and refuses, also while an accepted offer waits for its switch

Side effects:

- `switch` publishes `debt-question` to billing
- `switch` publishes `meter-question` to metering
- `switch` publishes `grid-order` to grid
- `contract` announces `tariff-started`, keyed by household and month

Verification: `gleam test`, and `contracts_postgres` compares the two stores

Source: [docs/design/contracts/design.typ#unit-contracts](../docs/design/contracts/design.typ#unit-contracts)

Full unit: `nix run github:lostbean/design-layer#context -- docs/design --unit contracts`

<!-- prettier-ignore-end -->
<!-- design-units:end -->
