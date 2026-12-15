import std;
import binary;
import adapters;
import model;
import error;
import workspace;
import tape;
import stream;
import bson;
import encode;
import bson_vector;
import bson_decimal;
import ion;

fn unhex(text: const u8[:], out: u8[>..]&) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_adapters::hex_decode(out, text, ws, goose_wire_adapters::HexCase.CaseInsensitive));
}
fn roundtrip(hex: const u8[:], expected: const u8[:] = "") {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var input: u8[>..] = [];
    unhex(hex, input);
    var canonical: u8[>..] = [];
    if expected.len != 0 { unhex(expected, canonical); }
    let options = goose_wire_bson::Options { accept_degenerate: expected.len != 0 };
    var output: u8[>..<] = [117];
    for pass in 0..2 {
        if pass == 0 { assert(goose_wire_bson::parse_document(input, doc, ws, options)); }
        else {
            var parser = goose_wire_bson::Parser {};
            assert(goose_wire_bson::begin(parser, doc, ws, true, options));
            for i in 0..input.len {
                let step = goose_wire_bson::feed(parser, input[i..(i + 1)], false, doc, ws);
                assert(step.consumed == 1 && step.status == goose_wire_bson::Status.NeedInput && !doc.published);
            }
            let result = goose_wire_bson::feed(parser, "", true, doc, ws);
            assert(result.status == goose_wire_bson::Status.ValueComplete);
        }
        assert(doc.published && doc.domain == goose_wire_model::Domain.Wire && doc.format == goose_wire_model::Format.BSON);
        assert(doc.spans[0].start == 0 && doc.spans[0].end == input.len as u64);
        assert(ws.accounting.input_bytes == input.len as u64 && ws.accounting.scratch_bytes == 0);
        assert(goose_wire_workspace::reset(ws));
        output.resize(1, 0);
        assert(goose_wire_bson::write_value(goose_wire_tape::root(doc), output, ws));
        assert(output[0] == 117);
        if expected.len == 0 { assert(output[1..] == input); } else { assert(output[1..] == canonical); }
        assert(ws.accounting.output_bytes == (output.len - 1) as u64 && ws.accounting.result_bytes == ws.accounting.output_bytes);
        assert(ws.accounting.scratch_bytes == 0 && goose_wire_workspace::reset(ws));
    }
}
fn reject(hex: const u8[:]) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var input: u8[>..] = [];
    unhex(hex, input);
    assert(!goose_wire_bson::parse_document(input, doc, ws));
    assert(!doc.published && doc.tokens.len == 0 && doc.bytes.len == 0);
    assert(ws.error.category != goose_wire_error::Category.None && ws.error.format == goose_wire_model::Format.BSON);
    assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0 && ws.accounting.retained_tokens == 0);
}
fn decimal(hex: const u8[:], expected: const u8[:], original: const u8[:], lossy: bool) {
    var raw: u8[>..] = [];
    unhex(hex, raw);
    let bid = goose_wire_bson_decimal::Decimal128 { binary::u64le(raw, 7), binary::u64le(raw, 15) };
    assert(goose_wire_bson_decimal::string(bid) == expected);
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let parsed, ok = goose_wire_bson_decimal::parse(original, ws);
    assert(ok && goose_wire_bson_decimal::string(parsed) == expected);
    if !lossy { assert(parsed == bid); }
}
fn bad_decimal(text: const u8[:]) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let parsed, valid = goose_wire_bson_decimal::parse(text, ws);
    assert(!valid && (ws.error.category == goose_wire_error::Category.Range || ws.error.category == goose_wire_error::Category.Syntax));
}
// Official fixtures: https://github.com/mongodb/specifications/tree/master/source/bson-corpus/tests
// --corpus lines: V<canonical hex>, X<decode error hex>, G<degenerate hex>|<canonical hex>,
// P<invalid decimal>, D<hex>|<canonical decimal>|<input decimal> (L for lossy).
fn corpus() {
    var cases: u64 = 0;
    loop {
        var line: u8[>..] = [];
        if !read_line(line) { break; }
        let kind = line[0];
        if kind == 'V' { roundtrip(line[1..]); }
        else if kind == 'X' { reject(line[1..]); }
        else if kind == 'P' { bad_decimal(line[1..]); }
        else {
            var a: i64 = 1;
            while line[a] != '|' { a++; }
            if kind == 'G' { roundtrip(line[1..a], line[(a + 1)..]); }
            else {
                assert(kind == 'D' || kind == 'L');
                var b = a + 1;
                while line[b] != '|' { b++; }
                decimal(line[1..a], line[(a + 1)..b], line[(b + 1)..], kind == 'L');
            }
        }
        cases++;
    }
    assert(cases != 0);
    print(cases);
}

