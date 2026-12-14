import std;
import binary;
import model;
import error;
import workspace;
import tape;
import encode;
import decode;
import json_format;
import cbor;
import cbor_keys;
import msgpack;
import postcard;
import descriptor;
import framing;
import raw;
import number;
import adapters;
import decimal_wire;
import integer;
import direct_binary;
import transcode;

// Recycle one transport cell after every accepted byte, including partial
// escapes, a split UTF-8 scalar and an unfinished decimal exponent.
fn recycled_json() {
    let input = "{\"\\uD834\\uDD1E\":[\"¢😀\",-1.25e-2,true,null]}";
    var parser = goose_wire_json::Parser {};
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::begin(parser, doc, ws));
    var transport: u8[1] = [0];
    for byte in input {
        transport[0] = byte;
        let result = goose_wire_json::feed(parser, transport, false, doc, ws);
        assert(result.status == goose_wire_json::Status.NeedInput && result.consumed == 1);
        transport[0] = 0xFF;
    }
    assert(goose_wire_json::feed(parser, "", true, doc, ws).status == goose_wire_json::Status.ValueComplete);
    assert(ws.accounting.input_bytes == input.len as u64 && ws.accounting.scratch_bytes == 0);
    assert(ws.accounting.result_bytes > 0 && ws.accounting.peak_result_bytes > 0);
    assert(goose_wire_workspace::reset(ws));
    var output: u8[>..<] = [];
    assert(goose_wire_json::write_document(doc, output, ws));
    assert(output == "{\"𝄞\":[\"¢😀\",-1.25e-2,true,null]}");
}

fn strict_names_and_ignored_values() {
    // Every invalid scalar is tested both as an object name and as a value in
    // validation-only mode, where no retained result can hide invalid input.
    let invalid: const u8[:][5] = ["\xC0\x80", "\xED\xA0\x80", "\xF4\x90\x80\x80", "\x80", "\\uDC00"];
    for scalar in invalid {
        for name in [false, true] {
            var input: u8[>..<] = [];
            input.append(if name { "{\"" } else { "{\"ignored\":\"" });
            input.append(scalar);
            input.append(if name { "\":0}" } else { "\"}" });
            var retained = goose_wire_tape::DocumentOwner {};
            var parse_ws = goose_wire_workspace::DecodeWorkspace {};
            var skip_ws = goose_wire_workspace::DecodeWorkspace {};
            assert(!goose_wire_json::parse_document(input, retained, parse_ws));
            let validation = goose_wire_json::validate(input, skip_ws);
            assert(!validation.valid && parse_ws.error.category == goose_wire_error::Category.InvalidText);
            assert(skip_ws.error.category == parse_ws.error.category && skip_ws.error.offset == parse_ws.error.offset);
            assert(!retained.published && skip_ws.accounting.result_bytes == 0 && skip_ws.accounting.retained_tokens == 0);
        }
    }
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_json::parse_document("{\"é\":0,\"e\\u0301\":1,\"A\":2,\"a\":3}", doc, ws));
    assert(doc.tokens[0].c == 4);
}

fn indexed_skip() {
    for count in [1, 1000] {
        var input: u8[>..<] = [];
        input.append("[[");
        for i in count { if i != 0 { input.push(','); } input.push('0'); }
        input.append("],7]");
        var doc = goose_wire_tape::DocumentOwner {};
        var ws = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_json::parse_document(input, doc, ws));
        assert(goose_wire_workspace::reset(ws));
        let cursor, made = goose_wire_decode::make(goose_wire_tape::root(doc), ws);
        assert(made && goose_wire_decode::open(cursor, ws, false));
        let first, found = goose_wire_decode::next_element(cursor, ws);
        assert(found);
        let work = ws.accounting.work;
        assert(goose_wire_decode::ignored_any(first, ws));
        assert(ws.accounting.work == work);
        assert(goose_wire_decode::finish_child(cursor, first, ws));
        let second, next = goose_wire_decode::next_element(cursor, ws);
        assert(next);
        let value, read = goose_wire_decode::unsigned(second, ws, 8);
        assert(read && value == 7);
        assert(goose_wire_decode::finish_child(cursor, second, ws));
        assert(goose_wire_decode::close(cursor, ws) && goose_wire_decode::complete(cursor, ws));
        assert(goose_wire_tape::reset(doc, ws));
        assert(!goose_wire_decode::check(first, ws) && ws.error.category == goose_wire_error::Category.APIState);
    }
}

