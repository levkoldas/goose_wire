import std;
import api;
import transcode;
import model;
import error;
import workspace;
import tape;
import descriptor;
import encode;
import decode;
import integer;
import json_format;
import msgpack;
import direct_binary;
import json_dialect;
import ndjson;
import bincode;
import borsh;
import urlencoded;
import delimited;

struct Payload { number: u16, text: const u8[] }
enum PayloadOutcome { Value { value: Payload }, Error { error: goose_wire_error::Error } }
var encode_calls: u32 = 0;
var decode_calls: u32 = 0;
fn encode_payload<E>(value: Payload&, backend: E&, ws: goose_wire_workspace::DecodeWorkspace&,
                      limits: goose_wire_model::Limits) -> bool {
    encode_calls++;
    if !goose_wire_encode::begin(backend, ws, limits) { return false; }
    if !goose_wire_encode::begin_compound(backend, ws, goose_wire_model::TUPLE, true, 2, 0) ||
       !goose_wire_encode::unsigned(backend, ws, goose_wire_model::U16, goose_wire_integer::from_u64(value.number)) ||
       !goose_wire_encode::text(backend, ws, value.text) || !goose_wire_encode::end_compound(backend, ws) ||
       !goose_wire_encode::finish(backend, ws) {
        goose_wire_encode::abort(backend, ws);
        return false;
    }
    return true;
}
// Same owned Outcome and entry signature emitted by derive/derive.goose. No
// default Payload is constructed in an error path, and text is copied to owned
// result storage rather than retained as a scratch/document slice.
fn decode_payload(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> PayloadOutcome.. {
    decode_calls++;
    fn failure() {
        goose_wire_decode::decorate_error(value, ws);
        return PayloadOutcome.Error { error: copy(ws.error) } from decode_payload;
    }
    if !goose_wire_workspace::begin(ws, value.owner.format, ws.limits, value.owner.profile) { failure(); }
    let cursor, made = goose_wire_decode::make(value, ws);
    if !made || !goose_wire_decode::open(cursor, ws, false) { failure(); }
    let first, have_first = goose_wire_decode::next_element(cursor, ws);
    if !have_first { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "missing number"); failure(); }
    let number, number_ok = goose_wire_decode::unsigned(first, ws, 16);
    if !number_ok || !goose_wire_decode::finish_child(cursor, first, ws) { failure(); }
    let second, have_second = goose_wire_decode::next_element(cursor, ws);
    if !have_second { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "missing text"); failure(); }
    let text, text_ok = goose_wire_decode::text(second, ws);
    if !text_ok || !goose_wire_decode::finish_child(cursor, second, ws) ||
       !goose_wire_decode::close(cursor, ws) || !goose_wire_decode::complete(cursor, ws) { failure(); }
    return PayloadOutcome.Value { value: Payload { number: number as u16, text: text } };
}
fn descriptors(graph: goose_wire_descriptor::DescriptorGraph&) {
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::TUPLE, edge_start: 0, edge_count: 2, arity: 2 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 1, kind: goose_wire_model::U16 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 2, kind: goose_wire_model::TEXT });
    graph.edges.append([1, 2]);
}
fn owned_next_and_exact() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    descriptors(graph);
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    var decode_ws = goose_wire_workspace::DecodeWorkspace {};
    var cursor: u64 = 0;
    decode_calls = 0;
    let first = goose_wire_api::decode_next<PayloadOutcome..>("[256,\"owned\"] [7,\"next\"]", goose_wire_model::Format.JSON,
        cursor, graph, 0, parse_ws, decode_ws, goose_wire_api::Options {}, decode_payload);
    assert(cursor == 13 && decode_calls == 1);
    assert(parse_ws.accounting.result_bytes == 0 && parse_ws.accounting.retained_tokens == 0);
    assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(decode_ws));
    let second = goose_wire_api::decode_next<PayloadOutcome..>("[256,\"owned\"] [7,\"next\"]", goose_wire_model::Format.JSON,
        cursor, graph, 0, parse_ws, decode_ws, goose_wire_api::Options {}, decode_payload);
    assert(cursor == 24 && decode_calls == 2);
    match first { Value got => assert(got.value.number == 256 && got.value.text == "owned"), Error => assert(false), }
    match second { Value got => assert(got.value.number == 7 && got.value.text == "next"), Error => assert(false), }
    assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(decode_ws));
    let exact = goose_wire_api::decode_exact<PayloadOutcome..>("[1,\"a\"] [2,\"b\"]", goose_wire_model::Format.JSON,
        graph, 0, parse_ws, decode_ws, goose_wire_api::Options {}, decode_payload);
    match exact { Error failed => assert(failed.error.category == goose_wire_error::Category.Syntax), Value => assert(false), }
    assert(decode_calls == 2);
    assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(decode_ws));
    let bad = goose_wire_api::decode_slice<PayloadOutcome..>("[70000,\"a\"]", goose_wire_model::Format.JSON,
        graph, 0, parse_ws, decode_ws, goose_wire_api::Options {}, decode_payload);
    assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(decode_ws));
    match bad { Error failed => assert(failed.error.category == goose_wire_error::Category.Range), Value => assert(false), }
}
fn output_contracts() {
    var value = Payload { 256, "x" };
    var ws = goose_wire_workspace::DecodeWorkspace {};
    encode_calls = 0;
    let owned = goose_wire_api::to_bytes(value, goose_wire_model::Format.JSON, ws, goose_wire_model::Limits {}, goose_wire_api::Options {}, encode_payload);
    assert(encode_calls == 1 && ws.accounting.model_tokens == 0);
    assert(goose_wire_workspace::reset(ws));
    match owned { Value bytes => assert(bytes.value == "[256,\"x\"]"), Error => assert(false), }
    var output: u8[>..<] = "prefix";
    let failed = goose_wire_api::encode_append(value, goose_wire_model::Format.JSON, output, ws,
        goose_wire_model::Limits { output_bytes: 4 }, goose_wire_api::Options {}, encode_payload);
    assert(!failed.success && failed.bytes_written == 0 && output == "prefix" && encode_calls == 2);
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws));
    let appended = goose_wire_api::encode_append(value, goose_wire_model::Format.JSON, output, ws,
        goose_wire_model::Limits {}, goose_wire_api::Options {}, encode_payload);
    assert(appended.success && appended.bytes_written == 9 && output == "prefix[256,\"x\"]");
    assert(goose_wire_workspace::reset(ws));
    var fixed: u8[12] = [42; 12];
    var capacity = fixed[..4];
    let short = goose_wire_api::encode_fixed(value, goose_wire_model::Format.JSON, capacity, ws,
        goose_wire_model::Limits {}, goose_wire_api::Options {}, encode_payload);
    assert(!short.success && short.bytes_written == 4 && fixed[..4] == "[256" && fixed[4] == 42);
    assert(ws.error.category == goose_wire_error::Category.InvalidLength && encode_calls == 4);
    assert(goose_wire_workspace::reset(ws));
    var whole = fixed[..];
    let enough = goose_wire_api::encode_fixed(value, goose_wire_model::Format.JSON, whole, ws,
        goose_wire_model::Limits {}, goose_wire_api::Options {}, encode_payload);
    assert(enough.success && enough.bytes_written == 9 && fixed[..9] == "[256,\"x\"]" && fixed[9] == 42);
    assert(goose_wire_workspace::reset(ws));
    let canonical = goose_wire_api::to_bytes(value, goose_wire_model::Format.JSON, ws, goose_wire_model::Limits {},
        goose_wire_api::Options { json: goose_wire_json::WriteOptions { style: goose_wire_json::Style.JCS } }, encode_payload);
    match canonical { Value bytes => assert(bytes.value == "[256,\"x\"]"), Error => assert(false), }
    assert(encode_calls == 6);
}
fn buffered_limits(target: goose_wire_model::Format, options: goose_wire_api::Options, expected: const u8[:]) {
    var value = Payload { 256, "x" };
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let length = expected.len as u64;
    var output: u8[>..<] = "prefix";
    let denied = goose_wire_api::encode_append(value, target, output, ws, goose_wire_model::Limits { output_bytes: 0 }, options, encode_payload);
    assert(!denied.success && ws.error.category == goose_wire_error::Category.LimitExceeded && output == "prefix");
    assert(ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
    assert(goose_wire_workspace::reset(ws));
    // Previous operation limits survive reset but must not override this call.
    match goose_wire_api::to_bytes(value, target, ws, goose_wire_model::Limits { output_bytes: length }, options, encode_payload) {
        Value bytes => assert(bytes.value == expected),
        Error => assert(false),
    }
    assert(ws.accounting.result_bytes == length && ws.accounting.output_bytes == length);
    assert(ws.accounting.result_components.decoded_text == 0 && ws.accounting.scratch_bytes == 0);
    let result = ws.accounting.peak_result_bytes;
    let work = ws.accounting.work;
    for limits in [goose_wire_model::Limits { result_bytes: result - 1 }, goose_wire_model::Limits { work: work - 1 }] {
        assert(goose_wire_workspace::reset(ws));
        let failed = goose_wire_api::encode_append(value, target, output, ws, limits, options, encode_payload);
        assert(!failed.success && ws.error.category == goose_wire_error::Category.LimitExceeded && output == "prefix");
        assert(ws.accounting.result_bytes == 0 && ws.accounting.result_components.decoded_text == 0);
        assert(ws.accounting.scratch_bytes == 0 && ws.accounting.retained_tokens == 0);
        if target == goose_wire_model::Format.CBOR && limits.result_bytes == result - 1 {
            assert(ws.accounting.output_bytes == 0);
        }
    }
    assert(goose_wire_workspace::reset(ws));
    let exact = goose_wire_api::encode_append(value, target, output, ws,
        goose_wire_model::Limits { result_bytes: result, work: work, output_bytes: length }, options, encode_payload);
    assert(exact.success && output[6..] == expected);
}
fn reused_binary_output() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var encoder = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::Postcard> {};
    var value = Payload { 256, "x" };
    let first = goose_wire_api::to_bytes_with_backend(value, encoder, ws, goose_wire_model::Limits {}, encode_payload);
    assert(goose_wire_workspace::reset(ws));
    value.number = 7;
    let second = goose_wire_api::to_bytes_with_backend(value, encoder, ws,
        goose_wire_model::Limits { output_bytes: 3, result_bytes: 3 }, encode_payload);
    match first { Value bytes => assert(bytes.value == "\x80\x02\x01x"), Error => assert(false), }
    match second { Value bytes => assert(bytes.value == "\x07\x01x"), Error => assert(false), }
    assert(encoder.output == "\x80\x02\x01x\x07\x01x" && ws.accounting.result_bytes == 3);
}
root struct SeedState { calls: u32 = 0, total: u64 = 0, values: u16[>..<] = [] }
fn seed(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, state: SeedState&) -> bool {
    state.calls++;
    let value, ok = goose_wire_decode::unsigned(cursor, ws, 16);
    if !ok { return false; }
    if !goose_wire_workspace::reserve_result(ws, 2, 0) { return false; }
    state.values.push(value as u16);
    state.total += value;
    return true;
}
struct Pair { first: u16 = 99, second: u16 = 88, calls: u32 = 0 }
fn update(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, target: Pair&) -> bool {
    target.calls++;
    if !goose_wire_decode::open(cursor, ws, false) { return false; }
    let first, have_first = goose_wire_decode::next_element(cursor, ws);
    if !have_first { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "missing first"); }
    let value, ok = goose_wire_decode::unsigned(first, ws, 16);
    if !ok || !goose_wire_decode::finish_child(cursor, first, ws) { return false; }
    target.first = value as u16;
    let second, have_second = goose_wire_decode::next_element(cursor, ws);
    if !have_second { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "missing second"); }
    let next, accepted = goose_wire_decode::unsigned(second, ws, 16);
    if !accepted || !goose_wire_decode::finish_child(cursor, second, ws) { return false; }
    target.second = next as u16;
    return goose_wire_decode::close(cursor, ws);
}
fn stateful_contracts() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    var decode_ws = goose_wire_workspace::DecodeWorkspace {};
    var state = SeedState {};
    assert(goose_wire_api::decode_with_seed("7", goose_wire_model::Format.JSON, state, graph, 0,
        parse_ws, decode_ws, goose_wire_api::Options {}, seed));
    assert(state.calls == 1 && state.total == 7);
    assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(decode_ws));
    assert(!goose_wire_api::decode_with_seed("8 9", goose_wire_model::Format.JSON, state, graph, 0,
        parse_ws, decode_ws, goose_wire_api::Options {}, seed));
    assert(state.calls == 1 && state.total == 7);
    assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(decode_ws));
    var pair = Pair {};
    assert(!goose_wire_api::decode_in_place("[7,70000]", goose_wire_model::Format.JSON, pair, graph, 0,
        parse_ws, decode_ws, goose_wire_api::Options {}, update));
    assert(pair.first == 7 && pair.second == 88 && pair.calls == 1);
    assert(decode_ws.error.category == goose_wire_error::Category.Range);
    assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(decode_ws));
    assert(goose_wire_api::decode_in_place("[3,4]", goose_wire_model::Format.JSON, pair, graph, 0,
        parse_ws, decode_ws, goose_wire_api::Options {}, update));
    assert(pair.first == 3 && pair.second == 4 && pair.calls == 2);
}
fn count_completion(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, success: bool) -> u64 {
    assert(success && document.published && ws.state == goose_wire_model::State.Complete);
    return document.tokens.len as u64;
}
fn custom_completion() {
    var value = Payload { 256, "x" };
    var document = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let count = goose_wire_api::encode<u64>(value, document, ws,
        goose_wire_model::Limits {}, encode_payload, count_completion);
    assert(count == 3);
}
fn interop() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    descriptors(graph);
    let formats: goose_wire_model::Format[4] = [goose_wire_model::Format.JSON, goose_wire_model::Format.CBOR,
        goose_wire_model::Format.MessagePack, goose_wire_model::Format.Postcard];
    for source in formats {
        for target in formats {
            var value = Payload { 256, "x" };
            var source_ws = goose_wire_workspace::DecodeWorkspace {};
            let bytes = goose_wire_api::to_bytes(value, source, source_ws, goose_wire_model::Limits {}, goose_wire_api::Options {}, encode_payload);
            match bytes {
                Value input => {
                    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
                    var decode_ws = goose_wire_workspace::DecodeWorkspace {};
                    var write_ws = goose_wire_workspace::DecodeWorkspace {};
                    var output: u8[>..<] = "!";
                    let result = goose_wire_transcode::transcode_typed<PayloadOutcome..>(input.value, source, target,
                        graph, 0, parse_ws, decode_ws, write_ws, output, goose_wire_api::Options {}, decode_payload, encode_payload);
                    assert(result.success && result.input_consumed == input.value.len as u64);
                    assert(result.bytes_written == (output.len - 1) as u64 && output[0] == '!');
                    assert(result.fidelity == goose_wire_model::Fidelity.Transformed && write_ws.accounting.model_tokens == 0);
                    match target {
                        JSON => assert(output[1..] == "[256,\"x\"]"),
                        CBOR => assert(output[1..] == "\x82\x19\x01\x00\x61x"),
                        MessagePack => assert(output[1..] == "\x92\xCD\x01\x00\xA1x"),
                        Postcard => assert(output[1..] == "\x80\x02\x01x"),
                        _ => assert(false),
                    }
                    assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(decode_ws));
                    let decoded = goose_wire_api::decode_exact<PayloadOutcome..>(output[1..], target, graph, 0,
                        parse_ws, decode_ws, goose_wire_api::Options {}, decode_payload);
                    match decoded { Value got => assert(got.value.number == 256 && got.value.text == "x"), Error => assert(false), }
                },
                Error => assert(false),
            }
        }
    }
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    var decode_ws = goose_wire_workspace::DecodeWorkspace {};
    var write_ws = goose_wire_workspace::DecodeWorkspace { limits: goose_wire_model::Limits { output_bytes: 2 } };
    var output: u8[>..<] = "prefix";
    let failure = goose_wire_transcode::transcode_typed<PayloadOutcome..>("[256,\"x\"]", goose_wire_model::Format.JSON,
        goose_wire_model::Format.CBOR, graph, 0, parse_ws, decode_ws, write_ws, output, goose_wire_api::Options {}, decode_payload, encode_payload);
    assert(!failure.success && failure.bytes_written == 0 && output == "prefix");
}
fn document_roundtrip<O, Write, Parse>(target: goose_wire_model::Format, options: O, expected: const u8[:]) {
    var value = Payload { 256, "x" };
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let before = encode_calls;
    let limits = goose_wire_model::Limits { result_bytes: expected.len as u64 };
    let encoded = goose_wire_api::to_document_bytes(value, target, ws, limits, options, encode_payload, Write);
    match encoded {
        Value bytes => { assert(bytes.value == expected); },
        Error failure => abort(failure.error.detail),
    }
    assert(encode_calls == before + 1 && ws.accounting.result_bytes == expected.len);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.retained_tokens == 0);
    assert(goose_wire_workspace::reset(ws));
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    ws.limits = goose_wire_model::Limits {};
    let decoded = goose_wire_api::from_document_bytes<PayloadOutcome..>(expected, parse_ws, ws, options, Parse, decode_payload);
    match decoded {
        Value item => assert(item.value.number == 256 && item.value.text == "x"),
        Error failure => abort(failure.error.detail),
    }
    assert(parse_ws.accounting.result_bytes == 0 && parse_ws.accounting.retained_tokens == 0);
    assert(goose_wire_workspace::reset(ws));
    let denied = goose_wire_api::to_document_bytes(value, target, ws,
        goose_wire_model::Limits { result_bytes: expected.len as u64 - 1 }, options, encode_payload, Write);
    match denied {
        Value => abort("typed writer exceeded result budget"),
        Error failure => assert(failure.error.category == goose_wire_error::Category.LimitExceeded),
    }
    assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0 && ws.accounting.retained_tokens == 0);
}
fn rust_roundtrip<O, Write, Parse>(target: goose_wire_model::Format, options: O, expected: const u8[:]) {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    descriptors(graph);
    fn write(value: goose_wire_tape::ValueRef, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, config: O) -> bool {
        return Write(value, graph, 0, out, ws, config);
    }
    fn read(input: const u8[:], doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, config: O) -> bool {
        return Parse(input, graph, 0, doc, ws, config);
    }
    document_roundtrip(target, options, expected, write, read);
}
fn document_codecs() {
    for format in [goose_wire_model::Format.JSON5, goose_wire_model::Format.JSONC] {
        document_roundtrip(format, goose_wire_json_dialect::Options { format: format }, "[256,\"x\"]",
            goose_wire_json_dialect::write_value, goose_wire_json_dialect::parse_document);
    }
    document_roundtrip(goose_wire_model::Format.NDJSON, goose_wire_ndjson::Options {}, "256\n\"x\"\n",
        goose_wire_ndjson::write_value, goose_wire_ndjson::parse_document);
    rust_roundtrip(goose_wire_model::Format.Bincode, goose_wire_bincode::Options {}, "\xfb\x00\x01\x01x",
        goose_wire_bincode::write_value, goose_wire_bincode::parse_document);
    rust_roundtrip(goose_wire_model::Format.Borsh, goose_wire_borsh::Options {}, "\x00\x01\x01\x00\x00\x00x",
        goose_wire_borsh::write_value, goose_wire_borsh::parse_document);
}
fn text_targets() {
    var doc = goose_wire_tape::DocumentOwner {};
    var parser = goose_wire_workspace::DecodeWorkspace {};
    for strict in [true, false] {
        assert(goose_wire_urlencoded::parse_document("a=42&b=false&c=1.25", doc, parser, goose_wire_urlencoded::Options { record: strict }));
        var ws = goose_wire_workspace::DecodeWorkspace {};
        let a, first = goose_wire_decode::make(goose_wire_tape::ValueRef { doc, doc.epoch, 2 }, ws);
        let value, parsed = goose_wire_decode::unsigned(a, ws, 8);
        assert(first && parsed == strict && (!strict || value == 42));
        assert(goose_wire_workspace::reset(ws));
        let b, second = goose_wire_decode::make(goose_wire_tape::ValueRef { doc, doc.epoch, 4 }, ws);
        let flag, valid = goose_wire_decode::boolean(b, ws);
        assert(second && valid == strict && !flag);
        assert(goose_wire_workspace::reset(ws));
        let c, third = goose_wire_decode::make(goose_wire_tape::ValueRef { doc, doc.epoch, 6 }, ws);
        let price, accepted = goose_wire_decode::float64(c, ws);
        assert(third && accepted == strict && (!strict || price == 1.25));
        assert(doc.tokens[2].kind == goose_wire_model::TEXT && goose_wire_workspace::reset(parser));
    }
    assert(goose_wire_delimited::parse_document("-7,x\n", doc, parser));
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let row, made = goose_wire_decode::make(goose_wire_tape::ValueRef { doc, doc.epoch, 1 }, ws);
    assert(made && goose_wire_decode::open(row, ws, false));
    let number, found = goose_wire_decode::next_element(row, ws);
    let value, valid = goose_wire_decode::signed(number, ws, 16);
    assert(found && valid && value == -7);
}
fn main() {
    owned_next_and_exact();
    output_contracts();
    buffered_limits(goose_wire_model::Format.JSON, goose_wire_api::Options { json: goose_wire_json::WriteOptions { style: goose_wire_json::Style.JCS } }, "[256,\"x\"]");
    buffered_limits(goose_wire_model::Format.JSON, goose_wire_api::Options { json: goose_wire_json::WriteOptions { decimal_binary64: true } }, "[256,\"x\"]");
    var deterministic = goose_wire_api::Options {};
    deterministic.cbor.deterministic = true;
    buffered_limits(goose_wire_model::Format.CBOR, deterministic, "\x82\x19\x01\x00\x61x");
    reused_binary_output();
    stateful_contracts();
    custom_completion();
    interop();
    replacement_and_values();
    readability();
    document_codecs();
    cursor_offsets();
    external_variant_limits();
    binary_projection_limits();
    text_targets();
    print("typed API ownership, callbacks, output atomicity, capacity and four-format transcoding passed");
}

