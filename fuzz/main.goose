import std;
import os;
import binary;
import goose_wire from "../goose_wire";
import goose_wire.model;
import goose_wire.error;
import goose_wire.workspace;
import goose_wire.tape;
import goose_wire.descriptor;
import goose_wire.json_format;
import goose_wire.decode;
import goose_wire.number;
import .formats;
import .partitions;
import .generated_checks;
import .numeric_checks;
import .exact;

fn partition(input: const u8[:], expected: bool, baseline: goose_wire_tape::DocumentOwner&,
             category: goose_wire_error::Category, offset: u64, cuts: const u8[:], split: i64) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var parser = goose_wire_json::Parser {};
    assert(goose_wire_json::begin(parser, doc, ws));
    var at: i64 = 0;
    var step: i64 = 0;
    var result = goose_wire_json::FeedResult { 0, goose_wire_json::Status.NeedInput };
    loop {
        var stop = input.len;
        if split >= 0 && step == 0 { stop = split; }
        else if split < 0 && at < input.len { stop = min(input.len, at + 1 + (if cuts.len == 0 { 0 } else { cuts[step % cuts.len] as i64 })); }
        let final = stop == input.len && !(split == input.len && step == 0);
        result = goose_wire_json::feed(parser, input[at..stop], final, doc, ws);
        assert(result.consumed <= (stop - at) as u64);
        if result.status == goose_wire_json::Status.Error || final { break; }
        assert(result.status == goose_wire_json::Status.NeedInput && result.consumed == (stop - at) as u64);
        assert(ws.state == goose_wire_model::State.Suspended && !doc.published);
        at = stop;
        step++;
    }
    let ok = result.status == goose_wire_json::Status.ValueComplete;
    harness_formats::check_parse(ok, doc, ws);
    assert(ok == expected);
    if ok { harness_formats::same(baseline, doc); }
    else { assert(ws.error.category == category && ws.error.offset == offset); }
}
fn cursor_replay(doc: goose_wire_tape::DocumentOwner&) {
    // Two independent decoder cursors over the same immutable retained tape.
    // This is replay, not a second parse, and never rewinds input/work counters.
    var ws = goose_wire_workspace::DecodeWorkspace {};
    for pass in 2 {
        let cursor, ok = goose_wire_decode::make(goose_wire_tape::root(doc), ws);
        assert(ok);
        let token = doc.tokens[0];
        if token.kind == goose_wire_model::SEQUENCE || token.kind == goose_wire_model::MAP || token.kind == goose_wire_model::TUPLE {
            assert(goose_wire_decode::open(cursor, ws, token.kind == goose_wire_model::MAP));
            assert(goose_wire_decode::skip_remaining(cursor, ws));
        } else { assert(goose_wire_decode::ignored_any(cursor, ws)); }
        assert(goose_wire_decode::complete(cursor, ws));
    }
}
fn roundtrip(kind: u8, doc: goose_wire_tape::DocumentOwner&, schema: goose_wire_descriptor::DescriptorGraph&) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var first: u8[>..<] = [];
    let written = harness_formats::encode(kind, doc, first, ws, schema);
    if !written {
        // Output normalization may merge otherwise distinct binary map keys.
        assert(kind == 1 || kind == 2);
        assert(ws.error.category == goose_wire_error::Category.DuplicateField);
        assert(first.len == 0);
        print("normalization-collision");
        return;
    }
    assert(ws.error.category == goose_wire_error::Category.None);
    assert(goose_wire_workspace::reset(ws));
    var replay = goose_wire_tape::DocumentOwner {};
    assert(harness_formats::parse(kind, first, replay, ws, schema));
    assert(goose_wire_workspace::reset(ws));
    var second: u8[>..<] = [];
    assert(harness_formats::encode(kind, replay, second, ws, schema));
    assert(first == second);
}
fn payload(kind: u8, input: const u8[:], controls: const u8[:], expected: const u8[:], schema_kind: u8) {
    var schema = goose_wire_descriptor::DescriptorGraph {};
    harness_formats::graph(schema, schema_kind);
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    let ok = harness_formats::parse(kind, input, doc, ws, schema);
    harness_formats::check_parse(ok, doc, ws);
    if expected == "accept" { assert(ok); }
    else if expected == "reject" { assert(!ok); }
    else { assert(expected == "either"); }
    if kind == 0 {
        var scalar_ws = goose_wire_workspace::DecodeWorkspace {};
        var scalar_doc = goose_wire_tape::DocumentOwner {};
        var scalar_parser = goose_wire_json::Parser { scanner: goose_wire_json::Scanner.Scalar };
        assert(goose_wire_json::begin(scalar_parser, scalar_doc, scalar_ws));
        let scalar_result = goose_wire_json::feed(scalar_parser, input, true, scalar_doc, scalar_ws);
        assert((scalar_result.status == goose_wire_json::Status.ValueComplete) == ok);
        assert(scalar_ws.error.category == ws.error.category && scalar_ws.error.offset == ws.error.offset);
        var validation_ws = goose_wire_workspace::DecodeWorkspace {};
        let validated = goose_wire_json::validate(input, validation_ws);
        assert(validated.valid == ok);
        assert(validation_ws.error.category == ws.error.category && validation_ws.error.offset == ws.error.offset);
        assert(validation_ws.accounting.result_bytes == 0 && validation_ws.accounting.retained_tokens == 0);
        if ok { harness_formats::same(doc, scalar_doc); }
        // Every two-way partition for bounded inputs, including empty chunks.
        if input.len <= 64 {
            for split in input.len + 1 { partition(input, ok, doc, ws.error.category, ws.error.offset, controls, split); }
        }
        partition(input, ok, doc, ws.error.category, ws.error.offset, controls, -1);
    }
    harness_partitions::check(kind, input, controls, schema, doc, ok, ws.error.category, ws.error.offset);
    if ok { cursor_replay(doc); roundtrip(kind, doc, schema); print("accepted"); }
    else { print("rejected"); }
}
fn numeric(input: const u8[:]) {
    // Payload bytes are raw IEEE bits. Non-finite values must be rejected by
    // shortest-decimal output; finite values must return bit-for-bit.
    if input.len >= 4 {
        let bits = binary::u32le(input, 0);
        var text: u8[>..<] = [];
        let ok = goose_wire_number::append_f32(text, binary::f32_of_bits(bits));
        if bits & 0x7F800000 == 0x7F800000 { assert(!ok && text.len == 0); }
        else {
            assert(ok);
            var ws = goose_wire_workspace::DecodeWorkspace {};
            let value, parsed = goose_wire_number::parse_f32(text, ws);
            assert(parsed && binary::bits_of_f32(value) == bits);
        }
    }
    if input.len >= 8 {
        let bits = binary::u64le(input, 0);
        var text: u8[>..<] = [];
        let ok = goose_wire_number::append_f64(text, binary::f64_of_bits(bits));
        if bits & 0x7FF0000000000000 == 0x7FF0000000000000 { assert(!ok && text.len == 0); }
        else {
            assert(ok);
            var ws = goose_wire_workspace::DecodeWorkspace {};
            let value, parsed = goose_wire_number::parse_f64(text, ws);
            assert(parsed && binary::bits_of_f64(value) == bits);
        }
    }
    print("numeric");
}
fn control(input: const u8[:]) {
    // The control path deliberately violates state contracts, and checks the
    // precise expected APIState rather than accepting arbitrary failures.
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var parser = goose_wire_json::Parser {};
    assert(goose_wire_json::begin(parser, doc, ws));
    let suspended = goose_wire_json::feed(parser, "[", false, doc, ws);
    assert(suspended.status == goose_wire_json::Status.NeedInput);
    if input.len == 0 || input[0] & 1 == 0 { assert(goose_wire_workspace::reset(ws)); }
    else { assert(goose_wire_tape::reset(doc, ws)); }
    let stale = goose_wire_json::feed(parser, "]", true, doc, ws);
    assert(stale.status == goose_wire_json::Status.Error && ws.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_workspace::resume(ws, ws.generation, 0));
    assert(ws.error.category == goose_wire_error::Category.APIState);
    print("control");
}
// Named metamorphic checks compare native parser results, not a Python oracle.
// The numeric generator keeps exponents within [-64,64] and tokens <=256 bytes,
// so scan's saturating out-of-range classification is never used as equality.
fn exact_decimal(left: const u8[:], right: const u8[:]) {
    assert(left.len <= 256 && right.len <= 256);
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let a, a_ok = goose_wire_number::scan(left, ws);
    let b, b_ok = goose_wire_number::scan(right, ws);
    assert(a_ok && b_ok && a.negative == b.negative);
    assert(a.exponent >= -512 && a.exponent <= 512 && b.exponent >= -512 && b.exponent <= 512);
    var x: u8[>..<] = [];
    var y: u8[>..<] = [];
    for c in left[a.start..a.end] { if c != '.' && !(x.len == 0 && c == '0') { x.push(c); } }
    for c in right[b.start..b.end] { if c != '.' && !(y.len == 0 && c == '0') { y.push(c); } }
    var ax = a.exponent;
    var bx = b.exponent;
    while x.len != 0 && x[x.len - 1] == '0' { x.resize(x.len - 1, 0); ax++; }
    while y.len != 0 && y[y.len - 1] == '0' { y.resize(y.len - 1, 0); bx++; }
    assert(x == y && (x.len == 0 || ax == bx));
    // Exercise both actual target-precision numeric converters as well.
    var aws = goose_wire_workspace::DecodeWorkspace {};
    var bws = goose_wire_workspace::DecodeWorkspace {};
    let af, af_ok = goose_wire_number::parse_f64(left, aws);
    let bf, bf_ok = goose_wire_number::parse_f64(right, bws);
    assert(af_ok == bf_ok);
    if af_ok { assert(binary::bits_of_f64(af) == binary::bits_of_f64(bf)); }
    else { assert(aws.error.category == bws.error.category); }
    var a32ws = goose_wire_workspace::DecodeWorkspace {};
    var b32ws = goose_wire_workspace::DecodeWorkspace {};
    let ag, ag_ok = goose_wire_number::parse_f32(left, a32ws);
    let bg, bg_ok = goose_wire_number::parse_f32(right, b32ws);
    assert(ag_ok == bg_ok);
    if ag_ok { assert(binary::bits_of_f32(ag) == binary::bits_of_f32(bg)); }
    else { assert(a32ws.error.category == b32ws.error.category); }
}
struct TokenPair { left: u32, right: u32 }
fn equivalent(left: goose_wire_tape::DocumentOwner&, right: goose_wire_tape::DocumentOwner&, unordered: bool) {
    var pending: TokenPair[>..<] = [TokenPair { 0, 0 }];
    // Each value is visited once. Unordered key lookup is quadratic but bounded
    // by the 4096-byte property input cap and a monotonic explicit work budget.
    var ws = goose_wire_workspace::DecodeWorkspace {};
    while pending.len != 0 {
        let pair = pending[pending.len - 1];
        pending.resize(pending.len - 1, TokenPair { 0, 0 });
        let a = left.tokens[pair.left as i64];
        let b = right.tokens[pair.right as i64];
        assert(a.kind == b.kind && a.flags == b.flags);
        if a.kind == goose_wire_model::TEXT || a.kind == goose_wire_model::DECIMAL {
            assert(left.bytes[(a.a as i64)..((a.a + a.b) as i64)] == right.bytes[(b.a as i64)..((b.a + b.b) as i64)]);
        } else if a.kind == goose_wire_model::MAP && unordered {
            assert(a.c == b.c);
            var ak = pair.left + 1;
            for member in a.c as i64 {
                let key = left.tokens[ak as i64];
                var bk = pair.right + 1;
                var found = false;
                for candidate in b.c as i64 {
                    let other = right.tokens[bk as i64];
                    assert(goose_wire_workspace::work(ws, key.b + other.b + 1, 0));
                    if left.bytes[(key.a as i64)..((key.a + key.b) as i64)] == right.bytes[(other.a as i64)..((other.a + other.b) as i64)] {
                        pending.push(TokenPair { key.next, other.next });
                        found = true;
                        break;
                    }
                    bk = right.tokens[other.next as i64].next;
                }
                assert(found);
                ak = left.tokens[key.next as i64].next;
            }
        } else if a.kind == goose_wire_model::SEQUENCE || a.kind == goose_wire_model::MAP {
            assert(a.c == b.c);
            var ac = pair.left + 1;
            var bc = pair.right + 1;
            while ac < a.next && bc < b.next {
                pending.push(TokenPair { ac, bc });
                ac = left.tokens[ac as i64].next;
                bc = right.tokens[bc as i64].next;
            }
            assert(ac == a.next && bc == b.next);
        } else { assert(a.a == b.a && a.b == b.b && a.c == b.c); }
    }
}
fn property(name: const u8[:], input: const u8[:], transformed: const u8[:]) {
    assert(input.len <= 4096 && transformed.len <= 4096);
    var left = goose_wire_tape::DocumentOwner {};
    var right = goose_wire_tape::DocumentOwner {};
    var lws = goose_wire_workspace::DecodeWorkspace {};
    var rws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(input, left, lws));
    assert(goose_wire_json::parse_document(transformed, right, rws));
    if name == "property-numeric-reformat" {
        assert(left.tokens[0].kind == goose_wire_model::DECIMAL && right.tokens[0].kind == goose_wire_model::DECIMAL);
        exact_decimal(input, transformed);
    } else if name == "property-ordered-map-exception" {
        // Deliberately ordered maps retain insertion order. A permutation must
        // NOT be mistaken for ordered-tape equivalence.
        assert(left.tokens[0].kind == goose_wire_model::MAP && right.tokens[0].kind == goose_wire_model::MAP);
        let a = left.tokens[1];
        let b = right.tokens[1];
        assert(left.bytes[(a.a as i64)..((a.a + a.b) as i64)] != right.bytes[(b.a as i64)..((b.a + b.b) as i64)]);
        equivalent(left, right, true);
    } else {
        assert(name == "property-whitespace" || name == "property-unicode-escape" || name == "property-object-permutation");
        equivalent(left, right, name == "property-object-permutation");
    }
    print(name);
}
fn main() {
    assert(arg_count() >= 3);
    let mode = harness_formats::argument(1);
    let path = harness_formats::argument(2);
    var input: u8[>..] = [];
    assert(read_file(path, input));
    if mode == "numeric" { numeric(input); return; }
    if mode == "control" { control(input); return; }
    if mode == "field-matcher" { harness_generated::matcher(input); return; }
    if mode == "untagged" { harness_generated::untagged(input); return; }
    if mode == "decimal" { harness_numeric::decimal(input); return; }
    if mode == "limb" { harness_numeric::limbs(input); return; }
    assert(arg_count() == 5);
    let control_path = harness_formats::argument(3);
    let expected = harness_formats::argument(4);
    var controls: u8[>..] = [];
    assert(read_file(control_path, controls));
    if mode == "exact" { assert(expected == "vector"); harness_exact::check(input, controls); return; }
    if expected == "property" { property(mode, input, controls); return; }
    if mode == "decimal32" || mode == "decimal64" { harness_numeric::expected_decimal(mode, input, controls, expected); return; }
    let kind = harness_formats::format(mode);
    payload(kind, input, controls, expected, if kind == 3 { harness_formats::postcard_kind(mode) } else { goose_wire_model::SEQUENCE });
}
