import std;
import unicode;
import json_format;
import model;
import tape;
import workspace;
import error;

fn compare(input: const u8[:], split: i64, limits: goose_wire_model::Limits,
           scanner: goose_wire_json::Scanner = goose_wire_json::Scanner.Block) -> u64 {
    var scalar = goose_wire_json::Parser { scanner: goose_wire_json::Scanner.Scalar };
    var accelerated = goose_wire_json::Parser { scanner: scanner };
    var a = goose_wire_tape::DocumentOwner {};
    var b = goose_wire_tape::DocumentOwner {};
    var aw = goose_wire_workspace::DecodeWorkspace { limits: limits };
    var bw = goose_wire_workspace::DecodeWorkspace { limits: limits };
    assert(goose_wire_json::begin(scalar, a, aw) && goose_wire_json::begin(accelerated, b, bw));
    let first = goose_wire_json::feed(scalar, input[..split], false, a, aw);
    let other = goose_wire_json::feed(accelerated, input[..split], false, b, bw);
    assert(first == other);
    if first.status != goose_wire_json::Status.Error {
        let last = goose_wire_json::feed(scalar, input[split..], true, a, aw);
        let next = goose_wire_json::feed(accelerated, input[split..], true, b, bw);
        assert(last == next);
    }
    assert(aw.error.category == bw.error.category && aw.error.offset == bw.error.offset);
    assert(aw.accounting.input_bytes == bw.accounting.input_bytes && aw.accounting.work == bw.accounting.work);
    assert(a.published == b.published);
    if a.published {
        assert(a.tokens == b.tokens && a.bytes == b.bytes && a.spans == b.spans);
    }
    return accelerated.ascii_blocks;
}
fn splits(input: const u8[:]) {
    for split in input.len + 1 {
        compare(input, split, goose_wire_model::Limits {});
        compare(input, split, goose_wire_model::Limits {}, goose_wire_json::Scanner.Indexed);
    }
}
fn bounded_values(scanner: goose_wire_json::Scanner) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    ws.limits.scratch_bytes = 128;
    ws.limits.result_bytes = 0;
    ws.limits.string_bytes = 4096;
    ws.limits.numeric_bytes = 512;
    var text: u8[>..] = ['"'];
    for i in 512 { text.append("漢🙂\\n"); }
    text.push('"');
    var number: u8[>..] = [];
    for i in 512 { number.push('8'); }
    assert(goose_wire_json::validate(text, ws, scanner).valid);
    assert(ws.accounting.peak_components.decoded_text == 0 && ws.accounting.scratch_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    ws.limits.string_bytes--;
    assert(!goose_wire_json::validate(text, ws, scanner).valid);
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.error.offset == text.len as u64 - 2);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_json::validate(number, ws, scanner).valid);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.peak_scratch_bytes <= 128);
    assert(goose_wire_workspace::reset(ws));
    ws.limits.numeric_bytes--;
    assert(!goose_wire_json::validate(number, ws, scanner).valid);
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.error.offset == 511);
}
fn main() {
    bounded_values(goose_wire_json::Scanner.Scalar);
    bounded_values(goose_wire_json::Scanner.Block);
    bounded_values(goose_wire_json::Scanner.Indexed);
    splits("   [   \"[, :] \\\"   \",    123,  false,   { \"\": \"  \" }  ]   ");
    splits("\"\\u0022\\u005c\\u07ff\\u0800\\uD800\\uDC00\\u00xz\"");
    splits("\"\\uD800\\uDFFF\\uDFFF\"");
    splits("\"\\uD800\\u1234\"");
    splits("\"\\uD800\\q\"");
    splits("\"\\uFFFF\\u1234\\uD800");
    splits("                                                                   null  x");
    splits("[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[[");
    var bytes: u8[..8] = [65,65,65,65,65,65,65,65];
    for lane in 8 {
        for value in 256 {
            bytes[lane] = value as u8;
            let expected = value >= 32 && value < 128 && value != 34 && value != 92;
            assert(goose_wire_unicode::json_ascii_block(bytes, 0) == expected);
            bytes[lane] = 65;
        }
    }
    for size in 8 { assert(!goose_wire_unicode::json_ascii_block(bytes[..size], 0)); }
    assert(!goose_wire_unicode::json_ascii_block(bytes, -1));
    assert(compare("\"abcdefghijklmnopqrstuvwxyz0123456789\"", 0, goose_wire_model::Limits {}) >= 4);
    splits("{\"abcdefghijklmnop\":\"0123456789abcdef\\\"xxxxxxxxxxxxxxxx\\\\\\n\"}");
    splits("[\"abcdefghijklmnopé😀xyz\\uD83D\\uDE00qrstuvwxyz\",true]");
    splits("{\"abcdefghijklmnop\":0,\"abcdefghijklmno\\u0070\":1}");
    splits("\"abcdefghijklmnop\xED\xA0\x80\"");
    splits("\"abcdefghijklmnop\\uD800xxxxxxxxxxxxxxxx\"");
    splits("\"abcdefghijklmnop\x01qrstuvwxyz\"");
    splits("\"abcdefghijklmnop\\");
    let mixed = "\"漢é🙂\\\"\\\\\\/\\n\\t\\b\\f\\r\\u0000\\uD83D\\uDE00abc\"";
    splits(mixed);
    splits("{\"漢é🙂\":1,\"\\u6f22é🙂\":2}");
    splits("\"漢é🙂\\n\\t\\q\"");
    splits("\"漢é🙂\xF4\x90\x80\x80\"");
    splits("\"漢é🙂\xE2\x82");
    var boundary: u8[>..] = ['"'];
    for i in 63 { boundary.push('a'); }
    boundary.append("🙂");
    for i in 35 { boundary.append("\\n"); }
    boundary.push('"');
    splits(boundary);
    let input = "\"abcdefghijklmnopqrstuvwxyz0123456789\"";
    for cap in 100 {
        compare(input, 0, goose_wire_model::Limits { input_bytes: cap as u64 });
        compare(input, 0, goose_wire_model::Limits { result_bytes: cap as u64 });
        compare(input, 0, goose_wire_model::Limits { string_bytes: cap as u64 });
        compare(input, 0, goose_wire_model::Limits { work: cap as u64 });
        compare(mixed, 0, goose_wire_model::Limits { input_bytes: cap as u64 });
        compare(mixed, 0, goose_wire_model::Limits { result_bytes: cap as u64 });
        compare(mixed, 0, goose_wire_model::Limits { string_bytes: cap as u64 });
        compare(mixed, 0, goose_wire_model::Limits { work: cap as u64 });
        compare(mixed, 0, goose_wire_model::Limits { work: cap as u64 }, goose_wire_json::Scanner.Indexed);
        compare(mixed, 0, goose_wire_model::Limits { string_bytes: cap as u64 }, goose_wire_json::Scanner.Indexed);
        compare(boundary, 0, goose_wire_model::Limits { result_bytes: cap as u64 });
    }
    print("bounded SWAR classification and scalar/block values, errors, offsets, budgets and all chunk splits passed");
}
