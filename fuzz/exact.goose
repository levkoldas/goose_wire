namespace harness_exact;
import std;
import binary;
import goose_wire from "../goose_wire";
import goose_wire.model;
import goose_wire.error;
import goose_wire.workspace;
import goose_wire.tape;
import goose_wire.descriptor;
import goose_wire.decode;
import goose_wire.json_format;
import goose_wire.cbor;
import goose_wire.msgpack;
import goose_wire.postcard;
import goose_wire.integer;
import .formats;

// Protocol metadata is the unchanged locked vector JSON, not reconstructed
// expected output. Every wire/profile/conversion call below is a library API.
fn member(meta: goose_wire_tape::DocumentOwner&, name: const u8[:]) -> u32 {
    assert(meta.tokens[0].kind == goose_wire_model::MAP);
    var key: u32 = 1;
    while key < meta.tokens[0].next {
        let token = meta.tokens[key as i64];
        assert(token.kind == goose_wire_model::TEXT);
        if meta.bytes[(token.a as i64)..((token.a + token.b) as i64)] == name { return token.next; }
        key = meta.tokens[token.next as i64].next;
    }
    return 0xFFFFFFFF;
}
fn text(meta: goose_wire_tape::DocumentOwner&, index: u32) -> const u8[:] {
    assert(index != 0xFFFFFFFF);
    let token = meta.tokens[index as i64]; assert(token.kind == goose_wire_model::TEXT);
    return meta.bytes[(token.a as i64)..((token.a + token.b) as i64)];
}
fn field(meta: goose_wire_tape::DocumentOwner&, name: const u8[:]) -> const u8[:] { return text(meta, member(meta, name)); }
fn number(meta: goose_wire_tape::DocumentOwner&, index: u32) -> u64 {
    let token = meta.tokens[index as i64]; assert(token.kind == goose_wire_model::DECIMAL);
    let value, ok = goose_wire_integer::parse_decimal(meta.bytes[(token.a as i64)..((token.a + token.b) as i64)]);
    assert(ok && value.hi == 0); return value.lo;
}
fn check(input: const u8[:], specification: const u8[:]) {
    var meta = goose_wire_tape::DocumentOwner {}; var metadata_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(specification, meta, metadata_ws));
    let backend = field(meta, "backend"); let profile = field(meta, "profile"); let declared = field(meta, "type");
    var ws = goose_wire_workspace::DecodeWorkspace {}; var doc = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_descriptor::DescriptorGraph {};
    var ok = false;
    if backend == "model-f64" {
        assert(profile == "jcs" && declared == "f64" && input.len == 8);
        var bits: u64 = 0; for byte in input { bits = (bits << 8) | byte as u64; }
        assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, ws.limits, 0));
        assert(goose_wire_tape::begin(doc, ws, goose_wire_model::Domain.Model, 0));
        assert(goose_wire_tape::append(doc, ws, goose_wire_model::Token { kind: goose_wire_model::F64, next: 1, a: bits }));
        ok = goose_wire_tape::finalize(doc, ws);
    } else if backend == "json" {
        assert(profile == "ordinary" || profile == "jcs" || profile == "incremental");
        if profile == "incremental" {
            var parser = goose_wire_json::Parser {}; assert(goose_wire_json::begin(parser, doc, ws));
            let first = goose_wire_json::feed(parser, input, false, doc, ws);
            assert(first.status == goose_wire_json::Status.NeedInput && first.consumed == input.len as u64 && !doc.published);
            let last = goose_wire_json::feed(parser, [], true, doc, ws);
            assert(last.consumed == 0); ok = last.status == goose_wire_json::Status.ValueComplete;
        } else { ok = goose_wire_json::parse_document(input, doc, ws); }
    } else if backend == "cbor" {
        assert(profile == "ordinary" || profile == "deterministic");
        ok = goose_wire_cbor::parse_document(input, doc, ws, ws.limits);
    } else if backend == "msgpack" {
        assert(profile == "ordinary"); ok = goose_wire_msgpack::parse_document(input, doc, ws, goose_wire_msgpack::Options {});
    } else {
        assert(backend == "postcard" && profile == "ordinary");
        harness_formats::graph(graph, harness_formats::postcard_kind(declared));
        ok = goose_wire_postcard::decode_exact(input, graph, harness_formats::root_type(graph), doc, ws, ws.limits);
    }
    var a: u64 = 0; var b: u64 = 0;
    if ok {
        a = doc.tokens[0].a; b = doc.tokens[0].b;
        if declared == "f64" || declared == "u64" {
            assert(goose_wire_workspace::reset(ws));
            let cursor, made = goose_wire_decode::make(goose_wire_tape::root(doc), ws); assert(made);
            if declared == "f64" { let value, converted = goose_wire_decode::float64(cursor, ws); ok = converted; a = binary::bits_of_f64(value); b = 0; }
            else { let value, converted = goose_wire_decode::unsigned(cursor, ws, 64); ok = converted; a = value; b = 0; }
        }
    }
    var output: u8[>..<] = [];
    if ok {
        assert(goose_wire_workspace::reset(ws));
        if backend == "json" || backend == "model-f64" {
            ok = goose_wire_json::write_document(doc, output, ws, goose_wire_json::WriteOptions { style: if profile == "jcs" { goose_wire_json::Style.JCS } else { goose_wire_json::Style.Compact }, decimal_binary64: profile == "jcs" });
        } else if backend == "cbor" { ok = goose_wire_cbor::encode_append(goose_wire_tape::root(doc), output, ws, goose_wire_cbor::Options { deterministic: profile == "deterministic" }, ws.limits); }
        else if backend == "msgpack" { ok = goose_wire_msgpack::write_document(goose_wire_tape::root(doc), output, ws, goose_wire_msgpack::Options {}); }
        else { ok = goose_wire_postcard::encode(goose_wire_tape::root(doc), graph, harness_formats::root_type(graph), output, ws, ws.limits); }
    }
    assert(goose_wire_error::name(ws.error.category) == field(meta, "expected_category"));
    assert(ok == (ws.error.category == goose_wire_error::Category.None));
    let offset = member(meta, "expected_offset"); if offset != 0xFFFFFFFF { assert(ws.error.offset == number(meta, offset)); }
    let expected_a = member(meta, "expected_a"); if expected_a != 0xFFFFFFFF { assert(a == number(meta, expected_a)); }
    let expected_b = member(meta, "expected_b"); if expected_b != 0xFFFFFFFF { assert(b == number(meta, expected_b)); }
    let stage = member(meta, "failure_stage");
    if stage != 0xFFFFFFFF { assert(text(meta, stage) == "output-normalization" && ws.error.stage == goose_wire_error::Stage.Normalization); }
    let expected_hex = member(meta, "expected_hex");
    if expected_hex != 0xFFFFFFFF {
        assert(ok); let expected = text(meta, expected_hex); let digits = "0123456789abcdef";
        assert(expected.len == output.len * 2);
        for byte, i in output { assert(expected[i * 2] == digits[byte >> 4] && expected[i * 2 + 1] == digits[byte & 15]); }
    }
    if !ok { assert(output.len == 0); }
    print("exact");
}
