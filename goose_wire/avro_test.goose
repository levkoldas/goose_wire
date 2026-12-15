import std;
import model;
import error;
import workspace;
import tape;
import avro;
import json_format;
import encode;
import api;
import decode;
import adapters;
namespace a = goose_wire_avro;
namespace w = goose_wire_workspace;
namespace m = goose_wire_model;
namespace e = goose_wire_error;
namespace t = goose_wire_tape;

fn sample_schema() -> const u8[:] {
    return "{\"type\":\"record\",\"name\":\"n.R\",\"fields\":[{\"name\":\"a\",\"type\":\"int\"},{\"name\":\"b\",\"type\":[\"null\",\"string\"]},{\"name\":\"c\",\"type\":{\"type\":\"enum\",\"name\":\"Choice\",\"symbols\":[\"A\",\"B\"]}},{\"name\":\"d\",\"type\":{\"type\":\"fixed\",\"size\":2,\"name\":\"F\"}}]}";
}
fn sample_json() -> const u8[:] { return "{\"a\":-1,\"b\":{\"string\":\"X\"},\"c\":\"B\",\"d\":\"\\u0000\\u00ff\"}"; }
fn sample_bytes() -> const u8[:] { return "\x01\x02\x02X\x02\x00\xFF"; }
fn encode() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var schema = goose_wire_avro::Schema {};
    assert(goose_wire_avro::compile_schema(sample_schema(), schema, ws));
    assert(ws.accounting.scratch_bytes == 0 && ws.state == goose_wire_model::State.Complete);
    // fastavro 1.14: fingerprint(to_parsing_canonical_form(schema), 'CRC-64-AVRO').
    assert(schema.fingerprint == 0xD87EA5C452D5BAFB);
    var d = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_workspace::reset(ws) && goose_wire_json::parse_document(sample_json(), d, ws));
    var out: u8[>..<] = [];
    assert(goose_wire_workspace::reset(ws) && goose_wire_avro::write_value(goose_wire_tape::root(d), schema, out, ws));
    assert(out == sample_bytes() && ws.accounting.scratch_bytes == 0);
    assert(ws.accounting.result_bytes == out.len as u64);
    assert(goose_wire_workspace::reset(ws) && goose_wire_avro::parse_document(sample_bytes(), schema, d, ws));
    assert(d.tokens[2].kind == goose_wire_model::I32 && d.tokens[2].a == 0xFFFFFFFFFFFFFFFF);
    assert(d.tokens[10].kind == goose_wire_model::BYTES && goose_wire_avro::payload(d, 10) == "\x00\xFF");
    let json = goose_wire_avro::Options { encoding: goose_wire_avro::Encoding.JSON };
    let single = goose_wire_avro::Options { encoding: goose_wire_avro::Encoding.SingleObject };
    out.resize(0, 0);
    assert(goose_wire_workspace::reset(ws) && goose_wire_avro::write_value(goose_wire_tape::root(d), schema, out, ws, json));
    assert(out == sample_json());
    assert(ws.accounting.result_bytes == out.len as u64);
    assert(goose_wire_workspace::reset(ws) && goose_wire_avro::parse_document(out, schema, d, ws, json));
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.input_bytes == out.len as u64);
    out.resize(0, 0);
    assert(goose_wire_workspace::reset(ws) && goose_wire_avro::write_value(goose_wire_tape::root(d), schema, out, ws, single));
    assert(out == "\xC3\x01\xFB\xBA\xD5\x52\xC4\xA5\x7E\xD8\x01\x02\x02X\x02\x00\xFF");
    assert(goose_wire_workspace::reset(ws) && goose_wire_avro::parse_document(out, schema, d, ws, single));
    out[4] = 0;
    assert(goose_wire_workspace::reset(ws) && !goose_wire_avro::parse_document(out, schema, d, ws, single));
    assert(!d.published && ws.error.category == goose_wire_error::Category.TypeMismatch);
}

