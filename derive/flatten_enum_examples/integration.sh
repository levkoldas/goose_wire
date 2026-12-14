#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
compiler=$(realpath "${1:?usage: bash derive/flatten_enum_examples/integration.sh /path/to/exporter-enabled/goose}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$root/derive/flatten_enum_examples/models.goose" "$work/models.goose"
printf 'import goose_wire from "%s";\nimport .models;\n' "$root/goose_wire" > "$work/export.goose"
"$compiler" describe-types "$work/export.goose" \
  --type 'flatten_enum_fixture::Before' --type 'flatten_enum_fixture::After' \
  --type 'flatten_enum_fixture::Captured' --type 'flatten_enum_fixture::Collision' \
  --callable 'flatten_enum_fixture::omit_empty' --callable 'flatten_enum_fixture::read_label' > "$work/types.json"
policy="$root/derive/flatten_enum_examples/goose_wire.json"
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$policy" "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/manifest.json"
for change in \
  '.types["flatten_enum_fixture::Before"].fields.id.rename={"serialize":"kind","deserialize":"id"}' \
  '.types["flatten_enum_fixture::After"].fields.id.alias=["kind"]' \
  '.types["flatten_enum_fixture::Detail"].fields.title.alias=["kind"]'; do
  jq "$change" "$policy" > "$work/collision.json"
  if "$compiler" "$root/derive/main.goose" -- "$work/types.json" "$work/collision.json" "$work/rejected.goose" models "$root/goose_wire" "$compiler" > "$work/rejected.log" 2>&1; then
    echo 'flattened enum discriminator collision unexpectedly generated' >&2
    exit 1
  fi
  grep -q 'flattened enum tag collides' "$work/rejected.log"
  grep -Eq 'Event\.\.; native .*models.goose:.*policy .*collision.json:' "$work/rejected.log"
  grep -Eq '::(id|title); native .*models.goose:.*policy .*collision.json:' "$work/rejected.log"
  test ! -e "$work/rejected.goose"
done
{
  printf 'import goose_wire from "%s";\n' "$root/goose_wire"
  for type in Before After Captured; do
    decoder=$(jq -er --arg name "flatten_enum_fixture::$type" '.roots[] | select(.type == $name) | .decode' "$work/manifest.json")
    printf 'fn decode_%s(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) { assert(goose_wire_workspace::reset(ws)); return goose_wire_generated::%s(value, ws); }\n' "$type" "$decoder"
  done
  cat "$root/derive/flatten_enum_examples/check.goose.in"
} > "$work/check.goose"
# Reuse the actual locked package/dependency graph; only replace its executable
# source with this independent serde-derive fixture. No repository binary/cache
# is accepted as reference evidence.
mkdir -p "$work/rust" "$work/wires"
cp "$root/interop/Cargo.toml" "$root/interop/Cargo.lock" "$work/rust/"
cp "$root/derive/flatten_enum_examples/reference.rs" "$work/rust/reference.rs"
cargo build --locked --offline --release --manifest-path "$work/rust/Cargo.toml" --target-dir "$work/target"
"$work/target/release/interop-reference" emit "$work/wires"
"$compiler" "$work/check.goose" -- "$work/wires"
"$work/target/release/interop-reference" check "$work/wires"
# Postcard has no self-describing heterogeneous map schema. Reject the selected
# capability before publication, rather than falling back for every format.
jq '.formats = ["postcard"]' "$policy" > "$work/postcard.json"
if "$compiler" "$root/derive/main.goose" -- "$work/types.json" "$work/postcard.json" "$work/postcard.goose" models "$root/goose_wire" "$compiler" > "$work/postcard.log" 2>&1; then
  printf 'Postcard internal flatten unexpectedly generated\n' >&2
  exit 1
fi
grep -Eq 'Postcard (requires a fixed shared positional mapping|cannot decode arbitrary captured values)' "$work/postcard.log"
test ! -e "$work/postcard.goose"
printf '%s\n' 'flatten.internal-enum native+pinned-Rust interop passed'