fn encode_readable<E>(value: bool&, backend: E&, ws: goose_wire_workspace::DecodeWorkspace&, limits: goose_wire_model::Limits) -> bool {
    if !goose_wire_encode::begin(backend, ws, limits) { return false; }
    var success = false;
    if goose_wire_encode::is_human_readable(backend) {
        success = goose_wire_encode::text(backend, ws, if value { "enabled" } else { "disabled" });
    } else {
        let bytes: u8[1] = [if value { 1 } else { 0 }];
        success = goose_wire_encode::bytes(backend, ws, bytes);
    }
    if success { success = goose_wire_encode::finish(backend, ws); }
    if !success { goose_wire_encode::abort(backend, ws); }
    return success;
}
fn readability() {
    var value = true;
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var options = goose_wire_api::Options {};
    options.json.style = goose_wire_json::Style.JCS;
    match goose_wire_api::to_bytes(value, goose_wire_model::Format.JSON, ws, goose_wire_model::Limits {}, options, encode_readable) {
        Value encoded => { assert(encoded.value == "\"enabled\""); },
        Error failure => { print(failure.error.detail); assert(false); },
    }
    assert(goose_wire_workspace::reset(ws));
    match goose_wire_api::to_bytes(value, goose_wire_model::Format.CBOR, ws, goose_wire_model::Limits {}, goose_wire_api::Options {}, encode_readable) {
        Value encoded => { assert(encoded.value == "\x41\x01"); },
        Error failure => { print(failure.error.detail); assert(false); },
    }
}