fn integers() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Avro, ws.limits, 1));
    var binary: u8[>..<] = [];
    assert(goose_wire_avro::put_long(binary, -9223372036854775807 - 1, ws));
    assert(binary == "\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x01");
    var offset: i64 = 0;
    let value, ok = goose_wire_avro::get_long(binary, offset, ws);
    assert(ok && value == -9223372036854775807 - 1 && offset == 10);
    assert(goose_wire_avro::decimal_fits("\x9D", 2, ws));
    assert(!goose_wire_avro::decimal_fits("\x9C", 2, ws));
    assert(goose_wire_avro::decimal_fits("\x63", 2, ws));
    assert(!goose_wire_avro::decimal_fits("\x64", 2, ws));
}
fn containers() {
    var ws = w::DecodeWorkspace {};
    var schema = a::Schema {};
    assert(a::compile_schema("\"long\"", schema, ws));
    var input = t::DocumentOwner {};
    assert(w::reset(ws) && goose_wire_json::parse_document("[0,-1,123,9223372036854775807]", input, ws));
    let codecs: a::Codec[4] = [a::Codec.Null, a::Codec.Deflate, a::Codec.Snappy, a::Codec.Zstandard];
    for codec in codecs {
        var h = a::Header {};
        var wire: u8[>..<] = [];
        assert(w::reset(ws) && a::add_metadata(h, "custom", "\x00\xFF", ws));
        let opts = a::ContainerOptions { codec: codec, block_items: 2 };
        assert(w::reset(ws) && a::write_container(t::root(input), schema, h, wire, ws, opts, "abcdefghijklmnop"));
        assert(ws.accounting.output_bytes == wire.len as u64 && ws.accounting.scratch_bytes == 0);
        assert(ws.accounting.result_bytes == wire.len as u64);
        var doc = t::DocumentOwner {};
        var writer = a::Schema {};
        assert(w::reset(ws) && a::parse_container(wire, h, writer, doc, ws));
        assert(doc.tokens[0].c == 4 && doc.tokens[4].a == 0x7FFFFFFFFFFFFFFF && h.codec == codec);
        assert(ws.accounting.input_bytes == wire.len as u64 && ws.accounting.scratch_bytes == 0);
        let info, found = a::property(h, "custom", ws);
        assert(found && info == "\x00\xFF");
        assert(w::reset(ws) && a::read_header(wire, h, writer, ws));
        assert(w::reset(ws));
        let consumed, read = a::read_block(wire[(h.length as i64)..], h, writer, schema, doc, ws);
        assert(read && consumed + h.length < wire.len as u64 && doc.tokens[0].c == 2 && doc.tokens[2].a == 0xFFFFFFFFFFFFFFFF);
        var p = a::Parser {};
        assert(w::reset(ws) && a::begin(p, h, writer, doc, ws));
        for i in wire.len {
            let result = a::feed(p, wire[i..i + 1], false, h, writer, doc, ws);
            assert(!doc.published && result.status == a::Status.NeedInput && result.consumed == 1);
        }
        assert(a::feed(p, "", true, h, writer, doc, ws).status == a::Status.ValueComplete);
        assert(doc.tokens[3].a == 123 && doc.tokens[0].c == 4 && ws.accounting.scratch_bytes == 0);
        wire[wire.len - 1] ^= 1;
        assert(w::reset(ws) && !a::parse_container(wire, h, writer, doc, ws));
        assert(ws.error.category == e::Category.Syntax && !doc.published && !writer.compiled && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    }
}
fn evolution() {
    var ws = w::DecodeWorkspace {};
    var old = a::Schema {}; var next = a::Schema {};
    assert(a::compile_schema(sample_schema(), old, ws));
    let source = "{\"type\":\"record\",\"name\":\"New\",\"aliases\":[\"n.R\"],\"fields\":[{\"name\":\"c\",\"type\":{\"type\":\"enum\",\"name\":\"Choice\",\"symbols\":[\"A\"],\"default\":\"A\"}},{\"name\":\"renamed\",\"aliases\":[\"a\"],\"type\":\"long\"},{\"name\":\"b\",\"type\":[\"null\",\"bytes\",\"string\"]},{\"name\":\"tags\",\"type\":{\"type\":\"array\",\"items\":\"int\"},\"default\":[2,3]},{\"name\":\"extra\",\"type\":[\"null\",\"string\"],\"default\":\"ok\"}]}";
    assert(w::reset(ws) && a::compile_schema(source, next, ws));
    var doc = t::DocumentOwner {};
    assert(w::reset(ws) && a::parse_document(sample_bytes(), old, next, doc, ws));
    var text: u8[>..<] = [];
    assert(w::reset(ws) && a::write_value(t::root(doc), next, text, ws, a::Options { encoding: a::Encoding.JSON }));
    assert(text == "{\"c\":\"A\",\"renamed\":-1,\"b\":{\"bytes\":\"X\"},\"tags\":[2,3],\"extra\":{\"string\":\"ok\"}}");
    assert(w::reset(ws) && a::compile_schema("{\"type\":\"record\",\"name\":\"List\",\"namespace\":\"ns\",\"fields\":[{\"name\":\"next\",\"type\":[\"null\",\"List\"]}]}", next, ws));
    assert(w::reset(ws) && a::parse_document("\x02\x00", next, doc, ws));
    text.resize(0, 0);
    assert(w::reset(ws) && a::write_value(t::root(doc), next, text, ws, a::Options { encoding: a::Encoding.JSON }));
    assert(text == "{\"next\":{\"ns.List\":{\"next\":null}}}");
}
fn union_resolution() {
    var ws = w::DecodeWorkspace {}; var writer = a::Schema {}; var reader = a::Schema {}; var doc = t::DocumentOwner {};
    assert(a::compile_schema("[\"float\",\"long\"]", writer, ws));
    assert(w::reset(ws) && a::compile_schema("[\"float\",{\"type\":\"long\"}]", reader, ws));
    // 16777217 cannot survive promotion to an earlier float branch.
    let bytes = "\x02\x82\x80\x80\x10";
    assert(w::reset(ws));
    let consumed, ok = a::parse_next(bytes, writer, reader, doc, ws);
    assert(ok && consumed == 5 && a::payload(doc, 1) == "long" && doc.tokens[2].a == 16777217);
    var out: u8[>..<] = [];
    assert(w::reset(ws) && a::write_value(t::root(doc), reader, out, ws) && out == bytes);
    // A record and field rename plus a new reader default must not turn
    // the unchanged long branch into the earlier, lossy float alternative.
    assert(w::reset(ws) && a::compile_schema("{\"type\":\"record\",\"name\":\"n.Before\",\"fields\":[{\"name\":\"code\",\"type\":[\"float\",\"long\"]}]}", writer, ws));
    assert(w::reset(ws) && a::compile_schema("{\"type\":\"record\",\"name\":\"n.After\",\"aliases\":[\"Before\"],\"fields\":[{\"name\":\"id\",\"aliases\":[\"code\"],\"type\":[\"float\",\"long\"]},{\"name\":\"active\",\"type\":\"boolean\",\"default\":false}]}", reader, ws));
    assert(w::reset(ws) && a::parse_document(bytes, writer, reader, doc, ws));
    assert(a::payload(doc, 1) == "id" && a::payload(doc, 3) == "long" && doc.tokens[4].a == 16777217);
    out.resize(0, 0);
    assert(w::reset(ws) && a::write_value(t::root(doc), reader, out, ws) && out == "\x02\x82\x80\x80\x10\x00");
    assert(w::reset(ws) && a::compile_schema("{\"type\":\"bytes\",\"logicalType\":\"decimal\",\"precision\":4,\"scale\":2}", writer, ws));
    assert(w::reset(ws) && a::compile_schema("{\"type\":\"bytes\",\"logicalType\":\"decimal\",\"precision\":4,\"scale\":1}", reader, ws));
    assert(w::reset(ws) && !a::parse_document("\x02\x01", writer, reader, doc, ws));
    assert(ws.error.category == e::Category.TypeMismatch && !doc.published && ws.accounting.result_bytes == 0);
}
fn nullable_defaults() {
    var ws = w::DecodeWorkspace {}; var writer = a::Schema {}; var reader = a::Schema {}; var doc = t::DocumentOwner {};
    assert(a::compile_schema("{\"type\":\"record\",\"name\":\"Node\",\"fields\":[]}", writer, ws));
    assert(w::reset(ws) && a::compile_schema("{\"type\":\"record\",\"name\":\"Node\",\"fields\":[{\"name\":\"next\",\"type\":[\"null\",\"Node\"],\"default\":null}]}", reader, ws));
    var out: u8[>..<] = [];
    assert(w::reset(ws)); ws.limits.depth = 1;
    assert(a::parse_document("", writer, reader, doc, ws));
    assert(doc.tokens[0].c == 1 && doc.tokens[2].kind == m::NULL);
    assert(w::reset(ws) && a::write_value(t::root(doc), reader, out, ws) && out == "\x00");
    let bare = a::Options { unwrap_nullable: true };
    assert(w::reset(ws)); ws.limits.depth = 2;
    assert(a::parse_document("\x02\x00", reader, doc, ws, bare));
    assert(doc.max_depth == 2 && doc.tokens[2].kind == m::MAP && doc.tokens[4].kind == m::NULL);
    out.resize(0, 0);
    assert(w::reset(ws) && a::write_value(t::root(doc), reader, out, ws, bare) && out == "\x02\x00");
    assert(w::reset(ws) && !a::write_value(t::root(doc), reader, out, ws, a::Options { encoding: a::Encoding.JSON, unwrap_nullable: true }));
    assert(ws.error.category == e::Category.LimitExceeded && out == "\x02\x00" && ws.accounting.result_bytes == 0);
}
fn block_writer_identity() {
    var ws = w::DecodeWorkspace {}; var writer = a::Schema {}; var reader = a::Schema {};
    var h = a::Header {}; var doc = t::DocumentOwner {}; var wire: u8[>..<] = [];
    let small = "{\"type\":\"bytes\",\"logicalType\":\"decimal\",\"precision\":2}";
    let large = "{\"type\":\"bytes\",\"logicalType\":\"decimal\",\"precision\":4}";
    assert(a::compile_schema(small, writer, ws));
    assert(w::reset(ws) && goose_wire_json::parse_document("[\"A\"]", doc, ws));
    assert(w::reset(ws) && a::write_container(t::root(doc), writer, h, wire, ws, a::ContainerOptions {}, "abcdefghijklmnop"));
    assert(w::reset(ws) && a::read_header(wire, h, writer, ws));
    assert(w::reset(ws) && a::compile_schema(large, reader, ws) && reader.fingerprint == writer.fingerprint);
    assert(w::reset(ws));
    let n, compatible = a::read_block(wire[(h.length as i64)..], h, writer, reader, doc, ws);
    assert(!compatible && n == 0 && ws.error.category == e::Category.TypeMismatch);
    assert(w::reset(ws) && a::compile_schema(large, writer, ws) && w::reset(ws));
    let mread, stale = a::read_block(wire[(h.length as i64)..], h, writer, reader, doc, ws);
    assert(!stale && mread == 0 && ws.error.category == e::Category.APIState && !doc.published && ws.accounting.result_bytes == 0);
}
fn invalids() {
    var ws = w::DecodeWorkspace {}; var schema = a::Schema {}; var doc = t::DocumentOwner {};
    let bad: const u8[:][6] = ["[\"int\",\"int\"]", "[[\"null\"]]", "\"unknown\"", "{\"type\":\"fixed\",\"name\":\"N\",\"size\":-1}", "{\"type\":\"enum\",\"name\":\"N\",\"symbols\":[\"A\",\"A\"]}", "{\"type\":\"record\",\"name\":\"Rec\",\"fields\":[{\"name\":\"x\",\"type\":\"int\",\"default\":false}]}"];
    for item in bad {
        assert(w::reset(ws) && !a::compile_schema(item, schema, ws));
        assert(!schema.compiled && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    }
    assert(w::reset(ws) && a::compile_schema("{\"type\":\"array\",\"items\":\"int\"}", schema, ws));
    assert(w::reset(ws) && a::parse_document("\x03\x04\x02\x04\x02\x06\x00", schema, doc, ws));
    assert(doc.tokens[0].c == 3 && doc.tokens[3].a == 3);
    assert(w::reset(ws) && !a::parse_document("\x03\x06\x02\x04\x00", schema, doc, ws));
    assert(!doc.published && ws.error.category == e::Category.InvalidLength);
    assert(w::reset(ws) && a::compile_schema("{\"type\":\"array\",\"items\":\"null\"}", schema, ws));
    ws.limits.elements = 3;
    assert(w::reset(ws) && !a::parse_document("\x04\x04\x00", schema, doc, ws));
    assert(ws.error.category == e::Category.LimitExceeded && ws.accounting.result_bytes == 0);
    ws.limits.elements = 100;
    assert(w::reset(ws) && a::compile_schema("{\"type\":\"map\",\"values\":\"boolean\"}", schema, ws));
    assert(w::reset(ws) && !a::parse_document("\x02\x02x\x01\x02\x02x\x00\x00", schema, doc, ws));
    assert(ws.error.category == e::Category.DuplicateField && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws) && a::compile_schema("\"long\"", schema, ws));
    assert(w::reset(ws) && !a::parse_document("\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x02", schema, doc, ws));
    assert(ws.error.category == e::Category.Range && !doc.published);
    assert(w::reset(ws) && w::configure_test_cancellation_probe(ws, 1));
    assert(!a::parse_document("\x01", schema, doc, ws) && ws.error.category == e::Category.Cancelled);
    assert(w::reset(ws) && a::parse_document("\x80\x01", schema, doc, ws));
    var out: u8[>..<] = []; out.append("prefix"); ws.limits.output_bytes = 1;
    assert(w::reset(ws) && !a::write_value(t::root(doc), schema, out, ws));
    assert(out == "prefix" && ws.error.category == e::Category.LimitExceeded);
    assert(ws.accounting.result_bytes == 0);
    ws.limits.output_bytes = 32; ws.limits.result_bytes = 11;
    assert(w::reset(ws) && !a::write_value(t::root(doc), schema, out, ws, a::Options { encoding: a::Encoding.SingleObject }));
    assert(out == "prefix" && ws.error.category == e::Category.LimitExceeded && ws.accounting.result_bytes == 0);
    ws.limits.result_bytes = 12;
    assert(w::reset(ws) && a::write_value(t::root(doc), schema, out, ws, a::Options { encoding: a::Encoding.SingleObject }));
    assert(out.len == 18 && ws.accounting.result_bytes == 12);
}
fn logical() {
    var ws = w::DecodeWorkspace {}; var schema = a::Schema {}; var doc = t::DocumentOwner {};
    assert(a::compile_schema("{\"type\":\"bytes\",\"logicalType\":\"decimal\",\"precision\":4,\"scale\":2}", schema, ws));
    assert(schema.types[0].logical == a::Logical.Decimal && schema.types[0].scale == 2);
    assert(w::reset(ws) && a::parse_document("\x04\x27\x0F", schema, doc, ws));
    assert(w::reset(ws) && !a::parse_document("\x04\x27\x10", schema, doc, ws));
    assert(ws.error.category == e::Category.Range);
    assert(w::reset(ws) && a::compile_schema("{\"type\":\"fixed\",\"name\":\"N\",\"size\":1,\"logicalType\":\"decimal\",\"precision\":3}", schema, ws));
    assert(schema.types[0].logical == a::Logical.Plain);
    assert(w::reset(ws) && a::compile_schema("{\"type\":\"bytes\",\"logicalType\":\"big-decimal\"}", schema, ws));
    assert(w::reset(ws) && a::parse_document("\x06\x02\xF6\x03", schema, doc, ws));
    let coefficient, scale, ok = a::big_decimal(a::payload(doc, 0), ws);
    assert(ok && scale == -2 && coefficient.start == 1 && coefficient.end == 2);
    let arbitrary, decoded = a::read_decimal(schema.types[0], a::payload(doc, 0), ws);
    assert(decoded && arbitrary.negative && arbitrary.coefficient[0] == 10 && arbitrary.scale == -2);
    var out: u8[>..<] = [];
    assert(w::reset(ws) && a::write_decimal(arbitrary, schema.types[0], out, ws));
    assert(out == "\x06\x02\xF6\x03" && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws) && a::compile_schema("{\"type\":\"fixed\",\"name\":\"C\",\"size\":20,\"precision\":46,\"scale\":3,\"logicalType\":\"decimal\"}", schema, ws));
    let huge, parsed = goose_wire_adapters::decimal_json("-1234567890123456789012345678901234567890123.456", ws);
    assert(parsed); out.resize(0, 0);
    assert(w::reset(ws) && a::write_decimal(huge, schema.types[0], out, ws));
    assert(out == "\xFF\xC8\xA3\xDB\x0C\x73\x39\xF3\xCC\x5B\x56\x42\xA6\x6D\x23\x6E\x8D\x23\x45\x40");
    let recovered, valid_huge = a::read_decimal(schema.types[0], out, ws);
    assert(valid_huge && recovered.negative && recovered.coefficient == huge.coefficient && recovered.scale == 3);
    assert(w::reset(ws) && a::compile_schema("{\"type\":\"long\",\"logicalType\":\"local-timestamp-nanos\"}", schema, ws));
    let instant, split = a::split_time(schema.types[0], -9223372036854775807 - 1, ws);
    assert(split && instant.seconds == -9223372037 && instant.nanosecond == 145224192);
    let epoch, joined = a::join_time(schema.types[0], instant, ws);
    assert(joined && epoch == -9223372036854775807 - 1);
    let bytes = a::duration_bytes(a::Duration { 1, 2, 0xFFFFFFFF });
    let value, valid = a::duration(bytes, ws);
    assert(valid && value.days == 2 && value.millis == 0xFFFFFFFF && bytes[0] == 1 && bytes[4] == 2);
    assert(w::reset(ws) && a::compile_schema("\"long\"", schema, ws));
    var reader = a::Schema {};
    assert(w::reset(ws) && a::compile_schema("\"float\"", reader, ws));
    assert(w::reset(ws) && a::parse_document("\xFE\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x01", schema, reader, doc, ws));
    assert(doc.tokens[0].kind == m::F32 && doc.tokens[0].a == 0x5F000000);
}
fn encode_number(n: i64&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, limits: m::Limits) -> bool {
    return goose_wire_encode::begin(doc, ws, limits) && goose_wire_encode::signed(doc, ws, m::I64, n) && goose_wire_encode::finish(doc, ws);
}
enum NumberOutcome { Value { value: i64 }, Error { error: e::Error } }
fn decode_number(root: t::ValueRef, ws: w::DecodeWorkspace&) -> NumberOutcome.. {
    if !w::begin(ws, root.owner.format, ws.limits, root.owner.profile) { return NumberOutcome.Error { error: copy(ws.error) }; }
    let c, made = goose_wire_decode::make(root, ws);
    if !made { return NumberOutcome.Error { error: copy(ws.error) }; }
    let n, read = goose_wire_decode::signed(c, ws, 64);
    if !read || !goose_wire_decode::complete(c, ws) { return NumberOutcome.Error { error: copy(ws.error) }; }
    return NumberOutcome.Value { value: n };
}
fn model_bridge() {
    var schema = a::Schema {}; var ws = w::DecodeWorkspace {};
    assert(a::compile_schema("\"long\"", schema, ws) && w::reset(ws));
    var n: i64 = -65;
    let result = goose_wire_api::to_document_bytes(n, m::Format.Avro, ws, m::Limits { result_bytes: 2 }, a::Bound { schema }, encode_number, a::write_value);
    match result {
        Value bytes => assert(bytes.value == "\x81\x01"),
        Error failure => abort(failure.error.detail),
    }
    assert(ws.accounting.result_bytes == 2 && ws.accounting.scratch_bytes == 0 && ws.accounting.retained_tokens == 0);
    var parse_ws = w::DecodeWorkspace {};
    assert(w::reset(ws));
    let read = goose_wire_api::from_document_bytes<NumberOutcome..>("\x81\x01", parse_ws, ws, a::Bound { schema }, a::parse_document, decode_number);
    match read {
        Value success => assert(success.value == -65),
        Error failure => abort(failure.error.detail),
    }
    assert(parse_ws.accounting.result_bytes == 0 && parse_ws.accounting.retained_tokens == 0);
}
fn projection_limits() {
    var schema = a::Schema {}; var ws = w::DecodeWorkspace {}; var doc = t::DocumentOwner {};
    assert(a::compile_schema("\"string\"", schema, ws) && w::reset(ws));
    ws.limits.input_bytes = 2;
    let n, ok = a::parse_next("\x02a\x02b", schema, schema, doc, ws);
    assert(ok && n == 2 && a::payload(doc, 0) == "a");
    assert(w::reset(ws));
    let partial, accepted = a::parse_next("\x04ab", schema, schema, doc, ws);
    assert(!accepted && partial == 0 && ws.error.category == e::Category.LimitExceeded);
    assert(!doc.published && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws)); ws.limits = m::Limits {};
    assert(a::compile_schema("{\"type\":\"record\",\"name\":\"Loop\",\"fields\":[{\"name\":\"self\",\"type\":\"Loop\"}]}", schema, ws));
    assert(w::reset(ws)); ws.limits.depth = 4;
    assert(!a::parse_document("", schema, doc, ws) && ws.error.category == e::Category.LimitExceeded);
    assert(!doc.published && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws)); ws.limits = m::Limits {};
    assert(a::compile_schema("{\"type\":\"array\",\"items\":\"long\"}", schema, ws));
    assert(w::reset(ws) && goose_wire_json::parse_document("[[]]", doc, ws));
    var out: u8[>..<] = [77]; var header = a::Header {};
    assert(w::reset(ws)); ws.limits.depth = 1;
    assert(!a::write_container(t::root(doc), schema, header, out, ws, a::ContainerOptions {}, "abcdefghijklmnop"));
    assert(ws.error.category == e::Category.LimitExceeded && out == "M" && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws)); ws.limits = m::Limits { members: 1 };
    var p = a::Parser {};
    assert(a::begin(p, header, schema, doc, ws));
    let result = a::feed(p, "Obj\x01\x02\x02x\x00\x02", false, header, schema, doc, ws);
    assert(result.status == a::Status.Error && ws.error.category == e::Category.LimitExceeded);
    assert(!doc.published && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws)); ws.limits = m::Limits {};
    assert(a::compile_schema("\"bytes\"", schema, ws));
    assert(w::reset(ws) && goose_wire_json::parse_document("\"abc\"", doc, ws));
    assert(w::reset(ws)); ws.limits.scratch_bytes = 0;
    assert(a::write_value(t::root(doc), schema, out, ws) && out == "M\x06abc");
}
fn skipped_map() {
    var writer = a::Schema {}; var reader = a::Schema {}; var ws = w::DecodeWorkspace {}; var doc = t::DocumentOwner {};
    assert(a::compile_schema("{\"type\":\"record\",\"name\":\"R\",\"fields\":[{\"name\":\"old\",\"type\":{\"type\":\"map\",\"values\":\"null\"}},{\"name\":\"n\",\"type\":\"int\"}]}", writer, ws));
    assert(w::reset(ws) && a::compile_schema("{\"type\":\"record\",\"name\":\"R\",\"fields\":[{\"name\":\"n\",\"type\":\"int\"}]}", reader, ws));
    assert(w::reset(ws) && a::parse_document("\x00\x06", writer, reader, doc, ws));
    let retained = ws.accounting.result_bytes;
    assert(w::reset(ws)); ws.limits.result_bytes = retained;
    // Two blocks, the second with an explicit byte size.
    assert(a::parse_document("\x02\x02b\x01\x04\x02a\x00\x06", writer, reader, doc, ws));
    assert(doc.tokens[0].c == 1 && doc.tokens[2].a == 3 && ws.accounting.result_bytes == retained && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws) && !a::parse_document("\x02\x02a\x01\x04\x02a\x00\x06", writer, reader, doc, ws));
    assert(ws.error.category == e::Category.DuplicateField && !doc.published && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    assert(w::reset(ws)); ws.limits.depth = 1;
    assert(!a::parse_document("\x00\x06", writer, reader, doc, ws));
    assert(ws.error.category == e::Category.LimitExceeded && !doc.published && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
}
fn integer_budget() {
    var s = a::Schema {}; var ws = w::DecodeWorkspace {}; var doc = t::DocumentOwner {};
    assert(a::compile_schema("\"int\"", s, ws));
    assert(w::reset(ws) && goose_wire_json::parse_document("-2147483648", doc, ws));
    var out: u8[>..<] = [77];
    assert(w::reset(ws)); ws.limits.numeric_bytes = 10;
    assert(!a::write_value(t::root(doc), s, out, ws));
    assert(ws.error.category == e::Category.LimitExceeded && out == "M" && ws.accounting.result_bytes == 0);
    assert(w::reset(ws)); ws.limits.numeric_bytes = 11;
    assert(a::write_value(t::root(doc), s, out, ws) && out == "M\xff\xff\xff\xff\x0f");
}
fn wide_record() {
    var schema = a::Schema {}; var ws = w::DecodeWorkspace {}; var doc = t::DocumentOwner {};
    var spec: u8[>..<] = []; var json: u8[>..<] = [];
    spec.append("{\"type\":\"record\",\"name\":\"R\",\"fields\":["); json.push('{');
    for i in 12 {
        if i != 0 { spec.push(','); json.push(','); }
        spec.append("{\"name\":\"n"); format(spec, i); spec.append("\",\"type\":\"int\"}");
        json.append("\"n"); format(json, 11 - i); json.append("\":"); format(json, 11 - i);
    }
    spec.append("]}"); json.push('}');
    assert(a::compile_schema(spec, schema, ws) && w::reset(ws));
    assert(a::parse_document(json, schema, doc, ws, a::Options { encoding: a::Encoding.JSON }));
    var out: u8[>..<] = [];
    assert(w::reset(ws) && a::write_value(t::root(doc), schema, out, ws));
    assert(out == "\x00\x02\x04\x06\x08\x0A\x0C\x0E\x10\x12\x14\x16");
}
fn main() {
    integers();
    encode();
    containers(); evolution(); invalids(); logical(); model_bridge();
    projection_limits(); skipped_map(); integer_budget(); wide_record(); union_resolution();
    nullable_defaults(); block_writer_identity();
    print("Avro: binary, JSON, schema evolution, single object, OCF and limits passed");
}
