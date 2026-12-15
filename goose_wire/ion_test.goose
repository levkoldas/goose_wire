import std;
import os;
import ion;
import model;
import workspace;
import tape;
import encode;
import error;
namespace enc = goose_wire_encode;
namespace e = goose_wire_error;
namespace ion = goose_wire_ion;
namespace w = goose_wire_workspace;
namespace t = goose_wire_tape;
namespace m = goose_wire_model;

fn field_boundaries() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var bytes: u8[..12] = [];
    var at = 0;
    ion::put_var(bytes, 64, true, true);
    assert(bytes == "\x40\xc0");
    let value, valid = ion::get_var(bytes, at, ws, 0, true);
    assert(valid && value == 64 && at == 2);
}
fn roundtrip(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, binary: bool) -> bool {
    var out: u8[>..<] = [];
    var copy = t::DocumentOwner {};
    let opt = ion::Options { encoding: if binary { ion::Encoding.Binary } else { ion::Encoding.Text } };
    if !w::reset(ws) || !ion::write_value(t::root(doc), out, ws, opt) { return false; }
    assert(ws.accounting.result_bytes == out.len as u64 && ws.accounting.scratch_bytes == 0);
    if !w::reset(ws) || !ion::parse_stream(out, copy, ws, opt) { return false; }
    assert(copy.tokens[0].c == doc.tokens[0].c);
    var stable: u8[>..<] = [];
    if !w::reset(ws) || !ion::write_value(t::root(copy), stable, ws, opt) { return false; }
    return stable == out;
}
fn chunked(data: const u8[:], expected: u64, chunk: i64, ws: w::DecodeWorkspace&, malformed: bool = false) -> bool {
    var parser = ion::Parser {};
    var doc = t::DocumentOwner {};
    assert(w::reset(ws) && ion::begin(parser, doc, ws));
    var at = 0;
    var count: u64 = 0;
    loop {
        let end = at + min(chunk, data.len - at);
        let result = ion::feed(parser, data[at..end], end == data.len, doc, ws);
        at += result.consumed;
        if result.step == ion::Step.Failed {
            assert(!doc.published && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
            return malformed && ws.error.category != e::Category.None && ws.error.offset <= data.len as u64;
        }
        if result.step == ion::Step.End { break; }
        if result.step == ion::Step.Value {
            assert(doc.published && doc.spans[0].end <= at as u64);
            count++;
        } else { assert(result.consumed != 0 && !doc.published); }
    }
    assert(ws.state == m::State.Complete && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    return !malformed && count == expected && at == data.len && ws.accounting.input_bytes == data.len as u64;
}
fn conversion(text: const u8[:], binary: const u8[:], expected: const u8[:]) {
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    assert(ion::parse_document(text, doc, ws));
    var encoded: u8[>..<] = [];
    assert(w::reset(ws) && ion::write_value(t::root(doc), encoded, ws, ion::Options { ion::Encoding.Binary }));
    assert(encoded == binary);
    assert(w::reset(ws) && ion::parse_document(binary, doc, ws));
    var rendered: u8[>..<] = [];
    assert(w::reset(ws) && ion::write_value(t::root(doc), rendered, ws));
    assert(rendered == expected);
}
fn exact_numbers() {
    // Binary fixtures from amazon.ion 0.16.1 (the pure Python writer).
    conversion("-1.23d4", "\xe0\x01\x00\xea\x52\x82\xfb", "-123d2");
    conversion("-0.", "\xe0\x01\x00\xea\x52\x80\x80", "-0d0");
    // https://github.com/amazon-ion/ion-tests/blob/main/conformance/data_model/float.ion
    // Exponent groups are digits too, including at the binary64 boundaries.
    conversion("-0.00d-1_2", "\xe0\x01\x00\xea\x52\xce\x80", "-0d-14");
    conversion("1_2.3_4D+1_0", "\xe0\x01\x00\xea\x53\x88\x04\xd2", "1234d8");
    conversion("1.7976931348623157e3_0_8", "\xe0\x01\x00\xea\x48\x7f\xef\xff\xff\xff\xff\xff\xff", "1.7976931348623157e+308");
    conversion("-1E-3_2_4", "\xe0\x01\x00\xea\x48\x80\x00\x00\x00\x00\x00\x00\x00", "-0.0e0");
    conversion("-1e3_0_9", "\xe0\x01\x00\xea\x48\xff\xf0\x00\x00\x00\x00\x00\x00", "-inf");
    conversion("2000-02-29T23:59:59.000-00:30", "\xe0\x01\x00\xea\x69\xde\x0f\xd0\x83\x81\x80\x9d\xbb\xc3",
        "2000-02-29T23:59:59.000-00:30");
    conversion("1844674407370955161600000000000000000000000000",
        "\xe0\x01\x00\xea\x2e\x93\x52\xb7\xd2\xdc\xc8\x0c\xd2\xe4\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00\x00",
        "1844674407370955161600000000000000000000000000");
    let source = "[-1.00d1000000000000000000000000000,0d-999999999999999999999999999,1234-05-06T12:00:00.000000000000000000000123400-00:00]";
    let expected = "[-100d999999999999999999999999998,0d-999999999999999999999999999,1234-05-06T12:00:00.000000000000000000000123400-00:00]";
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    var encoded: u8[>..<] = [];
    var text: u8[>..<] = [];
    assert(ion::parse_document(source, doc, ws));
    assert(w::reset(ws) && ion::write_value(t::root(doc), encoded, ws, ion::Options { ion::Encoding.Binary }));
    assert(w::reset(ws) && ion::parse_document(encoded, doc, ws));
    assert(w::reset(ws) && ion::write_value(t::root(doc), text, ws));
    assert(text == expected);
    assert(chunked("1e1_0 -0d-1_0 -1E+3_0_9", 3, 1, ws));
    // The compact 0x40 encoding would discard a float32 width observation.
    let zeros = "\xe0\x01\x00\xea\xba\x44\x00\x00\x00\x00\x44\x80\x00\x00\x00";
    assert(w::reset(ws) && ion::parse_document(zeros, doc, ws));
    assert(doc.tokens[1].kind == m::F32 && doc.tokens[2].a == 0x80000000);
    encoded.resize(0, 0);
    assert(w::reset(ws) && ion::write_value(t::root(doc), encoded, ws, ion::Options { ion::Encoding.Binary }));
    assert(encoded == zeros);
}
fn numeric_limits() {
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    for text in ["nan", "+inf", "-inf"] {
        assert(w::reset(ws)); ws.limits.numeric_bytes = text.len as u64 - 1;
        assert(!ion::parse_document(text, doc, ws) && ws.error.category == e::Category.LimitExceeded);
        assert(w::reset(ws)); ws.limits.numeric_bytes++;
        assert(ion::parse_document(text, doc, ws));
        var out: u8[>..<] = [42];
        assert(w::reset(ws)); ws.limits.numeric_bytes--;
        assert(!ion::write_value(t::root(doc), out, ws) && ws.error.category == e::Category.LimitExceeded);
        assert(out == "*" && ws.accounting.result_bytes == 0);
        assert(w::reset(ws)); ws.limits.numeric_bytes++;
        assert(ion::write_value(t::root(doc), out, ws) && out[1..] == text);
    }
    // 2000-01-01T00:00:00Z with implicit coefficient zero and scale 1024.
    let fractional = "\xe0\x01\x00\xea\x6a\x80\x0f\xd0\x81\x81\x80\x80\x80\x48\x80";
    for budget in [m::Limits { numeric_bytes: 1024 }, m::Limits { numeric_bytes: 1045, result_bytes: 1092 }] {
        assert(w::reset(ws)); ws.limits = budget;
        assert(!ion::parse_document(fractional, doc, ws) && ws.error.category == e::Category.LimitExceeded);
        assert(ws.accounting.peak_scratch_bytes < 1024 && ws.accounting.result_bytes == 0);
    }
    assert(w::reset(ws)); ws.limits = m::Limits { numeric_bytes: 1045, result_bytes: 1093 };
    assert(ion::parse_document(fractional, doc, ws));
    assert(doc.bytes.len == 1045 && doc.bytes[..20] == "2000-01-01T00:00:00." && doc.bytes[1044] == 'Z');
    for prefix in ["-0x", "-0b"] {
        var padded: u8[>..<] = [];
        padded.append(prefix); padded.resize(768, '0'); padded.append("_1");
        assert(w::reset(ws)); ws.limits = m::Limits { scratch_bytes: 32 };
        assert(ion::parse_document(padded, doc, ws));
        assert(doc.tokens[0].kind == m::I64 && doc.tokens[0].a as! i64 == -1);
    }
}
fn binary_prefixes() {
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    var p = ion::Parser {};
    // The 128-byte scalars fit the spool but not their type budgets. The
    // 129-byte list has no scalar limit and fails on the spool alone.
    for prefix in ["\x44", "\x2e\x01\x80", "\x8e\x01\x80", "\x9e\x01\x80", "\xae\x01\x80", "\xbe\x01\x81", "\x4e"] {
        assert(w::reset(ws)); ws.limits = m::Limits { numeric_bytes: 3, string_bytes: 127, scratch_bytes: 131 };
        assert(ion::begin(p, doc, ws));
        assert(ion::feed(p, ion::BVM, false, doc, ws).step == ion::Step.NeedInput);
        for i in prefix.len {
            let step = ion::feed(p, prefix[i..i+1], false, doc, ws).step;
            assert(step == (if i + 1 == prefix.len { ion::Step.Failed } else { ion::Step.NeedInput }));
        }
        assert(ws.error.category == (if prefix[0] == 0x4e { e::Category.Syntax } else { e::Category.LimitExceeded }));
        assert(!doc.published && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    }
    assert(w::reset(ws)); ws.limits = m::Limits { result_bytes: 51 };
    assert(ion::begin(p, doc, ws));
    assert(ion::feed(p, "\xe0\x01\x00\xea\xa4", false, doc, ws).step == ion::Step.Failed);
    assert(ws.error.category == e::Category.LimitExceeded && ws.accounting.scratch_bytes == 0);
    ws.limits = m::Limits { numeric_bytes: 4, string_bytes: 4 };
    assert(chunked("\xe0\x01\x00\xea\x44\x80\x00\x00\x00\x84test", 2, 1, ws));
}
fn values() {
    let source = "a::b::a::{x:null.int,x:(foo + 1),long:'''a''' /* join */ '''b''',octets:{{\"\\xff\"}},b:{{AP8=}}}";
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    assert(ion::parse_document(source, doc, ws));
    let info, ok = ion::inspect(t::root(doc), ws);
    assert(ok && info.kind == ion::Type.Struct && info.annotations == 3 && doc.tokens[info.content.index].c == 5);
    for i in 3 {
        let ref, valid = ion::annotation_at(info, i as u32, ws);
        let identity, name, known = ion::read_symbol(ref, ws);
        assert(valid && known && identity.kind == ion::SymbolKind.Known && name == "aba"[i..i+1]);
    }
    let null_info, typed = ion::inspect(t::ValueRef { doc, doc.epoch, 5 }, ws);
    assert(typed && null_info.kind == ion::Type.Int && null_info.is_null);
    var binary: u8[>..<] = [];
    assert(w::reset(ws) && ion::write_value(t::root(doc), binary, ws, ion::Options { ion::Encoding.Binary }));
    assert(chunked(binary, 1, 1, ws));
    assert(w::reset(ws) && ion::parse_document(binary, doc, ws));
    var rendered: u8[>..<] = [];
    assert(w::reset(ws) && ion::write_value(t::root(doc), rendered, ws));
    assert(rendered == "'a'::'b'::'a'::{'x':null.int,'x':('foo' '+' 1),'long':\"ab\",'octets':{{\"\\xff\"}},'b':{{AP8=}}}");
    assert(chunked("a /* gap */ :: 'b'::1  '''a''' //x\n'''b''' true {{//8=}} ()", 5, 1, ws));
    let expr = "(a+information b-infinity +inf -inf)";
    assert(chunked(expr, 1, 1, ws));
    assert(w::reset(ws) && ion::parse_document(expr, doc, ws));
    rendered.resize(0, 0);
    assert(w::reset(ws) && ion::write_value(t::root(doc), rendered, ws));
    assert(rendered == "('a' '+' 'information' 'b' '-' 'infinity' +inf -inf)");
}
fn literal_boundaries() {
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    var p = ion::Parser {};
    // A producer can pause after a complete value without closing the stream.
    for input in ["1\n", "-1 ", "[]", "{}", "()", "\"\"", "{{}}", "{{\"\"}}", "{a:1}"] {
        assert(w::reset(ws) && ion::begin(p, doc, ws));
        for j in input.len {
            let result = ion::feed(p, input[j..j+1], false, doc, ws);
            assert(result.step == (if j + 1 == input.len { ion::Step.Value } else { ion::Step.NeedInput }));
        }
        let info, ok = ion::inspect(t::root(doc), ws);
        assert(ok && !info.is_null);
        if input == "{{}}" { assert(info.kind == ion::Type.Blob); }
        if input == "{{\"\"}}" { assert(info.kind == ion::Type.Clob); }
        assert(ion::feed(p, "", true, doc, ws).step == ion::Step.End);
    }
    for literal in ["1", "a::1.25d0", "true", "null.blob", "nan", "-inf", "2000T"] {
        var input: u8[>..<] = [];
        input.append(literal); input.resize(1024, ' '); input.append("[]");
        assert(w::reset(ws)); ws.limits.scratch_bytes = 512;
        assert(ion::begin(p, doc, ws));
        let first = ion::feed(p, input[..256], false, doc, ws);
        assert(first.step == ion::Step.Value && first.consumed == 256 && doc.spans[0].end == literal.len as u64);
        let second = ion::feed(p, input[256..], true, doc, ws);
        assert(second.step == ion::Step.Value && doc.spans[0].start == 1024 && doc.tokens[0].kind == m::SEQUENCE);
        assert(ion::feed(p, "", true, doc, ws).step == ion::Step.End);
    }
    assert(chunked("trueish /* comment */ :: null.int 1/* gap */2", 3, 1, ws));
}
fn changed_bindings() {
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    var p = ion::Parser {};
    var stream = ion::StreamWriter {};
    for mode in 3 {
        assert(w::reset(ws) && ion::begin(p, doc, ws));
        assert(ion::feed(p, "[tru", false, doc, ws).step == ion::Step.NeedInput);
        if mode == 0 { ws.name_binding++; }
        else if mode == 1 { p.reader.options.encoding = ion::Encoding.Binary; }
        else { ws.name_profile = m::DynamicNameProfile.BoundedSort; }
        let result = ion::feed(p, "e]", true, doc, ws);
        assert(result.step == ion::Step.Failed && result.consumed == 0 && !doc.published);
        assert(ws.error.category == e::Category.APIState && ws.accounting.scratch_bytes == 0);
        assert(w::reset(ws) && ion::parse_document("123", doc, ws));
        var out: u8[>..<] = [];
        assert(w::reset(ws) && ion::begin_writer(stream, out, ws, ion::Options { ion::Encoding.Binary }));
        if mode == 0 { ws.name_binding++; }
        else if mode == 1 { stream.options.encoding = ion::Encoding.Text; }
        else { ws.name_profile = m::DynamicNameProfile.HostSecret; }
        assert(!ion::write_next(stream, t::root(doc), out, ws));
        assert(ws.error.category == e::Category.APIState && out == ion::BVM);
    }
}
fn wide_stream() {
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    var p = ion::Parser {};
    assert(ion::begin(p, doc, ws));
    let head = "\xff\xfe\"\x00\x3d\xd8";
    let tail = "\x42\xde\"\x00[\x00]\x00";
    let first = ion::feed(p, head, false, doc, ws);
    assert(first.step == ion::Step.NeedInput && first.consumed == head.len);
    let second = ion::feed(p, tail, false, doc, ws);
    assert(second.step == ion::Step.Value && second.consumed == tail.len && doc.bytes == "\xf0\x9f\x99\x82");
    assert(doc.spans[0].start == 2 && doc.spans[0].end == 10);
    let value = t::root(doc);
    let third = ion::feed(p, "", true, doc, ws);
    assert(third.step == ion::Step.Value && !t::valid(value) && doc.spans[0].start == 10 && doc.spans[0].end == 14);
    let last = ion::feed(p, "", true, doc, ws);
    assert(last.step == ion::Step.End && ws.accounting.scratch_bytes == 0);
    assert(chunked("\x00\x00\x00\x31\x00\x00\x00 \x00\x00\x00\x32", 2, 1, ws));
    assert(chunked(head, 0, 1, ws, true));
    var padded: u8[>..<] = [];
    padded.resize(4096, ' '); padded.append("1");
    ws.limits.scratch_bytes = 256;
    assert(chunked(padded, 1, 256, ws));
    assert(w::reset(ws) && ion::begin(p, doc, ws));
    assert(ion::feed(p, "[1,2", false, doc, ws).step == ion::Step.NeedInput);
    ws.limits.depth = 1;
    assert(ion::feed(p, "]", true, doc, ws).step == ion::Step.Failed);
    assert(ws.error.category == e::Category.APIState && ws.accounting.scratch_bytes == 0 && !doc.published);
    assert(w::reset(ws)); ws.limits = m::Limits { input_bytes: 20 };
    assert(ion::begin(p, doc, ws));
    assert(ion::feed(p, "\xe0\x01\x00\xea\xae\x90", false, doc, ws).step == ion::Step.Failed);
    assert(ws.error.category == e::Category.LimitExceeded && ws.accounting.scratch_bytes == 0 && !doc.published);
}
fn tables() {
    let entries: ion::SharedSymbol[4] = [
        ion::SharedSymbol { "a" }, ion::SharedSymbol { "", false }, ion::SharedSymbol { "x" }, ion::SharedSymbol { "x" }
    ];
    let catalog: ion::SharedTable[1] = [ion::SharedTable { "example", 2, entries }];
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    let source = "$ion_symbol_table::{imports:[{name:\"example\",version:2}],symbols:[\"v\",null]} $ion_symbol_table::{imports:$ion_symbol_table,symbols:[\"more\"]} $10::{$12:$14,$16:$15}";
    assert(ion::parse_document(source, doc, ws, ion::Options { catalog: catalog }));
    var plain: u8[>..<] = [];
    assert(w::reset(ws) && ion::write_value(t::root(doc), plain, ws));
    assert(plain == "'a'::{'x':'v','more':$0}");
    for mode in 2 {
        let encoding = if mode == 0 { ion::Encoding.Binary } else { ion::Encoding.Text };
        var wire: u8[>..<] = [];
        assert(w::reset(ws) && ion::write_value(t::root(doc), wire, ws, ion::Options { encoding: encoding, imports: catalog }));
        var unknown = t::DocumentOwner {};
        assert(w::reset(ws) && ion::parse_document(wire, unknown, ws));
        let symbol, name, ok = ion::read_symbol(t::ValueRef { unknown, unknown.epoch, 2 }, ws);
        assert(ok && name == "example" && symbol.kind == ion::SymbolKind.Import && symbol.version == 2 && symbol.position == 3);
        var replay: u8[>..<] = [];
        assert(w::reset(ws) && ion::write_value(t::root(unknown), replay, ws, ion::Options { encoding }));
        assert(w::reset(ws) && ion::parse_document(replay, unknown, ws, ion::Options { catalog: catalog }));
        var recovered: u8[>..<] = [];
        assert(w::reset(ws) && ion::write_value(t::root(unknown), recovered, ws));
        assert(recovered == plain);
    }
    assert(w::reset(ws) && !ion::parse_document(source, doc, ws));
    assert(ws.error.category == e::Category.MissingField && !doc.published);
}
fn model_value() {
    var doc = t::DocumentOwner { recording_target: m::Format.Ion };
    var ws = w::DecodeWorkspace {};
    assert(enc::begin(doc, ws, m::Limits {}));
    assert(enc::begin_compound(doc, ws, m::STRUCT, true, 2, 0));
    assert(enc::text(doc, ws, "id") && enc::signed(doc, ws, m::I64, -42));
    assert(enc::text(doc, ws, "bytes") && enc::bytes(doc, ws, "\xff\xfe"));
    assert(enc::end_compound(doc, ws) && enc::finish(doc, ws));
    var out: u8[>..<] = [];
    assert(w::reset(ws) && ion::write_value(t::root(doc), out, ws));
    assert(out == "{'id':-42,'bytes':{{//4=}}}");
}
fn variant_annotations() {
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    assert(enc::begin(doc, ws, ws.limits));
    assert(enc::begin_compound(doc, ws, m::VARIANT_NEWTYPE, true, 1, 0));
    assert(enc::identity(doc, ws, 0, "E", "outer"));
    assert(enc::begin_compound(doc, ws, m::SOME, true, 1, 0));
    assert(enc::begin_compound(doc, ws, m::VARIANT_STRUCT, true, 1, 0));
    assert(enc::identity(doc, ws, 2, "F", "inner"));
    assert(enc::text(doc, ws, "x") && enc::character(doc, ws, 0x20ac));
    for i in 3 { assert(enc::end_compound(doc, ws)); }
    assert(enc::finish(doc, ws));
    for encoding in [ion::Encoding.Text, ion::Encoding.Binary] {
        var out: u8[>..<] = [];
        assert(w::reset(ws) && ion::write_value(t::root(doc), out, ws, ion::Options { encoding }));
        var copy = t::DocumentOwner {};
        assert(w::reset(ws) && ion::parse_document(out, copy, ws));
        var rendered: u8[>..<] = [];
        assert(w::reset(ws) && ion::write_value(t::root(copy), rendered, ws));
        assert(rendered == "'outer'::'inner'::{'x':\"\xe2\x82\xac\"}");
        assert(w::reset(ws)); ws.limits.string_bytes = 2;
        assert(!ion::write_value(t::ValueRef { doc, doc.epoch, 4 }, out, ws, ion::Options { encoding }));
        assert(ws.error.category == e::Category.LimitExceeded && ws.accounting.result_bytes == 0);
        assert(w::reset(ws) && !ion::write_value(t::root(doc), out, ws, ion::Options { encoding }));
        assert(ws.error.category == e::Category.LimitExceeded && ws.accounting.scratch_bytes == 0);
        ws.limits = m::Limits {};
    }
}
fn extracted_values() {
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    assert(ion::parse_document("[$ion_1_0,$ion_symbol_table::{},$ion_symbol_table::null.struct,65536]", doc, ws));
    for encoding in [ion::Encoding.Text, ion::Encoding.Binary] {
        var out: u8[>..<] = [42];
        for index in [1, 2, 4, 6] {
            assert(w::reset(ws)); ws.limits.numeric_bytes = 2;
            assert(!ion::write_value(t::ValueRef { doc, doc.epoch, index as u32 }, out, ws, ion::Options { encoding }));
            assert(ws.error.category == (if index == 6 { e::Category.LimitExceeded } else { e::Category.UnsupportedCapability }));
            assert(out == "*" && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
        }
        assert(w::reset(ws)); ws.limits = m::Limits {};
        assert(ion::write_value(t::root(doc), out, ws, ion::Options { encoding }));
        var copy = t::DocumentOwner {};
        assert(w::reset(ws) && ion::parse_document(out[1..], copy, ws));
        assert(copy.tokens[0].c == 4);
    }
}
fn shared_definition() {
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    let spec = "$ion_shared_symbol_table::{name:\"app\",symbols:[\"foo\",12,\"bar\"],imports:[{name:\"irrelevant\"}]}";
    assert(ion::parse_document(spec, doc, ws) && w::reset(ws));
    var entries: ion::SharedSymbol[>..] = [];
    var bytes: u8[>..] = [];
    let table, ok = ion::read_shared_table(t::root(doc), entries, bytes, ws);
    assert(ok && table.name == "app" && table.version == 1 && table.symbols.len == 3 && !table.symbols[1].known);
    let catalog: ion::SharedTable[1] = [table];
    var imported = t::DocumentOwner {};
    let source = "$ion_symbol_table::{imports:[{name:\"app\"}]} $12";
    assert(w::reset(ws) && ion::parse_document(source, imported, ws, ion::Options { catalog: catalog }));
    let identity, text, resolved = ion::read_symbol(t::root(imported), ws);
    assert(resolved && identity.kind == ion::SymbolKind.Known && text == "bar");
}
fn failures() {
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    for input in ["$10", "[1,2", "2001-02-29", "null.int::1", "1 2", "0x_FF", "1__1", "{{A===}}", "+infinite", "[-infinity]",
                  "1.2e_3", "1.2e3_", "1e+_1", "1d-1__0", "1.0D1_",
                  "\xe0\x01\x00\xea\xe3\x81\x84\x00", "\xe0\x01\x00\xea\x31\x00", "\xe0\x01\x00\xea\xd1\x80"] {
        assert(w::reset(ws) && !ion::parse_document(input, doc, ws));
        assert(!doc.published && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
        assert(ws.error.category != e::Category.None && ws.error.offset <= input.len as u64);
    }
    ws.limits.depth = 2;
    assert(w::reset(ws) && !ion::parse_document("a::[[1]]", doc, ws) && ws.error.category == e::Category.LimitExceeded);
    assert(w::reset(ws) && w::configure_test_cancellation(ws, 3));
    assert(!ion::parse_document("{a:1,b:2}", doc, ws) && ws.state == m::State.Cancelled && !doc.published);
    assert(w::reset(ws) && ion::parse_document("[1,2,3]", doc, ws));
    for mode in 2 {
        var out: u8[>..<] = []; out.append("prefix");
        assert(w::reset(ws)); ws.limits.result_bytes = 4;
        let encoding = if mode == 0 { ion::Encoding.Binary } else { ion::Encoding.Text };
        assert(!ion::write_value(t::root(doc), out, ws, ion::Options { encoding }));
        assert(out == "prefix" && ws.error.category == e::Category.LimitExceeded && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    }
}
fn record_writer() {
    var doc = t::DocumentOwner {};
    var reader = w::DecodeWorkspace {};
    var writer = w::DecodeWorkspace {};
    var stream = ion::StreamWriter {};
    for mode in 2 {
        var out: u8[>..<] = [];
        let encoding = if mode == 0 { ion::Encoding.Binary } else { ion::Encoding.Text };
        assert(w::reset(writer) && ion::begin_writer(stream, out, writer, ion::Options { encoding }));
        for record in ["1", "2", "a::b", "c::d"] {
            assert(w::reset(reader) && ion::parse_document(record, doc, reader));
            assert(ion::write_next(stream, t::root(doc), out, writer));
            assert(writer.accounting.result_bytes == out.len as u64 && writer.accounting.scratch_bytes == 0);
        }
        assert(ion::finish_writer(stream, writer) && writer.state == m::State.Complete);
        assert(w::reset(reader) && ion::parse_stream(out, doc, reader));
        assert(doc.tokens[0].c == 4);
        var text: u8[>..<] = [];
        assert(w::reset(reader) && ion::write_value(t::root(doc), text, reader));
        assert(text == "1\n2\n'a'::'b'\n'c'::'d'");
    }
    var out: u8[>..<] = [];
    writer.limits.result_bytes = 3;
    assert(w::reset(writer) && ion::begin_writer(stream, out, writer));
    assert(w::reset(reader) && ion::parse_document("1", doc, reader));
    assert(ion::write_next(stream, t::root(doc), out, writer));
    assert(!ion::write_next(stream, t::root(doc), out, writer));
    assert(out == "1\n" && writer.accounting.result_bytes == 2 && writer.error.category == e::Category.LimitExceeded);
}
fn corpus() {
    for i in 1..arg_count() {
        var path: u8[>..] = []; arg(i, path);
        var data: u8[>..] = []; assert(read_file(path, data));
        var doc = goose_wire_tape::DocumentOwner {};
        var ws = goose_wire_workspace::DecodeWorkspace {};
        ws.limits.numeric_bytes = 65536;
        if !ion::parse_stream(data, doc, ws) {
            if !chunked(data, 0, 1, ws, true) || !chunked(data, 0, 257, ws, true) {
                print(path, "\tinvalid-stream\t", ws.error.offset, "\t", ws.error.detail);
            } else { print(path, "\tbad\t", ws.error.offset, "\t", ws.error.detail); }
        } else if !roundtrip(doc, ws, true) || !roundtrip(doc, ws, false) {
            print(path, "\troundtrip\t", ws.error.offset, "\t", ws.error.detail);
        } else if !chunked(data, doc.tokens[0].c, 1, ws) || !chunked(data, doc.tokens[0].c, 257, ws) {
            print(path, "\tstream\t", ws.error.offset, "\t", ws.error.detail);
        } else { print(path, "\tok\t", doc.tokens[0].c); }
    }
}
fn main() {
    field_boundaries();
    exact_numbers();
    numeric_limits();
    binary_prefixes();
    values();
    literal_boundaries();
    changed_bindings();
    wide_stream();
    tables();
    shared_definition();
    model_value();
    variant_annotations();
    extracted_values();
    record_writer();
    failures();
    if arg_count() > 1 { corpus(); }
}
