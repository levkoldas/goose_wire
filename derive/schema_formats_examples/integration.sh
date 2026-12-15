#!/usr/bin/env bash
set -euo pipefail
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../.." && pwd)
compiler=$(realpath "${1:?usage: bash derive/schema_formats_examples/integration.sh /path/to/goose}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$here"/{models,fixtures}.goose "$work/"
printf 'import goose_wire from "%s";\nimport .models;\n' "$root/goose_wire" > "$work/export.goose"
"$compiler" describe-types "$work/export.goose" --offline --type schema_fixture::Row > "$work/types.json"
derive=("$compiler" run "$root/derive/main.goose" --offline --debug --)
"${derive[@]}" "$work/types.json" "$here/goose_wire.json" "$work/codecs.goose" models "$root/goose_wire" "$compiler"
row=$("${derive[@]}" --manifest "$work/codecs.goose" | jq -er '.roots[] | select(.type == "schema_fixture::Row")')
{
  printf 'import goose_wire from "%s";\n' "$root/goose_wire"
  cat "$here/check.goose.in"
  printf 'fn main() { exercise<goose_wire_generated::%s>(goose_wire_generated::%s, goose_wire_generated::%s); }\n' \
    "$(jq -er .outcome <<< "$row")" "$(jq -er .encode <<< "$row")" "$(jq -er .decode <<< "$row")"
} > "$work/check.goose"
"$compiler" run "$work/check.goose" --offline --debug