fn simple_numeric_limits() {
    for token in ["0e999999999999999999999999", "-0.0000000000000000000000", "1e-999999999999999999999999"] {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        ws.limits.numeric_bytes = token.len as u64 - 1;
        let value, ok = goose_wire_number::parse_f64(token, ws);
        assert(!ok && ws.error.category == goose_wire_error::Category.LimitExceeded && ws.accounting.work == 0);
    }
}

fn typed_jcs_domain() {
    for value in [-9007199254740992, -9007199254740991, 9007199254740991, 9007199254740992] {
        var doc = goose_wire_tape::DocumentOwner {};
        var ws = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_encode::begin(doc, ws, goose_wire_model::Limits {}));
        assert(goose_wire_encode::signed(doc, ws, goose_wire_model::I64, value));
        assert(goose_wire_encode::finish(doc, ws));
        assert(goose_wire_workspace::reset(ws));
        var output: u8[>..<] = "prefix";
        let accepted = goose_wire_json::write_document(doc, output, ws, goose_wire_json::WriteOptions { style: goose_wire_json::Style.JCS });
        let in_domain = value >= -9007199254740991 && value <= 9007199254740991;
        assert(accepted == in_domain);
        if in_domain {
            assert(output == (if value < 0 { "prefix-9007199254740991" } else { "prefix9007199254740991" }));
        } else { assert(ws.error.category == goose_wire_error::Category.Range && output == "prefix"); }
    }
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(doc, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::text(doc, ws, "9007199254740992"));
    assert(goose_wire_encode::finish(doc, ws) && goose_wire_workspace::reset(ws));
    var output: u8[>..<] = [];
    assert(goose_wire_json::write_document(doc, output, ws, goose_wire_json::WriteOptions { style: goose_wire_json::Style.JCS }));
    assert(output == "\"9007199254740992\"");
}

fn canonical_idempotence() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var first: u8[>..<] = [];
    var second: u8[>..<] = [];
    let options = goose_wire_json::WriteOptions { style: goose_wire_json::Style.JCS, decimal_binary64: true };
    assert(goose_wire_json::parse_document("{\"z\":[-0,1.00],\"a\":{\"é\":0,\"e\\u0301\":1}}", doc, ws));
    assert(goose_wire_workspace::reset(ws) && goose_wire_json::write_document(doc, first, ws, options));
    assert(first == "{\"a\":{\"é\":1,\"é\":0},\"z\":[0,1]}");
    assert(goose_wire_workspace::reset(ws) && goose_wire_json::parse_document(first, doc, ws));
    assert(goose_wire_workspace::reset(ws) && goose_wire_json::write_document(doc, second, ws, options));
    assert(second == first);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_cbor::parse_document("\xBF\x20\xFA\x3F\x80\x00\x00\x18\x18\x9F\x01\xFF\xFF", doc, ws, goose_wire_model::Limits {}));
    first.resize(0, 0); second.resize(0, 0);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_cbor::encode_append(goose_wire_tape::root(doc), first, ws, goose_wire_cbor::Options { deterministic: true }, goose_wire_model::Limits {}));
    assert(first == "\xA2\x18\x18\x81\x01\x20\xF9\x3C\x00");
    assert(goose_wire_workspace::reset(ws) && goose_wire_cbor::parse_document(first, doc, ws, goose_wire_model::Limits {}));
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_cbor::encode_append(goose_wire_tape::root(doc), second, ws, goose_wire_cbor::Options { deterministic: true }, goose_wire_model::Limits {}));
    assert(second == first);
}

fn framed_exact_isolation() {
    let input = "\x00\x00\x00\x01\x80\x00\x00\x00\x01\x01";
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Postcard, goose_wire_model::Limits {}, 0));
    var reader = goose_wire_framing::Reader {};
    var record = goose_wire_framing::Record {};
    assert(goose_wire_framing::length_next(input, reader, true, 16, record, ws) == goose_wire_framing::Status.Record);
    assert(record.start == 4 && record.end == 5 && reader.position == 5);
    var graph = goose_wire_descriptor::DescriptorGraph {};
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::U16 });
    var doc = goose_wire_tape::DocumentOwner {};
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(!goose_wire_postcard::decode_exact(input[record.start..record.end], graph, 0, doc, parse_ws, goose_wire_model::Limits {}));
    assert(parse_ws.error.category == goose_wire_error::Category.UnexpectedEnd && !doc.published);
    assert(reader.position == 5 && ws.accounting.input_bytes == 5);
    assert(goose_wire_framing::length_next(input, reader, true, 16, record, ws) == goose_wire_framing::Status.Record);
    assert(record.index == 1 && record.start == 9 && record.end == 10);
    assert(goose_wire_workspace::reset(parse_ws));
    assert(goose_wire_postcard::decode_exact(input[record.start..record.end], graph, 0, doc, parse_ws, goose_wire_model::Limits {}));
    assert(doc.tokens[0].a == 1 && parse_ws.accounting.input_bytes == 1);
    assert(goose_wire_workspace::reset(parse_ws));
    var cursor: i64 = 0;
    assert(goose_wire_postcard::decode_next("\x01\x02", cursor, graph, 0, doc, parse_ws, goose_wire_model::Limits {}));
    assert(cursor == 1 && doc.tokens[0].a == 1);
    assert(goose_wire_workspace::reset(parse_ws));
    assert(!goose_wire_postcard::decode_exact("\x01\x02", graph, 0, doc, parse_ws, goose_wire_model::Limits {}));
    assert(parse_ws.error.category == goose_wire_error::Category.Syntax);
}

