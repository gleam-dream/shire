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
  gleam run -m cigogne down --count 3
  gleam run -m cigogne all
)
export PGHOST="$tmp" PGPORT=5432 PGUSER=folio_test
sql() { psql -X -q -A -t -v ON_ERROR_STOP=1 "$@"; }
cigogne() { DATABASE_URL="postgres://folio_test:$(cat "$tmp/password")@127.0.0.1:$port/$1" gleam run -m cigogne "${@:2}"; }
# The file that protects the credit limit, over accounts that are there. It
# counts what they owe, and fails whole if one is over its limit.
createdb -T generate_ledger used
cigogne used down --count 1
sql -d used \
  -c "INSERT INTO ledger.accounts VALUES ('a', 500, 0), ('b', 100, 0), ('none', 0, 0)" \
  -c "INSERT INTO ledger.invoices VALUES
    ('a', '1', 300, 100, 0, 'open', 'current'), ('a', '2', 50, 0, 0, 'open', 'overdue'),
    ('a', '3', 900, 900, 0, 'paid', 'current'), ('a', '4', 900, 0, 0, 'cancelled', 'current'),
    ('b', '1', 101, 0, 0, 'open', 'current')"
if cigogne used all; then exit 1; fi
[[ $(sql -d used -c "SELECT to_regprocedure('ledger.keep_open_total()') IS NULL") == t ]]
sql -d used -c "UPDATE ledger.accounts SET limit_cents = 101 WHERE id = 'b'"
cigogne used all
[[ $(sql -d used -c 'SELECT id, open_cents FROM ledger.accounts ORDER BY id' | xargs) == 'a|250 b|101 none|0' ]]
echo "migration: refused an account over its limit, and then counted what the accounts owe"
# The controls run without that file.
createdb -T generate_ledger ledger
createdb -T generate_ledger unprotected
cigogne unprotected down --count 1
gleam run -m ledger_postgres
# The audit as an operator schedules it. The controls' accounts are in it.
[[ -z $(sql -d ledger -f src/ledger/sql/over_limit.sql) ]]
psql -X -v ON_ERROR_STOP=1 -d unprotected -f src/ledger/sql/over_limit.sql
# Evidence that the database, not luck, arbitrated the races.
echo "server log: $(grep -c 'could not serialize access' "$tmp/log" || true) serialization failures, $(grep -c 'deadlock detected' "$tmp/log" || true) deadlocks, $(grep -c 'duplicate key' "$tmp/log" || true) duplicate-key errors"
