# Reservations

A customer orders several goods at once and gets all of them or none. Two
contexts do this, each with a database of its own, and they meet only in
messages.

| Context | Decides | Workflows |
| --- | --- | --- |
| [`inventory`](src/reservations/inventory.gleam) | What is in stock, and what is held of it | `stock`, `hold` |
| [`orders`](src/reservations/orders.gleam) | Whether all of an order can be had | `order` |

[`bridge.gleam`](src/reservations/bridge.gleam) joins them, and
[`contract.gleam`](src/reservations/contract.gleam) is all that they share.

- The [design](docs/design/design-layer.pdf) draws each context on a page: its
  workflows by key, the states, rules and refusals of each, and how the tables
  join.
- [FRICTION.md](FRICTION.md) has the checks and what was hard.

`scripts/check reservations` runs it, from the root of the repository and in
`nix develop`.

## Change the design

The design is written in [`docs/design`](docs/design/design.typ), a file for each
context. It is kept by hand: a check compares it with itself, and not with the
code. From the root of the repository:

```sh
nix run .#design-units -- consumers/reservations/docs/design consumers/reservations
nix run .#design-render -- consumers/reservations/docs/design consumers/reservations/docs/design/design-layer.pdf
nix run .#design-check -- consumers/reservations/docs/design consumers/reservations
```

The first writes [`AGENTS.md`](src/reservations/AGENTS.md) beside the code, the
second the PDF. CI runs the third, by `nix flake check`.
