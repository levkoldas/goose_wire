#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/../.." && pwd)
compiler=$(realpath "${1:?usage: bash derive/partition_examples/integration.sh /path/to/exporter-enabled/goose}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$root/derive/partition_examples/models.goose" "$work/models.goose"
printf 'import goose_wire from "%s";\nimport .models;\n' "$root/goose_wire" > "$work/export.goose"
"$compiler" describe-types "$work/export.goose" \
  --type 'partition_fixture::Record' --type 'partition_fixture::Mismatch' \
  --callable 'partition_fixture::read_number' --callable 'partition_fixture::read_boolean_as_number' \
  --callable 'partition_fixture::write_number' --callable 'partition_fixture::write_boolean' > "$work/types.json"
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$root/derive/partition_examples/goose_wire.json" \
  "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/manifest.json"
api() {
  jq -er --arg type "$1" --argjson path "$2" '.roots[] | select(.type == $type) | getpath($path) | strings' "$work/manifest.json"
}
record='partition_fixture::Record'
mismatch='partition_fixture::Mismatch'
record_encode=$(api "$record" '["encode"]')
mismatch_encode=$(api "$mismatch" '["encode"]')
{
  printf 'import goose_wire from "%s";\n' "$root/goose_wire"
  cat "$root/derive/partition_examples/check.goose.in"
} > "$work/check.goose"
for format in json cbor msgpack postcard; do
  graph_parameter=''; graph_argument=''; graph_setup=''
  case $format in
    json) parser=goose_wire_json; encoder='goose_wire_direct_json::Encoder' ;;
    cbor) parser=goose_wire_cbor_stream; encoder='goose_wire_direct_binary::Encoder<goose_wire_direct_binary::CBOR>' ;;
    msgpack) parser=goose_wire_msgpack_stream; encoder='goose_wire_direct_binary::Encoder<goose_wire_direct_binary::MessagePack>' ;;
    postcard)
      parser=goose_wire_postcard_stream; encoder='goose_wire_direct_binary::Encoder<goose_wire_direct_binary::Postcard>'
      graph_parameter=', graph: goose_wire_descriptor::DescriptorGraph&'; graph_argument=', graph'
      graph_setup='var graph = goose_wire_descriptor::DescriptorGraph {}; var options = goose_wire_schema::Options {}; var describe_ws = goose_wire_workspace::DecodeWorkspace {}; assert(goose_wire_generated::describe(graph, options, goose_wire_schema::Direction.Deserialization, describe_ws, goose_wire_descriptor::MappingContext { goose_wire_model::Format.Postcard, 0 }));'
      ;;
  esac
  for fixture in record mismatch; do
    if [[ $fixture == record ]]; then type=$record; else type=$mismatch; fi
    state=$(api "$type" '["decode_state"]')
    begin=$(api "$type" "[\"decode_formats\",\"$format\",\"begin\"]")
    feed=$(api "$type" "[\"decode_formats\",\"$format\",\"feed\"]")
    cancel=$(api "$type" "[\"decode_formats\",\"$format\",\"cancel\"]")
    template=$(< "$root/derive/partition_examples/error.goose.in")
    template=${template//@@FORMAT@@/$format}
    template=${template//@@ROOT@@/$fixture}
    template=${template//@@PARSER@@/$parser}
    template=${template//@@STATE@@/$state}
    template=${template//@@BEGIN@@/$begin}
    template=${template//@@FEED@@/$feed}
    template=${template//@@GRAPH_PARAMETER@@/"$graph_parameter"}
    template=${template//@@GRAPH_ARGUMENT@@/$graph_argument}
    case $template in *'@@'*) echo 'unresolved error consumer API token' >&2; exit 1;; esac
    printf '%s\n' "$template" >> "$work/check.goose"
    if [[ $fixture == record ]]; then
      template=$(< "$root/derive/partition_examples/format.goose.in")
      template=${template//@@FORMAT@@/$format}
      template=${template//@@PARSER@@/$parser}
      template=${template//@@ENCODER@@/$encoder}
      template=${template//@@ENCODE@@/$record_encode}
      template=${template//@@BAD_ENCODE@@/$mismatch_encode}
      template=${template//@@STATE@@/$state}
      template=${template//@@BEGIN@@/$begin}
      template=${template//@@FEED@@/$feed}
      template=${template//@@CANCEL@@/$cancel}
      template=${template//@@GRAPH_PARAMETER@@/"$graph_parameter"}
      template=${template//@@GRAPH_ARGUMENT@@/$graph_argument}
      template=${template//@@GRAPH_SETUP@@/$graph_setup}
      case $template in *'@@'*) echo 'unresolved partition consumer API token' >&2; exit 1;; esac
      printf '%s\n' "$template" >> "$work/check.goose"
    fi
  done
done
printf 'fn main() { check_json(); check_cbor(); check_msgpack(); check_postcard(); }\n' >> "$work/check.goose"
"$compiler" "$work/check.goose"
