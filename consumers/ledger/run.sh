#!/usr/bin/env bash
# Run the ledger consumer: memory checks, then PostgreSQL checks against a
# disposable cluster that is stopped and deleted on exit.
# Usage: consumers/ledger/run.sh   (needs gleam, erlang, rebar3, initdb, pg_ctl, createdb, psql)
set -euo pipefail
cd "$(dirname "$0")"
tmp=$(mktemp -d /tmp/folio-ledger.XXXXXXXX)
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
gleam run -m ledger_memory
gleam run -m ledger_probes
export FOLIO_SOCKET="$tmp"
source ../../scripts/cluster
start_cluster
squirrel . check
# That database holds what the migrations make. Take them all down and apply
# them again, and run the checks on a copy.
(
  export DATABASE_URL="postgres://folio_test:$(cat "$tmp/password")@127.0.0.1:$port/generate_ledger"
  gleam run -m cigogne down --count 2
  gleam run -m cigogne all
)
createdb -h "$tmp" -p 5432 -U folio_test -T generate_ledger ledger
gleam run -m ledger_postgres
# The audit as an operator schedules it. The control's accounts are in it.
psql -X -v ON_ERROR_STOP=1 -h "$tmp" -p 5432 -U folio_test -d ledger -f src/ledger/sql/over_limit.sql
# Evidence that the database, not luck, arbitrated the races.
echo "server log: $(grep -c 'could not serialize access' "$tmp/log" || true) serialization failures, $(grep -c 'deadlock detected' "$tmp/log" || true) deadlocks, $(grep -c 'duplicate key' "$tmp/log" || true) duplicate-key errors"