enum PairOutcome { Value { value: Pair }, Error { error: goose_wire_error::Error } }
fn decode_pair(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> PairOutcome.. {
    if !goose_wire_workspace::begin(ws, value.owner.format, ws.limits, value.owner.profile) {
        return PairOutcome.Error { ws.error };
    }
    let cursor, made = goose_wire_decode::make(value, ws);
    var result = Pair {};
    if !made || !update(cursor, ws, result) || !goose_wire_decode::complete(cursor, ws) {
        return PairOutcome.Error { ws.error };
    }
    return PairOutcome.Value { result };
}
fn replacement_and_values() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    var parsews = goose_wire_workspace::DecodeWorkspace {};
    var decodews = goose_wire_workspace::DecodeWorkspace {};
    var pair = Pair {};
    assert(!goose_wire_api::decode_replace<PairOutcome>("[7,70000]", goose_wire_model::Format.JSON, pair, graph, 0,
        parsews, decodews, goose_wire_api::Options {}, decode_pair));
    assert(pair.first == 99 && pair.second == 88 && pair.calls == 0);
    assert(goose_wire_workspace::reset(parsews) && goose_wire_workspace::reset(decodews));
    assert(goose_wire_api::decode_replace<PairOutcome>("[7,8]", goose_wire_model::Format.JSON, pair, graph, 0,
        parsews, decodews, goose_wire_api::Options {}, decode_pair));
    assert(pair.first == 7 && pair.second == 8 && pair.calls == 1);
    var original = Payload { 256, "model" };
    var encodews = goose_wire_workspace::DecodeWorkspace {};
    match goose_wire_api::to_value(original, encodews, goose_wire_model::Limits {}, true, encode_payload) {
        Error failure => { print(failure.error.detail); assert(false); },
        Value owned => {
            assert(goose_wire_workspace::reset(encodews));
            var loadws = goose_wire_workspace::DecodeWorkspace {};
            var resultws = goose_wire_workspace::DecodeWorkspace {};
            match goose_wire_api::from_value<PayloadOutcome..>(owned.value, loadws, resultws, decode_payload) {
                Error failure => { print(failure.error.detail); assert(false); },
                Value result => { assert(result.value.number == 256 && result.value.text == "model"); },
            }
            assert(loadws.accounting.result_bytes == 0 && loadws.accounting.retained_tokens == 0);
        },
    }
}

