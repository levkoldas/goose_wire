#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
compiler=${1:?usage: bash derive/composition_examples/integration.sh /path/to/exporter-enabled/goose}
compiler=$(realpath "$compiler")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$root/derive/composition_examples/models.goose" "$work/models.goose"
printf 'import goose_wire from "%s";\nimport .models;\n' "$root/goose_wire" > "$work/model_export.goose"
"$compiler" describe-types "$work/model_export.goose" \
  --type 'composition_fixture::Record' --type 'composition_fixture::KeyPolicy' \
  --type 'composition_fixture::Pair' --type 'composition_fixture::Nullable' --type 'goose_wire_model::Text' --type u8 \
  --type 'composition_fixture::CustomNullable' --type 'composition_fixture::NullableWrapper' \
  --type 'composition_fixture::EnumBoundary' \
  --callable 'composition_fixture::display' --callable 'composition_fixture::parse' > "$work/types.json"
"$compiler" "$root/derive/composition_test.goose"
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$root/derive/composition_examples/goose_wire.json" \
  "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/manifest.json"
decoder=$(jq -er '.roots[] | select(.type == "composition_fixture::Record") | .decode' "$work/manifest.json")
descriptor=$(jq -er '.roots[] | select(.type == "composition_fixture::Record") | .descriptor' "$work/manifest.json")
input='{"numbers":["0","18446744073709551615"],"optional_bytes":"Zg==","dictionary":{"12":"ff"},"pair":["23",true],"tagged":{"present":11},"tagged_nullable":{"present":null},"state":7,"strict_state":9,"fork":"-_8","hexadecimal":"abcd","checked":255,"label":"42","raw":[1,2],"explicit_bytes":[3,4],"compact":[5,6]}'
{
  printf 'import goose_wire from "%s";\n' "$root/goose_wire"
  printf 'fn decode_Record(value:goose_wire_tape::ValueRef,ws:goose_wire_workspace::DecodeWorkspace&) { assert(goose_wire_workspace::reset(ws)); return goose_wire_generated::%s(value,ws); }\n' "$decoder"
  printf 'fn descriptor_Record() -> u32 { return goose_wire_generated::%s(); }\n' "$descriptor"
  for entry in Pair Nullable CustomNullable NullableWrapper; do
    root_descriptor=$(jq -er --arg name "composition_fixture::$entry" '.roots[] | select(.type == $name) | .descriptor' "$work/manifest.json")
    printf 'fn descriptor_%s() -> u32 { return goose_wire_generated::%s(); }\n' "$entry" "$root_descriptor"
  done
  nullable_decoder=$(jq -er '.roots[] | select(.type == "composition_fixture::Nullable") | .decode' "$work/manifest.json")
  printf 'fn decode_Nullable(value:goose_wire_tape::ValueRef,ws:goose_wire_workspace::DecodeWorkspace&) { assert(goose_wire_workspace::reset(ws)); return goose_wire_generated::%s(value,ws); }\n' "$nullable_decoder"
  cat "$root/derive/composition_examples/check.goose.in"
  printf '\nfn main() {\n    injectivity_proofs();\n    nullable_wire_collision();\n    success(%s);\n' "$(jq -Rn --arg value "$input" '$value')"
  for change in '.state=123456' '.tagged={"absent":null}'; do
    value=$(jq -c "$change" <<< "$input")
    if [[ $change == .state* ]]; then
      printf '    success(%s, true);\n' "$(jq -Rn --arg value "$value" '$value')"
    else
      printf '    success(%s, false, true);\n' "$(jq -Rn --arg value "$value" '$value')"
    fi
  done
  while IFS='|' read -r category change; do
    value=$(jq -c "$change" <<< "$input")
    printf '    failure(%s, goose_wire_error::Category.%s);\n' "$(jq -Rn --arg value "$value" '$value')" "$category"
  done <<'CASES'
InvalidText|.optional_bytes="Zh=="
InvalidLength|.optional_bytes="Zg"
InvalidText|.fork="+/8"
Range|.numbers=["18446744073709551616"]
Range|.checked=256
InvalidLength|.hexadecimal="abc"
InvalidLength|.compact=[range(0;256)]
UnknownVariant|.strict_state=123456
UnknownVariant|.tagged={"unexpected":null}
Conversion|.label="not-a-label"
CASES
  printf '    print("composed codecs integration passed");\n}\n'
} > "$work/check.goose"
"$compiler" "$work/check.goose"
for change in \
  '.types["composition_fixture::Record"].fields.numbers.as.item={"kind":"bytes"}' \
  '.types["composition_fixture::Record"].fields.optional_bytes.as.item.item={"kind":"identity"}' \
  '.types["composition_fixture::Record"].fields.optional_bytes.as.item.padding="inferred"' \
  '.types["composition_fixture::Record"].fields.pair.as.items=[{"kind":"identity"}]' \
  '.types["composition_fixture::Record"].fields.state.as.discriminants.Busy=7' \
  '.types["composition_fixture::Record"].fields.state.as.fallback="Undeclared"' \
  '.types["composition_fixture::Record"].fields.checked.as.type="goose_wire_model::Text"' \
  '.types["composition_fixture::Record"].fields.label.as.parse="composition_fixture::display"' \
  '.types["composition_fixture::Record"].fields.label.as.display="composition_fixture::display();evil()"' \
  '.types["composition_fixture::Record"].fields.raw.as={"kind":"optional","item":{"kind":"identity"}}'; do
  jq "$change" "$root/derive/composition_examples/goose_wire.json" > "$work/rejected.json"
  if "$compiler" "$root/derive/main.goose" -- "$work/types.json" "$work/rejected.json" \
      "$work/rejected.goose" models "$root/goose_wire" "$compiler" > "$work/rejected.out" 2>&1; then
    echo "invalid composition unexpectedly generated: $change" >&2
    exit 1
  fi
  grep -q 'models.goose:' "$work/rejected.out"