fn start_model(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) {
    assert(goose_wire_encode::begin(doc, ws, ws.limits));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::STRUCT, false, 0, 0));
}
fn finish_model(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) {
    assert(goose_wire_encode::end_compound(doc, ws));
    assert(goose_wire_encode::finish(doc, ws));
    assert(goose_wire_workspace::reset(ws));
}
fn field(doc: goose_wire_tape::DocumentOwner&, index: u32) -> goose_wire_tape::ValueRef {
    return goose_wire_tape::ValueRef { doc, doc.epoch, index };
}
fn typed_values() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    let id, valid = goose_wire_bson::parse_object_id("F6E1FC72E0C917E9C4714161", ws);
    assert(valid && goose_wire_bson::object_id_seconds(id) == 0xF6E1FC72);
    assert(goose_wire_bson::object_id_text(id) == "f6e1fc72e0c917e9c4714161");
    assert(goose_wire_workspace::reset(ws));
    start_model(doc, ws);
    assert(goose_wire_encode::text(doc, ws, "t"));
    assert(goose_wire_bson::append_timestamp(doc, ws, goose_wire_bson::Timestamp { 123456789, 42 }));
    assert(goose_wire_encode::text(doc, ws, "d"));
    assert(goose_wire_bson::append_datetime(doc, ws, -1));
    assert(goose_wire_encode::text(doc, ws, "i"));
    assert(goose_wire_bson::append_extension(doc, ws, goose_wire_bson::OBJECT_ID, id.bytes));
    assert(goose_wire_encode::text(doc, ws, "p"));
    assert(goose_wire_bson::append_extension(doc, ws, goose_wire_bson::DB_POINTER, "b", id.bytes));
    assert(goose_wire_encode::text(doc, ws, "r"));
    assert(goose_wire_bson::append_extension(doc, ws, goose_wire_bson::REGEX, "^a", "imsux"));
    assert(goose_wire_encode::text(doc, ws, "m"));
    let decimal128 = goose_wire_bson_decimal::Decimal128 { 0x12, 0x7E00000000000000 };
    assert(goose_wire_bson::append_decimal128(doc, ws, decimal128));
    assert(goose_wire_encode::text(doc, ws, "b"));
    assert(goose_wire_bson::append_binary(doc, ws, 255, [0,255,0]));
    assert(goose_wire_encode::text(doc, ws, "s"));
    assert(goose_wire_bson::begin_code_scope(doc, ws, "a\x00b"));
    assert(goose_wire_encode::text(doc, ws, "x"));
    assert(goose_wire_encode::signed(doc, ws, goose_wire_model::I32, -2));
    assert(goose_wire_bson::end_code_scope(doc, ws));
    finish_model(doc, ws);
    var output: u8[>..<] = [];
    assert(goose_wire_bson::write_value(goose_wire_tape::root(doc), output, ws));
    assert(output[4..15] == "\x11t\x00\x2A\x00\x00\x00\x15\xCD\x5B\x07");
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_bson::parse_document(output, doc, ws));
    let timestamp, ts_ok = goose_wire_bson::read_timestamp(field(doc, 2), ws);
    assert(ts_ok && timestamp.seconds == 123456789 && timestamp.increment == 42);
    let millis, ms_ok = goose_wire_bson::read_datetime(field(doc, 4), ws);
    assert(ms_ok && millis == -1);
    let oid, oid_ok = goose_wire_bson::read_object_id(field(doc, 6), ws);
    assert(oid_ok && oid == id);
    let name, ptr, db_ok = goose_wire_bson::read_db_pointer(field(doc, 8), ws);
    assert(db_ok && name == "b" && ptr == id);
    let pattern, flags, regex_ok = goose_wire_bson::read_regex(field(doc, 10), ws);
    assert(regex_ok && pattern == "^a" && flags == "imsux");
    let bid, bid_ok = goose_wire_bson::read_decimal128(field(doc, 12), ws);
    assert(bid_ok && bid == decimal128);
    let subtype, data, bin_ok = goose_wire_bson::read_binary(field(doc, 14), ws);
    assert(bin_ok && subtype == 255 && data == "\x00\xFF\x00");
    let code, scope, scope_ok = goose_wire_bson::read_code_scope(field(doc, 16), ws);
    assert(scope_ok && code == "a\x00b" && doc.tokens[scope.index].c == 1);
    assert(goose_wire_workspace::reset(ws));
    output.resize(0, 0);
    assert(goose_wire_bson::write_value(scope, output, ws));
    assert(output == "\x0C\x00\x00\x00\x10x\x00\xFE\xFF\xFF\xFF\x00");
}
fn foreign_binary() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_ion::parse_document("{c:{{\"\\x03\\x00x\"}},b:{{AP8=}}}", doc, ws));
    let subtype, clob, valid = goose_wire_bson::read_binary(field(doc, 2), ws);
    assert(valid && subtype == goose_wire_bson::GENERIC && clob == "\x03\x00x");
    var output: u8[>..<] = [];
    assert(goose_wire_workspace::reset(ws) && goose_wire_bson::write_value(goose_wire_tape::root(doc), output, ws));
    assert(output == "\x1A\x00\x00\x00\x05c\x00\x03\x00\x00\x00\x00\x03\x00x\x05b\x00\x02\x00\x00\x00\x00\x00\xFF\x00");
}
fn model_and_rollback() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    start_model(doc, ws);
    assert(goose_wire_encode::text(doc, ws, "a"));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::SEQUENCE, true, 1, 0));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::SOME, true, 1, 0));
    assert(goose_wire_encode::signed(doc, ws, goose_wire_model::I8, 10));
    assert(goose_wire_encode::end_compound(doc, ws));
    assert(goose_wire_encode::end_compound(doc, ws));
    finish_model(doc, ws);
    var expected: u8[>..] = [];
    unhex("140000000461000C0000001030000A0000000000", expected);
    var output: u8[>..<] = [101];
    assert(goose_wire_bson::write_value(goose_wire_tape::root(doc), output, ws));
    assert(output[1..] == expected);
    output.resize(1, 0);
    for i in 0..7 {
        assert(goose_wire_workspace::reset(ws));
        ws.limits = goose_wire_model::Limits {};
        if i == 0 { ws.limits.output_bytes = 19; }
        if i == 1 { ws.limits.result_bytes = 19; }
        if i == 2 { ws.limits.depth = 1; }
        if i == 3 { ws.limits.elements = 0; }
        if i == 4 { ws.limits.members = 0; }
        if i == 5 { ws.limits.string_bytes = 0; }
        if i == 6 { assert(goose_wire_workspace::configure_test_cancellation_probe(ws, 5)); }
        assert(!goose_wire_bson::write_value(goose_wire_tape::root(doc), output, ws));
        assert(ws.error.category == (if i == 6 { goose_wire_error::Category.Cancelled } else { goose_wire_error::Category.LimitExceeded }));
        assert(output == "e" && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    }
    for i in 0..4 {
        assert(goose_wire_workspace::reset(ws));
        ws.limits = goose_wire_model::Limits {};
        start_model(doc, ws);
        if i == 0 { assert(goose_wire_encode::text(doc, ws, "a\x00b")); }
        else { assert(goose_wire_encode::text(doc, ws, "a")); }
        if i == 0 { assert(goose_wire_encode::boolean(doc, ws, true)); }
        if i == 1 { assert(goose_wire_bson::append_extension(doc, ws, goose_wire_bson::REGEX, "a\x00b", "i")); }
        if i == 2 { assert(goose_wire_encode::scalar(doc, ws, goose_wire_model::U64, 0x8000000000000000, 0)); }
        if i == 3 { assert(goose_wire_bson::append_binary(doc, ws, 57, "")); }
        finish_model(doc, ws);
        assert(!goose_wire_bson::write_value(goose_wire_tape::root(doc), output, ws));
        assert(output == "e" && ws.accounting.result_bytes == 0);
        if i == 3 {
            assert(goose_wire_workspace::reset(ws));
            assert(goose_wire_bson::write_value(goose_wire_tape::root(doc), output, ws, goose_wire_bson::Options { allow_reserved_subtypes: true }));
            assert(output[12] == 57);
        }
    }
}
struct Sink { bytes: u8[..128] = [] }
fn short_write(sink: Sink&, bytes: const u8[:]) -> goose_wire_stream::SinkPoll {
    let count = min(3, bytes.len);
    sink.bytes.append(bytes[..count]);
    return goose_wire_stream::SinkPoll { count as u64, goose_wire_stream::PollStatus.WouldBlock };
}
fn lifecycle() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var input: u8[>..] = [];
    unhex("140000000461000C0000001030000A00000000000500000000", input);
    var cursor: u64 = 0;
    assert(goose_wire_bson::parse_next(input, cursor, doc, ws));
    assert(cursor == 20 && ws.accounting.input_bytes == 20);
    let root = goose_wire_tape::root(doc);
    assert(goose_wire_workspace::reset(ws));
    var writer = goose_wire_stream::CapturedWriter {};
    assert(goose_wire_bson::capture(root, writer, ws));
    assert(ws.accounting.scratch_components.byte_spool == 20 && ws.accounting.result_bytes == 0);
    var sink = Sink {};
    var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    var status = goose_wire_stream::DrainStatus.NeedOutput;
    while status == goose_wire_stream::DrainStatus.NeedOutput {
        status = goose_wire_stream::drain(writer, ws, 0, ws.options_id, lease, short_write);
    }
    assert(status == goose_wire_stream::DrainStatus.Complete && sink.bytes == input[..20]);
    assert(goose_wire_stream::reset(writer, ws) && ws.accounting.scratch_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_bson::parse_next(input, cursor, doc, ws));
    assert(cursor == 25 && !goose_wire_tape::valid(root) && doc.source_base == 20);
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_bson::parse_next(input, cursor, doc, ws) && cursor == 25);
    for i in 0..9 {
        assert(goose_wire_workspace::reset(ws));
        ws.limits = goose_wire_model::Limits {};
        if i == 0 { ws.limits.input_bytes = 19; }
        if i == 1 { ws.limits.result_bytes = 100; }
        if i == 2 { ws.limits.depth = 1; }
        if i == 3 { ws.limits.elements = 0; }
        if i == 4 { ws.limits.members = 0; }
        if i == 5 { ws.limits.string_bytes = 0; }
        if i == 6 { ws.limits.work = 17; }
        if i == 7 { ws.limits.scratch_bytes = 30; }
        if i == 8 { assert(goose_wire_workspace::configure_test_cancellation_probe(ws, 12)); }
        assert(!goose_wire_bson::parse_document(input[..20], doc, ws));
        assert(ws.error.category == (if i == 8 { goose_wire_error::Category.Cancelled } else { goose_wire_error::Category.LimitExceeded }));
        assert(!doc.published && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    }
    assert(goose_wire_workspace::reset(ws));
    var parser = goose_wire_bson::Parser {};
    assert(goose_wire_bson::begin(parser, doc, ws));
    let partial = goose_wire_bson::feed(parser, input[..15], false, doc, ws);
    assert(partial.status == goose_wire_bson::Status.NeedInput);
    assert(!goose_wire_bson::cancel(parser, doc, ws));
    assert(ws.error.category == goose_wire_error::Category.Cancelled && !doc.published);
    assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    for mode in 4 {
        assert(goose_wire_bson::begin(parser, doc, ws));
        assert(goose_wire_bson::feed(parser, input[..5], false, doc, ws).status == goose_wire_bson::Status.NeedInput);
        var stale = parser;
        if mode == 0 { stale.exact = false; }
        else if mode == 1 { ws.name_binding++; }
        else if mode == 2 { ws.name_profile = goose_wire_model::DynamicNameProfile.BoundedSort; }
        else { assert(goose_wire_bson::feed(parser, input[5..9], false, doc, ws).status == goose_wire_bson::Status.NeedInput); }
        assert(goose_wire_bson::feed(stale, input[5..], true, doc, ws).status == goose_wire_bson::Status.Error);
        assert(ws.error.category == goose_wire_error::Category.APIState && !doc.published && doc.tokens.len == 0);
        assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0 && goose_wire_workspace::reset(ws));
    }
    assert(goose_wire_bson::parse_document(input[..20], doc, ws));
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_bson::begin(parser, doc, ws, false));
    let prefix = goose_wire_bson::feed(parser, input, false, doc, ws);
    assert(prefix.status == goose_wire_bson::Status.ValueComplete && prefix.consumed == 20);
    let again = goose_wire_bson::feed(parser, "", true, doc, ws);
    assert(again.status == goose_wire_bson::Status.ValueComplete && again.consumed == 0);
}
fn declared_payloads() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var p = goose_wire_bson::Parser {};
    // Empty keys keep the first text-region charge on the payload itself.
    for input in ["\x10\x00\x00\x00\x02\x00\x05\x00\x00\x00abcd\x00\x00",
                  "\x14\x00\x00\x00\x05\x00\x08\x00\x00\x00\x02\x04\x00\x00\x00abcd\x00",
                  "\x1c\x00\x00\x00\x0c\x00\x05\x00\x00\x00abcd\x000123456789ab\x00"] {
        assert(goose_wire_workspace::reset(ws)); ws.limits = goose_wire_model::Limits { string_bytes: 4 };
        assert(goose_wire_bson::parse_document(input, doc, ws));
        let exact = ws.accounting.result_bytes;
        let header = if input[4] == goose_wire_bson::BINARY { 15 } else { 10 };
        assert(goose_wire_workspace::reset(ws)); ws.limits.result_bytes = exact - 1;
        assert(goose_wire_bson::begin(p, doc, ws));
        assert(goose_wire_bson::feed(p, input[..header], false, doc, ws).status == goose_wire_bson::Status.Error);
        assert(ws.error.category == goose_wire_error::Category.LimitExceeded && !doc.published);
        assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
        assert(goose_wire_workspace::reset(ws)); ws.limits.result_bytes = exact;
        assert(goose_wire_bson::parse_document(input, doc, ws));
    }
}
fn admissions() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var input: u8[>..] = [];
    unhex("210000000F6100190000000500000061626364000C000000107800010000000000", input);
    assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.Observe));
    assert(goose_wire_bson::parse_document(input, doc, ws));
    let reads = ws.test_failure_plan.admissions;
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.Observe));
    var out: u8[>..<] = [97];
    assert(goose_wire_bson::write_value(goose_wire_tape::root(doc), out, ws));
    let writes = ws.test_failure_plan.admissions;
    out.resize(1, 0);
    for i in 1..(writes as i64 + 1) {
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.FailAt, i as u64));
        assert(!goose_wire_bson::write_value(goose_wire_tape::root(doc), out, ws));
        assert(out == "a" && ws.test_failure_plan.fired && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    }
    for i in 1..(reads as i64 + 1) {
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.FailAt, i as u64));
        assert(!goose_wire_bson::parse_document(input, doc, ws));
        assert(ws.test_failure_plan.fired && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
        assert(ws.accounting.retained_tokens == 0 && ws.accounting.result_components.decoded_text == 0);
    }
}
fn all_subtypes() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var output: u8[>..<] = [];
    let options = goose_wire_bson::Options { allow_reserved_subtypes: true };
    start_model(doc, ws);
    for i in 0..256 {
        assert(goose_wire_encode::text(doc, ws, "bin"));
        assert(goose_wire_bson::append_binary(doc, ws, i as u8, [255,1]));
    }
    finish_model(doc, ws);
    assert(goose_wire_bson::write_value(goose_wire_tape::root(doc), output, ws, options));
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_bson::parse_document(output, doc, ws, options));
    for i in 0..256 {
        let subtype, bytes, ok = goose_wire_bson::read_binary(field(doc, (2 * i + 2) as u32), ws);
        assert(ok && subtype == i && bytes == "\xFF\x01");
    }
}
fn deep_tree() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var input: u8[>..<] = [];
    let depth = 384;
    for i in 0..depth {
        // Each enclosing level adds a length, marker, "x" cstring and EOO.
        goose_wire_bson::put32(input, (5 + 8 * (depth - i - 1)) as u32);
        if i + 1 != depth { input.append("\x03x\x00"); }
    }
    input.resize(input.len + depth, 0);
    ws.limits.depth = depth as u32;
    assert(goose_wire_bson::parse_document(input, doc, ws));
    assert(doc.max_depth == depth && ws.accounting.scratch_bytes == 0);
    var output: u8[>..<] = [];
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_bson::write_value(goose_wire_tape::root(doc), output, ws));
    assert(output == input);
}
// https://github.com/mongodb/specifications/tree/master/source/bson-binary-vector/tests
fn vector(hex: const u8[:], valid: bool) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var raw: u8[>..] = [];
    unhex(hex, raw);
    assert(goose_wire_bson::parse_document(raw, doc, ws));
    let dtype, padding, bytes, ok = goose_wire_bson_vector::read(field(doc, 2), ws);
    assert(ok == valid);
    if !valid { assert(ws.error.category == goose_wire_error::Category.InvalidLength); return; }
    assert(goose_wire_workspace::reset(ws));
    var model = goose_wire_tape::DocumentOwner {};
    start_model(model, ws);
    assert(goose_wire_encode::text(model, ws, "vector"));
    if dtype == goose_wire_bson_vector::INT8 {
        assert(padding == 0 && bytes == "\x7F\x07");
        var values: i8[>..<] = [];
        assert(goose_wire_bson_vector::unpack(field(doc, 2), ws, values));
        assert(values.len == 2 && values[0] == 127 && values[1] == 7);
        assert(goose_wire_bson_vector::append_int8(model, ws, [127,7]));
    } else if dtype == goose_wire_bson_vector::PACKED_BIT {
        assert(padding == 3 && bytes == "\x7F\x08");
        assert(goose_wire_bson_vector::append_packed(model, ws, [127,8], 3));
    } else {
        assert(padding == 0 && binary::u32le(bytes, 0) == 0x42FF6666 && binary::u32le(bytes, 4) == 0xC0F66666);
        var values: f32[>..<] = [];
        assert(goose_wire_bson_vector::unpack(field(doc, 2), ws, values));
        assert(values.len == 2 && values[0] == 127.7 && values[1] == -7.7 as f32);
        assert(goose_wire_bson_vector::append_float32(model, ws, [127.7 as f32, -7.7 as f32]));
    }
    finish_model(model, ws);
    var output: u8[>..<] = [];
    assert(goose_wire_bson::write_value(goose_wire_tape::root(model), output, ws) && output == raw);
}
fn vector_fixtures() {
    vector("1C00000005766563746F72000A0000000927006666FF426666F6C000", true);
    vector("1600000005766563746F7200040000000903007F0700", true);
    vector("1600000005766563746F7200040000000910037F0800", true);
    vector("1C00000005766563746F72000A0000000927030000FE420000E04000", false);
    vector("1700000005766563746F7200050000000927002A2A2A00", false);
    vector("1900000005766563746F7200070000000927002A2A2A2A2A00", false);
    vector("1600000005766563746F7200040000000903037F0700", false);
    vector("1400000005766563746F72000200000009100100", false);
    vector("1500000005766563746F7200030000000910080100", false);
    vector("1500000005766563746F720003000000091007FF00", false);
}
fn main() {
    if arg_count() > 1 {
        var mode: u8[>..] = [];
        arg(1, mode);
        assert(mode == "--corpus");
        corpus();
        return;
    }
    roundtrip("0500000000");
    roundtrip("210000000F6100190000000500000061626364000C000000107800010000000000");
    roundtrip("1B0000000C610003000000C3A90056E1FC72E0C917E9C471416100");
    roundtrip("1700000010666F6F000100000010666F6F000200000000");
    roundtrip("13000000057800060000000202000000FFFF00");
    roundtrip("100000000B6100616263006D69780000", "100000000B610061626300696D780000");
    roundtrip("1b000000046100130000001030000a000000103000140000000000", "1b000000046100130000001030000a000000103100140000000000");
    reject("1b000000046100130000001030000a000000103000140000000000");
    reject("100000000B6100616263006D69780000");
    reject("13000000057800060000000201000000FFFF00");
    reject("160000000F61000D0000000100000000050000000000");
    reject("140000000461000D0000001030000A0000000000");
    reject("0E00000002610002000000E90000");
    decimal("18000000136400F2AF967ED05C82DE3297FF6FDE3CF22F00", "0.000001234567890123456789012345678901234", "0.000001234567890123456789012345678901234", false);
    bad_decimal("1E-6177");
    bad_decimal("1.11111111111111111111111111111234550");
    roundtrip("0C0000001069000000008000");
    roundtrip("10000000126100000000000000008000");
    roundtrip("10000000016400120000000000F87F00");
    roundtrip("10000000116100FFFFFFFFFFFFFFFF00");
    roundtrip("180000001364001200000000000000000000000000007E00");
    roundtrip("1A0000000F61001200000005000000C3A9006400050000000000");
    reject("FFFFFF7F00");
    reject("050000000000");
    reject("09000000086200FF00");
    reject("0D000000057800FFFFFFFF0000");
    typed_values();
    foreign_binary();
    model_and_rollback();
    lifecycle();
    declared_payloads();
    admissions();
    all_subtypes();
    deep_tree();
    vector_fixtures();
    print("BSON corpus fixtures and byte-at-a-time parsing passed");
}
