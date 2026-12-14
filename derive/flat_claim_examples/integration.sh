#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
compiler=$(realpath "${1:?usage: bash derive/flat_claim_examples/integration.sh /path/to/exporter-enabled/goose}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$root/derive/flat_claim_examples/models.goose" "$work/models.goose"
printf 'import goose_wire from "%s";\nimport .models;\n' "$root/goose_wire" > "$work/export.goose"
"$compiler" describe-types "$work/export.goose" \
  --type 'flat_claim_fixture::Shared' --type 'flat_claim_fixture::Captured' \
  --type 'flat_claim_fixture::Borrowed' --type 'flat_claim_fixture::Nested' > "$work/types.json"
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$root/derive/flat_claim_examples/goose_wire.json" \
  "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/manifest.json"
{
  printf 'import goose_wire from "%s";\n' "$root/goose_wire"
  for type in Shared Captured Nested; do
    decoder=$(jq -er --arg name "flat_claim_fixture::$type" '.roots[] | select(.type == $name) | .decode' "$work/manifest.json")
    printf 'fn decode_%s(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) { return goose_wire_generated::%s(value, ws); }\n' "$type" "$decoder"
  done
  decoder=$(jq -er '.roots[] | select(.type == "flat_claim_fixture::Borrowed") | .decode_borrowed' "$work/manifest.json")
  printf 'fn decode_Borrowed(value: goose_wire_tape::ValueRef, lease: goose_wire_raw::InputLease&, owner: goose_wire_borrowed::RetainedTextOwner&, ws: goose_wire_workspace::DecodeWorkspace&) { return goose_wire_generated::%s(value, lease, owner, ws); }\n' "$decoder"
  cat "$root/derive/flat_claim_examples/check.goose.in"
} > "$work/check.goose"
"$compiler" "$work/check.goose"
printf '%s\n' 'native ordered flat bags and packed claim masks passed'
