#!/usr/bin/env bash
# A private PostgreSQL cluster for the Postgres tests, kept inside this
# checkout (in .test-db/, git-ignored) and reachable only on 127.0.0.1.
#
#   scripts/test-db.sh start    create the cluster if needed, start it, and
#                               create a fresh test database
#   scripts/test-db.sh stop     stop it
#   scripts/test-db.sh status   say whether it runs
#
# Port: CANTON_TEST_PGPORT, 54421 by default. The tests read the same
# variable. Run from inside the dev shell (`nix develop`).
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
dir="$root/.test-db"
data="$dir/data"
port="${CANTON_TEST_PGPORT:-54421}"
user=canton
database=canton_test

running() {
  pg_ctl -D "$data" status >/dev/null 2>&1
}

case "${1:-}" in
start)
  if [[ ! -d "$data" ]]; then
    mkdir -p "$dir"
    initdb -D "$data" --username="$user" --auth-local=trust --auth-host=trust \
      --encoding=UTF8 --locale=C >/dev/null
  fi
  if ! running; then
    if pg_isready -h 127.0.0.1 -p "$port" >/dev/null 2>&1; then
      echo "port $port is taken by another server; set CANTON_TEST_PGPORT" >&2
      exit 1
    fi
    pg_ctl -D "$data" -l "$dir/postgres.log" -w start \
      -o "-h 127.0.0.1 -p $port -k $dir -c max_connections=200" >/dev/null
  fi
  # A fresh database each start: what one run left behind never meets the next.
  PGOPTIONS="-c client_min_messages=warning" dropdb -h 127.0.0.1 -p "$port" -U "$user" --if-exists "$database"
  createdb -h 127.0.0.1 -p "$port" -U "$user" "$database"
  for role in canton_a canton_b; do
    psql -h 127.0.0.1 -p "$port" -U "$user" -d "$database" -v ON_ERROR_STOP=1 -q \
      -c "DO \$\$ BEGIN CREATE ROLE $role LOGIN; EXCEPTION WHEN duplicate_object THEN NULL; END \$\$"
  done
  echo "test database running on 127.0.0.1:$port"
  ;;
stop)
  if running; then
    pg_ctl -D "$data" -m fast -w stop >/dev/null
  fi
  echo "test database stopped"
  ;;
status)
  if running; then echo "running on 127.0.0.1:$port"; else echo "stopped"; fi
  ;;
*)
  echo "usage: $0 start|stop|status" >&2
  exit 2
  ;;
esac
