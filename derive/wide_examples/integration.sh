#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
compiler=$(realpath "${1:?usage: bash derive/wide_examples/integration.sh /path/to/exporter-enabled/goose}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$root/derive/wide_examples/models.goose" "$work/models.goose"
printf 'import goose_wire from "%s";\nimport .models;\n' "$root/goose_wire" > "$work/model_export.goose"
"$compiler" describe-types "$work/model_export.goose" --type 'wide_fixture::Maps' \
  --type 'wide_fixture::Count' \
  --type 'goose_wire_model::NonZero<i8>' --type 'goose_wire_model::NonZero<goose_wire_integer::UInt128>' \
  --type 'goose_wire_value::OrderedMap<goose_wire_integer::UInt128, u8>' --type 'goose_wire_integer::UInt128' > "$work/types.json"
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$root/derive/wide_examples/goose_wire.json" \
  "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --check "$work/types.json" "$root/derive/wide_examples/goose_wire.json" \
  "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/manifest.json"
map_decode=$(jq -er '.roots[] | select(.type | startswith("goose_wire_value::OrderedMap<")) | .decode' "$work/manifest.json")
flat_decode=$(jq -er '.roots[] | select(.type == "wide_fixture::Maps") | .decode' "$work/manifest.json")
wide_decode=$(jq -er '.roots[] | select(.type == "goose_wire_integer::UInt128") | .decode' "$work/manifest.json")
signed_decode=$(jq -er '.roots[] | select(.type == "goose_wire_model::NonZero<i8>") | .decode' "$work/manifest.json")
signed_descriptor=$(jq -er '.roots[] | select(.type == "goose_wire_model::NonZero<i8>") | .descriptor' "$work/manifest.json")
positive_decode=$(jq -er '.roots[] | select(.type == "goose_wire_model::NonZero<goose_wire_integer::UInt128>") | .decode' "$work/manifest.json")
count_decode=$(jq -er '.roots[] | select(.type == "wide_fixture::Count") | .decode' "$work/manifest.json")
{
  printf 'import goose_wire from "%s";\n' "$root/goose_wire"
  printf 'fn decode_map(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) { return goose_wire_generated::%s(value, ws); }\n' "$map_decode"
  printf 'fn decode_count(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) { return goose_wire_generated::%s(value, ws); }\n' "$count_decode"
  printf 'fn decode_flat(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) { return goose_wire_generated::%s(value, ws); }\n' "$flat_decode"
  printf 'fn decode_wide(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) { return goose_wire_generated::%s(value, ws); }\n' "$wide_decode"
  printf 'fn decode_signed(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) { return goose_wire_generated::%s(value, ws); }\n' "$signed_decode"
  printf 'fn descriptor_signed() -> u32 { return goose_wire_generated::%s(); }\n' "$signed_descriptor"
  printf 'fn decode_positive(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) { return goose_wire_generated::%s(value, ws); }\n' "$positive_decode"
  cat "$root/derive/wide_examples/check.goose.in"
} > "$work/check.goose"
(cd "$work" && "$compiler" "$work/check.goose")
jq -e 'any(."$defs"[]; .type == "integer" and .minimum == -128 and .maximum == 127 and .not.const == 0)' "$work/nonzero.json" >/dev/null
cp "$work/codecs.goose" "$work/accepted-facade.goose"
source_path=$("$compiler" "$root/derive/main.goose" -- --source "$work/codecs.goose")
cp "$source_path" "$work/accepted-source.goose"
for scalar in f32 f64; do
  "$compiler" describe-types "$work/model_export.goose" --type "goose_wire_value::OrderedMap<$scalar, u8>" > "$work/float-types.json"
  for format in cbor msgpack postcard; do
    printf '{"formats":["%s"],"types":{}}\n' "$format" > "$work/float-policy.json"
    if "$compiler" "$root/derive/main.goose" -- "$work/float-types.json" "$work/float-policy.json" \
      "$work/codecs.goose" models "$root/goose_wire" "$compiler" > "$work/rejected.stdout" 2> "$work/rejected.stderr"; then
      echo "unlawful native floating map-key equality was accepted ($scalar/$format)" >&2
      exit 1
    fi
    grep -q 'OrderedMap default key equality' "$work/rejected.stderr"
    cmp "$work/codecs.goose" "$work/accepted-facade.goose"
    cmp "$source_path" "$work/accepted-source.goose"
    "$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/still-accepted.json"
    cmp "$work/still-accepted.json" "$work/manifest.json"
  done
done
