Run the command at the end of this file in `consumers/energy`.

<!-- design-units:begin -->
<!-- Generated from the design layer by design-units. Do not edit between these markers: change the unit in its Typst source and regenerate. -->
<!-- prettier-ignore-start -->

## Design unit: Metering context

Overview: Knows what a household used in each month, and whether its meter counts the night apart.

Interface:

- `meter` takes `install`, from clerk
- `meter` takes `ask-night`, from contracts
- `meter` takes `exchanged`, from visitor
- `meter` takes `missed`, from visitor
- `metering-closing` takes `close-household`, from clerk
- `reading` takes `expect`, from supplier
- `reading` takes `record`, from visitor
- `reading` takes `correct`, from clerk, visitor
- `reading` takes `verify`, from billing
- `reading` takes `confirm`, from visitor

Invariants:

- A month is read only for a household with a meter. Over meters, readings, held by mechanism: a foreign key
- A household is not deleted while somebody is owed an answer about it. Over meters, readings, held by partial: `closing` loads the visit and the doubts, and refuses

Side effects:

- `reading` announces `use-known`, keyed by household, month, and version

Verification: `gleam test`, and `metering_postgres` compares the two stores

Source: [docs/design/metering/design.typ#unit-metering](../docs/design/metering/design.typ#unit-metering)

Full unit: `nix run github:lostbean/design-layer#context -- docs/design --unit metering`

<!-- prettier-ignore-end -->
<!-- design-units:end -->
