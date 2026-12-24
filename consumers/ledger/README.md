# Ledger

A company's customers have accounts with a credit limit. The ledger issues
invoices to them, records what they pay, and follows up what is late. It is one
context, rooted on the account, whose six workflows write three tables. One rule
spans them: an account never owes more than its limit.

- The [design](docs/design/design-layer.pdf) draws the context on a page: its
  workflows by key, the rules and refusals of each, and how the tables join.
- [FRICTION.md](FRICTION.md) has the files, the checks, and what was hard.
- The rules are in [`ledger.gleam`](src/ledger.gleam) and
  [`policy.gleam`](src/ledger/policy.gleam).

`scripts/check ledger` runs it, from the root of the repository and in
`nix develop`.

## Change the design

The design is written in [`docs/design`](docs/design/design.typ). It is kept by
hand: a check compares it with itself, and not with the code. From the root of
the repository:

```sh
nix run .#design-units -- consumers/ledger/docs/design consumers/ledger
nix run .#design-render -- consumers/ledger/docs/design consumers/ledger/docs/design/design-layer.pdf
nix run .#design-check -- consumers/ledger/docs/design consumers/ledger
```

The first writes [`src/AGENTS.md`](src/AGENTS.md), the second the PDF. CI runs
the third, by `nix flake check`.
