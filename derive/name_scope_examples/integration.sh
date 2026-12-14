#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
compiler=$(realpath "${1:?usage: bash derive/name_scope_examples/integration.sh /path/to/exporter-enabled/goose}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$root/derive/name_scope_examples/models.goose" "$work/models.goose"
printf 'import goose_wire from "%s";\nimport .models;\n' "$root/goose_wire" > "$work/export.goose"
"$compiler" describe-types "$work/export.goose" --type 'name_scope_fixture::Strict' --type 'name_scope_fixture::Captured' > "$work/types.json"
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$root/derive/name_scope_examples/goose_wire.json" "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/manifest.json"
matcher=$(jq -er '.types[] | select(.type == "name_scope_fixture::Strict") | .shapes[0].lookup.matcher | strings' "$work/manifest.json")
{
  printf 'import goose_wire from "%s";\n' "$root/goose_wire"
  printf 'fn match_known(key: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> u32 { return %s(key, ws); }\n' "$matcher"
  for type in Strict Captured; do
    decode=$(jq -er --arg type "name_scope_fixture::$type" '.roots[] | select(.type == $type) | .decode' "$work/manifest.json")
    printf 'fn decode_%s(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) { return goose_wire_generated::%s(value, ws); }\n' "$type" "$decode"
  done
  cat "$root/derive/name_scope_examples/check.goose.in"
} > "$work/check.goose"
"$compiler" "$work/check.goose"
