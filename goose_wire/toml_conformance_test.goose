import std;
import os;
import binary;
import model;
import workspace;
import error;
import tape;
import number;
import json_format;
import toml;
import toml_scalar;
import toml_stream;
namespace m = goose_wire_model;
namespace t = goose_wire_tape;
namespace w = goose_wire_workspace;
namespace toml = goose_wire_toml;
namespace scalar = goose_wire_toml_scalar;
namespace stream = goose_wire_toml_stream;

// Pass the tests/ directory of https://github.com/toml-lang/toml-test to
// check the official 1.1 manifest. No reference runtime is required. Compare
// the typed JSON after parsing, and after both writer styles and re-parsing.
fn bytes(doc: t::DocumentOwner&, i: u32) -> const u8[:] {
    let token = doc.tokens[i];
    return doc.bytes[(token.a as i64)..((token.a + token.b) as i64)];
}
fn find(doc: t::DocumentOwner&, i: u32, key: const u8[:]) -> u32 {
    var child = i + 1;
    while child < doc.tokens[i].next {
        if bytes(doc, child) == key { return child + 1; }
        child = doc.tokens[child + 1].next;
    }
    return 0;
}
fn temporal(doc: t::DocumentOwner&, i: u32, kind: const u8[:], expected: const u8[:]) -> bool {
    let tag = doc.tokens[i].flags;
    if tag == scalar::LOCAL_DATE { return kind == "date-local" && bytes(doc, i) == expected; }
    if tag == scalar::LOCAL_TIME && kind != "time-local" || tag == scalar::LOCAL_DATETIME && kind != "datetime-local" ||
       tag == scalar::OFFSET_DATETIME && kind != "datetime" { return false; }
    var ws = w::DecodeWorkspace {};
    let time, fraction, ok = toml::date_time(t::ValueRef { doc, doc.epoch, i }, ws);
    if !ok { return false; }
    var normalized: u8[>..] = [];
    let raw = bytes(doc, i);
    let clock = if tag == scalar::LOCAL_TIME { 0 } else { 11 };
    if clock > 0 { normalized.append(raw[..10]); normalized.push('T'); }
    normalized.append(raw[clock..clock + 5]);
    if time.has_seconds { normalized.append(raw[clock + 5..clock + 8]); }
    else { normalized.append(":00"); }
    if fraction.len > 0 {
        normalized.push('.'); normalized.append(fraction);
        // The corpus contains both .5 and .600 spellings. Match its scale
        // by adding zeros only; never truncate a digit from the parsed value.
        while normalized.len < expected.len && ascii::is_digit(expected[normalized.len]) { normalized.push('0'); }
    }
    if tag == scalar::OFFSET_DATETIME {
        let z = raw[raw.len - 1];
        if z == 'z' || z == 'Z' { normalized.push('Z'); }
        else { normalized.append(raw[raw.len - 6..]); }
    }
    return normalized == expected;
}
recursive fn same(doc: t::DocumentOwner&, i: u32, expected: t::DocumentOwner&, j: u32) -> bool {
    let actual = doc.tokens[i];
    let want = expected.tokens[j];
    if actual.kind == m::MAP || actual.kind == m::SEQUENCE {
        if actual.kind != want.kind || actual.c != want.c { return false; }
        var a = i + 1;
        var b = j + 1;
        while a < actual.next {
            if actual.kind == m::MAP {
                b = find(expected, j, bytes(doc, a));
                if b == 0 { return false; }
                a++;
            }
            if !same(doc, a, expected, b) { return false; }
            a = doc.tokens[a].next;
            b = expected.tokens[b].next;
        }
        return true;
    }
    if want.kind != m::MAP || want.c != 2 { return false; }
    let type_id = find(expected, j, "type");
    let value_id = find(expected, j, "value");
    if type_id == 0 || value_id == 0 { return false; }
    let kind = bytes(expected, type_id);
    let value = bytes(expected, value_id);
    if actual.kind == m::TEXT { return kind == "string" && bytes(doc, i) == value; }
    if actual.kind == m::EXTENSION { return temporal(doc, i, kind, value); }
    if actual.kind == m::BOOL { return kind == "bool" && (if actual.a == 1 { value == "true" } else { value == "false" }); }
    if actual.kind == m::I64 {
        var number: u8[..32] = [];
        format(number, actual.a as! i64);
        return kind == "integer" && number == value;
    }
    if actual.kind != m::F64 || kind != "float" { return false; }
    if value == "nan" { return actual.a & 0x7FFFFFFFFFFFFFFF > 0x7FF0000000000000; }
    if value == "inf" { return actual.a == 0x7FF0000000000000; }
    if value == "-inf" { return actual.a == 0xFFF0000000000000; }
    var ws = w::DecodeWorkspace {};
    let n, ok = goose_wire_number::parse_f64(value, ws);
    return ok && actual.a == binary::bits_of_f64(n);
}
fn streamed(source: const u8[:], doc: t::DocumentOwner&) -> bool {
    var ws = w::DecodeWorkspace {};
    var p = stream::Parser {};
    assert(stream::begin(p, doc, ws));
    for i in source.len {
        let result = stream::feed(p, source[i..i + 1], false, doc, ws);
        if result.status == stream::Status.Error { break; }
        assert(result.status == stream::Status.NeedInput && result.consumed == 1 && !doc.published);
    }
    let result = stream::feed(p, "", true, doc, ws);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == doc.billed_bytes);
    if result.status == stream::Status.Error {
        assert(!doc.published && ws.error.category != goose_wire_error::Category.APIState &&
            ws.error.category != goose_wire_error::Category.LimitExceeded);
        return false;
    }
    return result.status == stream::Status.ValueComplete && doc.published && doc.source_length == source.len as u64;
}
fn check(source: const u8[:], tagged: const u8[:]) -> bool {
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    var incremental = t::DocumentOwner {};
    if streamed(source, incremental) != (tagged.len != 0) { print("stream acceptance mismatch"); return false; }
    if !toml::parse_document(source, doc, ws) {
        if tagged.len != 0 { print(ws.error.detail, " @", ws.error.offset); return false; }
        return !doc.published && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0 &&
            (ws.error.category == goose_wire_error::Category.Syntax || ws.error.category == goose_wire_error::Category.UnexpectedEnd ||
             ws.error.category == goose_wire_error::Category.InvalidText || ws.error.category == goose_wire_error::Category.DuplicateField ||
             ws.error.category == goose_wire_error::Category.Range);
    }
    if tagged.len == 0 { return false; }
    var expected = t::DocumentOwner {};
    assert(w::reset(ws) && goose_wire_json::parse_document(tagged, expected, ws));
    if !same(doc, 0, expected, 0) { print("decode mismatch"); return false; }
    if !same(incremental, 0, expected, 0) || incremental.spans != doc.spans { print("stream decode mismatch"); return false; }
    for inline_tables in [false, true] {
        var out: u8[>..<] = [];
        var roundtrip = t::DocumentOwner {};
        if !w::reset(ws) || !toml::write_value(t::root(doc), out, ws, toml::Options { inline_tables: inline_tables }) ||
           !w::reset(ws) || !toml::parse_document(out, roundtrip, ws) || !same(roundtrip, 0, expected, 0) {
            print("round trip mismatch: ", ws.error.detail, " @", ws.error.offset, "\n", out);
            return false;
        }
    }
    return true;
}
fn corpus(dir: const u8[:]) {
    var path: u8[>..<] = [];
    path.append(dir); path.push('/');
    let base = path.len;
    path.append("files-toml-1.1.0");
    var list: u8[>..] = [];
    assert(read_file(path, list));
    var valid = 0;
    var invalid = 0;
    var failed = 0;
    var at = 0;
    while at < list.len {
        let start = at;
        while at < list.len && list[at] != '\n' { at++; }
        let file = list[start..at];
        at++;
        if file.len < 5 || file[file.len - 5..] != ".toml" { continue; }
        path.resize(base, 0); path.append(file);
        var source: u8[>..] = [];
        var tagged: u8[>..] = [];
        assert(read_file(path, source));
        if file[0] == 'v' {
            valid++;
            path.resize(path.len - 5, 0); path.append(".json");
            assert(read_file(path, tagged) && tagged.len != 0);
        } else { invalid++; }
        if !check(source, tagged) { print("FAILED ", file); failed++; }
    }
    print("toml-test 1.1: ", valid, " valid, ", invalid, " invalid, ", failed, " failures");
    assert(valid > 0 && invalid > 0 && failed == 0);
}
fn main() {
    assert(check("n = 0x2a\n[[a]]\nk = [true, -0.0]\n[[a]]", "{\"a\":[{\"k\":[{\"type\":\"bool\",\"value\":\"true\"},{\"type\":\"float\",\"value\":\"-0\"}]},{}],\"n\":{\"type\":\"integer\",\"value\":\"42\"}}"));
    assert(check("n = 0o8", ""));
    for i in 1..arg_count() {
        var dir: u8[>..] = [];
        arg(i, dir);
        corpus(dir);
    }
}
