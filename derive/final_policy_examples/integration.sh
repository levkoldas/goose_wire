#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
compiler=$(realpath "${1:?usage: bash derive/final_policy_examples/integration.sh /path/to/exporter-enabled/goose}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$root/derive/final_policy_examples/models.goose" "$work/models.goose"
printf 'import goose_wire from "%s";\nimport .models;\n' "$root/goose_wire" > "$work/export.goose"
args=(describe-types "$work/export.goose")
for type in PresenceField PresenceSequence External FlatClaims FlatReverse Counted BorrowedName CounterLog ReplayUnread ReplayTrailing ReplayComplete ReplayReject PositionMatrix OrderedHooks; do
  args+=(--type "final_policy_fixture::$type")
done
args+=(--type 'goose_wire_model::Presence<goose_wire_model::Option<u16>>')
for callable in read_first read_second read_third model_hook read_counted append_counts unread_value trailing_value complete_value later_value at_least_ten; do
  args+=(--callable "final_policy_fixture::$callable")
done
"$compiler" "${args[@]}" > "$work/types.json"
policy="$root/derive/final_policy_examples/goose_wire.json"
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$policy" "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --check "$work/types.json" "$policy" "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/manifest.json"
{
  printf 'import goose_wire from "%s";\n' "$root/goose_wire"
  for type in FlatClaims FlatReverse External PositionMatrix BorrowedName CounterLog; do
    id=$(jq -er --arg name "final_policy_fixture::$type" '.roots[] | select(.type == $name) | .type_id' "$work/manifest.json")
    printf 'let id_%s: u32 = %s;\n' "$type" "$id"
  done
  dependency=$(jq -er '.types[] | select(.type == "final_policy_fixture::First") | .id' "$work/manifest.json")
  printf 'let id_First: u32 = %s;\n' "$dependency"
  jq -e '.roots[] | select(.type == "final_policy_fixture::CounterLog") | .registration | .decoder_into == "dispatch_decoder_into" and (has("decoder") | not) and (has("encoder") | not)' "$work/manifest.json" >/dev/null
  for type in PresenceField PresenceSequence External FlatClaims FlatReverse ReplayUnread ReplayTrailing ReplayComplete ReplayReject PositionMatrix OrderedHooks; do
    decode=$(jq -er --arg name "final_policy_fixture::$type" '.roots[] | select(.type == $name) | .decode' "$work/manifest.json")
    printf 'fn decode_%s(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) { assert(goose_wire_workspace::reset(ws)); return goose_wire_generated::%s(value, ws); }\n' "$type" "$decode"
  done
  encode=$(jq -er '.roots[] | select(.type == "final_policy_fixture::Counted") | .encode' "$work/manifest.json")
  descriptor=$(jq -er '.roots[] | select(.type == "final_policy_fixture::Counted") | .descriptor' "$work/manifest.json")
  printf 'fn encode_Counted(value: final_policy_fixture::Counted&, model: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { return goose_wire_generated::%s(value, model, ws, goose_wire_model::Limits {}); }\n' "$encode"
  printf 'fn descriptor_Counted() -> u32 { return goose_wire_generated::%s(); }\n' "$descriptor"
  cat "$root/derive/final_policy_examples/check.goose.in"
} > "$work/check.goose"
"$compiler" "$work/check.goose"

# Required rejection: flatten cannot be combined with deny_unknown_fields.
jq '.types["final_policy_fixture::FlatClaims"].deny_unknown_fields = true' "$policy" > "$work/deny.json"
if "$compiler" "$root/derive/main.goose" -- "$work/types.json" "$work/deny.json" "$work/deny.goose" models "$root/goose_wire" "$compiler" > "$work/deny.log" 2>&1; then
  printf 'flatten.reject-deny-unknown unexpectedly generated\n' >&2
  exit 1
fi
grep -Fq 'flatten cannot be combined with transparent or deny_unknown_fields' "$work/deny.log" || { cat "$work/deny.log" >&2; exit 1; }
test ! -e "$work/deny.goose"

rules=(
  '.types["final_policy_fixture::External"].tag="kind" | .types["final_policy_fixture::External"].content="kind"'
  '.types["final_policy_fixture::External"].tag="kind" | .types["final_policy_fixture::External"].untagged=true'
  '.types["final_policy_fixture::External"].content="payload"'
  '.types["final_policy_fixture::PresenceField"].fields.value.borrow=true'
)
diagnostics=(
  'enum tag/content must be distinct names'
  'untagged conflicts with tag/content'
  'adjacent content requires a tag'
  'borrow policy selects a field with no borrowed storage'
)
for index in "${!rules[@]}"; do
  jq "${rules[$index]}" "$policy" > "$work/conflict-$index.json"
  if "$compiler" "$root/derive/main.goose" -- "$work/types.json" "$work/conflict-$index.json" "$work/conflict-$index.goose" models "$root/goose_wire" "$compiler" > "$work/conflict-$index.log" 2>&1; then
    printf 'invalid tag/content/borrow rule unexpectedly generated\n' >&2
    exit 1
  fi
  grep -Fq "${diagnostics[$index]}" "$work/conflict-$index.log" || { cat "$work/conflict-$index.log" >&2; exit 1; }
  test ! -e "$work/conflict-$index.goose"
done

"$compiler" describe-types "$work/export.goose" --type 'final_policy_fixture::External' > "$work/postcard-types.json"
jq '{formats:["postcard"],roots:["final_policy_fixture::External"],types:{"final_policy_fixture::External":(.types["final_policy_fixture::External"] + {untagged:true})}}' "$policy" > "$work/postcard-untagged.json"
cp "$work/codecs.goose" "$work/accepted-facade.goose"
accepted_source=$("$compiler" "$root/derive/main.goose" -- --source "$work/codecs.goose")
cp "$accepted_source" "$work/accepted-source.goose"
cp "$work/manifest.json" "$work/accepted-manifest.json"
if "$compiler" "$root/derive/main.goose" -- "$work/postcard-types.json" "$work/postcard-untagged.json" "$work/codecs.goose" models "$root/goose_wire" "$compiler" > "$work/postcard-untagged.log" 2>&1; then
  printf 'Postcard untagged decoder without schema-aware adapter unexpectedly generated\n' >&2
  exit 1
fi
grep -Fq 'Postcard cannot decode untagged enum candidates without a shared discriminant; use an explicit schema-aware conversion or custom decoder' "$work/postcard-untagged.log" || { cat "$work/postcard-untagged.log" >&2; exit 1; }
cmp "$work/codecs.goose" "$work/accepted-facade.goose"
cmp "$accepted_source" "$work/accepted-source.goose"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/postcard-still-accepted.json"
cmp "$work/postcard-still-accepted.json" "$work/accepted-manifest.json"
jq '.types["final_policy_fixture::External"].derive=["serialize"]' "$work/postcard-untagged.json" > "$work/postcard-encode.json"
"$compiler" "$root/derive/main.goose" -- "$work/postcard-types.json" "$work/postcard-encode.json" "$work/postcard_encode.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/postcard_encode.goose" > "$work/postcard-encode-manifest.json"
jq -e '.roots[0] | .type == "final_policy_fixture::External" and .serialize and (.deserialize | not) and (has("decode") | not)' "$work/postcard-encode-manifest.json" >/dev/null
{
  printf 'import goose_wire from "%s";\n' "$root/goose_wire"
  id=$(jq -er '.roots[0] | select(.registration.encoder == "dispatch_encoder" and (.registration | has("decoder") | not)) | .type_id' "$work/postcard-encode-manifest.json")
  printf 'let id_External: u32 = %s;\n' "$id"
  cat <<'GOOSE'
import goose_wire.workspace;
import goose_wire.model;
import goose_wire.direct_binary;
import .models;
import .postcard_encode;
fn main() {
    var value: final_policy_fixture::External = final_policy_fixture::External.Pair { 7, 513 };
    var encoder = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::Postcard> {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_generated::encode(value, encoder, ws, goose_wire_model::Limits {}));
    assert(encoder.output == "\x07\x81\x04" && ws.accounting.model_tokens == 0);
    var registered = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::Postcard> {};
    fn write<Encode>(tag: goose_wire_generated::RootType<final_policy_fixture::External>, scratch: goose_wire_workspace::DecodeWorkspace&) -> bool {
        return Encode(value, registered, scratch, goose_wire_model::Limits {});
    }
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_generated::dispatch_encoder(id_External, ws, write));
    assert(registered.output == encoder.output && ws.accounting.model_tokens == 0);
}
GOOSE
} > "$work/postcard_check.goose"
"$compiler" "$work/postcard_check.goose"

printf 'native final policy semantic consumers complete\n'
