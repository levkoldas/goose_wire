#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
compiler=$(realpath "${1:?usage: integration.sh /path/to/exporter-enabled/goose}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$root/derive/policy_contract_examples/models.goose" "$work/models.goose"
printf 'import goose_wire from "%s/goose_wire";\nimport .models;\n' "$root" > "$work/export.goose"
args=(describe-types "$work/export.goose")
for type in Directional RenamedFields Skips Transparent Custom UnicodeNames UnicodeInternal UnicodeAdjacent; do
  args+=(--type "policy_contract_fixture::$type")
done
args+=(--type u16)
for callable in paired_encode paired_decode decode_even; do
  args+=(--callable "policy_contract_fixture::$callable")
done
"$compiler" "${args[@]}" > "$work/types.json"
policy="$root/derive/policy_contract_examples/goose_wire.json"
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$policy" "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --check "$work/types.json" "$policy" "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/manifest.json"
{
  printf 'import goose_wire from "%s/goose_wire";\n' "$root"
  for type in Directional RenamedFields Skips Transparent Custom UnicodeNames UnicodeInternal UnicodeAdjacent; do
    decode=$(jq -er --arg name "policy_contract_fixture::$type" '.roots[] | select(.type == $name) | .decode' "$work/manifest.json")
    printf 'fn decode_%s(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) { assert(goose_wire_workspace::reset(ws)); return goose_wire_generated::%s(value, ws); }\n' "$type" "$decode"
  done
  descriptor=$(jq -er '.roots[] | select(.type == "policy_contract_fixture::Transparent") | .descriptor' "$work/manifest.json")
  printf 'fn descriptor_Transparent() -> u32 { return goose_wire_generated::%s(); }\n' "$descriptor"
  cat "$root/derive/policy_contract_examples/check.goose.in"
} > "$work/check.goose"
"$compiler" "$work/check.goose"
cp "$work/codecs.goose" "$work/before.goose"
for case in transparent conflicting_codec missing_adapter rename_type; do
  case "$case" in
    transparent)
      rule='.types["policy_contract_fixture::Skips"].transparent = true'
      diagnostic='transparent requires exactly one effective field in each direction'
      ;;
    conflicting_codec)
      rule='.types["policy_contract_fixture::Custom"].fields.paired.deserialize_with = "policy_contract_fixture::decode_even"'
      diagnostic='with conflicts with directional replacement codecs'
      ;;
    missing_adapter)
      rule='.types["policy_contract_fixture::Custom"].fields.paired.with = "policy_contract_fixture::missing"'
      diagnostic='with requires a declared qualified adapter registration'
      ;;
    rename_type)
      rule='.types["policy_contract_fixture::Directional"].fields.value.rename.serialize = true'
      diagnostic='goose_wire policy has the wrong JSON value type'
      ;;
  esac
  jq "$rule" "$policy" > "$work/rejected.json"
  if "$compiler" "$root/derive/main.goose" -- "$work/types.json" "$work/rejected.json" "$work/codecs.goose" models "$root/goose_wire" "$compiler" > "$work/rejected.log" 2>&1; then
    printf 'invalid policy contract generated: %s\n' "$case" >&2
    exit 1
  fi
  grep -Fq "$diagnostic" "$work/rejected.log"
  cmp "$work/codecs.goose" "$work/before.goose"
done
printf 'native policy contract examples complete\n'
