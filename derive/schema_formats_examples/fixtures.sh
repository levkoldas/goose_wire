#!/usr/bin/env bash
# Optional regeneration with capnp 1.5.0 and flatc 26.12.11.
# Verify: bash fixtures.sh | cmp - fixtures.goose
set -euo pipefail
cd "$(dirname "$0")"
literal() {
  printf 'let %s: const u8[:] = "' "$1"
  od -An -v -tx1 | awk '{for (i=1; i<=NF; i++) printf "\\x%s", $i}'
  printf '";\n'
}
printf 'namespace schema_fixture;\n'
capnp compile -o- row.capnp | literal request
capnp encode row.capnp Row <<< '(delta = -150, active = true, name = "Ada")' | literal message
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
flatc -b --schema -o "$work" row.fbs
literal reflection < "$work/row.bfbs"
