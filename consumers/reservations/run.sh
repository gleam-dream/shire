#!/usr/bin/env bash
# Run the reservations consumer: memory checks, then PostgreSQL checks
# against a disposable cluster holding two databases (one per
# context), migrated by Cigogne, stopped and deleted on exit.
# Usage: consumers/reservations/run.sh   (needs gleam, erlang, rebar3, initdb, pg_ctl, createdb, psql)
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d /tmp/folio-reservations.XXXXXXXX)
cleanup() {
  if [[ -f "$tmp/db/postmaster.pid" ]]; then
    pg_ctl -D "$tmp/db" -m fast -w stop > /dev/null || return
  fi
  rm -rf -- "$tmp"
}
trap cleanup EXIT
gleam build --warnings-as-errors
gleam format --check src
gleam run -m folio/migration -- check
gleam run -m reservations_memory
gleam run -m reservations_probes
export FOLIO_SOCKET="$tmp"
source ../../scripts/cluster
start_cluster
squirrel . check
# Two services, each with a database of its own. Cigogne applies the whole
# folder of a project, so each is a copy of the migrated database without the
# other's schema.
export PGHOST="$tmp" PGPORT=5432 PGUSER=folio_test
sql() { psql -X -q -A -t -v ON_ERROR_STOP=1 "$@"; }
for service in inventory orders; do createdb -T generate_reservations "$service"; done
sql -d inventory -c 'SET client_min_messages = warning' -c 'DROP SCHEMA orders CASCADE'
sql -d orders -c 'SET client_min_messages = warning' -c 'DROP SCHEMA inventory CASCADE'
for service in inventory orders; do
  createdb -T "$service" "erasure_$service"
  sql -d "erasure_$service" -f ../../scripts/named.sql
done
gleam run -m reservations_postgres
gleam run -m reservations_erasure
# The audit is a query an operator can schedule: it names the SKU, its counter
# and its sum when a writer forgets the counter.
audit() { sql -d inventory -f src/reservations/inventory/sql/audit.sql; }
[[ -z $(audit) ]]
sql -d inventory -c "UPDATE inventory.skus SET taken = taken - 1 WHERE sku = 'A'"
[[ $(audit) == 'A|3|4' ]]
echo "audit: no SKU's counter differed from its holds, and a write past the counter was found"
# Evidence that the database, not luck, arbitrated the races.
echo "server log: $(grep -c 'could not serialize access' "$tmp/log" || true) serialization failures, $(grep -c 'deadlock detected' "$tmp/log" || true) deadlocks, $(grep -c 'duplicate key' "$tmp/log" || true) duplicate-key errors"
