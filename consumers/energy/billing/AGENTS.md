Run the command at the end of this file in `consumers/energy`.

<!-- design-units:begin -->
<!-- Generated from the design layer by design-units. Do not edit between these markers: change the unit in its Typst source and regenerate. -->
<!-- prettier-ignore-start -->

## Design unit: Billing context

Overview: Knows what a household owes for each month, and whether it is late.

Interface:

- `account` takes `tariff-started`, from contracts
- `debt` takes `ask-debt`, from contracts
- `billing-closing` takes `close-household`, from clerk
- `bill` takes `heard`, from metering
- `bill` takes `pay`, from bank
- `bill` takes `dispute`, from household
- `bill` takes `answered`, from metering

Invariants:

- One tariff starts in a month. Over periods, held by mechanism: primary key `periods_one_a_month`
- A bill is priced by the latest tariff that started by its month. Over periods, bills, lines, held by partial: `account` has every bill from that month on priced again
- A payment is recorded once. Over payments, held by mechanism: primary key `payments_reference_once`

Side effects:

- `bill` publishes `letter` to post
- `bill` publishes `doubt` to metering
- `bill` announces `payment-overdue`, keyed by household, month, and due time

Verification: `gleam test`, and `billing_postgres` compares the two stores

Source: [docs/design/billing/design.typ#unit-billing](../docs/design/billing/design.typ#unit-billing)

Full unit: `nix run github:lostbean/design-layer#context -- docs/design --unit billing`

<!-- prettier-ignore-end -->
<!-- design-units:end -->
