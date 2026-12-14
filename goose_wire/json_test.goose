import std;
import binary;
import model;
import error;
import workspace;
import tape;
import json_format;
import number;
import unicode;

fn reject(input: const u8[:], category: goose_wire_error::Category) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(!goose_wire_json::parse_document(input, doc, ws));
    assert(ws.error.category == category);
    assert(!doc.published);
    assert(ws.frames.len == 0 && ws.indices.len == 0 && ws.accounting.scratch_bytes == 0);
}
fn render(input: const u8[:], expected: const u8[:], style: goose_wire_json::Style) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_json::parse_document(input, doc, ws));
    assert(goose_wire_workspace::reset(ws));
    var out: u8[>..] = [];
    assert(goose_wire_json::write_document(doc, out, ws, goose_wire_json::WriteOptions { style: style, decimal_binary64: true }));
    assert(out == expected);
    assert(ws.accounting.output_bytes == out.len as u64);
    assert(ws.accounting.scratch_bytes == 0);
}
fn split_case(input: const u8[:], split: i64) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var parser = goose_wire_json::Parser {};
    assert(goose_wire_json::begin(parser, doc, ws));
    let first = goose_wire_json::feed(parser, input[..split], false, doc, ws);
    assert(first.status == goose_wire_json::Status.NeedInput && first.consumed == split as u64);
    assert(!doc.published);
    let second = goose_wire_json::feed(parser, input[split..], true, doc, ws);
    assert(second.status == goose_wire_json::Status.ValueComplete && second.consumed == (input.len - split) as u64);
    assert(ws.accounting.input_bytes == input.len as u64);
    assert(doc.published);
    let work = ws.accounting.work;
    let again = goose_wire_json::feed(parser, "", true, doc, ws);
    assert(again.status == goose_wire_json::Status.ValueComplete && again.consumed == 0);
    assert(ws.accounting.work == work);
}
fn partial(input: const u8[:]) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var parser = goose_wire_json::Parser {};
    assert(goose_wire_json::begin(parser, doc, ws));
    let first = goose_wire_json::feed(parser, input, false, doc, ws);
    assert(first.status == goose_wire_json::Status.NeedInput && first.consumed == input.len as u64);
    let last = goose_wire_json::feed(parser, "", true, doc, ws);
    assert(last.status == goose_wire_json::Status.Error && ws.error.category == goose_wire_error::Category.UnexpectedEnd);
    assert(!doc.published);
    let work = ws.accounting.work;
    let again = goose_wire_json::feed(parser, "", true, doc, ws);
    assert(again.status == goose_wire_json::Status.Error && ws.accounting.work == work);
}
fn next_case(input: const u8[:], consumed: u64) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    let count, ok = goose_wire_json::parse_next(input, doc, ws);
    assert(ok && count == consumed && ws.accounting.input_bytes == consumed);
}
fn limits() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    ws.limits.depth = 1;
    assert(!goose_wire_json::parse_document("[[]]", doc, ws));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.error.offset == 1);
    assert(goose_wire_workspace::reset(ws)); ws.limits = goose_wire_model::Limits {};
    ws.limits.input_bytes = 2;
    assert(!goose_wire_json::parse_document("true", doc, ws));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.error.offset == 2);
    assert(goose_wire_workspace::reset(ws)); ws.limits = goose_wire_model::Limits {};
    ws.limits.elements = 1;
    assert(!goose_wire_json::parse_document("[0,1]", doc, ws));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.error.offset == 3);
    assert(goose_wire_workspace::reset(ws)); ws.limits = goose_wire_model::Limits {};
    ws.limits.members = 1;
    assert(!goose_wire_json::parse_document("{\"a\":0,\"b\":1}", doc, ws));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws)); ws.limits = goose_wire_model::Limits {};
    ws.limits.string_bytes = 1;
    assert(!goose_wire_json::parse_document("\"\\u00a2\"", doc, ws));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws)); ws.limits = goose_wire_model::Limits {};
    ws.limits.numeric_bytes = 1;
    assert(!goose_wire_json::parse_document("12", doc, ws));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.error.offset == 1);
    assert(goose_wire_workspace::reset(ws)); ws.limits = goose_wire_model::Limits {};
    ws.limits.result_bytes = 31;
    assert(!goose_wire_json::parse_document("null", doc, ws));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws)); ws.limits = goose_wire_model::Limits {};
    ws.limits.scratch_bytes = 29;
    assert(!goose_wire_json::parse_document("[]", doc, ws));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
}
fn numeric_and_consumption() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_json::parse_document("18446744073709551616", doc, ws));
    let token, ok = goose_wire_tape::read(goose_wire_tape::root(doc), ws);
    assert(ok && token.kind == goose_wire_model::DECIMAL);
    let text, readable = goose_wire_tape::bytes(goose_wire_tape::root(doc), ws);
    assert(readable && text == "18446744073709551616");
    assert(goose_wire_workspace::reset(ws));
    var out: u8[>..] = [];
    assert(goose_wire_json::write_document(doc, out, ws));
    assert(out == "18446744073709551616");
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_json::write_document(doc, out, ws, goose_wire_json::WriteOptions { style: goose_wire_json::Style.JCS }));
    assert(ws.error.category == goose_wire_error::Category.UnsupportedCapability && out == "18446744073709551616");
    assert(goose_wire_workspace::reset(ws));
    let options = goose_wire_json::WriteOptions { style: goose_wire_json::Style.JCS, decimal_binary64: true };
    var canonical: u8[>..] = [];
    assert(goose_wire_json::write_document(doc, canonical, ws, options));
    assert(canonical == "18446744073709552000");
    assert(goose_wire_workspace::reset(ws) && goose_wire_json::parse_document("1e20", doc, ws));
    var first_pass: u8[>..] = [];
    assert(goose_wire_workspace::reset(ws) && goose_wire_json::write_document(doc, first_pass, ws, options));
    assert(first_pass == "100000000000000000000");
    assert(goose_wire_workspace::reset(ws) && goose_wire_json::parse_document(first_pass, doc, ws));
    var replay: u8[>..] = [];
    assert(goose_wire_workspace::reset(ws) && goose_wire_json::write_document(doc, replay, ws, options));
    assert(replay == first_pass);
    assert(goose_wire_workspace::reset(ws));
    let negative_zero, converted = goose_wire_number::parse_f64("-0", ws);
    assert(converted && binary::bits_of_f64(negative_zero) == 0x8000000000000000);
    assert(goose_wire_workspace::reset(ws));
    var parser = goose_wire_json::Parser {};
    assert(goose_wire_json::begin(parser, doc, ws, false));
    let first = goose_wire_json::feed(parser, "123", false, doc, ws);
    assert(first.status == goose_wire_json::Status.NeedInput && first.consumed == 3 && doc.tokens.len == 0);
    let second = goose_wire_json::feed(parser, "4 ", false, doc, ws);
    assert(second.status == goose_wire_json::Status.ValueComplete && second.consumed == 1);
    assert(ws.accounting.input_bytes == 4 && parser.root_end == 4);
    assert(goose_wire_workspace::reset(ws));
    let stale = goose_wire_json::feed(parser, "", true, doc, ws);
    assert(stale.status == goose_wire_json::Status.Error && ws.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_json::begin(parser, doc, ws));
    let waiting = goose_wire_json::feed(parser, "[]  ", false, doc, ws);
    assert(waiting.status == goose_wire_json::Status.NeedInput && parser.root_end == 2 && !doc.published);
    let complete = goose_wire_json::feed(parser, "", true, doc, ws);
    assert(complete.status == goose_wire_json::Status.ValueComplete && ws.accounting.input_bytes == 4);
}
fn model_output() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, ws.limits, 0));
    assert(goose_wire_tape::begin(doc, ws, goose_wire_model::Domain.Model, 0));
    assert(goose_wire_tape::append(doc, ws, goose_wire_model::Token { kind: goose_wire_model::SEQUENCE, next: 7, c: 5 }));
    assert(goose_wire_tape::append(doc, ws, goose_wire_model::Token { kind: goose_wire_model::I64, next: 2, a: 0xFFFFFFFFFFFFFFFF, b: 0xFFFFFFFFFFFFFFFF }));
    assert(goose_wire_tape::append(doc, ws, goose_wire_model::Token { kind: goose_wire_model::CHAR, next: 3, a: 0x10000 }));
    assert(goose_wire_tape::append(doc, ws, goose_wire_model::Token { kind: goose_wire_model::BYTES, next: 4, a: 0, b: 2 }));
    assert(goose_wire_tape::append(doc, ws, goose_wire_model::Token { kind: goose_wire_model::SOME, next: 6, c: 1 }));
    assert(goose_wire_tape::append(doc, ws, goose_wire_model::Token { kind: goose_wire_model::UNIT, next: 6 }));
    assert(goose_wire_tape::append(doc, ws, goose_wire_model::Token { kind: goose_wire_model::F32, next: 7, a: 0x3DCCCCCD }));
    let bytes: u8[2] = [0, 255];
    assert(goose_wire_tape::append_bytes(doc, ws, bytes, 0));
    assert(goose_wire_tape::finalize(doc, ws));
    assert(goose_wire_workspace::reset(ws));
    var out: u8[>..] = [];
    assert(goose_wire_json::write_document(doc, out, ws));
    assert(out == "[-1,\"𐀀\",[0,255],null,0.1]");
    assert(goose_wire_workspace::reset(ws));
    out.resize(0, 0);
    assert(goose_wire_json::write_document(doc, out, ws, goose_wire_json::WriteOptions { style: goose_wire_json::Style.JCS }));
    assert(out == "[-1,\"𐀀\",[0,255],null,0.10000000149011612]");
}
fn variant_output() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, ws.limits, 0));
    assert(goose_wire_tape::begin(doc, ws, goose_wire_model::Domain.Model, 0));
    assert(goose_wire_tape::append(doc, ws, goose_wire_model::Token { kind: goose_wire_model::VARIANT_NEWTYPE, next: 2, c: 1 }));
    assert(goose_wire_tape::append(doc, ws, goose_wire_model::Token { kind: goose_wire_model::BOOL, next: 2, a: 1 }));
    assert(goose_wire_tape::append_bytes(doc, ws, "Active", 0));
    assert(goose_wire_tape::annotate(doc, ws, goose_wire_tape::Annotation { token: 0, variant_offset: 0, variant_length: 6 }));
    assert(goose_wire_tape::finalize(doc, ws));
    assert(goose_wire_workspace::reset(ws));
    var out: u8[>..] = [];
    assert(goose_wire_json::write_document(doc, out, ws));
    assert(out == "{\"Active\":true}");
}
fn half_output(bits: u16, expected: const u8[:], succeeds: bool) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.CBOR, ws.limits, 0));
    assert(goose_wire_tape::begin(doc, ws, goose_wire_model::Domain.Wire, 0));
    assert(goose_wire_tape::append(doc, ws, goose_wire_model::Token { kind: goose_wire_model::F16, next: 1, a: bits }));
    assert(goose_wire_tape::finalize(doc, ws));
    assert(goose_wire_workspace::reset(ws));
    var out: u8[>..] = [];
    let ok = goose_wire_json::write_document(doc, out, ws, goose_wire_json::WriteOptions { style: goose_wire_json::Style.JCS });
    assert(ok == succeeds && out == expected);
    if !succeeds { assert(ws.error.category == goose_wire_error::Category.Range); }
}
fn raw_and_rollback() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var out: u8[>..] = [];
    out.append("prefix");
    assert(!goose_wire_json::write_raw("{\"a\":1,\"\\u0061\":2}", doc, out, ws));
    assert(ws.error.category == goose_wire_error::Category.DuplicateField && out == "prefix");
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_json::write_raw(" { \"x\" : 1 } ", doc, out, ws));
    assert(out == "prefix{\"x\":1}");
    assert(goose_wire_workspace::reset(ws));
    ws.limits.output_bytes = 2;
    assert(!goose_wire_json::write_document(doc, out, ws));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && out == "prefix{\"x\":1}");
    // Escaped strings are admitted as whole fragments before any bytes copy.
    assert(ws.accounting.output_bytes == 1 && ws.accounting.scratch_bytes == 0);
}
fn diagnostics() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(!goose_wire_json::parse_document("{\"items\":[0,\"\\q\"]}", doc, ws));
    assert(ws.error.category == goose_wire_error::Category.Syntax && ws.error.offset == 14);
    var pointer: u8[>..] = [];
    assert(goose_wire_error::json_pointer(pointer, ws.error) && pointer == "/items/1");
    assert(ws.frames.len == 0 && ws.indices.len == 0 && ws.accounting.scratch_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_json::parse_document("{\"a\":1,\"\\u0061\":2}", doc, ws));
    assert(ws.error.category == goose_wire_error::Category.DuplicateField && ws.error.offset == 17);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_json::parse_document("1", doc, ws));
    assert(goose_wire_workspace::reset(ws));
    var out: u8[>..] = [];
    assert(!goose_wire_json::write_document(doc, out, ws, goose_wire_json::WriteOptions { style: goose_wire_json::Style.JCS }));
    assert(ws.error.category == goose_wire_error::Category.UnsupportedCapability && out.len == 0);
}
fn main() {
    reject("{\"a\":1,\"\\u0061\":2}", goose_wire_error::Category.DuplicateField);
    reject("{\"a\":\"b\",\"a\":\"b\"}", goose_wire_error::Category.DuplicateField);
    reject("{\"unknown\":0,\"unk\\u006eown\":1}", goose_wire_error::Category.DuplicateField);
    reject("[1,]", goose_wire_error::Category.Syntax);
    reject("{\"a\":1,}", goose_wire_error::Category.Syntax);
    reject("{\"a\" 1}", goose_wire_error::Category.Syntax);
    reject("{1:2}", goose_wire_error::Category.Syntax);
    reject("[1 2]", goose_wire_error::Category.Syntax);
    reject("[}", goose_wire_error::Category.Syntax);
    reject("01", goose_wire_error::Category.Syntax);
    reject("+1", goose_wire_error::Category.Syntax);
    reject("1e ", goose_wire_error::Category.Syntax);
    reject("NaN", goose_wire_error::Category.Syntax);
    reject("truex", goose_wire_error::Category.Syntax);
    reject("/*x*/null", goose_wire_error::Category.Syntax);
    reject("null true", goose_wire_error::Category.Syntax);
    reject("\"\\x00\"", goose_wire_error::Category.Syntax);
    reject("\"\\u0g00\"", goose_wire_error::Category.Syntax);
    reject("\"\\udc00\"", goose_wire_error::Category.InvalidText);
    reject("\"\\ud800x\"", goose_wire_error::Category.InvalidText);
    reject("\"\\ud800\\u0041\"", goose_wire_error::Category.InvalidText);
    let overlong: u8[4] = ['"', 0xC0, 0x80, '"']; reject(overlong, goose_wire_error::Category.InvalidText);
    let surrogate: u8[5] = ['"', 0xED, 0xA0, 0x80, '"']; reject(surrogate, goose_wire_error::Category.InvalidText);
    let too_large: u8[6] = ['"', 0xF4, 0x90, 0x80, 0x80, '"']; reject(too_large, goose_wire_error::Category.InvalidText);
    let isolated: u8[3] = ['"', 0x80, '"']; reject(isolated, goose_wire_error::Category.InvalidText);
    let control: u8[3] = ['"', 0x1F, '"']; reject(control, goose_wire_error::Category.Syntax);
    partial("1e"); partial("-"); partial("1."); partial("1e+"); partial("tru"); partial("[");
    partial("\"\\u12"); partial("\"\\ud800\\u");
    let incomplete_utf8: u8[3] = ['"', 0xF0, 0x90]; partial(incomplete_utf8);
    render(" {\"b\":[true,null,1.00e+2],\"a\":\"\\u0061\\n\"} ", "{\"b\":[true,null,1.00e+2],\"a\":\"a\\n\"}", goose_wire_json::Style.Compact);
    render("{\"b\":[1,2],\"a\":{}}", "{\n  \"b\": [\n    1,\n    2\n  ],\n  \"a\": {}\n}", goose_wire_json::Style.Pretty);
    render("{\"\":1,\"\\ud800\\udc00\":2}", "{\"𐀀\":2,\"\":1}", goose_wire_json::Style.JCS);
    assert(goose_wire_unicode::compare_utf16("𐀀", "") < 0);
    render("[-0,1e30,4.50,2e-3,1e-27,0.000001,1e21]", "[0,1e+30,4.5,0.002,1e-27,0.000001,1e+21]", goose_wire_json::Style.JCS);
    render("{\"z\":{\"b\":2,\"a\":1},\"a\":0}", "{\"a\":0,\"z\":{\"a\":1,\"b\":2}}", goose_wire_json::Style.JCS);
    let chunked = "{\"\\ud800\\udc00\":\"¢𐀀\\n\",\"n\":[-1.25e-2,true,null]}";
    for i in chunked.len + 1 { split_case(chunked, i); }
    for i in 4 { split_case("123", i); }
    next_case("[1] true", 3); next_case("123 456", 3); next_case("true false", 4);
    diagnostics();
    numeric_and_consumption(); limits(); model_output(); variant_output(); raw_and_rollback();
    half_output(0x3E00, "1.5", true); half_output(0x8000, "0", true);
    half_output(0x7C00, "", false); half_output(0x7E00, "", false);
    print("strict JSON, streaming, exact bytes, JCS, ownership and limit fixtures passed");
}
