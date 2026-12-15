import std;
import os;
import model;
import error;
import workspace;
import tape;
import encode;
import adapters;
import stream;
import smile;
import ion;
namespace s = goose_wire_smile;
namespace m = goose_wire_model;
namespace t = goose_wire_tape;
namespace w = goose_wire_workspace;
namespace e = goose_wire_error;
namespace enc = goose_wire_encode;
namespace stream = goose_wire_stream;

fn unhex(hex: const u8[:], data: u8[>..]&) {
    var ws = w::DecodeWorkspace {};
    assert(goose_wire_adapters::hex_decode(data, hex, ws, goose_wire_adapters::HexCase.CaseInsensitive));
}
fn reject(hex: const u8[:], offset: u64, options: s::Options = s::Options {}) {
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    var input: u8[>..] = []; unhex(hex, input);
    assert(!s::parse_document(input, doc, ws, options));
    assert(!doc.published && doc.tokens.len == 0 && doc.bytes.len == 0);
    assert(ws.error.category != e::Category.None && ws.error.offset == offset && ws.error.format == m::Format.Smile);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
}
struct Sink { data: u8[..256] = [] }
fn short_write(sink: Sink&, bytes: const u8[:]) -> stream::SinkPoll {
    let n = min(3, bytes.len); sink.data.append(bytes[..n]);
    return stream::SinkPoll { n as u64, stream::PollStatus.WouldBlock };
}
fn compact() {
    // SmileGenerator 2.19.2, interop/smile_jackson.java document(3, true).
    var input: u8[>..] = [];
    unhex("3a290a03f82122232080cea901dfde24a124a0241f7f7f7fbf241f7f7f7fbe25037f7f7f7f7f7f7f7fbf25037f7f7f7f7f7f7f7fbe28040f3e37262901401e7c6e4b63297d7a26957b63300964592a076157557d4c2e0a071c034d130e036a2e2a888a7e5857544d46130e5e6d60002aa18100002a80810001e8887f7f5f5f676f75797c00fa20208169644374657374c0c3a401fbfa202040024101fbf9ff", input);
    let options = s::Options { shared_values: true, end_marker: true };
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    var out: u8[>..<] = [7];
    for split in 0..(input.len + 1) {
        var parser = s::Parser {};
        assert(s::begin(parser, doc, ws));
        let first = s::feed(parser, input[..split], false, doc, ws);
        assert(first.status == s::Status.NeedInput && first.consumed == split as u64 && !doc.published);
        let second = s::feed(parser, input[split..], true, doc, ws);
        assert(second.status == s::Status.ValueComplete && second.consumed == (input.len - split) as u64);
        assert(ws.accounting.input_bytes == input.len as u64 && ws.accounting.scratch_bytes == 0);
        assert(doc.tokens[0].c == 23 && doc.tokens[5].a == doc.tokens[6].a && doc.tokens[6].b == 2);
        assert(doc.tokens[11].a as! i64 == -2147483648 && doc.tokens[13].a == 0x8000000000000000);
        assert(doc.tokens[15].a == 0x41EF9BA6 && doc.tokens[16].a == 0xC03DF374BC6A7EFA);
        let integer, is_decimal, integer_scale, ok = s::read_big(t::ValueRef { doc, doc.epoch, 17 }, ws);
        assert(ok && !is_decimal && integer_scale == 0 && integer == "-12345678901234567890123456789012345678901234567890");
        let decimal, decimal_kind, scale, found = s::read_big(t::ValueRef { doc, doc.epoch, 18 }, ws);
        assert(found && decimal_kind && decimal == "-12345678901234567891200" && scale == 4);
        let zero, zero_kind, zero_scale, scaled = s::read_big(t::ValueRef { doc, doc.epoch, 19 }, ws);
        assert(scaled && zero_kind && zero == "0" && zero_scale == -17);
        assert(doc.spans[0].start == 4 && doc.spans[0].end == input.len as u64 - 1 && doc.source_length == input.len as u64);
        assert(w::reset(ws)); out.resize(1, 0);
        assert(s::write_value(t::root(doc), out, ws, options));
        assert(out[0] == 7 && out[1..] == input && ws.accounting.result_bytes == input.len as u64 && ws.accounting.output_bytes == input.len as u64);
        assert(ws.accounting.scratch_bytes == 0 && w::reset(ws));
    }
    var writer = stream::CapturedWriter {};
    assert(s::capture(t::root(doc), writer, ws, options));
    var sink = Sink {};
    var lease = stream::SinkLease<Sink> { state: sink };
    var status = stream::DrainStatus.NeedOutput;
    while status == stream::DrainStatus.NeedOutput { status = stream::drain(writer, ws, 0, ws.options_id, lease, short_write); }
    assert(status == stream::DrainStatus.Complete && sink.data == input);
    assert(stream::reset(writer, ws) && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws));
    var parser = s::Parser {};
    assert(s::begin(parser, doc, ws, false, s::Options { require_end_marker: true }));
    var extra: u8[>..] = []; extra.append(input); extra.push(0x21);
    let prefix = s::feed(parser, extra, false, doc, ws);
    assert(prefix.status == s::Status.ValueComplete && prefix.consumed == input.len as u64);
}
fn sections() {
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    var input: u8[>..] = [];
    unhex("3a290a02407801ff3a290a02407901fffa8061c0fbfa40c2fb", input);
    assert(s::parse_stream(input, doc, ws));
    assert(doc.tokens[0].c == 6 && doc.tokens[2].a == 0 && doc.tokens[4].a == 1 && doc.bytes == "xya");
    var bytes: u8[>..<] = [];
    assert(w::reset(ws) && s::write_stream(t::root(doc), bytes, ws, s::Options { shared_values: true, end_marker: true }));
    assert(w::reset(ws) && s::parse_stream(bytes, doc, ws));
    assert(doc.tokens[0].c == 6 && doc.bytes == "xya");
    var plain: u8[>..] = []; unhex("f8fa8061c0fbfa40c2fbf9", plain);
    assert(w::reset(ws) && s::parse_document(plain, doc, ws));
    bytes.resize(0, 0);
    assert(w::reset(ws) && s::write_value(t::root(doc), bytes, ws, s::Options { write_header: false }));
    assert(bytes == plain);
    var duplicates: u8[>..] = []; unhex("fa8061c040c2fb", duplicates);
    assert(w::reset(ws) && s::parse_document(duplicates, doc, ws, s::Options { reject_duplicates: false }));
    assert(doc.tokens[0].c == 2 && doc.tokens[1].a == doc.tokens[3].a);
    assert(w::reset(ws) && !s::write_value(t::root(doc), bytes, ws));
    assert(bytes == plain && ws.error.category == e::Category.DuplicateField && ws.accounting.result_bytes == 0);
}
fn windows() {
    // A full table is still referenceable. FE and FF suffixes consume slots
    // but cannot be referenced. A literal after the window resets index zero.
    var data: u8[>..] = [];
    unhex("3a290a03f8", data);
    for i in 1024 {
        let hi = (i >> 7) as u8;
        let lo = (i & 127) as u8;
        let obj: u8[8] = [0xFA, 0x81, hi, lo, 0x41, hi, lo, 0xFB];
        data.append(obj);
    }
    let tail: u8[25] = [0xFA,0x30,64,0xEC,31,0xFB, 0xFA,0x33,253,0xEF,253,0xFB,
        0xFA,0x81,1,126,0x41,1,126,0xFB, 0xFA,0x40,1,0xFB,0xF9];
    data.append(tail);
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    assert(s::parse_document(data, doc, ws));
    assert(doc.tokens[0].c == 1028 && doc.bytes.len == 4100);
    assert(doc.tokens[3074].a == 256 && doc.tokens[3075].a == 126 && doc.tokens[3083].a == 4096);
    var out: u8[>..<] = [];
    assert(w::reset(ws) && s::write_value(t::root(doc), out, ws, s::Options { shared_values: true }));
    assert(out == data);
    var long: u8[>..] = [];
    unhex("3a290a03f8fa34", long);
    for i in 70 { long.push('a'); }
    long.push(0xFC); long.push(0xE0);
    for i in 65 { long.push('b'); }
    let suffix: u8[10] = [0xFC,0xFB,0xFA,0x40,0x80,0xC3,0xA9,0xFB,1,0xF9];
    long.append(suffix);
    assert(w::reset(ws) && s::parse_document(long, doc, ws));
    assert(doc.bytes.len == 137 && doc.tokens[5].a == 0 && doc.tokens[7].a == 135);
    out.resize(0, 0);
    assert(w::reset(ws) && s::write_value(t::root(doc), out, ws, s::Options { shared_values: true }));
    assert(out == long);
}
fn numeric() {
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    var bytes: u8[>..<] = [];
    for scale in [-2147483648, -1, 0, 1, 2147483647] {
        let big = "-17014118346046923173168730371588410572800";
        bytes.resize(0, 0);
        assert(s::write_big(big, true, scale as i32, bytes, ws));
        assert(w::reset(ws) && s::parse_document(bytes, doc, ws));
        let read, decimal, actual, ok = s::read_big(t::root(doc), ws);
        assert(ok && decimal && actual == scale && read == big);
        assert(w::reset(ws));
    }
    var padded: u8[>..] = []; unhex("f828740f3e3726e8817f7f2481f9", padded);
    assert(s::parse_document(padded, doc, ws));
    assert(doc.tokens[1].a == 0x41EF9BA6 && doc.bytes[0] == 255 && doc.tokens[3].a as! i64 == -1);
    var wide: u8[>..] = []; unhex("f8250000000080250000000081251f7f7f7fbff9", wide);
    assert(w::reset(ws) && s::parse_document(wide, doc, ws));
    assert(doc.tokens[1].kind == m::I64 && doc.tokens[1].a == 0 && doc.tokens[2].a as! i64 == -1);
    assert(doc.tokens[3].kind == m::I64 && doc.tokens[3].a as! i64 == -2147483648);
    bytes.resize(0, 0);
    assert(w::reset(ws) && s::write_value(t::root(doc), bytes, ws, s::Options { write_header: false }));
    assert(bytes == wide);
    // Jackson emits 0x2a for BigDecimal.ONE even with a scale of zero.
    assert(w::reset(ws) && goose_wire_ion::parse_document("[1.,1d0,1]", doc, ws));
    bytes.resize(0, 0);
    assert(w::reset(ws) && s::write_value(t::root(doc), bytes, ws, s::Options { write_header: false }));
    assert(bytes == "\xf8\x2a\x80\x81\x00\x01\x2a\x80\x81\x00\x01\xc2\xf9");
    assert(w::reset(ws) && goose_wire_ion::parse_document("-0.", doc, ws));
    bytes.resize(0, 0);
    assert(w::reset(ws) && !s::write_value(t::root(doc), bytes, ws));
    assert(ws.error.category == e::Category.Range && bytes.len == 0);
}
fn limits() {
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    var input: u8[>..] = []; unhex("3a290a07f8fd84fefdfcff407801f9ff", input);
    ws.limits.depth = 0;
    assert(!s::parse_document(input, doc, ws) && ws.error.category == e::Category.LimitExceeded);
    assert(w::reset(ws)); ws.limits = m::Limits {};
    var parser = s::Parser {};
    assert(s::begin(parser, doc, ws));
    assert(s::feed(parser, input[..10], false, doc, ws).status == s::Status.NeedInput);
    assert(!s::cancel(parser, doc, ws) && ws.error.category == e::Category.Cancelled && !doc.published);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0 && w::reset(ws));
    assert(s::parse_document(input, doc, ws));
    assert(doc.bytes[..4] == input[7..11]);
    assert(w::reset(ws)); ws.limits.output_bytes = 7;
    var out: u8[>..<] = [42];
    assert(!s::write_value(t::root(doc), out, ws));
    assert(out.len == 1 && out[0] == 42 && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    assert(w::reset(ws)); ws.limits = m::Limits {};
    assert(w::configure_test_cancellation(ws, 2));
    assert(!s::parse_document(input, doc, ws) && ws.error.category == e::Category.Cancelled && !doc.published);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    assert(w::reset(ws) && s::begin(parser, doc, ws));
    assert(s::feed(parser, input[..5], false, doc, ws).status == s::Status.NeedInput);
    var stale = parser;
    assert(s::feed(parser, input[5..11], false, doc, ws).status == s::Status.NeedInput);
    assert(s::feed(stale, input[5..], true, doc, ws).status == s::Status.Error);
    assert(ws.error.category == e::Category.APIState && !doc.published);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    assert(w::reset(ws) && s::begin(parser, doc, ws));
    assert(s::feed(parser, input[..5], false, doc, ws).status == s::Status.NeedInput);
    parser.exact = false;
    assert(s::feed(parser, input[5..], true, doc, ws).status == s::Status.Error);
    assert(ws.error.category == e::Category.APIState && !doc.published && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    for cancelling in [false, true] {
        assert(w::reset(ws) && s::begin(parser, doc, ws));
        assert(s::feed(parser, "\xfa\x80x", false, doc, ws).status == s::Status.NeedInput);
        ws.name_binding++;
        if cancelling { assert(!s::cancel(parser, doc, ws)); }
        else {
            let result = s::feed(parser, "\x21\xfb", true, doc, ws);
            assert(result.status == s::Status.Error && result.consumed == 0);
        }
        assert(ws.error.category == e::Category.APIState && !doc.published);
        assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    }
    // Seven safe binary bytes require eight septets beyond the length field.
    assert(w::reset(ws)); ws.limits.input_bytes = 9;
    assert(s::begin(parser, doc, ws));
    assert(s::feed(parser, "\xe8\x87", false, doc, ws).status == s::Status.Error);
    assert(ws.error.category == e::Category.LimitExceeded && !doc.published && ws.accounting.result_bytes == 0);
    assert(w::reset(ws)); ws.limits = m::Limits { result_bytes: 3 };
    assert(s::begin(parser, doc, ws));
    assert(s::feed(parser, input[..4], false, doc, ws).status == s::Status.NeedInput);
    assert(s::feed(parser, "\xfd\x84", false, doc, ws).status == s::Status.Error);
    assert(ws.error.category == e::Category.LimitExceeded && ws.accounting.result_bytes == 0);
    for data in ["\xe8\x84\x00\x00\x00\x00\x00", "\x43abcd", "\xfa\x83abcd\x21\xfb"] {
        let key = data[0] == 0xFA;
        let prefix = if data[0] == 0x43 { 1 } else { 2 };
        assert(w::reset(ws)); ws.limits = m::Limits {};
        assert(s::parse_document(data, doc, ws));
        let exact = ws.accounting.result_bytes;
        // The key must fit even before its null value is supplied.
        assert(w::reset(ws)); ws.limits.result_bytes = exact - (if key { 49 as u64 } else { 1 });
        assert(s::begin(parser, doc, ws));
        assert(s::feed(parser, data[..prefix], false, doc, ws).status == s::Status.Error);
        assert(ws.error.category == e::Category.LimitExceeded && !doc.published && ws.accounting.result_bytes == 0);
        assert(w::reset(ws)); ws.limits.result_bytes = exact;
        assert(s::parse_document(data, doc, ws));
    }
    assert(w::reset(ws)); ws.limits = m::Limits { input_bytes: 64 };
    assert(s::begin(parser, doc, ws));
    assert(s::feed(parser, "\x7f", false, doc, ws).status == s::Status.Error);
    assert(ws.error.category == e::Category.LimitExceeded && ws.accounting.result_bytes == 0);
}
fn admissions() {
    var data: u8[>..] = []; unhex("3a290a03fa80612a88827f7f038062f8407801f9fb", data);
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    assert(w::configure_test_failure(ws, m::TestFailureMode.Observe));
    assert(s::parse_document(data, doc, ws));
    let reads = ws.test_failure_plan.admissions;
    for i in 0..(reads as i64) {
        assert(w::reset(ws) && w::configure_test_failure(ws, m::TestFailureMode.FailAt, i as u64 + 1));
        var failed = t::DocumentOwner {};
        assert(!s::parse_document(data, failed, ws));
        assert(ws.test_failure_plan.fired && !failed.published && failed.tokens.len == 0);
        assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0 && ws.accounting.retained_tokens == 0);
    }
    let options = s::Options { shared_values: true };
    var out: u8[>..<] = [5];
    assert(w::reset(ws) && w::configure_test_failure(ws, m::TestFailureMode.Observe));
    assert(s::write_value(t::root(doc), out, ws, options));
    let writes = ws.test_failure_plan.admissions;
    out.resize(1, 0);
    for i in 0..(writes as i64) {
        assert(w::reset(ws) && w::configure_test_failure(ws, m::TestFailureMode.FailAt, i as u64 + 1));
        assert(!s::write_value(t::root(doc), out, ws, options));
        assert(ws.test_failure_plan.fired && out.len == 1 && out[0] == 5 && doc.published);
        assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    }
}
fn model(out: u8[>..<]&) {
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    assert(enc::begin(doc, ws, ws.limits));
    assert(enc::begin_compound(doc, ws, m::SEQUENCE, true, 4, 0));
    assert(enc::scalar(doc, ws, m::U128, 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF));
    assert(enc::scalar(doc, ws, m::I128, 0, 0x8000000000000000));
    assert(t::append_bytes(doc, ws, "-12345.6700", 0));
    assert(enc::scalar(doc, ws, m::DECIMAL, 0, 11));
    let data: u8[4] = [255, 0, 254, 1];
    assert(enc::bytes(doc, ws, data) && enc::end_compound(doc, ws) && enc::finish(doc, ws));
    assert(w::reset(ws) && s::write_value(t::root(doc), out, ws));
    assert(w::reset(ws) && s::parse_document(out, doc, ws));
    let max, max_decimal, max_scale, ok = s::read_big(t::ValueRef { doc, doc.epoch, 1 }, ws);
    assert(ok && !max_decimal && max_scale == 0 && max == "340282366920938463463374607431768211455");
    let min, min_decimal, min_scale, valid = s::read_big(t::ValueRef { doc, doc.epoch, 2 }, ws);
    assert(valid && !min_decimal && min_scale == 0 && min == "-170141183460469231731687303715884105728");
    let decimal, kind, scale, found = s::read_big(t::ValueRef { doc, doc.epoch, 3 }, ws);
    assert(found && kind && scale == 4 && decimal == "-123456700");
}
fn differential(dir: const u8[:], own: const u8[:]) {
    var target: u8[>..] = []; target.append(dir); target.append("/model");
    assert(write_file(target, own));
    for mode in 0..9 {
        var input_path: u8[>..] = []; input_path.append(dir); input_path.append("/jackson"); format(input_path, mode);
        var output_path: u8[>..] = []; output_path.append(dir); output_path.append("/goose"); format(output_path, mode);
        var data: u8[>..] = []; assert(read_file(input_path, data));
        var ws = w::DecodeWorkspace {};
        var doc = t::DocumentOwner {};
        var p = s::Parser {};
        assert(s::begin(p, doc, ws));
        var i: i64 = 0;
        while i < data.len {
            let end = min(data.len, i + 1 + i % 257);
            let status = s::feed(p, data[i..end], false, doc, ws);
            assert(status.status == s::Status.NeedInput && status.consumed == (end - i) as u64);
            i = end;
        }
        assert(s::feed(p, "", true, doc, ws).status == s::Status.ValueComplete);
        var out: u8[>..<] = [];
        let options = s::Options { write_header: mode != 8, shared_names: mode == 8 || (mode & 1) != 0,
            shared_values: (mode & 2) != 0, raw_binary: (mode & 4) != 0, end_marker: mode != 8 };
        assert(w::reset(ws) && s::write_value(t::root(doc), out, ws, options));
        assert(write_file(output_path, out));
    }
}
fn main() {
    compact(); sections(); windows(); numeric(); limits(); admissions();
    reject("", 0); reject("3a29", 2); reject("3a290a08", 3); reject("3a290a10", 3);
    reject("21", 0, s::Options { require_header: true }); reject("21", 1, s::Options { require_end_marker: true });
    reject("21ff21", 2); reject("f8ff", 1); reject("fa8061fb", 3); reject("f8fb", 1);
    reject("fa8061c040c2fb", 4); reject("fa40c0fb", 1); reject("f8406101f9", 3);
    reject("3a290a00fa8061c040c2fb", 8); reject("3a290a02f84061ec00f9", 7);
    reject("e061", 2); reject("40ff", 1); reject("80c080", 1); reject("fd80", 0);
    reject("e8841234", 4); reject("242000000080", 5); reject("2580", 1); reject("2a80", 2);
    var own: u8[>..<] = []; model(own);
    if arg_count() == 2 { var dir: u8[>..] = []; arg(1, dir); differential(dir, own); }
    print("Smile: Jackson vectors, split points, sections, budgets and Model passed");
}
