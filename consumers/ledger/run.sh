#!/usr/bin/env bash
# Run the ledger consumer: memory checks, then PostgreSQL checks against a
# disposable, socket-only cluster that is stopped and deleted on exit.
# Usage: consumers/ledger/run.sh   (needs gleam, erlang, rebar3, initdb, pg_ctl)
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
gleam run -m ledger_memory
gleam run -m ledger_probes
export FOLIO_SOCKET="$tmp"
initdb -D "$tmp/db" -U folio_test --encoding=UTF8 --locale=C --auth-local=trust --auth-host=reject >/dev/null
pg_ctl -D "$tmp/db" -l "$tmp/log" -w start -o "-k $tmp -p 5432 -c listen_addresses=''" >/dev/null
gleam run -m ledger_postgres
# Evidence that the database, not luck, arbitrated the races.
echo "server log: $(grep -c 'could not serialize access' "$tmp/log" || true) serialization failures, $(grep -c 'deadlock detected' "$tmp/log" || true) deadlocks, $(grep -c 'duplicate key' "$tmp/log" || true) duplicate-key errors"
