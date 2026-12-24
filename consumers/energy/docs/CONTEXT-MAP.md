# Context map

- [Metering](design/metering/CONTEXT.typ): what a household used, and what its
  meter can do.
- [Contracts](design/contracts/CONTEXT.typ): which tariff a household has, and
  how it changes.
- [Billing](design/billing/CONTEXT.typ): what a household owes.

## Relationships

The contexts are peers. None imports another: the application puts what one says
into the words of the other, in
[`links.gleam`](../supplier/src/supplier/links.gleam).
