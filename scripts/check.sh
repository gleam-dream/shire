#!/usr/bin/env bash
# Every check of the three packages, as CI runs them: the format, a build
# with warnings as errors and the tests of the core, of the conformance
# package in `conformance/` and of the Postgres package in `postgres/`, on a
# test database started here and stopped on exit, then the negative proofs.
# Run inside the dev shell (`nix develop`).
set -euo pipefail
root="$(cd "$(dirname "$0")/.." && pwd)"
export SHIRE_REQUIRE_POSTGRES=1

for package in . conformance postgres; do
  (cd "$root/$package" && gleam format --check src test)
done
gleam format --check "$root/docs/negative"

(cd "$root" && gleam build --warnings-as-errors && gleam test)
(cd "$root/conformance" && gleam build --warnings-as-errors && gleam test)

bash "$root/postgres/scripts/test-db.sh" start
trap 'bash "$root/postgres/scripts/test-db.sh" stop' EXIT
(cd "$root/postgres" && gleam build --warnings-as-errors && gleam test)

sh "$root/scripts/negative.sh"
