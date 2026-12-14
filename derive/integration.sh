#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
compiler=${1:?usage: derive/integration.sh /path/to/exporter-enabled/goose}
compiler=$(realpath "$compiler")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$root/derive/examples/models.goose" "$work/models.goose"
printf 'import goose_wire from "%s";\nimport .models;\n' "$root/goose_wire" > "$work/model_export.goose"
"$compiler" describe-types "$work/model_export.goose" \
  --type 'derive_fixture::Record' --type 'derive_fixture::Event..' --type 'derive_fixture::Link' \
  --type 'derive_fixture::Profile' --type 'derive_fixture::BorrowedName' \
  --type 'derive_fixture::Scalar..' --type 'derive_fixture::Overlap..' \
  --type 'derive_fixture::Container' --callable 'derive_fixture::container_default' \
  --type 'derive_fixture::FlatOuter' --type 'derive_fixture::FlatShared' --type 'derive_fixture::FlatTwoMaps' \
  --type 'derive_fixture::Internal..' --type 'derive_fixture::Adjacent..' --type 'derive_fixture::Untagged..' \
  --type 'derive_fixture::PresenceCase' --type 'derive_fixture::Borrowed' --type 'derive_fixture::PathCase' --type 'derive_fixture::BorrowedBytes' \
  --type 'derive_fixture::BorrowedLength' --callable 'derive_fixture::borrowed_length' \
  --type 'derive_fixture::BorrowedChoice..' > "$work/types.json"
"$compiler" "$root/derive/derive_test.goose"
"$compiler" "$root/derive/diagnostics_test.goose"
"$compiler" "$root/derive/hash_test.goose"
"$compiler" "$root/derive/validation_test.goose"
python3 "$root/derive/source_identity_inventory_test.py" "$compiler"
"$compiler" "$root/derive/builtin_test.goose"
"$compiler" "$root/derive/borrowed_test.goose"
"$compiler" "$root/derive/construction_test.goose"
"$compiler" "$root/derive/enums_test.goose"
"$compiler" "$root/derive/source_map_test.goose"
"$compiler" "$root/derive/publication_test.goose"
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$root/derive/examples/goose_wire.json" \
  "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --check "$work/types.json" "$root/derive/examples/goose_wire.json" \
  "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/manifest.json"
generated_source=$("$compiler" "$root/derive/main.goose" -- --source "$work/codecs.goose")
cp "$work/codecs.goose" "$work/original-facade.goose"
cp "$generated_source" "$work/original-source.goose"
cp "$work/manifest.json" "$work/original-manifest.json"
if "$compiler" "$root/derive/main.goose" -- "$work/types.json" "$root/derive/examples/goose_wire.json" "$work/codecs.goose" models "$root/goose_wire" "$work/missing-compiler"; then
  echo 'missing formatter unexpectedly replaced generation' >&2
  exit 1
