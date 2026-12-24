# Context map

- [Inventory](design/inventory/CONTEXT.typ): what is in stock, and what is held
  of it.
- [Orders](design/orders/CONTEXT.typ): what a customer ordered, and whether all
  of it can be had.

## Relationships

Orders is the customer of inventory, the supplier. Inventory publishes its
commands, answers and refusals in
[`contract.gleam`](../src/reservations/contract.gleam), and does not know who
asks. [`bridge.gleam`](../src/reservations/bridge.gleam) puts its answers into the
words of orders.
