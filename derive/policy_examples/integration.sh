#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
compiler=$(realpath "${1:?usage: integration.sh /path/to/goose}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$root/derive/policy_examples/models.goose" "$work/models.goose"
cp -R "$root/goose_wire" "$work/runtime"
mv "$work/runtime/goose_wire.goose" "$work/runtime/framework.goose"
printf 'import framework from "%s";\nimport .models;\n' "$work/runtime" > "$work/export.goose"
"$compiler" describe-types "$work/export.goose" --type 'derive_policy_fixture::Item' > "$work/types.json"
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$root/derive/policy_examples/goose_wire.json" "$work/codecs.goose" models "$work/runtime" "$compiler"
"$compiler" "$root/derive/main.goose" -- --check "$work/types.json" "$root/derive/policy_examples/goose_wire.json" "$work/codecs.goose" models "$work/runtime" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/manifest.json"
jq -e '.runtime_crate == "framework" and (.source_map | length > 0)' "$work/manifest.json" >/dev/null
decode=$(jq -er '.roots[] | select(.type == "derive_policy_fixture::Item") | .decode' "$work/manifest.json")
{
  printf 'import std;\nimport framework from "%s";\nimport framework.json_format;\nimport framework.direct_json;\nimport .models;\nimport .codecs;\n' "$work/runtime"
  printf 'fn decode_fixture(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) { assert(goose_wire_workspace::reset(ws)); return goose_wire_generated::%s(value, ws); }\n' "$decode"
  cat "$root/derive/policy_examples/check.goose.in"
} > "$work/check.goose"
"$compiler" "$work/check.goose"
for rule in '.types["derive_policy_fixture::Item"].bound.deserialize = ["not_an_exported_type"]' '.types["derive_policy_fixture::Item"].crate = ".relative"' '.types["derive_policy_fixture::Item"].expecting = 7'; do
  jq "$rule" "$root/derive/policy_examples/goose_wire.json" > "$work/rejected.json"
  cp "$work/codecs.goose" "$work/before.goose"
  if "$compiler" "$root/derive/main.goose" -- "$work/types.json" "$work/rejected.json" "$work/codecs.goose" models "$work/runtime" "$compiler"; then
    echo "invalid policy unexpectedly generated: $rule" >&2
    exit 1
  fi
  cmp "$work/codecs.goose" "$work/before.goose"
done
