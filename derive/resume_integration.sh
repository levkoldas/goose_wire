#!/usr/bin/env bash
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
compiler=$(realpath "${1:?usage: bash derive/resume_integration.sh /path/to/exporter-enabled/goose}")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cp "$root/derive/examples/resume_models.goose" "$work/models.goose"
printf 'import goose_wire from "%s";\nimport .models;\n' "$root/goose_wire" > "$work/model_export.goose"
"$compiler" describe-types "$work/model_export.goose" \
  --type 'resume_fixture::Plain' --type 'resume_fixture::Hooks' \
  --type 'resume_fixture::Link' --type 'resume_fixture::Outer..' --type 'u16[]' \
  --type 'resume_fixture::Flat' --type 'resume_fixture::Internal..' --type 'resume_fixture::Adjacent..' --type 'resume_fixture::Untagged..' \
  --type 'resume_fixture::Converted' --type 'resume_fixture::Remote' --type 'resume_fixture::Owner' --type 'resume_fixture::Wire' --type u16 \
  --type 'resume_fixture::Adapted' --type 'resume_fixture::Rows' --type 'resume_fixture::Failing..' --type 'resume_fixture::MapFailure' --type u32 \
  --type 'resume_fixture::Mixed..' --type 'resume_fixture::MixedAdjacent..' --type 'resume_fixture::Identifier' \
  --callable 'resume_fixture::into_number' --callable 'resume_fixture::remote_number' --callable 'resume_fixture::construct_owner' \
  --callable 'resume_fixture::byte_hook' --callable 'resume_fixture::omitted' --callable 'resume_fixture::reject_byte' > "$work/types.json"
"$compiler" "$root/derive/resume_test.goose"
jq '.formats = ["json","cbor","msgpack","postcard"] | reduce ["Hooks","Flat","Internal..","Adjacent..","Untagged..","Converted","Remote","Owner","Adapted","Broken","Failing..","MapFailure","Mixed..","MixedAdjacent..","Identifier"][] as $name (. ; .types["resume_fixture::" + $name] = {derive:[]})' \
  "$root/derive/examples/resume_goose_wire.json" > "$work/all.json"
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$work/all.json" \
  "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/manifest.json"
plain_encode=$(jq -er '.roots[] | select(.type == "resume_fixture::Plain") | .encode' "$work/manifest.json")
plain=${plain_encode#encode_}
array_id=$(jq -er '.types[] | select(.spelling == "resume_fixture::Plain") | .fields[] | select(.name == "values") | .type' "$work/types.json")
array_encode=$(jq -er --argjson id "$array_id" '.roots[] | select(.type_id == $id) | .encode' "$work/manifest.json")
array=${array_encode#encode_}
{
  printf 'import goose_wire from "%s";\n' "$root/goose_wire"
  cat <<'GOOSE'
import std;
import .models;
import .codecs;
import goose_wire.model;
import goose_wire.error;
import goose_wire.tape;
import goose_wire.workspace;
import goose_wire.descriptor;
import goose_wire.schema;
import goose_wire.direct_json;
import goose_wire.direct_binary;
import goose_wire.json_format;
import goose_wire.json_items;
import goose_wire.cbor_stream;
import goose_wire.msgpack_stream;
import goose_wire.postcard_stream;
fn plain_value(value: resume_fixture::Plain&) {
    assert(value.id == 7 && value.text.bytes == "hi😀" && value.values == [1 as u16, 300 as u16] && value.enabled);
}
GOOSE
  for format in json cbor msgpack postcard; do
    case $format in
      json) parser=goose_wire_json ;;
      cbor) parser=goose_wire_cbor_stream ;;
      msgpack) parser=goose_wire_msgpack_stream ;;
      postcard) parser=goose_wire_postcard_stream ;;
    esac
    extra=''; argument=''
    if [[ $format == postcard ]]; then extra=', graph: goose_wire_descriptor::DescriptorGraph&'; argument=', graph'; fi
    cat <<GOOSE
