#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
compiler=$(realpath "${1:?usage: bash derive/resume_examples/integration.sh /path/to/exporter-enabled/goose}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$root/derive/resume_examples/models.goose" "$work/resume_models.goose"
cp "$root/derive/examples/capture_models.goose" "$work/capture_models.goose"
cp "$root/derive/flatten_enum_examples/models.goose" "$work/flatten_enum_models.goose"
printf 'import .resume_models;\nimport .capture_models;\nimport .flatten_enum_models;\n' > "$work/models.goose"
cp "$root/derive/resume_examples/goose_wire.json" "$work/base-policy.json"
jq --slurpfile capture "$root/derive/examples/capture_goose_wire.json" --slurpfile flatten "$root/derive/flatten_enum_examples/goose_wire.json" '.types += ($capture[0].types + $flatten[0].types) | .types["goose_wire_capture::OwnedMembers"] = {derive:["serialize"]}' "$work/base-policy.json" > "$work/policy.json"
printf 'import goose_wire from "%s";\nimport .models;\n' "$root/goose_wire" > "$work/export.goose"
"$compiler" describe-types "$work/export.goose" \
  --type 'resume_consumer_fixture::Record' --type 'resume_consumer_fixture::Event..' --type 'resume_consumer_fixture::Choice..' \
  --type 'resume_consumer_fixture::BorrowedRecord' --type '(resume_consumer_fixture::BorrowedChild)[u32]' --type 'resume_consumer_fixture::OwnedTarget' --type 'resume_consumer_fixture::BorrowingTarget' \
  --type 'capture_fixture::Owned' --type 'capture_fixture::Borrowed' --type 'capture_fixture::Roundtrip' \
  --type 'capture_fixture::Shared' --type 'capture_fixture::Nested' --type 'capture_fixture::Tagged..' --type 'capture_fixture::External..' \
  --type 'flatten_enum_fixture::Before' --type 'flatten_enum_fixture::After' --type 'flatten_enum_fixture::Captured' --type 'flatten_enum_fixture::Collision' \
  --callable 'flatten_enum_fixture::omit_empty' --callable 'flatten_enum_fixture::read_label' \
  --type 'goose_wire_capture::OwnedMembers' --callable 'capture_fixture::omit_zero' \
  --callable 'resume_consumer_fixture::value_hook' --callable 'resume_consumer_fixture::omitted' \
  --callable 'resume_consumer_fixture::construct_target' --callable 'resume_consumer_fixture::construct_borrowing_target' > "$work/types.json"
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$work/policy.json" \
  "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --check "$work/types.json" "$work/policy.json" \
  "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/manifest.json"
jq -e '.resumption.encoder == "finite-typed-frame-dispatcher" and .resumption.json_output_retention == "append-only-root-prefix" and .resumption.binary_output_retention == "complete-encoded-root-spool"' "$work/manifest.json" >/dev/null
api() {
  jq -er --arg type "$1" --argjson path "$2" '.roots[] | select(.type == $type) | getpath($path) | strings' "$work/manifest.json"
}
record='resume_consumer_fixture::Record'
event='resume_consumer_fixture::Event..'
encode_state=$(api "$record" '["encode_state"]')
encode_resume=$(api "$record" '["encode_resume"]')
cancel_encode=$(api "$record" '["cancel_encode"]')
decode_state=$(api "$record" '["decode_state"]')
decode_begin=$(api "$record" '["decode_formats","json","begin"]')
decode_feed=$(api "$record" '["decode_formats","json","feed"]')
decode_cancel=$(api "$record" '["decode_formats","json","cancel"]')
event_encode_state=$(api "$event" '["encode_state"]')
event_encode_resume=$(api "$event" '["encode_resume"]')
borrowed='resume_consumer_fixture::BorrowedRecord'
borrowed_state=$(api "$borrowed" '["decode_state"]')
borrowed_begin=$(api "$borrowed" '["decode_formats","json","begin"]')
borrowed_feed=$(api "$borrowed" '["decode_formats","json","feed"]')
borrowed_cancel=$(api "$borrowed" '["decode_formats","json","cancel"]')
borrowed_encode_state=$(api "$borrowed" '["encode_state"]')
borrowed_encode_resume=$(api "$borrowed" '["encode_resume"]')
borrowed_cancel_encode=$(api "$borrowed" '["cancel_encode"]')
borrowed_items_feed=$(api '(resume_consumer_fixture::BorrowedChild)[u32]' '["json_items","feed"]')
target='resume_consumer_fixture::OwnedTarget'
target_state=$(api "$target" '["decode_state"]')
target_begin=$(api "$target" '["decode_formats","json","begin"]')
target_feed=$(api "$target" '["decode_formats","json","feed"]')
choice='resume_consumer_fixture::Choice..'
choice_state=$(api "$choice" '["decode_state"]')
choice_begin=$(api "$choice" '["decode_formats","json","begin"]')
choice_feed=$(api "$choice" '["decode_formats","json","feed"]')
borrowing_target_decode=$(api 'resume_consumer_fixture::BorrowingTarget' '["decode_retained_into"]')
template=$(< "$root/derive/resume_examples/check.goose.in")
template=${template//@@ENCODE_STATE@@/$encode_state}
template=${template//@@ENCODE_RESUME@@/$encode_resume}
template=${template//@@CANCEL_ENCODE@@/$cancel_encode}
template=${template//@@DECODE_STATE@@/$decode_state}
template=${template//@@DECODE_BEGIN@@/$decode_begin}
template=${template//@@DECODE_FEED@@/$decode_feed}
template=${template//@@DECODE_CANCEL@@/$decode_cancel}
template=${template//@@EVENT_ENCODE_STATE@@/$event_encode_state}
template=${template//@@EVENT_ENCODE_RESUME@@/$event_encode_resume}
template=${template//@@BORROWED_STATE@@/$borrowed_state}
template=${template//@@BORROWED_BEGIN@@/$borrowed_begin}
template=${template//@@BORROWED_FEED@@/$borrowed_feed}
template=${template//@@BORROWED_CANCEL@@/$borrowed_cancel}
template=${template//@@BORROWED_ENCODE_STATE@@/$borrowed_encode_state}
template=${template//@@BORROWED_ENCODE_RESUME@@/$borrowed_encode_resume}
template=${template//@@BORROWED_CANCEL_ENCODE@@/$borrowed_cancel_encode}
template=${template//@@BORROWED_ITEMS_FEED@@/$borrowed_items_feed}
array='(resume_consumer_fixture::BorrowedChild)[u32]'
symbol=$(api "$array" '["decode_state"]')
template=${template//@@ARRAY_STATE@@/$symbol}
for key in begin feed cancel; do
  symbol=$(api "$array" "[\"decode_formats\",\"json\",\"$key\"]")
  token="@@ARRAY_${key^^}@@"
  template=${template//"$token"/$symbol}
done
template=${template//@@TARGET_STATE@@/$target_state}
template=${template//@@TARGET_BEGIN@@/$target_begin}
template=${template//@@TARGET_FEED@@/$target_feed}
template=${template//@@CHOICE_STATE@@/$choice_state}
template=${template//@@CHOICE_BEGIN@@/$choice_begin}
template=${template//@@CHOICE_FEED@@/$choice_feed}
template=${template//@@BORROWING_TARGET_DECODE@@/$borrowing_target_decode}
for entry in Owned Nested 'External..' 'Tagged..' Borrowed; do
  stem=${entry%..}
  for key in encode_state encode_resume cancel_encode; do
    symbol=$(api "capture_fixture::$entry" "[\"$key\"]")
    token="@@CAPTURE_${stem^^}_${key^^}@@"
    template=${template//"$token"/$symbol}
  done
done
for key in decode_state; do
  symbol=$(api 'capture_fixture::Borrowed' "[\"$key\"]")
  token="@@CAPTURE_BORROWED_${key^^}@@"
  template=${template//"$token"/$symbol}
done
for key in begin feed; do
  symbol=$(api 'capture_fixture::Borrowed' "[\"decode_formats\",\"json\",\"$key\"]")
  token="@@CAPTURE_BORROWED_${key^^}@@"
  template=${template//"$token"/$symbol}
done
for key in encode_state encode_resume; do
  symbol=$(api 'goose_wire_capture::OwnedMembers' "[\"$key\"]")
  token="@@CAPTURE_BAG_${key^^}@@"
  template=${template//"$token"/$symbol}
done
for entry in Captured Collision; do
  for key in encode_state encode_resume; do
    symbol=$(api "flatten_enum_fixture::$entry" "[\"$key\"]")
    token="@@FLAT_ENUM_${entry^^}_${key^^}@@"
    template=${template//"$token"/$symbol}
  done
done
case $template in *'@@'*) echo 'unresolved generated API template token' >&2; exit 1;; esac
{
  printf 'import goose_wire from "%s";\n' "$root/goose_wire"
  for entry in Owned Nested 'External..' 'Tagged..'; do
    stem=${entry%..}
    decoder=$(api "capture_fixture::$entry" '["decode"]')
    printf 'fn capture_decode_%s(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) { assert(goose_wire_workspace::reset(ws)); return goose_wire_generated::%s(value, ws); }\n' "$stem" "$decoder"
  done
  printf '%s\n' "$template"
} > "$work/check.goose"
"$compiler" "$work/check.goose"

# Separate binary policy: the JSON fixture also contains deliberately
# JSON-specific hooks and untagged roots that have no Postcard mapping.
"$compiler" describe-types "$work/export.goose" --type "$array" --type 'u16[]' > "$work/binary-types.json"
jq --arg array "$array" '.formats = ["cbor","msgpack","postcard"] |
  .types |= with_entries(select(.key == $array or .key == "resume_consumer_fixture::BorrowedChild"))' \
  "$work/base-policy.json" > "$work/binary-policy.json"
"$compiler" "$root/derive/main.goose" -- "$work/binary-types.json" "$work/binary-policy.json" \
  "$work/binary_codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/binary_codecs.goose" > "$work/manifest.json"
jq -e '.resumption.binary_root_arrays == "explicit-prefix-commit-largest-unfinished-item" and
  all(.roots[]; .cbor_items.prefix_commit and .msgpack_items.prefix_commit and .postcard_items.prefix_commit and (has("json_items") | not))' \
  "$work/manifest.json" >/dev/null
template=$(< "$root/derive/resume_examples/binary_items.goose.in")
symbol=$(api "$array" '["decode_state"]')
template=${template//@@ARRAY_STATE@@/$symbol}
for format in cbor msgpack postcard; do
  symbol=$(api "$array" "[\"${format}_items\",\"feed\"]")
  token="@@${format^^}@@"
  template=${template//"$token"/$symbol}
  for key in begin feed; do
    symbol=$(api "$array" "[\"decode_formats\",\"$format\",\"$key\"]")
    token="@@${format^^}_${key^^}@@"
    template=${template//"$token"/$symbol}
  done
done
descriptor=$(api "$array" '["descriptor"]')
plain=$(jq -er --arg array "$array" '.roots[] | select(.type != $array) | .cbor_items.feed' "$work/manifest.json")
template=${template//@@DESCRIPTOR@@/$descriptor}
template=${template//@@PLAIN@@/$plain}
printf 'import goose_wire from "%s";\n%s\n' "$root/goose_wire" "$template" > "$work/check_binary.goose"
"$compiler" "$work/check_binary.goose"