fn borrowed_raw_current_limits() {
    var lease = goose_wire_raw::InputLease { "\"\\u00a2\"", 17 };
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let value, borrowed = goose_wire_raw::borrow(lease, 0, lease.bytes.len as u64, ws);
    assert(borrowed);
    assert(goose_wire_workspace::reset(ws));
    ws.limits.string_bytes = 1;
    var output: u8[>..<] = "prefix";
    assert(!goose_wire_raw::write(value, output, ws, 0, goose_wire_json::WriteOptions {}));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && output == "prefix");
    assert(goose_wire_workspace::reset(ws));
    ws.limits = goose_wire_model::Limits {};
    assert(goose_wire_raw::write(value, output, ws, 0, goose_wire_json::WriteOptions {}));
    assert(output == "prefix\"\\u00a2\"");
}

fn decimal_backend_bytes() {
    for mapping in [goose_wire_decimal_wire::Mapping.CBORTag4, goose_wire_decimal_wire::Mapping.MessagePackCoefficientBytes, goose_wire_decimal_wire::Mapping.PostcardCoefficientScale] {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        let value, parsed = goose_wire_adapters::decimal_json("-1.00", ws);
        assert(parsed);
        var doc = goose_wire_tape::DocumentOwner {};
        assert(goose_wire_encode::begin(doc, ws, goose_wire_model::Limits {}));
        assert(goose_wire_decimal_wire::encode(doc, value, mapping, ws) && goose_wire_encode::finish(doc, ws));
        assert(goose_wire_workspace::reset(ws));
        var output: u8[>..<] = [];
        var graph = goose_wire_descriptor::DescriptorGraph {};
        if mapping == goose_wire_decimal_wire::Mapping.CBORTag4 {
            assert(goose_wire_cbor::encode_append(goose_wire_tape::root(doc), output, ws, goose_wire_cbor::Options {}, goose_wire_model::Limits {}));
            assert(output == "\xC4\x82\x21\x38\x63");
            assert(goose_wire_workspace::reset(ws) && goose_wire_cbor::parse_document(output, doc, ws, goose_wire_model::Limits {}));
        } else if mapping == goose_wire_decimal_wire::Mapping.MessagePackCoefficientBytes {
            assert(goose_wire_msgpack::write_document(goose_wire_tape::root(doc), output, ws, goose_wire_msgpack::Options {}));
            assert(output == "\x92\x02\xC4\x10\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x9C");
            assert(goose_wire_workspace::reset(ws) && goose_wire_msgpack::parse_document(output, doc, ws, goose_wire_msgpack::Options {}));
        } else {
            graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::I32 });
            graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 1, kind: goose_wire_model::I128 });
            graph.edges.append([0 as u32, 1]);
            graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 2, kind: goose_wire_model::TUPLE, edge_count: 2, arity: 2 });
            assert(goose_wire_postcard::encode(goose_wire_tape::root(doc), graph, 2, output, ws, goose_wire_model::Limits {}));
            assert(output == "\x04\xC7\x01");
            assert(goose_wire_workspace::reset(ws) && goose_wire_postcard::decode_exact(output, graph, 2, doc, ws, goose_wire_model::Limits {}));
        }
        assert(goose_wire_workspace::reset(ws));
        let cursor, made = goose_wire_decode::make(goose_wire_tape::root(doc), ws);
        assert(made);
        let restored, decoded = goose_wire_decimal_wire::decode(cursor, mapping, ws);
        assert(decoded && restored.negative && restored.scale == 2 && restored.coefficient.len == 1 && restored.coefficient[0] == 100);
        assert(goose_wire_decode::complete(cursor, ws));
    }
}