fn split_${format}(input: const u8[:]${extra}, expected_defaults: u64 = 0) {
    for split in 0..input.len + 1 {
        var parser = ${parser}::Parser {};
        var doc = goose_wire_tape::DocumentOwner {};
        var parsews = goose_wire_workspace::DecodeWorkspace {};
        var codecws = goose_wire_workspace::DecodeWorkspace {};
        var state = goose_wire_generated::DecodeState_${plain}<${parser}::Parser> { parser: parser };
        resume_fixture::default_calls = 0;
        assert(goose_wire_generated::begin_decode_${format}_${plain}(state, doc, codecws, parsews${argument}));
        let first = goose_wire_generated::feed_decode_${format}_${plain}(state, input[..split], false, doc, codecws, parsews${argument});
        match first { NeedInput payload => assert(payload.consumed == split as u64), _ => abort("nonfinal exact decode published") }
        assert(resume_fixture::default_calls == 0);
        let second = goose_wire_generated::feed_decode_${format}_${plain}(state, input[split..], true, doc, codecws, parsews${argument});
        match second { Value payload => plain_value(payload.value), Error payload => abort(payload.error.detail), _ => abort("final decode suspended") }
        let defaults = resume_fixture::default_calls;
        assert(defaults == expected_defaults);
        let repeated = goose_wire_generated::feed_decode_${format}_${plain}(state, "", true, doc, codecws, parsews${argument});
        match repeated { Value payload => plain_value(payload.value), _ => abort("repeated final changed result") }
        assert(resume_fixture::default_calls == defaults);
        assert(parsews.accounting.scratch_bytes == 0 && codecws.accounting.scratch_bytes == 0);
    }
    for end in 0..input.len {
        var parser = ${parser}::Parser {};
        var doc = goose_wire_tape::DocumentOwner {};
        var parsews = goose_wire_workspace::DecodeWorkspace {};
        var codecws = goose_wire_workspace::DecodeWorkspace {};
        var state = goose_wire_generated::DecodeState_${plain}<${parser}::Parser> { parser: parser };
        assert(goose_wire_generated::begin_decode_${format}_${plain}(state, doc, codecws, parsews${argument}));
        let rejected = goose_wire_generated::feed_decode_${format}_${plain}(state, input[..end], true, doc, codecws, parsews${argument});
        match rejected { Error payload => assert(payload.error.category == goose_wire_error::Category.UnexpectedEnd), _ => abort("truncated root accepted") }
        assert(parsews.accounting.scratch_bytes == 0);
    }
}
GOOSE
  done
  cat <<GOOSE
fn owners() {
    var parser = goose_wire_json::Parser {}; var doc = goose_wire_tape::DocumentOwner {};
    var parsews = goose_wire_workspace::DecodeWorkspace {}; var codecws = goose_wire_workspace::DecodeWorkspace {};
    var wrong = goose_wire_workspace::DecodeWorkspace {};
    var state = goose_wire_generated::DecodeState_${plain}<goose_wire_json::Parser> { parser: parser };
    assert(goose_wire_generated::begin_decode_json_${plain}(state, doc, codecws, parsews));
    let rejected = goose_wire_generated::feed_decode_json_${plain}(state, "{}", true, doc, codecws, wrong);
    match rejected { Error payload => assert(payload.error.category == goose_wire_error::Category.APIState), _ => abort("wrong input workspace accepted") }
    assert(!goose_wire_generated::cancel_decode_json_${plain}(state, doc, codecws, parsews));
    assert(parsews.accounting.scratch_bytes == 0 && doc.tokens.len == 0);
}
fn input_options() {
    var parser = goose_wire_json::Parser {}; var doc = goose_wire_tape::DocumentOwner {};
    var parsews = goose_wire_workspace::DecodeWorkspace {}; var codecws = goose_wire_workspace::DecodeWorkspace {};
    var state = goose_wire_generated::DecodeState_${plain}<goose_wire_json::Parser> { parser: parser };
    assert(goose_wire_generated::begin_decode_json_${plain}(state, doc, codecws, parsews));
    state.exact = false;
    let rejected = goose_wire_generated::feed_decode_json_${plain}(state, "{}", true, doc, codecws, parsews);
    match rejected { Error payload => assert(payload.error.category == goose_wire_error::Category.APIState), _ => abort("changed input options accepted") }
    state.exact = true;
    assert(!goose_wire_generated::cancel_decode_json_${plain}(state, doc, codecws, parsews));
    assert(parsews.accounting.scratch_bytes == 0);
}
fn item(state: u64&, value: u16, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { state += value as u64; return true; }
fn items() {
    var visitor = goose_wire_json_items::Visitor {}; var parserdoc = goose_wire_tape::DocumentOwner {}; var itemdoc = goose_wire_tape::DocumentOwner {};
    var parsews = goose_wire_workspace::DecodeWorkspace {}; var itemws = goose_wire_workspace::DecodeWorkspace {}; var sum: u64 = 0;
    assert(goose_wire_json_items::begin(visitor, parserdoc, parsews));
    for byte, index in "[1,2,300]" {
        let chunk = [byte];
        let result = goose_wire_generated::feed_decode_json_items_${array}(visitor, chunk, index == 8, parserdoc, parsews, itemdoc, itemws, sum, item);
        assert(result.status != goose_wire_json_items::Status.Error);
    }
    assert(sum == 303 && visitor.count == 3 && parsews.accounting.scratch_bytes == 0);
}
fn main() {
    var value = resume_fixture::Plain { id: 7, text: goose_wire_model::Text { bytes: "hi😀" }, values: [1,300], enabled: true };
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var json = goose_wire_direct_json::Encoder {};
    assert(goose_wire_generated::${plain_encode}(value, json, ws, goose_wire_model::Limits {})); split_json(json.output);
    assert(goose_wire_workspace::reset(ws));
    var cbor = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::CBOR> {};
    assert(goose_wire_generated::${plain_encode}(value, cbor, ws, goose_wire_model::Limits {})); split_cbor(cbor.output);
    assert(goose_wire_workspace::reset(ws));
    var msgpack = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::MessagePack> {};
    assert(goose_wire_generated::${plain_encode}(value, msgpack, ws, goose_wire_model::Limits {})); split_msgpack(msgpack.output);
    assert(goose_wire_workspace::reset(ws));
    var postcard = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::Postcard> {};
    assert(goose_wire_generated::${plain_encode}(value, postcard, ws, goose_wire_model::Limits {}));
    var graph = goose_wire_descriptor::DescriptorGraph {}; var options = goose_wire_schema::Options {}; var describe_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_generated::describe(graph, options, goose_wire_schema::Direction.Deserialization, describe_ws, goose_wire_descriptor::MappingContext { goose_wire_model::Format.Postcard, 0 }));
    split_postcard(postcard.output, graph);
    split_json("{\"values\":[1,300],\"text\":\"hi😀\",\"id\":7}", 1);
    owners(); input_options(); items();
}
GOOSE
} > "$work/check.goose"
"$compiler" "$work/check.goose"
"$compiler" "$root/derive/main.goose" -- "$work/types.json" "$root/derive/examples/resume_goose_wire.json" \
  "$work/codecs.goose" models "$root/goose_wire" "$compiler"