done
# Noncanonical text keys must collide after conversion, not survive as two keys.
jq '.types["composition_fixture::KeyPolicy"].fields.dictionary.as.key.leading_zeros="allow"' \
  "$root/derive/composition_examples/goose_wire.json" > "$work/duplicate-policy.json"
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$work/duplicate-policy.json" \
  "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/manifest.json"
decoder=$(jq -er '.roots[] | select(.type == "composition_fixture::KeyPolicy") | .decode' "$work/manifest.json")
{
  printf 'import goose_wire from "%s";\n' "$root/goose_wire"
  printf 'fn decode_KeyPolicy(value:goose_wire_tape::ValueRef,ws:goose_wire_workspace::DecodeWorkspace&) { assert(goose_wire_workspace::reset(ws)); return goose_wire_generated::%s(value,ws); }\n' "$decoder"
  cat "$root/derive/composition_examples/duplicate.goose.in"
} > "$work/duplicate.goose"
"$compiler" "$work/duplicate.goose"
# Keep the exact i64 minimum outside jq policy rewrites: JSON numbers can be
# rounded by jq builds that do not preserve their original decimal spelling.
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$root/derive/composition_examples/enum_min.json" \
  "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/manifest.json"
decoder=$(jq -er '.roots[] | select(.type == "composition_fixture::EnumBoundary") | .decode' "$work/manifest.json")
{
  printf 'import goose_wire from "%s";\n' "$root/goose_wire"
  printf 'fn decode_EnumBoundary(value:goose_wire_tape::ValueRef,ws:goose_wire_workspace::DecodeWorkspace&) { assert(goose_wire_workspace::reset(ws)); return goose_wire_generated::%s(value,ws); }\n' "$decoder"
  cat "$root/derive/composition_examples/enum_min.goose.in"
} > "$work/enum_min.goose"
"$compiler" "$work/enum_min.goose"
printf 'composition integration passed\n'
