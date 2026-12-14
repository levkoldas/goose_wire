#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
compiler=$(realpath "${1:?usage: integration.sh /path/to/goose}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$root/derive/enum_policy_examples/models.goose" "$work/models.goose"
printf 'import goose_wire from "%s/goose_wire";\nimport .models;\n' "$root" > "$work/export.goose"
types=(FieldId VariantId Internal Adjacent Strict Mixed Directions 'Retry..' RetryOnly Packed Views 'Inline..')
args=(describe-types "$work/export.goose" --type u16)
for type in "${types[@]}"; do args+=(--type "enum_policy_fixture::$type"); done
for fn in pack unpack unread write_byte read_byte; do args+=(--callable "enum_policy_fixture::$fn"); done
"$compiler" "${args[@]}" > "$work/types.json"
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$root/derive/enum_policy_examples/goose_wire.json" "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/manifest.json"
{
  printf 'import goose_wire from "%s/goose_wire";\n' "$root"
  for type in "${types[@]}"; do
    function_name=${type%..}
    decoder=$(jq -er --arg name "enum_policy_fixture::$type" '.roots[] | select(.type == $name) | .decode' "$work/manifest.json")
    printf 'fn decode_%s(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) { assert(goose_wire_workspace::reset(ws)); return goose_wire_generated::%s(value, ws); }\n' "$function_name" "$decoder"
    descriptor=$(jq -er --arg name "enum_policy_fixture::$type" '.roots[] | select(.type == $name) | .descriptor' "$work/manifest.json")
    printf 'fn descriptor_%s() -> u32 { return goose_wire_generated::%s(); }\n' "$function_name" "$descriptor"
    case $type in
      Internal|Adjacent|FieldId|Packed)
        state=$(jq -er --arg name "enum_policy_fixture::$type" '.roots[] | select(.type==$name) | .encode_state' "$work/manifest.json")
        resume=$(jq -er --arg name "enum_policy_fixture::$type" '.roots[] | select(.type==$name) | .encode_resume' "$work/manifest.json")
        printf 'fn resumed<E>(value: enum_policy_fixture::%s, encoder: E&, expected: const u8[:]) {\n' "$type"
        printf '    var state = goose_wire_generated::%s<E> { value: value };\n' "$state"
        printf '    drain(state, encoder, expected, goose_wire_generated::%s);\n}\n' "$resume"
        ;;
    esac
  done
  cat "$root/derive/enum_policy_examples/check.goose.in"
} > "$work/check.goose"
(cd "$work" && "$compiler" "$work/check.goose")
python3 - "$work" <<'PY'
import json
from pathlib import Path
import sys
from jsonschema import Draft202012Validator

for name, allowed, rejected in [
    ("Internal", [{"kind":"future","extra":1},{"kind":"Data","x":2}], [{"kind":"Ready","extra":1}]),
    ("Strict", [{"kind":"Ready"},{"kind":"future"}], [{"kind":"Ready","extra":1},{"kind":"future","extra":1}]),
    ("Inline", [{"kind":"Byte","payload":17}], [{"kind":"Byte","payload":{"bytes":[17]}},{"kind":"Byte","payload":256}]),
    ("Adjacent", [{"kind":"Ready","payload":None},{"kind":"future","payload":[1,2]}],
        [{"kind":"Ready","extra":1},{"kind":"future","extra":1},{"kind":"Data","payload":{"x":1},"extra":1}]),
]:
    schema = json.loads((Path(sys.argv[1]) / name).read_text())
    Draft202012Validator.check_schema(schema)
    validator = Draft202012Validator(schema)
    assert schema["x-goose_wire-fidelity"] != "opaque", name
    for case in allowed:
        assert validator.is_valid(case), (name, case)
    for case in rejected:
        assert not validator.is_valid(case), (name, case)
PY
policy="$root/derive/enum_policy_examples/goose_wire.json"
jq '.formats=["postcard","msgpack"] | .roots=["enum_policy_fixture::Internal","enum_policy_fixture::Adjacent","enum_policy_fixture::FieldId"]' "$policy" > "$work/binary.json"
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$work/binary.json" "$work/binary.goose" models "$root/goose_wire" "$compiler"
jq '.types["enum_policy_fixture::Packed"].untagged=true' "$policy" > "$work/speculative.json"
if "$compiler" "$root/derive/main.goose" -- "$work/types.json" "$work/speculative.json" "$work/rejected.goose" models "$root/goose_wire" "$compiler" > "$work/rejected.log" 2>&1; then
  echo 'unclassified variant decoder was speculated' >&2
  exit 1
fi
grep -Fq 'explicit replayable effect' "$work/rejected.log" || { cat "$work/rejected.log" >&2; exit 1; }
