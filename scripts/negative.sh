#!/bin/sh
# The negative proofs: each `docs/negative/<name>.gleam` is code the API
# must refuse to compile, and `docs/negative/<name>.error.txt` holds the
# error the compiler gave for it, as reported here.
#
#   scripts/negative.sh          check that each proof still fails to
#                                compile, with the first lines recorded
#   scripts/negative.sh record   write each proof's error anew
#
# Each proof is built alone, in a scratch project that depends on this
# package by path, beside `account.gleam`, a copy of
# `test/readme_account.gleam`. Run inside the dev shell.
set -eu
root=$(cd "$(dirname "$0")/.." && pwd)
mode=${1:-check}
scratch=$(cd "$(mktemp -d "${TMPDIR:-/tmp}/canton-negative.XXXXXX")" && pwd -P)
trap 'rm -rf "$scratch"' EXIT
cat >"$scratch/gleam.toml" <<TOML
name = "negative"
version = "0.0.0"
target = "erlang"

[dependencies]
canton = { path = "$root" }
gleam_stdlib = ">= 0.70.0 and < 2.0.0"
gleam_time = ">= 1.12.0 and < 2.0.0"
TOML
mkdir -p "$scratch/src"
cp "$root/test/readme_account.gleam" "$scratch/src/account.gleam"
# The account alone must build: a proof fails for its own reason only.
(cd "$scratch" && gleam build >/dev/null 2>&1) || {
  echo "the scratch project does not build without a proof" >&2
  exit 2
}
status=0
for proof in "$root"/docs/negative/*.gleam; do
  name=$(basename "$proof" .gleam)
  cp "$proof" "$scratch/src/proof.gleam"
  if (cd "$scratch" && gleam build >"$scratch/out.txt" 2>&1); then
    echo "COMPILES: $name"
    status=1
  else
    # The errors, without colour, naming the proof by its own path.
    sed -e 's/\x1b\[[0-9;]*m//g' \
      -e "s|$scratch/src/proof.gleam|docs/negative/$name.gleam|g" \
      "$scratch/out.txt" |
      sed -n '/^error/,$p' >"$scratch/error.txt"
    expected="$root/docs/negative/$name.error.txt"
    if [ "$mode" = record ]; then
      cp "$scratch/error.txt" "$expected"
      echo "recorded: $name"
    elif [ -f "$expected" ] && diff -q "$expected" "$scratch/error.txt" >/dev/null; then
      echo "refused as recorded: $name"
    else
      echo "REFUSED OTHERWISE: $name"
      diff "$expected" "$scratch/error.txt" || true
      status=1
    fi
  fi
  rm "$scratch/src/proof.gleam"
done
exit $status
