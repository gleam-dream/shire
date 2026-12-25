Run the command at the end of this file in `consumers/energy`, and `run.sh` at the
root of the repository.

<!-- design-units:begin -->
<!-- Generated from the design layer by design-units. Do not edit between these markers: change the unit in its Typst source and regenerate. -->
<!-- prettier-ignore-start -->

## Design unit: Supplier

Overview: Joins the three contexts on one database. It decides nothing about a tariff, a reading, or a bill.

Interface:

- `supplier.open` joins the contexts to the database and to each other. `supplier.start` runs a worker for each.
- `expect_month` asks for a reading of each household when a month begins, and may be repeated.
- `supplier/simulate` prices a tariff on a household's past months and saves nothing.
- `supplier/erasure` deletes a household from all three contexts.

Invariants:

- `supplier/links` is the one list of what passes between the contexts.
- A letter or an order may be delivered again, under the same ID.

Side effects:

- Delivers letters to the post, one at a time for a household.
- Delivers orders to the grid operator, whose answer may come at once or days later.

Verification: `consumers/energy/run.sh`: eleven households, races, killed workers, a late listener, an erasure, and a next release.

Source: [docs/design/design.typ#unit-supplier](../docs/design/design.typ#unit-supplier)

Full unit: `nix run github:lostbean/design-layer#context -- docs/design --unit supplier`

<!-- prettier-ignore-end -->
<!-- design-units:end -->
