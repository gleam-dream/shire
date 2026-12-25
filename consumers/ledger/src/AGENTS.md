Run the command at the end of this file in `consumers/ledger`, and `run.sh` at the
root of the repository.

<!-- design-units:begin -->
<!-- Generated from the design layer by design-units. Do not edit between these markers: change the unit in its Typst source and regenerate. -->
<!-- prettier-ignore-start -->

## Design unit: Ledger context

Overview: Knows what each account may owe, what it owes, and how far the collection of each invoice has gone.

Interface:

- `credit` takes `open-account`, from clerk
- `credit` takes `set-limit`, from clerk
- `closing` takes `close`, from clerk
- `invoice` takes `issue`, from clerk
- `invoice` takes `cancel`, from clerk
- `payment` takes `pay`, from bank
- `reopen` takes `reopen`, from clerk

Invariants:

- An account owes no more than its limit. Over accounts, invoices, held by mechanism: constraint `accounts_within_limit`, over a total that the trigger `keep_open_total` counts; `credit`, `invoice`, and `reopen` refuse first
- An invoice is paid exactly when its whole amount is paid, and a cancelled one has no payment. Over invoices, held by mechanism: two `CHECK`s on the table
- A payment is recorded once in an account, for an invoice of that account. Over payments, invoices, held by mechanism: the primary key, and a foreign key
- An account that owes something is not deleted. Over accounts, invoices, payments, held by partial: `closing` loads the open total and refuses

Side effects: None

Verification: `consumers/ledger/run.sh`: both stores compared, races at the limit with and without the trigger, and an erasure

Source: [docs/design/design.typ#unit-ledger](../docs/design/design.typ#unit-ledger)

Full unit: `nix run github:lostbean/design-layer#context -- docs/design --unit ledger`

<!-- prettier-ignore-end -->
<!-- design-units:end -->