fi
cmp "$work/codecs.goose" "$work/original-facade.goose"
cmp "$generated_source" "$work/original-source.goose"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/manifest.json"
cmp "$work/manifest.json" "$work/original-manifest.json"
decode_record=$(jq -er '.roots[] | select(.type == "derive_fixture::Record") | .decode' "$work/manifest.json")
decode_event=$(jq -er '.roots[] | select(.type == "derive_fixture::Event..") | .decode' "$work/manifest.json")
descriptor_record=$(jq -er '.roots[] | select(.type == "derive_fixture::Record") | .descriptor' "$work/manifest.json")
jq -e '.roots[] | select(.type == "derive_fixture::BorrowedLength") | .decode_requires_borrow_context == true and .result_contains_native_borrows == false' "$work/manifest.json" >/dev/null
jq -e '.roots[] | select(.type == "derive_fixture::BorrowedName") | .decode_requires_borrow_context and .result_contains_native_borrows' "$work/manifest.json" >/dev/null
profile=$(jq -er '.roots[] | select(.type == "derive_fixture::Profile")' "$work/manifest.json")
{
  printf 'import goose_wire from "%s";\n' "$root/goose_wire"
  printf 'fn decode_record(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) { assert(goose_wire_workspace::reset(ws)); return goose_wire_generated::%s(value, ws); }\n' "$decode_record"
  printf 'fn decode_event(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) { assert(goose_wire_workspace::reset(ws)); return goose_wire_generated::%s(value, ws); }\n' "$decode_event"
  printf 'fn descriptor_record() -> u32 { return goose_wire_generated::%s(); }\n' "$descriptor_record"
  printf 'fn worked_profile() { profile_examples<goose_wire_generated::%s>(goose_wire_generated::%s(), goose_wire_generated::%s); }\n' \
    "$(jq -er .outcome <<< "$profile")" "$(jq -er .descriptor <<< "$profile")" "$(jq -er .decode <<< "$profile")"
  for entry in Container FlatOuter FlatShared FlatTwoMaps 'Internal..' 'Adjacent..' 'Untagged..' PresenceCase Borrowed BorrowedBytes 'Scalar..' 'Overlap..'; do
    function_name=${entry%..}
    decoder=$(jq -er --arg name "derive_fixture::$entry" '.roots[] | select(.type == $name) | .decode' "$work/manifest.json")
    printf 'fn decode_%s(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) { assert(goose_wire_workspace::reset(ws)); return goose_wire_generated::%s(value, ws); }\n' "$function_name" "$decoder"
  done
  for entry in Borrowed BorrowedName BorrowedLength BorrowedBytes 'BorrowedChoice..'; do
    function_name=${entry%..}
    decoder=$(jq -er --arg name "derive_fixture::$entry" '.roots[] | select(.type == $name) | .decode_borrowed' "$work/manifest.json")
    retained=$(jq -er --arg name "derive_fixture::$entry" '.roots[] | select(.type == $name) | .decode_retained' "$work/manifest.json")
    printf 'fn decode_borrowed_%s(value: goose_wire_tape::ValueRef, lease: goose_wire_raw::InputLease&, owner: goose_wire_borrowed::RetainedTextOwner&, ws: goose_wire_workspace::DecodeWorkspace&) { assert(goose_wire_workspace::reset(ws)); return goose_wire_generated::%s(value, lease, owner, ws); }\n' "$function_name" "$decoder"
    printf 'fn decode_retained_%s(value: goose_wire_tape::ValueRef, owner: goose_wire_borrowed::RetainedTextOwner&, ws: goose_wire_workspace::DecodeWorkspace&) { assert(goose_wire_workspace::reset(ws)); return goose_wire_generated::%s(value, owner, ws); }\n' "$function_name" "$retained"
  done
  cat "$root/derive/examples/check.goose.in"
} > "$work/check.goose"
"$compiler" "$work/check.goose"
printf '\n' >> "$work/codecs.goose"
if "$compiler" "$root/derive/main.goose" -- --check "$work/types.json" "$root/derive/examples/goose_wire.json" \
    "$work/codecs.goose" models "$root/goose_wire" "$compiler"; then
  echo 'stale generation unexpectedly passed' >&2
  exit 1
fi
mv "$work/original-facade.goose" "$work/codecs.goose"
mkdir "$work/staged"
cp "$work/models.goose" "$work/staged/models.goose"
jq '.types["derive_fixture::Record"].fields.display_name.rename = "atomicName"' "$root/derive/examples/goose_wire.json" > "$work/changed.json"
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$work/changed.json" "$work/staged/codecs.goose" models "$root/goose_wire" "$compiler"
staged_source=$("$compiler" "$root/derive/main.goose" -- --source "$work/staged/codecs.goose")
generation=$(basename "$(dirname "$staged_source")")
mkdir -p "$work/_goose_wire_generated/$generation/manifest.json"
cp "$work/codecs.goose" "$work/original-facade.goose"
if "$compiler" "$root/derive/main.goose" -- "$work/types.json" "$work/changed.json" "$work/codecs.goose" models "$root/goose_wire" "$compiler"; then
  echo 'blocked immutable manifest unexpectedly published facade' >&2
  exit 1
fi
cmp "$work/codecs.goose" "$work/original-facade.goose"
cmp "$generated_source" "$work/original-source.goose"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/manifest.json"
cmp "$work/manifest.json" "$work/original-manifest.json"
for rule in \
  '.types["derive_fixture::Record"].fields.unknown = {}' \
  '.types["derive_fixture::Record"].fields.display_name.alias = ["id"]' \
  '.types["derive_fixture::Record"].fields.display_name.rename = "id"' \
  '.types["derive_fixture::Record"].fields.id.skip_serializing_if = "bad(); injected()"' \
  '.types["derive_fixture::Record"].transparent = true' \
  '.types["derive_fixture::Record"].default = false'; do
  jq "$rule" "$root/derive/examples/goose_wire.json" > "$work/rejected.json"
  if "$compiler" "$root/derive/main.goose" -- "$work/types.json" "$work/rejected.json" \
      "$work/rejected.goose" models "$root/goose_wire" "$compiler"; then
    echo "invalid policy unexpectedly generated: $rule" >&2
    exit 1
  fi
  test ! -e "$work/rejected.goose"
done
bash "$root/derive/policy_examples/integration.sh" "$compiler"
bash "$root/derive/policy_contract_examples/integration.sh" "$compiler"
bash "$root/derive/wide_examples/integration.sh" "$compiler"
bash "$root/derive/capture_integration.sh" "$compiler"
bash "$root/derive/final_policy_examples/integration.sh" "$compiler"
bash "$root/derive/struct_tag_examples/integration.sh" "$compiler"
bash "$root/derive/flatten_enum_examples/integration.sh" "$compiler"
bash "$root/derive/partition_examples/integration.sh" "$compiler"
bash "$root/derive/traversal_examples/integration.sh" "$compiler"
bash "$root/derive/transaction_examples/integration.sh" "$compiler"