enum Key { Ready, Busy }
fn encode_key<E>(value: Key, encoder: E&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return goose_wire_encode::text(encoder, ws, if value == Key.Ready { "ready" } else { "busy" });
}
fn decode_key(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> Key, bool {
    let name, ok = goose_wire_decode::text(cursor, ws);
    if !ok { return Key.Ready, false; }
    if name == "ready" { return Key.Ready, true; }
    if name == "busy" { return Key.Busy, true; }
    goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownVariant, 0, "unknown explicit text key");
    return Key.Ready, false;
}
fn explicit_key_codecs() {
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(doc, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::MAP, true, 2, 0));
    assert(encode_key(Key.Ready, doc, ws) && goose_wire_encode::boolean(doc, ws, true));
    assert(encode_key(Key.Busy, doc, ws) && goose_wire_encode::boolean(doc, ws, false));
    assert(goose_wire_encode::end_compound(doc, ws) && goose_wire_encode::finish(doc, ws));
    assert(goose_wire_workspace::reset(ws));
    var output: u8[>..<] = [];
    assert(goose_wire_json::write_document(doc, output, ws));
    assert(output == "{\"ready\":true,\"busy\":false}");
    assert(goose_wire_workspace::reset(ws) && goose_wire_json::parse_document(output, doc, ws));
    assert(goose_wire_workspace::reset(ws));
    let map, made = goose_wire_decode::make(goose_wire_tape::root(doc), ws);
    assert(made && goose_wire_decode::open(map, ws, true));
    for expected in [Key.Ready, Key.Busy] {
        let key, found = goose_wire_decode::next_key(map, ws);
        assert(found);
        let decoded, ok = decode_key(key, ws);
        assert(ok && decoded == expected && goose_wire_decode::finish_child(map, key, ws));
        let value, present = goose_wire_decode::next_value(map, ws);
        assert(present && goose_wire_decode::ignored_any(value, ws) && goose_wire_decode::finish_child(map, value, ws));
    }
    assert(goose_wire_decode::close(map, ws) && goose_wire_decode::complete(map, ws));
    assert(goose_wire_workspace::reset(ws) && goose_wire_json::parse_document("\"Ready\"", doc, ws));
    assert(goose_wire_workspace::reset(ws));
    let unknown, exists = goose_wire_decode::make(goose_wire_tape::root(doc), ws);
    assert(exists);
    let invalid, ok = decode_key(unknown, ws);
    assert(!ok && ws.error.category == goose_wire_error::Category.UnknownVariant);
}
fn explicit_pair_representation() {
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(doc, ws, goose_wire_model::Limits {}));
    // The user codec explicitly selects sequence-of-pairs, rather than
    // pretending a compound application key has a reversible JSON string.
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::SEQUENCE, true, 1, 0));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::TUPLE, true, 2, 0));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::TUPLE, true, 2, 0));
    assert(goose_wire_encode::unsigned(doc, ws, goose_wire_model::U8, goose_wire_integer::from_u64(7)));
    assert(goose_wire_encode::boolean(doc, ws, true));
    assert(goose_wire_encode::end_compound(doc, ws));
    assert(goose_wire_encode::text(doc, ws, "value"));
    assert(goose_wire_encode::end_compound(doc, ws) && goose_wire_encode::end_compound(doc, ws));
    assert(goose_wire_encode::finish(doc, ws) && goose_wire_workspace::reset(ws));
    var output: u8[>..<] = [];
    assert(goose_wire_json::write_document(doc, output, ws));
    assert(output == "[[[7,true],\"value\"]]");
    assert(goose_wire_workspace::reset(ws) && goose_wire_json::parse_document(output, doc, ws));
    assert(doc.tokens[0].c == 1 && doc.tokens[1].c == 2 && doc.tokens[2].c == 2);
    assert(doc.tokens[3].kind == goose_wire_model::DECIMAL && doc.tokens[4].kind == goose_wire_model::BOOL && doc.tokens[4].a == 1);
}