fn cursor_offsets() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    descriptors(graph);
    var parser = goose_wire_workspace::DecodeWorkspace {};
    var codec = goose_wire_workspace::DecodeWorkspace {};
    var cursor: u64 = 0;
    let input = "[7,\"a\"][7,\"a\"][70000,\"a\"][!";
    for i in 2 {
        match goose_wire_api::decode_next<PayloadOutcome..>(input, goose_wire_model::Format.JSON,
                cursor, graph, 0, parser, codec, goose_wire_api::Options {}, decode_payload) {
            Value got => assert(got.value.number == 7 && cursor == (i as u64 + 1) * 7),
            Error failed => abort(failed.error.detail),
        }
        let budget = parser.accounting.work;
        assert(goose_wire_workspace::reset(parser) && goose_wire_workspace::reset(codec));
        if i == 0 { parser.limits.work = budget; }
    }
    parser.limits = goose_wire_model::Limits {};
    match goose_wire_api::decode_next<PayloadOutcome..>(input, goose_wire_model::Format.JSON,
            cursor, graph, 0, parser, codec, goose_wire_api::Options {}, decode_payload) {
        Value => assert(false),
        Error failed => assert(failed.error.category == goose_wire_error::Category.Range && failed.error.offset == 15 && cursor == 14),
    }
    assert(goose_wire_workspace::reset(parser) && goose_wire_workspace::reset(codec));
    cursor = 25;
    match goose_wire_api::decode_next<PayloadOutcome..>(input, goose_wire_model::Format.JSON,
            cursor, graph, 0, parser, codec, goose_wire_api::Options {}, decode_payload) {
        Value => assert(false),
        Error failed => assert(failed.error.category == goose_wire_error::Category.Syntax && failed.error.offset == 26 && cursor == 25),
    }
}

