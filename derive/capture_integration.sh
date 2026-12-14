#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
compiler=$(realpath "${1:?usage: bash derive/capture_integration.sh /path/to/exporter-enabled/goose}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$root/derive/examples/capture_models.goose" "$work/models.goose"
printf 'import goose_wire from "%s";\nimport .models;\n' "$root/goose_wire" > "$work/model_export.goose"
"$compiler" describe-types "$work/model_export.goose" \
  --type 'capture_fixture::Owned' --type 'capture_fixture::Borrowed' \
  --type 'capture_fixture::Roundtrip' --type 'capture_fixture::Shared' \
  --type 'capture_fixture::Nested' --type 'capture_fixture::Tagged..' \
  --type 'capture_fixture::External..' \
  --type 'goose_wire_capture::OwnedMembers' --type 'goose_wire_capture::BorrowedMembers' \
  --callable 'capture_fixture::omit_zero' > "$work/types.json"
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$root/derive/examples/capture_goose_wire.json" \
  "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/manifest.json"
jq -e '.roots[] | select(.type == "capture_fixture::Borrowed") | .decode_requires_borrow_context == true and .result_contains_native_borrows == true' "$work/manifest.json" >/dev/null
{
  printf 'import goose_wire from "%s";\n' "$root/goose_wire"
  for entry in Owned Roundtrip Shared Nested 'Tagged..' 'External..'; do
    name=${entry%..}
    decoder=$(jq -er --arg name "capture_fixture::$entry" '.roots[] | select(.type == $name) | .decode' "$work/manifest.json")
    printf 'fn decode_%s(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) { assert(goose_wire_workspace::reset(ws)); return goose_wire_generated::%s(value, ws); }\n' "$name" "$decoder"
  done
  decoder=$(jq -er '.roots[] | select(.type == "goose_wire_capture::OwnedMembers") | .decode' "$work/manifest.json")
  printf 'fn decode_Members(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) { assert(goose_wire_workspace::reset(ws)); return goose_wire_generated::%s(value, ws); }\n' "$decoder"
  descriptor=$(jq -er '.roots[] | select(.type == "capture_fixture::Roundtrip") | .descriptor' "$work/manifest.json")
  printf 'fn descriptor_Roundtrip() -> u32 { return goose_wire_generated::%s(); }\n' "$descriptor"
  decoder=$(jq -er '.roots[] | select(.type == "capture_fixture::Borrowed") | .decode_borrowed' "$work/manifest.json")
  printf 'fn decode_borrowed_Borrowed(value: goose_wire_tape::ValueRef, lease: goose_wire_raw::InputLease&, owner: goose_wire_borrowed::RetainedTextOwner&, ws: goose_wire_workspace::DecodeWorkspace&) { assert(goose_wire_workspace::reset(ws)); return goose_wire_generated::%s(value, lease, owner, ws); }\n' "$decoder"
  cat "$root/derive/examples/capture_check.goose.in"
} > "$work/check.goose"
"$compiler" "$work/check.goose"
for rule in \
  '.types["capture_fixture::Owned"].fields.extras.flatten = true' \
  '.types["capture_fixture::Owned"].fields.extras = {"capture": false, "flatten": true}' \
  '.types["capture_fixture::Owned"].fields.extras.rename = "other"' \
  '.types["capture_fixture::Owned"].fields.id.capture = true' \
  '.types["capture_fixture::Owned"].deny_unknown_fields = true' \
  '.formats = ["postcard"]'; do
  jq "$rule" "$root/derive/examples/capture_goose_wire.json" > "$work/rejected.json"
  if "$compiler" "$root/derive/main.goose" -- "$work/types.json" "$work/rejected.json" \
      "$work/rejected.goose" models "$root/goose_wire" "$compiler"; then
    echo "invalid capture mapping unexpectedly generated: $rule" >&2
    exit 1
  fi
  test ! -e "$work/rejected.goose"
done
for rule in \
  '.types["capture_fixture::Detail"].fields.known.rename = "id"' \
  '.types["capture_fixture::Detail"].fields.known.alias = ["id"]'; do
  jq "$rule" "$root/derive/examples/capture_goose_wire.json" > "$work/conflict.json"
  if "$compiler" "$root/derive/main.goose" -- "$work/types.json" "$work/conflict.json" \
      "$work/conflict.goose" models "$root/goose_wire" "$compiler" > "$work/conflict.log" 2>&1; then
    echo "flattened name conflict unexpectedly generated: $rule" >&2
    exit 1
  fi
  grep -Eq 'first: .*::id; native .*models.goose:[0-9]+:[0-9]+' "$work/conflict.log"
  grep -Eq 'second: .*::known; native .*models.goose:[0-9]+:[0-9]+' "$work/conflict.log"
  grep -Eq 'policy .*conflict.json:[0-9]+:[0-9]+ bytes [0-9]+\.\.[0-9]+' "$work/conflict.log"
  test ! -e "$work/conflict.goose"
done
printf '%s\n' 'native explicit unknown-member capture integration passed'
