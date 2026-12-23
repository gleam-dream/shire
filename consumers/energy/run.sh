#!/usr/bin/env bash
# Run the energy supplier: each package alone, in memory and on PostgreSQL, and
# then the application, whose one database holds the schemas of all three. The
# cluster is disposable: it is stopped and deleted on exit.
# Usage: consumers/energy/run.sh   (needs gleam, erlang, rebar3 and PostgreSQL)
set -euo pipefail
cd "$(dirname "$0")"
source ../../scripts/cluster
disposable
start_cluster

# begin <name> <command>...: run it beside at most two others. `finish` waits for
# all, shows what each has said, and stops if one has failed.
mkdir "$tmp/said"
begun=()
begin() {
  local name=$1
  shift
  while [[ $(jobs -pr | wc -l) -ge 3 ]]; do sleep 0.1; done
  (
    "$@"
    touch "$tmp/said/$name.passed"
  ) > "$tmp/said/$name" 2>&1 < /dev/null &
  begun+=("$name")
}
finish() {
  local name failed=
  wait
  for name in "${begun[@]}"; do
    printf '\n-- %s\n' "$name"
    cat "$tmp/said/$name"
    [[ -f "$tmp/said/$name.passed" ]] || failed="$failed $name"
  done
  begun=()
  if [[ -n "$failed" ]]; then
    echo "energy: failed:$failed" >&2
    exit 1
  fi
}

# A package needs no other one: `squirrel` applies its migrations to a database
# of its own and compares its queries with that.
package() {
  (
    cd "$1"
    gleam build --warnings-as-errors
    gleam format --check src test
    gleam run -m shire/migration -- check
    gleam test
  )
  squirrel "$1" check
  cd "$1"
  DATABASE_URL=$(database_url "generate_$1") gleam run -m "$1_postgres"
}
for package in metering contracts billing; do begin "$package" package "$package"; done
finish

cd supplier
gleam build --warnings-as-errors
gleam format --check src

createdb -h "$tmp" -p 5432 -U shire_test supplier
DATABASE_URL=$(database_url supplier)
export DATABASE_URL
migrate() {
  gleam run -m supplier/migrate -- "$@" > "$tmp/migrate.log" 2>&1 || {
    cat "$tmp/migrate.log" >&2
    exit 1
  }
}
at() { # at <revisions of billing, contracts and metering>
  local found
  found=$(psql -X -q -A -t -h "$tmp" -p 5432 -U shire_test supplier -c "
    SELECT string_agg(right(viewname, 1), ' ' ORDER BY schemaname)
    FROM pg_views WHERE viewname LIKE 'shire\_revision\_%'")
  if [[ "$found" != "$1" ]]; then
    echo "migrations: at '$found' and not at '$1'" >&2
    exit 1
  fi
}
migrate
at "1 1 1"
migrate
at "1 1 1"
# A down undoes the last file of the package that it names. The files of the
# other two are newer.
migrate down contracts
at "1 0 1"
migrate
at "1 1 1"
echo "migrations: three packages in one database, applied twice, one undone and applied again"

# Metering's next release, made as its author would make it, in a copy: a patch,
# and a new migration file.
release() {
  local next="$tmp/next/consumers/energy" package
  mkdir -p "$next"
  cp -R ../../../src ../../../gleam.toml "$tmp/next"
  for package in metering contracts billing supplier; do
    mkdir -p "$next/$package/build"
    cp -R ../$package/{gleam.toml,manifest.toml,src} "$next/$package"
    cp -Rp ../$package/build/packages "$next/$package/build"
  done
  cp -R ../metering/{priv,test} "$next/metering"
  cp -R ../contracts/priv "$next/contracts"
  cp -R ../billing/priv "$next/billing"
  patch -s -p1 -d "$next/metering" < ../metering_2.patch
  (
    cd "$next/metering"
    gleam run -m shire/migration -- metering 2
    gleam run -m shire/migration -- check
    gleam format --check src test
    gleam test
  )
  gleam run -m release_postgres -- leave
  (
    cd "$next/supplier"
    gleam build --warnings-as-errors
    gleam run -m release_postgres -- ask
    migrate
  )
  gleam run -m release_postgres -- refused
  cd "$next/supplier"
  gleam run -m release_postgres -- take
}

# Each in a migrated database of its own: what goes right, then what goes wrong.
psql -X -q -h "$tmp" -p 5432 -U shire_test supplier -f ../../../scripts/named.sql
topics="simulate grid scenarios races listener late_listener crash overview audit erasure"
for topic in $topics release; do
  createdb -h "$tmp" -p 5432 -U shire_test -T supplier "$topic"
done
at_database() { # at_database <name> <command>...
  DATABASE_URL=$(database_url "$1")
  "${@:2}"
}
begin memory gleam run -m supplier_memory
begin explore gleam run -m explore_memory
begin release at_database release release
for topic in $topics; do
  begin "$topic" at_database "$topic" gleam run -m "${topic}_postgres"
done
begin supplier at_database supplier gleam run -m supplier_postgres
finish

# A statement that is stopped for its time is tried again, and no program above
# would notice.
if grep -E '57014|canceling statement' "$tmp/log"; then
  echo "PostgreSQL stopped the statements above" >&2
  exit 1
fi