fn empty_variant<E>(kind: u8&, backend: E&, ws: goose_wire_workspace::DecodeWorkspace&, limits: goose_wire_model::Limits) -> bool {
    if !goose_wire_encode::begin(backend, ws, limits) { return false; }
    if !goose_wire_encode::begin_compound(backend, ws, kind, true, 0, 0) ||
       !goose_wire_encode::identity(backend, ws, 0, "Event", "V") ||
       !goose_wire_encode::end_compound(backend, ws) || !goose_wire_encode::finish(backend, ws) {
        goose_wire_encode::abort(backend, ws);
        return false;
    }
    return true;
}
fn external_variant_limits() {
    for target in [goose_wire_model::Format.JSON, goose_wire_model::Format.CBOR, goose_wire_model::Format.MessagePack] {
        for canonical in [false, true] {
            if canonical && target == goose_wire_model::Format.MessagePack { continue; }
            var options = goose_wire_api::Options {};
            if canonical { options.json.style = goose_wire_json::Style.JCS; options.cbor.deterministic = true; }
            for shape in [goose_wire_model::VARIANT_TUPLE, goose_wire_model::VARIANT_STRUCT] {
                var kind = shape;
                for limit in 3 {
                    var ws = goose_wire_workspace::DecodeWorkspace {};
                    let limits = goose_wire_model::Limits { depth: if limit == 1 { 1 } else { 2 }, members: if limit == 0 { 0 } else { 1 } };
                    match goose_wire_api::to_bytes(kind, target, ws, limits, options, empty_variant) {
                        Error failed => {
                            assert(limit != 2 && failed.error.category == goose_wire_error::Category.LimitExceeded);
                            assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
                        },
                        Value encoded => {
                            assert(limit == 2 && ws.accounting.max_depth == 2);
                            var graph = goose_wire_descriptor::DescriptorGraph {};
                            var doc = goose_wire_tape::DocumentOwner {};
                            var parser = goose_wire_workspace::DecodeWorkspace { limits: limits };
                            let consumed, ok = goose_wire_api::parse(encoded.value, target, true, doc, parser, graph, 0, options);
                            assert(ok && consumed == encoded.value.len && doc.tokens[0].c == 1 && doc.tokens[2].c == 0);
                        },
                    }
                }
            }
        }
    }
}

