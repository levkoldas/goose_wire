#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
compiler=$(realpath "${1:?usage: bash derive/sorted_name_examples/integration.sh /path/to/exporter-enabled/goose}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$root/derive/sorted_name_examples/models.goose" "$work/models.goose"
printf 'import goose_wire from "%s";\nimport .models;\n' "$root/goose_wire" > "$work/export.goose"
"$compiler" describe-types "$work/export.goose" \
  --type 'sorted_name_fixture::Record' --type '(sorted_name_fixture::Record)[u32]' \
  --callable 'sorted_name_fixture::read_a' > "$work/types.json"
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$root/derive/sorted_name_examples/goose_wire.json" \
  "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/manifest.json"
api() {
  jq -er --arg type "$1" --argjson path "$2" '.roots[] | select(.type == $type) | getpath($path) | strings' "$work/manifest.json"
}
state=$(api 'sorted_name_fixture::Record' '["decode_state"]')
begin=$(api 'sorted_name_fixture::Record' '["decode_formats","json","begin"]')
feed=$(api 'sorted_name_fixture::Record' '["decode_formats","json","feed"]')
items_feed=$(api '(sorted_name_fixture::Record)[u32]' '["json_items","feed"]')
jq -e '.roots[] | select(.type == "(sorted_name_fixture::Record)[u32]") | .json_items.prefix_commit == true' "$work/manifest.json" >/dev/null
template=$(< "$root/derive/sorted_name_examples/check.goose.in")
template=${template//@@STATE@@/$state}
template=${template//@@BEGIN@@/$begin}
template=${template//@@FEED@@/$feed}
template=${template//@@ITEMS_FEED@@/$items_feed}
case $template in *'@@'*) echo 'unresolved generated API template token' >&2; exit 1;; esac
{
  printf 'import goose_wire from "%s";\n' "$root/goose_wire"
  printf '%s\n' "$template"
} > "$work/check.goose"
"$compiler" "$work/check.goose"
