#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
compiler=$(realpath "${1:?usage: bash derive/struct_tag_examples/integration.sh /path/to/goose}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$root/derive/struct_tag_examples/models.goose" "$work/models.goose"
cp "$root/interop/Cargo.toml" "$root/interop/Cargo.lock" "$work/"
cp "$root/derive/struct_tag_examples/reference.rs" "$work/reference.rs"
cargo build --locked --release --manifest-path "$work/Cargo.toml" --target-dir "$work/target"
"$work/target/release/interop-reference" > "$work/reference.json"
printf 'import goose_wire from "%s/goose_wire";\nimport .models;\n' "$root" > "$work/export.goose"
"$compiler" describe-types "$work/export.goose" --type struct_tag_fixture::Packet --type struct_tag_fixture::Directional --type struct_tag_fixture::NativeRoot --type struct_tag_fixture::Empty > "$work/types.json"
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$root/derive/struct_tag_examples/goose_wire.json" "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/manifest.json"
jq -e '.types[] | select(.type == "struct_tag_fixture::Packet") | .construction_plan.shapes[0] | .retained_slots == 2 and ([.fields[].name] == ["first_value","second_value"]) and .presence.field_count == 2' "$work/manifest.json" > /dev/null
{
  printf 'import goose_wire from "%s/goose_wire";\n' "$root"
  for type in Packet Directional Empty; do
    decoder=$(jq -er --arg name "struct_tag_fixture::$type" '.roots[] | select(.type == $name) | .decode' "$work/manifest.json")
    descriptor=$(jq -er --arg name "struct_tag_fixture::$type" '.roots[] | select(.type == $name) | .descriptor' "$work/manifest.json")
    printf 'fn decode_%s(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) { assert(goose_wire_workspace::reset(ws)); return goose_wire_generated::%s(value, ws); }\n' "$type" "$decoder"
    printf 'fn descriptor_%s() -> u32 { return goose_wire_generated::%s(); }\n' "$type" "$descriptor"
  done
  packet_state=$(jq -er '.roots[] | select(.type == "struct_tag_fixture::Packet") | .encode_state' "$work/manifest.json")
  packet_resume=$(jq -er '.roots[] | select(.type == "struct_tag_fixture::Packet") | .encode_resume' "$work/manifest.json")
  source=$(<"$root/derive/struct_tag_examples/check.goose.in")
  source=${source//@@PACKET_STATE@@/$packet_state}
  source=${source//@@PACKET_RESUME@@/$packet_resume}
  printf '%s\n' "$source"
  printf '\nfn main() {\n    json_wire(%s, %s);\n' "$(jq -c .json "$work/reference.json")" "$(jq -c .directional "$work/reference.json")"
  printf '    binary_wire(goose_wire_direct_binary::CBOR {}, goose_wire_model::Format.CBOR, true, %s);\n' "$(jq -c .cbor "$work/reference.json")"
  printf '    binary_wire(goose_wire_direct_binary::MessagePack {}, goose_wire_model::Format.MessagePack, true, %s);\n' "$(jq -c .msgpack_named "$work/reference.json")"
  printf '    binary_wire(goose_wire_direct_binary::MessagePack { named_structs: false }, goose_wire_model::Format.MessagePack, false, %s);\n' "$(jq -c .msgpack_positional "$work/reference.json")"
  printf '    binary_wire(goose_wire_direct_binary::Postcard {}, goose_wire_model::Format.Postcard, false, %s);\n' "$(jq -c .postcard "$work/reference.json")"
  printf '    schema_proofs(%s, %s, %s, %s);\n}\n' \
    "$(jq -Rn --arg x "$work/packet-output.json" '$x')" "$(jq -Rn --arg x "$work/packet-input.json" '$x')" \
    "$(jq -Rn --arg x "$work/directional-output.json" '$x')" "$(jq -Rn --arg x "$work/directional-input.json" '$x')"
} > "$work/check.goose"
"$compiler" "$work/check.goose"
python3 - "$work" <<'PY'
import json
from pathlib import Path
import sys
from jsonschema import Draft202012Validator
root = Path(sys.argv[1])
for filename, tag, fields in [
    ("packet-output.json", "Packet", {"firstValue": 7, "secondValue": 300}),
    ("packet-input.json", "Packet", {"firstValue": 7, "secondValue": 300}),
    ("directional-output.json", "WireOut", {"value": 9}),
    ("directional-input.json", "WireIn", {"value": 9}),
]:
    schema = json.loads((root / filename).read_text())
    Draft202012Validator.check_schema(schema)
    validator = Draft202012Validator(schema)
    assert validator.is_valid({"type": tag, **fields}), filename
    assert not validator.is_valid(fields), filename
    assert not validator.is_valid({"type": "incorrect", **fields}), filename
    assert not validator.is_valid({"type": 7, **fields}), filename
PY
for change in \
  '.types["struct_tag_fixture::Packet"].fields.first_value.rename={"serialize":"type","deserialize":"firstValue"}' \
  '.types["struct_tag_fixture::Packet"].fields.first_value.alias=["type"]' \
  '.types["struct_tag_fixture::Packet"].rename_all="lowercase" | .types["struct_tag_fixture::Packet"].tag="first_value"'; do
  jq "$change" "$root/derive/struct_tag_examples/goose_wire.json" > "$work/collision.json"
  if "$compiler" "$root/derive/main.goose" -- "$work/types.json" "$work/collision.json" "$work/rejected.goose" models "$root/goose_wire" "$compiler" > "$work/rejected.out" 2>&1; then
    echo 'named struct tag collision unexpectedly generated' >&2; exit 1
  fi
  grep -q 'named struct tag collides' "$work/rejected.out"
  grep -q 'first:.*models.goose:.*policy.*collision.json:' "$work/rejected.out"
  grep -q 'second:.*models.goose:.*policy.*collision.json:' "$work/rejected.out"
done
"$compiler" describe-types "$work/export.goose" --type struct_tag_fixture::Effects --type struct_tag_fixture::Omitted --type struct_tag_fixture::FlatOuter --type struct_tag_fixture::Borrowed --type struct_tag_fixture::Remote --type struct_tag_fixture::RemoteWire \
  --callable struct_tag_fixture::first --callable struct_tag_fixture::second --callable struct_tag_fixture::write_u16 --callable struct_tag_fixture::omitted \
  --callable struct_tag_fixture::remote_get --callable struct_tag_fixture::remote_construct --callable struct_tag_fixture::kept > "$work/effects-types.json"
"$compiler" "$root/derive/main.goose" -- "$work/effects-types.json" "$root/derive/struct_tag_examples/effects.json" "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/effects-manifest.json"
decoder=$(jq -er '.roots[] | select(.type == "struct_tag_fixture::Effects") | .decode' "$work/effects-manifest.json")
{
  printf 'import goose_wire from "%s/goose_wire";\n' "$root"
  printf 'fn decode_Effects(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) { assert(goose_wire_workspace::reset(ws)); return goose_wire_generated::%s(value, ws); }\n' "$decoder"
  flat_decoder=$(jq -er '.roots[] | select(.type == "struct_tag_fixture::FlatOuter") | .decode' "$work/effects-manifest.json")
  flat_descriptor=$(jq -er '.roots[] | select(.type == "struct_tag_fixture::FlatOuter") | .descriptor' "$work/effects-manifest.json")
  printf 'fn decode_FlatOuter(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) { assert(goose_wire_workspace::reset(ws)); return goose_wire_generated::%s(value, ws); }\n' "$flat_decoder"
  printf 'fn descriptor_FlatOuter() -> u32 { return goose_wire_generated::%s(); }\n' "$flat_descriptor"
  borrowed_decoder=$(jq -er '.roots[] | select(.type == "struct_tag_fixture::Borrowed") | .decode_borrowed' "$work/effects-manifest.json")
  printf 'fn decode_Borrowed(value: goose_wire_tape::ValueRef, lease: goose_wire_raw::InputLease&, owner: goose_wire_borrowed::RetainedTextOwner&, ws: goose_wire_workspace::DecodeWorkspace&) { assert(goose_wire_workspace::reset(ws)); return goose_wire_generated::%s(value, lease, owner, ws); }\n' "$borrowed_decoder"
  remote_decoder=$(jq -er '.roots[] | select(.type == "struct_tag_fixture::Remote") | .decode' "$work/effects-manifest.json")
  printf 'fn decode_Remote(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) { assert(goose_wire_workspace::reset(ws)); return goose_wire_generated::%s(value, ws); }\n' "$remote_decoder"
  source=$(<"$root/derive/struct_tag_examples/effects.goose.in")
  for type in Remote FlatOuter; do
    state=$(jq -er --arg name "struct_tag_fixture::$type" '.roots[] | select(.type == $name) | .encode_state' "$work/effects-manifest.json")
    resume=$(jq -er --arg name "struct_tag_fixture::$type" '.roots[] | select(.type == $name) | .encode_resume' "$work/effects-manifest.json")
    source=${source//@@${type}_STATE@@/$state}
    source=${source//@@${type}_RESUME@@/$resume}
  done
  printf '%s\n' "$source"
} > "$work/effects.goose"
"$compiler" "$work/effects.goose" -- "$work/flat-schema.json"
python3 - "$work/flat-schema.json" <<'PY'
import json
import sys
from jsonschema import Draft202012Validator
schema = json.load(open(sys.argv[1]))
Draft202012Validator.check_schema(schema)
validator = Draft202012Validator(schema)
value = {"type": "Outer", "before": 11, "kind": "Child", "value": 22, "after": 3}
assert validator.is_valid(value)
assert not validator.is_valid({k: v for k, v in value.items() if k != "kind"})
assert not validator.is_valid({**value, "kind": "incorrect"})
PY
for change in \
  '.types["struct_tag_fixture::Child"].tag="type"' \
  '.types["struct_tag_fixture::FlatOuter"].fields.before.rename="kind"' \
  '.types["struct_tag_fixture::FlatOuter"].fields.before.alias=["kind"]'; do
  jq "$change" "$root/derive/struct_tag_examples/effects.json" > "$work/flat-collision.json"
  if "$compiler" "$root/derive/main.goose" -- "$work/effects-types.json" "$work/flat-collision.json" "$work/rejected.goose" models "$root/goose_wire" "$compiler" > "$work/rejected.out" 2>&1; then
    echo 'flattened child discriminator collision unexpectedly generated' >&2; exit 1
  fi
  grep -q 'named struct tag collides' "$work/rejected.out"
  grep -q 'first:.*models.goose:.*policy.*flat-collision.json:' "$work/rejected.out"
  grep -q 'second:.*models.goose:.*policy.*flat-collision.json:' "$work/rejected.out"
done
printf 'named struct tag native integration passed\n'