fn binary_projection_limits() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var kind = goose_wire_model::VARIANT_TUPLE;
    assert(empty_variant(kind, doc, ws, goose_wire_model::Limits {}));
    var out: u8[>..<] = "!";
    for depth in [1, 2] {
        var writer = goose_wire_workspace::DecodeWorkspace {};
        writer.limits.depth = depth as u32;
        let ok = goose_wire_msgpack::write_document(goose_wire_tape::root(doc), out, writer, goose_wire_msgpack::Options {});
        if depth == 1 {
            assert(!ok && out == "!" && writer.error.category == goose_wire_error::Category.LimitExceeded);
        } else { assert(ok && out == "!\x81\xA1V\x90" && writer.accounting.max_depth == 2); }
        assert(writer.accounting.scratch_bytes == 0);
    }
    for scenario in 4 {
        var writer = goose_wire_workspace::DecodeWorkspace {};
        var encoder = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::CBOR> {};
        let limits = goose_wire_model::Limits { depth: if scenario == 0 { 0 } else { 1 },
            string_bytes: if scenario == 1 { 8 } else if scenario == 2 { 1 } else { 9 } };
        assert(goose_wire_encode::begin(encoder, writer, limits));
        let ok = if scenario == 2 { goose_wire_encode::character(encoder, writer, 0xA2) }
            else { goose_wire_encode::unsigned(encoder, writer, goose_wire_model::U128, goose_wire_integer::UInt128 { 0, 1 }) };
        if scenario == 3 {
            assert(ok && goose_wire_encode::finish(encoder, writer) && writer.accounting.max_depth == 1);
            assert(encoder.output == "\xC2\x49\x01\x00\x00\x00\x00\x00\x00\x00\x00");
        } else {
            assert(!ok && writer.error.category == goose_wire_error::Category.LimitExceeded);
            assert(!goose_wire_encode::abort(encoder, writer) && encoder.output.len == 0);
        }
        assert(writer.accounting.scratch_bytes == 0);
    }
    var writer = goose_wire_workspace::DecodeWorkspace {};
    var encoder = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::MessagePack> {};
    assert(goose_wire_encode::begin(encoder, writer, goose_wire_model::Limits { depth: 0 }));
    assert(!goose_wire_encode::scalar(encoder, writer, goose_wire_model::UNIT_STRUCT, 0, 0));
    assert(writer.error.category == goose_wire_error::Category.LimitExceeded && !goose_wire_encode::abort(encoder, writer));
}
