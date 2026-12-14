#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
compiler=$(realpath "${1:?usage: bash derive/transaction_examples/integration.sh /path/to/exporter-enabled/goose}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$root/derive/transaction_examples/models.goose" "$work/models.goose"
printf 'import goose_wire from "%s";\nimport .models;\n' "$root/goose_wire" > "$work/export.goose"
"$compiler" describe-types "$work/export.goose" --type 'transaction_fixture::Choice..' --type 'transaction_fixture::BorrowedHook' \
  --callable 'transaction_fixture::transactional_value' --callable 'transaction_fixture::read_borrowed' \
  --callable 'transaction_fixture::read_interned_without_context' > "$work/types.json"
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$root/derive/transaction_examples/goose_wire.json" \
  "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/manifest.json"
jq -e '.effects["transaction_fixture::transactional_value"] == "transactional" and (.roots[] | select(.type == "transaction_fixture::Choice..") | .serialize and (.deserialize | not) and (has("decode") | not))' "$work/manifest.json" >/dev/null
hook=$(jq -er '.roots[] | select(.type == "transaction_fixture::BorrowedHook") | .decode_retained' "$work/manifest.json")
{
  printf 'import goose_wire from "%s";\n' "$root/goose_wire"
  printf 'fn decode_borrowed_hook(value: goose_wire_tape::ValueRef, owner: goose_wire_borrowed::RetainedTextOwner&, ws: goose_wire_workspace::DecodeWorkspace&) { return goose_wire_generated::%s(value, owner, ws); }\n' "$hook"
  cat "$root/derive/transaction_examples/check.goose.in"
} > "$work/check.goose"
printf 'not a directory\n' > "$work/io-blocker"
"$compiler" "$work/check.goose" -- "$work/io-blocker/child"
cp "$work/codecs.goose" "$work/accepted-facade.goose"
source_path=$("$compiler" "$root/derive/main.goose" -- --source "$work/codecs.goose")
cp "$source_path" "$work/accepted-source.goose"
jq '.types["transaction_fixture::Choice.."] = {derive:["deserialize"],untagged:true,variants:{First:{fields:{value:{deserialize_with:"transaction_fixture::transactional_value"}}},Second:{fields:{value:{deserialize_with:"transaction_fixture::transactional_value"}}}}}' \
  "$root/derive/transaction_examples/goose_wire.json" > "$work/unsafe-policy.json"
if "$compiler" "$root/derive/main.goose" -- "$work/types.json" "$work/unsafe-policy.json" \
  "$work/codecs.goose" models "$root/goose_wire" "$compiler" > "$work/rejected.stdout" 2> "$work/rejected.stderr"; then
  echo 'autoderive incorrectly speculated an arbitrary transactional field hook' >&2
  exit 1
fi
grep -q 'custom enum decoder with transaction callbacks' "$work/rejected.stderr"
cmp "$work/codecs.goose" "$work/accepted-facade.goose"
cmp "$source_path" "$work/accepted-source.goose"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/still-accepted.json"
cmp "$work/still-accepted.json" "$work/manifest.json"
jq '.types["transaction_fixture::BorrowedHook"].fields.text.deserialize_with = "transaction_fixture::read_interned_without_context"' \
  "$root/derive/transaction_examples/goose_wire.json" > "$work/no-owner-hook-policy.json"
if "$compiler" "$root/derive/main.goose" -- "$work/types.json" "$work/no-owner-hook-policy.json" \
  "$work/codecs.goose" models "$root/goose_wire" "$compiler" > "$work/rejected-hook.stdout" 2> "$work/rejected-hook.stderr"; then
  echo 'native-borrow hook without explicit owner Context was accepted' >&2
  exit 1
fi
grep -q 'native borrowed deserialize hooks require' "$work/rejected-hook.stderr"
cmp "$work/codecs.goose" "$work/accepted-facade.goose"
cmp "$source_path" "$work/accepted-source.goose"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/still-accepted-hook.json"
cmp "$work/still-accepted-hook.json" "$work/manifest.json"
