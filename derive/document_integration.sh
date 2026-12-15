#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
compiler=$(realpath "${1:?usage: bash derive/document_integration.sh /path/to/goose}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cat > "$work/models.goose" <<'EOF'
namespace document_fixture;
import goose_wire.model;
struct Record { id: i32, label: goose_wire_model::Text, active: bool }
struct Id { value: i32 }
enum Event { Idle, Update { delta: Id, active: bool } }
enum Command { Set { key: Id } }
EOF
printf 'import goose_wire from "%s/goose_wire";\nimport .models;\n' "$root" > "$work/export.goose"
record='document_fixture::Record'
rows="($record)[u32]"
event='document_fixture::Event'
command='document_fixture::Command'
"$compiler" describe-types "$work/export.goose" --type "$record" --type "$rows" --type "$event" --type "$command" > "$work/types.json"
cat > "$work/policy.json" <<EOF
{
  "formats": ["toml", "csv", "tsv", "json5", "jsonc", "ndjson", "urlencoded", "ini",
              "yaml", "xml", "bson", "bincode", "borsh", "ron", "kdl", "flexbuffers", "ion", "smile", "ubjson"],
  "types": {
    "$record": {"derive": ["serialize", "deserialize"]}, "$rows": {"derive": ["serialize", "deserialize"]},
    "$command": {"derive": ["serialize", "deserialize"]},
    "$event": {"derive": ["serialize", "deserialize"], "tag": "kind"}, "document_fixture::Id": {"transparent": true}
  }
}
EOF
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$work/policy.json" "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/manifest.json"
jq -e --slurpfile policy "$work/policy.json" '.document_formats == $policy[0].formats' "$work/manifest.json" >/dev/null
helpers() {
    jq -er --arg type "$1" '.roots[] | select(.type == $type) | [.encode, .decode, .outcome, .descriptor] | @tsv' "$work/manifest.json"
}
IFS=$'\t' read -r encode decode outcome descriptor <<< "$(helpers "$record")"
IFS=$'\t' read -r encode_rows decode_rows rows_outcome _ <<< "$(helpers "$rows")"
IFS=$'\t' read -r encode_event decode_event event_outcome event_descriptor <<< "$(helpers "$event")"
IFS=$'\t' read -r encode_command decode_command command_outcome command_descriptor <<< "$(helpers "$command")"
{
    printf 'import goose_wire from "%s/goose_wire";\n' "$root"
    cat "$root/derive/document_check.goose.in"
    printf 'fn record_id() -> u32 { return goose_wire_generated::%s(); }\n' "$descriptor"
    printf 'fn event_id() -> u32 { return goose_wire_generated::%s(); }\n' "$event_descriptor"
    printf 'fn command_id() -> u32 { return goose_wire_generated::%s(); }\n' "$command_descriptor"
    printf 'fn command<O, Write, Parse>(target: goose_wire_model::Format, options: O) {\n'
    printf '    var value: document_fixture::Command = document_fixture::Command.Set { document_fixture::Id { 17 } };\n    roundtrip<goose_wire_generated::%s>(value, target, options, goose_wire_generated::%s, goose_wire_generated::%s, Write, Parse);\n}\n' "$command_outcome" "$encode_command" "$decode_command"
    printf 'fn event<O, Write, Parse>(target: goose_wire_model::Format, options: O) {\n'
    printf '    var value: document_fixture::Event = document_fixture::Event.Update { document_fixture::Id { -9 }, true };\n    roundtrip<goose_wire_generated::%s>(value, target, options, goose_wire_generated::%s, goose_wire_generated::%s, Write, Parse);\n}\n' "$event_outcome" "$encode_event" "$decode_event"
    printf 'fn record<O, Write, Parse>(target: goose_wire_model::Format, options: O) {\n'
    printf '    var value = sample();\n    roundtrip<goose_wire_generated::%s>(value, target, options, goose_wire_generated::%s, goose_wire_generated::%s, Write, Parse);\n}\n' "$outcome" "$encode" "$decode"
    printf 'fn table<O, Write, Parse>(target: goose_wire_model::Format, options: O) {\n'
    printf '    var values: document_fixture::Record[] = [sample(), sample()];\n    roundtrip<goose_wire_generated::%s>(values, target, options, goose_wire_generated::%s, goose_wire_generated::%s, Write, Parse);\n}\n' "$rows_outcome" "$encode_rows" "$decode_rows"
} > "$work/check.goose"
"$compiler" run "$work/check.goose" --offline --debug