"$compiler" "$root/derive/main.goose" -- --manifest "$work/codecs.goose" > "$work/json_manifest.json"
hooks_encode=$(jq -er '.roots[] | select(.type == "resume_fixture::Hooks") | .encode' "$work/json_manifest.json")
hooks=${hooks_encode#encode_}
link_encode=$(jq -er '.roots[] | select(.type == "resume_fixture::Link") | .encode' "$work/json_manifest.json")
link=${link_encode#encode_}
outer_encode=$(jq -er '.roots[] | select(.type == "resume_fixture::Outer..") | .encode' "$work/json_manifest.json")
outer=${outer_encode#encode_}
for entry in Flat 'Internal..' 'Adjacent..' 'Untagged..' Converted Remote Owner Adapted Rows 'Failing..' MapFailure 'Mixed..' 'MixedAdjacent..' Identifier; do
  key=${entry%..}
  if [[ $entry == Owner ]]; then
    api=$(jq -er --arg name "resume_fixture::$entry" '.roots[] | select(.type == $name) | .decode_into' "$work/json_manifest.json")
    symbol=${api#decode_into_}
  else
    api=$(jq -er --arg name "resume_fixture::$entry" '.roots[] | select(.type == $name) | .encode' "$work/json_manifest.json")
    symbol=${api#encode_}
  fi
  printf -v "$key" '%s' "$symbol"
done
identifier_id=$(jq -er '.types[] | select(.spelling == "resume_fixture::Identifier") | .id' "$work/types.json")
{
  printf 'import goose_wire from "%s";\n' "$root/goose_wire"
  cat <<GOOSE
import std;
import .models;
import .codecs;
import goose_wire.model;
import goose_wire.error;
import goose_wire.workspace;
import goose_wire.direct_json;
import goose_wire.stream;
import goose_wire.value;
import goose_wire.json_format;
import goose_wire.tape;
import goose_wire.encode;
root struct Sink { bytes: u8[>..] = [], allow: bool = true }
fn poll(sink: Sink&, bytes: const u8[:]) -> goose_wire_stream::SinkPoll {
    if !sink.allow { return goose_wire_stream::SinkPoll { 0, goose_wire_stream::PollStatus.WouldBlock }; }
    sink.allow = false;
    let count = min(bytes.len, 1);
    sink.bytes.append(bytes[..count]);
    return goose_wire_stream::SinkPoll { count as u64, goose_wire_stream::PollStatus.WouldBlock };
}
fn hooks() {
    var value = resume_fixture::Hooks { 1,0,2 }; var encoder = goose_wire_direct_json::Encoder {}; var ws = goose_wire_workspace::DecodeWorkspace {};
    var sink = Sink {}; var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    var state = goose_wire_generated::EncodeState_${hooks}<goose_wire_direct_json::Encoder> { value: value };
    resume_fixture::hook_calls = 0; resume_fixture::predicate_calls = 0;
    var suspensions: u64 = 0;
    loop {
        let result = goose_wire_generated::encode_resume_${hooks}(state, encoder, ws, lease, goose_wire_model::Limits {}, poll);
        assert(result != goose_wire_stream::DrainStatus.Error);
        assert(resume_fixture::hook_calls <= 2 && resume_fixture::predicate_calls == 1);
        assert(ws.path.len == 0);
        if result == goose_wire_stream::DrainStatus.Complete { break; }
        suspensions++; sink.allow = true;
    }
    assert(suspensions > 4 && resume_fixture::hook_calls == 2 && resume_fixture::predicate_calls == 1);
    assert(sink.bytes == "{\"first\":1,\"last\":2}" && ws.accounting.scratch_bytes == 0);
}
fn cancelled() {
    var value = resume_fixture::Hooks { 1,0,2 }; var encoder = goose_wire_direct_json::Encoder {}; var ws = goose_wire_workspace::DecodeWorkspace {};
    var sink = Sink {}; var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    var state = goose_wire_generated::EncodeState_${hooks}<goose_wire_direct_json::Encoder> { value: value };
    assert(goose_wire_generated::encode_resume_${hooks}(state, encoder, ws, lease, goose_wire_model::Limits {}, poll) == goose_wire_stream::DrainStatus.NeedOutput);
    assert(!goose_wire_generated::cancel_encode_${hooks}(state, encoder, ws));
    assert(ws.error.category == goose_wire_error::Category.Cancelled && ws.accounting.scratch_bytes == 0);
}
fn wrong_sink() {
    var value = resume_fixture::Hooks { 1,0,2 }; var encoder = goose_wire_direct_json::Encoder {}; var ws = goose_wire_workspace::DecodeWorkspace {};
    var sink = Sink {}; var lease = goose_wire_stream::SinkLease<Sink> { state: sink }; var other = goose_wire_stream::SinkLease<Sink> { state: sink };
    var state = goose_wire_generated::EncodeState_${hooks}<goose_wire_direct_json::Encoder> { value: value };
    assert(goose_wire_generated::encode_resume_${hooks}(state, encoder, ws, lease, goose_wire_model::Limits {}, poll) == goose_wire_stream::DrainStatus.NeedOutput);
    assert(goose_wire_generated::encode_resume_${hooks}(state, encoder, ws, other, goose_wire_model::Limits {}, poll) == goose_wire_stream::DrainStatus.Error);
    assert(ws.error.category == goose_wire_error::Category.APIState && ws.accounting.scratch_bytes == 0);
}
fn output_options() {
    var value = resume_fixture::Hooks { 1,0,2 }; var encoder = goose_wire_direct_json::Encoder {}; var ws = goose_wire_workspace::DecodeWorkspace {};
    var sink = Sink {}; var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    var state = goose_wire_generated::EncodeState_${hooks}<goose_wire_direct_json::Encoder> { value: value };
    assert(goose_wire_generated::encode_resume_${hooks}(state, encoder, ws, lease, goose_wire_model::Limits {}, poll) == goose_wire_stream::DrainStatus.NeedOutput);
    ws.options_id++;
    assert(goose_wire_generated::encode_resume_${hooks}(state, encoder, ws, lease, goose_wire_model::Limits {}, poll) == goose_wire_stream::DrainStatus.Error);
    assert(ws.error.category == goose_wire_error::Category.APIState);
    ws.options_id = state.options_id;
    assert(!goose_wire_generated::cancel_encode_${hooks}(state, encoder, ws));
    assert(ws.accounting.scratch_bytes == 0);
}
fn recursive_fields() {
    var tail = resume_fixture::Link { [2,3],null }; var value = resume_fixture::Link { [1],tail };
    var encoder = goose_wire_direct_json::Encoder {}; var ws = goose_wire_workspace::DecodeWorkspace {}; var sink = Sink {}; var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    var state = goose_wire_generated::EncodeState_${link}<goose_wire_direct_json::Encoder> { value: value };
    loop { let result = goose_wire_generated::encode_resume_${link}(state, encoder, ws, lease, goose_wire_model::Limits {}, poll); assert(result != goose_wire_stream::DrainStatus.Error); if result == goose_wire_stream::DrainStatus.Complete { break; } sink.allow = true; }
    assert(sink.bytes == "{\"bytes\":[1],\"next\":{\"bytes\":[2,3],\"next\":null}}" && ws.accounting.scratch_bytes == 0);
}
fn nested_enum() {
    var value: resume_fixture::Outer.. = resume_fixture::Outer.Wrapped { inner: resume_fixture::Inner.Data { bytes: [4,5] }, values: [9,10] };
    var encoder = goose_wire_direct_json::Encoder {}; var ws = goose_wire_workspace::DecodeWorkspace {}; var sink = Sink {}; var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    var state = goose_wire_generated::EncodeState_${outer}<goose_wire_direct_json::Encoder> { value: value };
    loop { let result = goose_wire_generated::encode_resume_${outer}(state, encoder, ws, lease, goose_wire_model::Limits {}, poll); assert(result != goose_wire_stream::DrainStatus.Error); if result == goose_wire_stream::DrainStatus.Complete { break; } sink.allow = true; }
    assert(sink.bytes == "{\"Wrapped\":{\"inner\":{\"Data\":{\"bytes\":[4,5]}},\"values\":[9,10]}}" && ws.accounting.scratch_bytes == 0);
}
fn flat_fields() {
    var value = resume_fixture::Flat { id: 1, info: resume_fixture::FlatInfo { 2 }, extras: goose_wire_value::OrderedMap<goose_wire_model::Text,u8> { entries: [goose_wire_value::Entry<goose_wire_model::Text,u8> { key: goose_wire_model::Text { bytes: "extra" }, value: 3 }] } };
    var encoder = goose_wire_direct_json::Encoder {}; var ws = goose_wire_workspace::DecodeWorkspace {}; var sink = Sink {}; var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    var state = goose_wire_generated::EncodeState_${Flat}<goose_wire_direct_json::Encoder> { value: value };
    loop { let result = goose_wire_generated::encode_resume_${Flat}(state, encoder, ws, lease, goose_wire_model::Limits {}, poll); assert(result != goose_wire_stream::DrainStatus.Error); if result == goose_wire_stream::DrainStatus.Complete { break; } sink.allow = true; }
    assert(sink.bytes == "{\"id\":1,\"code\":2,\"extra\":3}" && ws.accounting.scratch_bytes == 0);
}
fn internal_enum() {
    var value: resume_fixture::Internal.. = resume_fixture::Internal.Data { bytes: [1,2] };
    var encoder = goose_wire_direct_json::Encoder {}; var ws = goose_wire_workspace::DecodeWorkspace {}; var sink = Sink {}; var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    var state = goose_wire_generated::EncodeState_${Internal}<goose_wire_direct_json::Encoder> { value: value };
    loop { let result = goose_wire_generated::encode_resume_${Internal}(state, encoder, ws, lease, goose_wire_model::Limits {}, poll); assert(result != goose_wire_stream::DrainStatus.Error); if result == goose_wire_stream::DrainStatus.Complete { break; } sink.allow = true; }
    assert(sink.bytes == "{\"kind\":\"Data\",\"bytes\":[1,2]}" && ws.accounting.scratch_bytes == 0);
}
fn adjacent_enum() {
    var value: resume_fixture::Adjacent.. = resume_fixture::Adjacent.Data { inner: resume_fixture::Inner.Data { bytes: [1,2] } };
    var encoder = goose_wire_direct_json::Encoder {}; var ws = goose_wire_workspace::DecodeWorkspace {}; var sink = Sink {}; var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    var state = goose_wire_generated::EncodeState_${Adjacent}<goose_wire_direct_json::Encoder> { value: value };
    loop { let result = goose_wire_generated::encode_resume_${Adjacent}(state, encoder, ws, lease, goose_wire_model::Limits {}, poll); assert(result != goose_wire_stream::DrainStatus.Error); if result == goose_wire_stream::DrainStatus.Complete { break; } sink.allow = true; }
    assert(sink.bytes == "{\"t\":\"Data\",\"c\":{\"inner\":{\"Data\":{\"bytes\":[1,2]}}}}" && ws.accounting.scratch_bytes == 0);
}
fn untagged_enum() {
    var value: resume_fixture::Untagged.. = resume_fixture::Untagged.Data { bytes: [1,2] };
    var encoder = goose_wire_direct_json::Encoder {}; var ws = goose_wire_workspace::DecodeWorkspace {}; var sink = Sink {}; var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    var state = goose_wire_generated::EncodeState_${Untagged}<goose_wire_direct_json::Encoder> { value: value };
    loop { let result = goose_wire_generated::encode_resume_${Untagged}(state, encoder, ws, lease, goose_wire_model::Limits {}, poll); assert(result != goose_wire_stream::DrainStatus.Error); if result == goose_wire_stream::DrainStatus.Complete { break; } sink.allow = true; }
    assert(sink.bytes == "{\"bytes\":[1,2]}" && ws.accounting.scratch_bytes == 0);
}
fn converted() {
    var value = resume_fixture::Converted { 7 }; var encoder = goose_wire_direct_json::Encoder {}; var ws = goose_wire_workspace::DecodeWorkspace {}; var sink = Sink {}; var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    var state = goose_wire_generated::EncodeState_${Converted}<goose_wire_direct_json::Encoder> { value: value };
    resume_fixture::hook_calls = 0;
    loop { let result = goose_wire_generated::encode_resume_${Converted}(state, encoder, ws, lease, goose_wire_model::Limits {}, poll); assert(result != goose_wire_stream::DrainStatus.Error); if result == goose_wire_stream::DrainStatus.Complete { break; } sink.allow = true; }
    assert(sink.bytes == "7" && resume_fixture::hook_calls == 1 && ws.accounting.scratch_bytes == 0);
}
fn remote_fields() {
    var value = resume_fixture::Remote { 8 }; var encoder = goose_wire_direct_json::Encoder {}; var ws = goose_wire_workspace::DecodeWorkspace {}; var sink = Sink {}; var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    var state = goose_wire_generated::EncodeState_${Remote}<goose_wire_direct_json::Encoder> { value: value };
    resume_fixture::hook_calls = 0;
    loop { let result = goose_wire_generated::encode_resume_${Remote}(state, encoder, ws, lease, goose_wire_model::Limits {}, poll); assert(result != goose_wire_stream::DrainStatus.Error); if result == goose_wire_stream::DrainStatus.Complete { break; } sink.allow = true; }
    assert(sink.bytes == "{\"number\":8}" && resume_fixture::hook_calls == 1 && ws.accounting.scratch_bytes == 0);
}
fn owner_decode() {
    var target = resume_fixture::Owner {}; var parser = goose_wire_json::Parser {}; var doc = goose_wire_tape::DocumentOwner {}; var parsews = goose_wire_workspace::DecodeWorkspace {}; var codecws = goose_wire_workspace::DecodeWorkspace {};
    var state = goose_wire_generated::DecodeState_${Owner}<goose_wire_json::Parser> { parser: parser, target: target };
    resume_fixture::hook_calls = 0;
    assert(goose_wire_generated::begin_decode_json_${Owner}(state, doc, codecws, parsews));
    let first = goose_wire_generated::feed_decode_json_${Owner}(state, "{\"number\":", false, doc, codecws, parsews);
    match first { NeedInput => {}, _ => abort("owner constructed before final") }
    assert(resume_fixture::hook_calls == 0);
    let second = goose_wire_generated::feed_decode_json_${Owner}(state, "9}", true, doc, codecws, parsews);
    match second { Value payload => assert(payload.value.numbers == [9 as u8]), Error payload => abort(payload.error.detail), _ => abort("owner not constructed") }
    let repeated = goose_wire_generated::feed_decode_json_${Owner}(state, "", true, doc, codecws, parsews);
    match repeated { Value payload => assert(payload.value.numbers == [9 as u8]), _ => abort("owner final changed") }
    assert(resume_fixture::hook_calls == 1 && parsews.accounting.scratch_bytes == 0 && codecws.accounting.scratch_bytes == 0);
}
fn composed_fields() {
    var value = resume_fixture::Adapted {
        sequence: [1,2],
        map: goose_wire_value::OrderedMap<u16,goose_wire_model::Option<u16>> { entries: [goose_wire_value::Entry<u16,goose_wire_model::Option<u16>> { key: 3, value: goose_wire_model::Option<u16>.Some { value: 4 } }] },
        tuple: resume_fixture::Pair { number: 5, choice: goose_wire_model::Option<u16>.None },
        optional: goose_wire_model::Option<u16[]>.Some { value: [6,7] },
        tagged: goose_wire_model::Option<u8>.Some { value: 8 },
        profile: 9
    };
    var encoder = goose_wire_direct_json::Encoder {}; var ws = goose_wire_workspace::DecodeWorkspace {}; var sink = Sink {}; var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    var state = goose_wire_generated::EncodeState_${Adapted}<goose_wire_direct_json::Encoder> { value: value };
    loop { let result = goose_wire_generated::encode_resume_${Adapted}(state, encoder, ws, lease, goose_wire_model::Limits {}, poll); assert(result != goose_wire_stream::DrainStatus.Error); if result == goose_wire_stream::DrainStatus.Complete { break; } sink.allow = true; }
    assert(sink.bytes == "{\"sequence\":[\"1\",\"2\"],\"map\":{\"3\":4},\"tuple\":[5,{\"absent\":null}],\"optional\":[\"6\",\"7\"],\"tagged\":{\"full\":8},\"profile\":\"9\"}" && ws.accounting.scratch_bytes == 0);
}
fn variable_rows() {
    var value = resume_fixture::Rows { rows: [
        resume_fixture::Plain { id: 1, text: goose_wire_model::Text { bytes: "a" }, values: [1], enabled: true },
        resume_fixture::Plain { id: 2, text: goose_wire_model::Text { bytes: "longer" }, values: [2,3], enabled: false }
    ] };
    var baseline = goose_wire_direct_json::Encoder {}; var baseline_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_generated::encode_${Rows}(value, baseline, baseline_ws, goose_wire_model::Limits {}));
    var encoder = goose_wire_direct_json::Encoder {}; var ws = goose_wire_workspace::DecodeWorkspace {}; var sink = Sink {}; var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    var state = goose_wire_generated::EncodeState_${Rows}<goose_wire_direct_json::Encoder> { value: value };
    loop { let result = goose_wire_generated::encode_resume_${Rows}(state, encoder, ws, lease, goose_wire_model::Limits {}, poll); assert(result != goose_wire_stream::DrainStatus.Error); if result == goose_wire_stream::DrainStatus.Complete { break; } sink.allow = true; }
    assert(sink.bytes == baseline.output && ws.accounting.scratch_bytes == 0);
}
fn owned_failure() {
    var value: resume_fixture::Failing.. = resume_fixture::Failing.Data { items: [resume_fixture::Broken { 1 }] };
    var encoder = goose_wire_direct_json::Encoder {}; var ws = goose_wire_workspace::DecodeWorkspace {}; var sink = Sink {}; var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    var state = goose_wire_generated::EncodeState_${Failing}<goose_wire_direct_json::Encoder> { value: value };
    resume_fixture::hook_calls = 0;
    loop { let result = goose_wire_generated::encode_resume_${Failing}(state, encoder, ws, lease, goose_wire_model::Limits {}, poll); if result == goose_wire_stream::DrainStatus.Error { break; } assert(result == goose_wire_stream::DrainStatus.NeedOutput && ws.path.len == 0); sink.allow = true; }
    assert(resume_fixture::hook_calls == 1 && ws.error.category == goose_wire_error::Category.Conversion);
    assert(ws.path.len == 0 && ws.accounting.scratch_bytes == 0 && ws.error.path.len == 4);
    assert(ws.error.path[0].kind == goose_wire_error::SegmentKind.Variant && ws.error.path[0].excerpt == "Data");
    assert(ws.error.path[1].kind == goose_wire_error::SegmentKind.Field && ws.error.path[1].excerpt == "items");
    assert(ws.error.path[2].kind == goose_wire_error::SegmentKind.Index && ws.error.path[2].id == 0);
    assert(ws.error.path[3].kind == goose_wire_error::SegmentKind.Field && ws.error.path[3].excerpt == "value");
}
fn owned_map_failure() {
    var value = resume_fixture::MapFailure { entries: goose_wire_value::OrderedMap<goose_wire_model::Text,resume_fixture::Broken> { entries: [goose_wire_value::Entry<goose_wire_model::Text,resume_fixture::Broken> { key: goose_wire_model::Text { bytes: "item" }, value: resume_fixture::Broken { 1 } }] } };
    var encoder = goose_wire_direct_json::Encoder {}; var ws = goose_wire_workspace::DecodeWorkspace {}; var sink = Sink {}; var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    var state = goose_wire_generated::EncodeState_${MapFailure}<goose_wire_direct_json::Encoder> { value: value };
    loop { let result = goose_wire_generated::encode_resume_${MapFailure}(state, encoder, ws, lease, goose_wire_model::Limits {}, poll); if result == goose_wire_stream::DrainStatus.Error { break; } assert(result == goose_wire_stream::DrainStatus.NeedOutput && ws.path.len == 0); sink.allow = true; }
    assert(ws.error.category == goose_wire_error::Category.Conversion && ws.error.path.len == 3);
    assert(ws.error.path[0].kind == goose_wire_error::SegmentKind.Field && ws.error.path[0].excerpt == "entries");
    assert(ws.error.path[1].kind == goose_wire_error::SegmentKind.Key && ws.error.path[1].id == 0 && ws.error.path[1].excerpt == "item");
    assert(ws.error.path[2].kind == goose_wire_error::SegmentKind.Field && ws.error.path[2].excerpt == "value");
    assert(ws.path.len == 0 && ws.accounting.scratch_bytes == 0);
}
fn mixed_bytes(value: resume_fixture::Mixed..&, expected: const u8[:]) {
    var encoder = goose_wire_direct_json::Encoder {}; var ws = goose_wire_workspace::DecodeWorkspace {}; var sink = Sink {}; var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    var state = goose_wire_generated::EncodeState_${Mixed}<goose_wire_direct_json::Encoder> { value: value };
    loop { let result = goose_wire_generated::encode_resume_${Mixed}(state, encoder, ws, lease, goose_wire_model::Limits {}, poll); assert(result != goose_wire_stream::DrainStatus.Error); if result == goose_wire_stream::DrainStatus.Complete { break; } assert(ws.path.len == 0); sink.allow = true; }
    assert(sink.bytes == expected && ws.accounting.scratch_bytes == 0);
}
fn mixed_rejected(value: resume_fixture::Mixed..&, name: const u8[:], index: u64) {
    var encoder = goose_wire_direct_json::Encoder {}; var ws = goose_wire_workspace::DecodeWorkspace {}; var sink = Sink {}; var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    var state = goose_wire_generated::EncodeState_${Mixed}<goose_wire_direct_json::Encoder> { value: value };
    resume_fixture::hook_calls = 0;
    assert(goose_wire_generated::encode_resume_${Mixed}(state, encoder, ws, lease, goose_wire_model::Limits {}, poll) == goose_wire_stream::DrainStatus.Error);
    assert(ws.error.category == goose_wire_error::Category.UnknownVariant && ws.error.path.len == 1 && ws.error.path[0].id == index && ws.error.path[0].excerpt == name);
    assert(sink.bytes.len == 0 && resume_fixture::hook_calls == 0 && ws.path.len == 0 && ws.accounting.scratch_bytes == 0);
}
fn variant_policies() {
    var tagged: resume_fixture::Mixed.. = resume_fixture::Mixed.Tagged { value: 1 };
    var hidden: resume_fixture::Mixed.. = resume_fixture::Mixed.Hidden { secret: resume_fixture::HiddenPayload { bytes: [9,10] } };
    var decode_only: resume_fixture::Mixed.. = resume_fixture::Mixed.DecodeOnly { value: 2 };
    var encode_only: resume_fixture::Mixed.. = resume_fixture::Mixed.EncodeOnly { value: 3 };
    var plain: resume_fixture::Mixed.. = resume_fixture::Mixed.Plain { value: 4 };
    mixed_bytes(tagged, "{\"kind\":\"Tagged\",\"value\":1}");
    mixed_rejected(hidden, "Hidden", 1); mixed_rejected(decode_only, "DecodeOnly", 2);
    mixed_bytes(encode_only, "{\"kind\":\"EncodeOnly\",\"value\":3}");
    mixed_bytes(plain, "{\"value\":4}");
    var adjacent: resume_fixture::MixedAdjacent.. = resume_fixture::MixedAdjacent.Plain { value: 5 };
    var encoder = goose_wire_direct_json::Encoder {}; var ws = goose_wire_workspace::DecodeWorkspace {}; var sink = Sink {}; var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    var state = goose_wire_generated::EncodeState_${MixedAdjacent}<goose_wire_direct_json::Encoder> { value: adjacent };
    loop { let result = goose_wire_generated::encode_resume_${MixedAdjacent}(state, encoder, ws, lease, goose_wire_model::Limits {}, poll); assert(result != goose_wire_stream::DrainStatus.Error); if result == goose_wire_stream::DrainStatus.Complete { break; } sink.allow = true; }
    assert(sink.bytes == "{\"value\":5}" && ws.accounting.scratch_bytes == 0);
}
fn identifiers() {
    var value = resume_fixture::Identifier.First;
    var document = goose_wire_tape::DocumentOwner {}; var ws = goose_wire_workspace::DecodeWorkspace {};
    var state = goose_wire_generated::EncodeState_${Identifier}<goose_wire_tape::DocumentOwner> { value: value };
    assert(goose_wire_encode::begin(document, ws, goose_wire_model::Limits {}));
    assert(goose_wire_generated::resume_push(state, ws, ${identifier_id}));
    assert(goose_wire_generated::resume_step_${identifier_id}(value, state, 0, document, ws));
    assert(goose_wire_encode::finish(document, ws) && document.tokens[0].kind == goose_wire_model::TEXT);
    assert(ws.path.len == 0 && ws.accounting.scratch_bytes == 0);
    var parser = goose_wire_json::Parser {}; var doc = goose_wire_tape::DocumentOwner {}; var parsews = goose_wire_workspace::DecodeWorkspace {}; var codecws = goose_wire_workspace::DecodeWorkspace {};
    var reader = goose_wire_generated::DecodeState_${Identifier}<goose_wire_json::Parser> { parser: parser };
    assert(goose_wire_generated::begin_decode_json_${Identifier}(reader, doc, codecws, parsews));
    let result = goose_wire_generated::feed_decode_json_${Identifier}(reader, "\"unknown\"", true, doc, codecws, parsews);
    match result { Value item => assert(item.value == resume_fixture::Identifier.Other), Error item => abort(item.error.detail), _ => abort("identifier suspended after final") }
}
fn main() { hooks(); cancelled(); wrong_sink(); output_options(); recursive_fields(); nested_enum(); flat_fields(); internal_enum(); adjacent_enum(); untagged_enum(); converted(); remote_fields(); owner_decode(); composed_fields(); variable_rows(); owned_failure(); owned_map_failure(); variant_policies(); identifiers(); }
GOOSE
} > "$work/resume_check.goose"
"$compiler" "$work/resume_check.goose"