fn semantic_key_cache() {
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_cbor::parse_document("\x82\xA2\x02\x03\x00\x01\xA2\x00\x01\x02\x03", doc, ws, goose_wire_model::Limits {}));
    assert(goose_wire_workspace::reset(ws));
    var cache = goose_wire_cbor_keys::SemanticKeyView {};
    assert(goose_wire_cbor_keys::build(cache, doc, ws));
    assert(cache.nodes.len == doc.tokens.len && cache.nodes[1].group == 11 && cache.nodes[1].count == 4);
    let start = cache.nodes[1].start as i64;
    assert(cache.order[start] == 4 && cache.order[start + 1] == 5 && cache.order[start + 2] == 2 && cache.order[start + 3] == 3);
    let storage = ws.accounting.scratch_bytes;
    let nodes = cache.nodes.len;
    let indexes = cache.order.len;
    let work = ws.accounting.key_work;
    for repeat in 4 {
        let equal, ok = goose_wire_cbor_keys::equal(cache, doc, 1, 6, ws);
        assert(ok && equal);
        assert(cache.nodes.len == nodes && cache.order.len == indexes && ws.accounting.scratch_bytes == storage);
    }
    assert(ws.accounting.key_work > work && doc.tokens[2].a == 2 && doc.tokens[4].a == 0);
    var denied_ws = goose_wire_workspace::DecodeWorkspace {};
    denied_ws.limits.scratch_bytes = doc.tokens.len as u64 * 64 - 1;
    var denied = goose_wire_cbor_keys::SemanticKeyView {};
    assert(!goose_wire_cbor_keys::build(denied, doc, denied_ws));
    assert(denied_ws.error.category == goose_wire_error::Category.LimitExceeded && denied.nodes.len == 0 && denied.order.len == 0);
}

var map_hook_calls: u64 = 0;
fn map_value<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    map_hook_calls++;
    return goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U8, goose_wire_integer::from_u64(7));
}
fn unknown_map_once<P>(profile: P, expected: const u8[:]) {
    var encoder = goose_wire_direct_binary::Encoder<P> { profile: profile };
    var ws = goose_wire_workspace::DecodeWorkspace {};
    map_hook_calls = 0;
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::MAP, false, 999, 0));
    assert(goose_wire_encode::text(encoder, ws, "k") && map_value(encoder, ws));
    assert(goose_wire_encode::end_compound(encoder, ws) && goose_wire_encode::finish(encoder, ws));
    assert(map_hook_calls == 1 && encoder.output == expected && ws.accounting.model_tokens == 0);
}
fn postcard_map_admission() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::U8 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 1, kind: goose_wire_model::UNIT });
    graph.edges.append([0 as u32, 1]);
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 2, kind: goose_wire_model::MAP, edge_count: 2 });
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_postcard::decode_exact("\x02\x01\x02", graph, 2, doc, ws, goose_wire_model::Limits { members: 2 }));
    assert(doc.tokens[0].c == 2 && doc.tokens.len == 5);
    for bytes in ["\x03", "\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x01"] {
        assert(goose_wire_workspace::reset(ws));
        assert(!goose_wire_postcard::decode_exact(bytes, graph, 2, doc, ws, goose_wire_model::Limits { members: 2 }));
        assert(ws.error.category == goose_wire_error::Category.LimitExceeded && !doc.published);
    }
}
fn raw_cross_format() {
    let input = " { \"n\" : 1.00 } ";
    var lease = goose_wire_raw::InputLease { input, 29 };
    var raw_ws = goose_wire_workspace::DecodeWorkspace {};
    let value, ok = goose_wire_raw::borrow(lease, 0, input.len as u64, raw_ws);
    assert(ok && goose_wire_raw::valid(value));
    var source = goose_wire_tape::DocumentOwner {};
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    var write_ws = goose_wire_workspace::DecodeWorkspace {};
    var output: u8[>..<] = [];
    let converted = goose_wire_transcode::transcode_wire(
        lease.bytes[(value.start as i64)..((value.start + value.length) as i64)],
        goose_wire_model::Format.JSON, goose_wire_model::Format.CBOR, source, parse_ws, write_ws, output,
        goose_wire_transcode::Options { numeric: goose_wire_transcode::NumericPolicy.Binary64 });
    assert(converted.success && converted.fidelity == goose_wire_model::Fidelity.Transformed);
    assert(output == "\xA1\x61n\xFB\x3F\xF0\x00\x00\x00\x00\x00\x00");
}

fn main() {
    recycled_json();
    strict_names_and_ignored_values();
    indexed_skip();
    simple_numeric_limits();
    typed_jcs_domain();
    canonical_idempotence();
    framed_exact_isolation();
    borrowed_raw_current_limits();
    decimal_backend_bytes();
    explicit_key_codecs();
    explicit_pair_representation();
    semantic_key_cache();
    unknown_map_once(goose_wire_direct_binary::MessagePack {}, "\x81\xA1k\x07");
    unknown_map_once(goose_wire_direct_binary::Postcard {}, "\x01\x01k\x07");
    postcard_map_admission();
    raw_cross_format();
    print("format requirement isolation, recycled chunks, canonical domains and exact decimal backend bytes passed");
}
