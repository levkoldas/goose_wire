import std;
import binary;
import model;
import error;
import workspace;
import tape;
import integer;
import cbor;
import cbor_keys;

fn failure(input: const u8[:], category: goose_wire_error::Category) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_tape::DocumentOwner {};
    assert(!goose_wire_cbor::parse_document(input, owner, ws, goose_wire_model::Limits {}));
    assert(ws.error.category == category);
    assert(!owner.published);
}
fn fixture(input: const u8[:], expected: const u8[:], options: goose_wire_cbor::Options) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_cbor::parse_document(input, owner, ws, goose_wire_model::Limits {}));
    assert(goose_wire_workspace::reset(ws));
    var output: u8[>..<] = [];
    assert(goose_wire_cbor::encode_append(goose_wire_tape::root(owner), output, ws, options, goose_wire_model::Limits {}));
    assert(output == expected);
    assert(ws.accounting.output_bytes == expected.len as u64);
    assert(ws.accounting.scratch_bytes == 0);
}
fn ordinary(input: const u8[:], expected: const u8[:]) { fixture(input, expected, goose_wire_cbor::Options {}); }
fn deterministic(input: const u8[:], expected: const u8[:]) {
    fixture(input, expected, goose_wire_cbor::Options { deterministic: true });
}
fn model_fixture(tokens: const goose_wire_model::Token[:], bytes: const u8[:], expected: const u8[:]) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, goose_wire_model::Limits {}, 0));
    assert(goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Model, 0));
    assert(goose_wire_tape::append_bytes(owner, ws, bytes, 0));
    for token in tokens { assert(goose_wire_tape::append(owner, ws, token)); }
    assert(goose_wire_tape::finalize(owner, ws));
    assert(goose_wire_workspace::reset(ws));
    var output: u8[>..<] = [];
    assert(goose_wire_cbor::encode_append(goose_wire_tape::root(owner), output, ws,
                                   goose_wire_cbor::Options { deterministic: true }, goose_wire_model::Limits {}));
    assert(output == expected);
}
fn appendix_c() {
    failure([0xF8, 0x1F], goose_wire_error::Category.Syntax);
    failure([0x7F, 0x61, 0xC2, 0x61, 0xA2, 0xFF], goose_wire_error::Category.InvalidText);
    failure([0xA2, 0xF9, 0x00, 0x00, 0x00, 0xF9, 0x80, 0x00, 0x01], goose_wire_error::Category.DuplicateField);
    ordinary([0xA2, 0x00, 0x00, 0xF9, 0x00, 0x00, 0x01], [0xA2, 0x00, 0x00, 0xF9, 0x00, 0x00, 0x01]);
    let negative: u8[9] = [0x3B, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF];
    ordinary(negative, negative);
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_cbor::parse_document(negative, owner, ws, goose_wire_model::Limits {}));
    assert(owner.tokens[0].kind == goose_wire_model::I128);
    let number, ok = goose_wire_cbor::as_i128(goose_wire_tape::root(owner), ws);
    assert(ok && number.lo == 0 && number.hi == 0xFFFFFFFFFFFFFFFF);
    var decimal: u8[>..] = [];
    goose_wire_integer::append_decimal(decimal, number);
    assert(decimal == "-18446744073709551616");
}
fn major_types() {
    ordinary([0x00], [0x00]);
    ordinary([0x18, 0x17], [0x17]);
    ordinary([0x19, 0x01, 0x00], [0x19, 0x01, 0x00]);
    ordinary([0x1A, 0x00, 0x01, 0x00, 0x00], [0x1A, 0x00, 0x01, 0x00, 0x00]);
    ordinary([0x1B, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00], [0x1B, 0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00]);
    ordinary([0x20], [0x20]);
    ordinary([0x38, 0x18], [0x38, 0x18]);
    ordinary([0x43, 0x00, 0xFF, 0x80], [0x43, 0x00, 0xFF, 0x80]);
    ordinary([0x62, 0xC2, 0xA2], [0x62, 0xC2, 0xA2]);
    ordinary([0x5F, 0x41, 0x00, 0x42, 0xFF, 0x80, 0xFF], [0x43, 0x00, 0xFF, 0x80]);
    ordinary([0x7F, 0x61, 0x61, 0x62, 0xC2, 0xA2, 0xFF], [0x63, 0x61, 0xC2, 0xA2]);
    ordinary([0x9F, 0x01, 0x82, 0x02, 0x03, 0xFF], [0x82, 0x01, 0x82, 0x02, 0x03]);
    ordinary([0xBF, 0x61, 0x61, 0x01, 0xFF], [0xA1, 0x61, 0x61, 0x01]);
    ordinary([0xD8, 0x2A, 0x01], [0xD8, 0x2A, 0x01]);
    ordinary([0xF4], [0xF4]);
    ordinary([0xF5], [0xF5]);
    ordinary([0xF6], [0xF6]);
    ordinary([0xF7], [0xF7]);
    ordinary([0xE0], [0xE0]);
    ordinary([0xF3], [0xF3]);
    ordinary([0xF8, 0x20], [0xF8, 0x20]);
    ordinary([0xF8, 0xFF], [0xF8, 0xFF]);
    fixture([0x82, 0x01, 0xA1, 0x02, 0x03], [0x9F, 0x01, 0xBF, 0x02, 0x03, 0xFF, 0xFF],
            goose_wire_cbor::Options { indefinite: true });
    fixture([0x62, 0xC2, 0xA2], [0x7F, 0x62, 0xC2, 0xA2, 0xFF], goose_wire_cbor::Options { indefinite: true });
    fixture([0x41, 0x00], [0x5F, 0x41, 0x00, 0xFF], goose_wire_cbor::Options { indefinite: true });
    fixture([0x9F, 0x01, 0xFF], [0x81, 0x01], goose_wire_cbor::Options { deterministic: true, indefinite: true });
    ordinary([0x5F, 0xFF], [0x40]);
    ordinary([0x7F, 0xFF], [0x60]);
    ordinary([0x9F, 0xFF], [0x80]);
    ordinary([0xBF, 0xFF], [0xA0]);
}
fn invalid_input() {
    failure([], goose_wire_error::Category.UnexpectedEnd);
    failure([0x1C], goose_wire_error::Category.Syntax);
    failure([0x1D], goose_wire_error::Category.Syntax);
    failure([0x1E], goose_wire_error::Category.Syntax);
    failure([0x1F], goose_wire_error::Category.Syntax);
    failure([0xFF], goose_wire_error::Category.Syntax);
    failure([0xDF], goose_wire_error::Category.Syntax);
    failure([0xF8, 0x00], goose_wire_error::Category.Syntax);
    failure([0xF8, 0x18], goose_wire_error::Category.Syntax);
    failure([0xBF, 0x00, 0xFF], goose_wire_error::Category.Syntax);
    failure([0xA1, 0x00, 0xFF], goose_wire_error::Category.Syntax);
    failure([0x81, 0xFF], goose_wire_error::Category.Syntax);
    failure([0xC0, 0xFF], goose_wire_error::Category.Syntax);
    failure([0x5F, 0x60, 0xFF], goose_wire_error::Category.Syntax);
    failure([0x5F, 0x5F, 0xFF, 0xFF], goose_wire_error::Category.Syntax);
    failure([0x7F, 0x7F, 0xFF, 0xFF], goose_wire_error::Category.Syntax);
    failure([0x62, 0xC0, 0xAF], goose_wire_error::Category.InvalidText);
    failure([0x63, 0xED, 0xA0, 0x80], goose_wire_error::Category.InvalidText);
    failure([0x64, 0xF4, 0x90, 0x80, 0x80], goose_wire_error::Category.InvalidText);
    failure([0x61, 0x80], goose_wire_error::Category.InvalidText);
    failure([0x19, 0x01], goose_wire_error::Category.UnexpectedEnd);
    failure([0x42, 0x00], goose_wire_error::Category.UnexpectedEnd);
    failure([0x9F, 0x01], goose_wire_error::Category.UnexpectedEnd);
    failure([0xA1, 0x00], goose_wire_error::Category.UnexpectedEnd);
    failure([0xF9, 0x00], goose_wire_error::Category.UnexpectedEnd);
    failure([0x00, 0x00], goose_wire_error::Category.Syntax);
}
fn floating_point() {
    ordinary([0xF9, 0x7D, 0x01], [0xF9, 0x7D, 0x01]);
    ordinary([0xFA, 0x7F, 0xC0, 0x00, 0x01], [0xFA, 0x7F, 0xC0, 0x00, 0x01]);
    ordinary([0xFB, 0x7F, 0xF8, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01], [0xFB, 0x7F, 0xF8, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01]);
    deterministic([0xFA, 0x3F, 0x80, 0x00, 0x00], [0xF9, 0x3C, 0x00]);
    deterministic([0xFB, 0x3F, 0xF0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00], [0xF9, 0x3C, 0x00]);
    deterministic([0xFA, 0x33, 0x80, 0x00, 0x00], [0xF9, 0x00, 0x01]);
    deterministic([0xFA, 0x38, 0x80, 0x00, 0x00], [0xF9, 0x04, 0x00]);
    deterministic([0xFA, 0x47, 0x7F, 0xE0, 0x00], [0xF9, 0x7B, 0xFF]);
    deterministic([0xFA, 0x47, 0x80, 0x00, 0x00], [0xFA, 0x47, 0x80, 0x00, 0x00]);
    deterministic([0xFB, 0x3F, 0xF0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01], [0xFB, 0x3F, 0xF0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01]);
    deterministic([0xFB, 0x80, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00], [0xF9, 0x80, 0x00]);
    deterministic([0xFA, 0x00, 0x00, 0x00, 0x00], [0xF9, 0x00, 0x00]);
    deterministic([0xFB, 0x7F, 0xF0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00], [0xF9, 0x7C, 0x00]);
    deterministic([0xFA, 0xFF, 0x80, 0x00, 0x00], [0xF9, 0xFC, 0x00]);
    deterministic([0xF9, 0xFD, 0x01], [0xF9, 0x7E, 0x00]);
    deterministic([0xFA, 0x7F, 0x80, 0x00, 0x01], [0xF9, 0x7E, 0x00]);
    failure([0xA2, 0xF9, 0x7E, 0x00, 0x00, 0xFA, 0x7F, 0xC0, 0x00, 0x00, 0x01], goose_wire_error::Category.DuplicateField);
    failure([0xA2, 0xF9, 0x7E, 0x00, 0x00, 0xF9, 0xFE, 0x00, 0x01], goose_wire_error::Category.DuplicateField);
    failure([0xA2, 0xF9, 0x3C, 0x00, 0x00, 0xFB, 0x3F, 0xF0, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x01], goose_wire_error::Category.DuplicateField);
    // Different NaN significands survive generic input but cannot both be
    // written under the selected single-NaN deterministic output rule.
    let nan_map: u8[9] = [0xA2, 0xF9, 0x7E, 0x00, 0x00, 0xF9, 0x7E, 0x01, 0x01];
    ordinary(nan_map, nan_map);
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_cbor::parse_document(nan_map, owner, ws, goose_wire_model::Limits {}));
    assert(goose_wire_workspace::reset(ws));
    var output: u8[>..<] = [0x44];
    assert(!goose_wire_cbor::encode_append(goose_wire_tape::root(owner), output, ws,
                                    goose_wire_cbor::Options { deterministic: true }, goose_wire_model::Limits {}));
    assert(ws.error.category == goose_wire_error::Category.DuplicateField);
    assert(output.len == 1 && output[0] == 0x44);
    assert(ws.error.detail == "normalization-stage collision in deterministic CBOR keys");
    // Verify the exact half conversion for every bit pattern without a host
    // float16 implementation or the parser normalizing the fixture first.
    for bits: u32 in 0..65536 {
        let half = bits as u16;
        let wide = goose_wire_cbor_keys::half_bits(half);
        if half & 0x7C00 != 0x7C00 || half & 1023 == 0 {
            let recovered, ok = goose_wire_cbor::half_exact(wide);
            assert(ok && recovered == half);
        }
    }
}
fn normalized_keys(input: const u8[:]) {
    ordinary(input, input);
    var owner = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_cbor::parse_document(input, owner, ws, ws.limits));
    let options = goose_wire_cbor::Options { deterministic: true };
    assert(goose_wire_workspace::reset(ws));
    var out: u8[>..<] = [42];
    assert(!goose_wire_cbor::encode_append(goose_wire_tape::root(owner), out, ws, options, ws.limits));
    assert(out == "\x2A" && ws.error.category == goose_wire_error::Category.DuplicateField);
    assert(ws.error.stage == goose_wire_error::Stage.Normalization && ws.accounting.output_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    var graph = goose_wire_cbor::Output {};
    assert(!goose_wire_cbor::prepare_output(goose_wire_tape::root(owner), graph, ws, options, ws.limits));
    assert(!graph.published && ws.error.category == goose_wire_error::Category.DuplicateField);
    assert(ws.error.stage == goose_wire_error::Stage.Normalization && ws.accounting.scratch_bytes == 0);
}
fn structural_keys() {
    // The two keys remain byte-distinct after NaN normalization because
    // deterministic output retains zero signs, but the reader equates them.
    normalized_keys("\xA2\x82\xF9\x7E\x00\xF9\x00\x00\x00\x82\xF9\x7E\x01\xF9\x80\x00\x01");
    normalized_keys("\xA2\xA2\x00\xF9\x7E\x01\x01\xF9\x80\x00\x00\xA2\x01\xF9\x00\x00\x00\xF9\x7E\x02\x01");
    // A sibling can be encoded without inspecting an unrelated colliding map.
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_cbor::parse_document("\x82\xA2\xF9\x7E\x00\x00\xF9\x7E\x01\x01\xA1\x01\x02", doc, ws, ws.limits));
    assert(goose_wire_workspace::reset(ws));
    var output: u8[>..<] = [];
    assert(goose_wire_cbor::encode_append(goose_wire_tape::ValueRef { doc, doc.epoch, 6 }, output, ws,
        goose_wire_cbor::Options { deterministic: true }, goose_wire_model::Limits { key_work: 16 }));
    assert(output == "\xA1\x01\x02");
    failure([0xA2, 0x81, 0x00, 0x00, 0x81, 0x00, 0x01], goose_wire_error::Category.DuplicateField);
    failure([0xA2, 0xA2, 0x00, 0x01, 0x02, 0x03, 0x00,
                   0xA2, 0x02, 0x03, 0x00, 0x01, 0x01], goose_wire_error::Category.DuplicateField);
    failure([0xA2, 0xC1, 0x00, 0x00, 0xC1, 0x00, 0x01], goose_wire_error::Category.DuplicateField);
    ordinary([0xA2, 0x41, 0x61, 0x00, 0x61, 0x61, 0x01], [0xA2, 0x41, 0x61, 0x00, 0x61, 0x61, 0x01]);
    ordinary([0xA2, 0x00, 0x00, 0xC0, 0x00, 0x01], [0xA2, 0x00, 0x00, 0xC0, 0x00, 0x01]);
    ordinary([0xA2, 0xA1, 0x00, 0x00, 0x00, 0xA1, 0x00, 0x01, 0x01], [0xA2, 0xA1, 0x00, 0x00, 0x00, 0xA1, 0x00, 0x01, 0x01]);
    // Core deterministic order, deliberately different from length-first.
    deterministic([0xA2, 0x20, 0x00, 0x18, 0x18, 0x01], [0xA2, 0x18, 0x18, 0x01, 0x20, 0x00]);
    deterministic([0xA2, 0x61, 0x62, 0xA2, 0x02, 0x00, 0x01, 0x00, 0x61, 0x61, 0x00],
                  [0xA2, 0x61, 0x61, 0x00, 0x61, 0x62, 0xA2, 0x01, 0x00, 0x02, 0x00]);
    deterministic([0xA2, 0x81, 0x02, 0x00, 0x81, 0x01, 0x01], [0xA2, 0x81, 0x01, 0x01, 0x81, 0x02, 0x00]);
}
fn bignums() {
    model_fixture([goose_wire_model::Token { kind: goose_wire_model::U128, next: 1, a: 0, b: 1 }], [],
                  [0xC2, 0x49, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00]);
    model_fixture([goose_wire_model::Token { kind: goose_wire_model::I128, next: 1, a: 0, b: 0xFFFFFFFFFFFFFFFF }], [],
                  [0x3B, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]);
    model_fixture([goose_wire_model::Token { kind: goose_wire_model::I128, next: 1, a: 0, b: 0x8000000000000000 }], [],
                  [0xC3, 0x50, 0x7F, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]);
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_cbor::parse_document([0xC2, 0x49, 0x01, 0, 0, 0, 0, 0, 0, 0, 0], owner, ws, goose_wire_model::Limits {}));
    assert(owner.tokens[0].kind == goose_wire_model::TAG && owner.tokens[0].a == 2);
    let number, ok = goose_wire_cbor::as_u128(goose_wire_tape::root(owner), ws);
    assert(ok && number.lo == 0 && number.hi == 1);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_cbor::parse_document([0xC3, 0x41, 0x00], owner, ws, goose_wire_model::Limits {}));
    let negative, negative_ok = goose_wire_cbor::as_i128(goose_wire_tape::root(owner), ws);
    assert(negative_ok && negative.lo == 0xFFFFFFFFFFFFFFFF && negative.hi == 0xFFFFFFFFFFFFFFFF);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_cbor::parse_document([0xC2, 0x00], owner, ws, goose_wire_model::Limits {}));
    let invalid, invalid_ok = goose_wire_cbor::as_u128(goose_wire_tape::root(owner), ws);
    assert(!invalid_ok && ws.error.category == goose_wire_error::Category.TypeMismatch);
    assert(goose_wire_workspace::reset(ws));
    var too_wide: u8[>..<] = [0xC2, 0x51, 0x01];
    for i in 0..16 { too_wide.push(0); }
    assert(goose_wire_cbor::parse_document(too_wide, owner, ws, goose_wire_model::Limits {}));
    let overflow, overflow_ok = goose_wire_cbor::as_u128(goose_wire_tape::root(owner), ws);
    assert(!overflow_ok && ws.error.category == goose_wire_error::Category.Range);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_cbor::parse_document([0xC2, 0x42, 0x00, 0x01], owner, ws, goose_wire_model::Limits {}));
    let leading_zero, leading_ok = goose_wire_cbor::as_u128(goose_wire_tape::root(owner), ws);
    assert(leading_ok && leading_zero.lo == 1 && leading_zero.hi == 0);
    ws.limits.numeric_bytes = 1;
    let limited, limited_ok = goose_wire_cbor::as_u128(goose_wire_tape::root(owner), ws);
    assert(!limited_ok && ws.error.category == goose_wire_error::Category.LimitExceeded);
    // Generic tag preservation does not equate a bignum with an untagged int.
    ordinary([0xA2, 0x00, 0x00, 0xC2, 0x41, 0x00, 0x01], [0xA2, 0x00, 0x00, 0xC2, 0x41, 0x00, 0x01]);
    // A wide integer and the explicit tag it emits are the same wire key,
    // even when the surrounding arrays retain different signed zero bytes.
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, goose_wire_model::Limits {}, 0));
    assert(goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Model, 0));
    assert(goose_wire_tape::append_bytes(owner, ws, "\x01\x00\x00\x00\x00\x00\x00\x00\x00", 0));
    for token in [
        goose_wire_model::Token { kind: goose_wire_model::MAP, next: 10, c: 2 },
        goose_wire_model::Token { kind: goose_wire_model::SEQUENCE, next: 4, c: 2 },
        goose_wire_model::Token { kind: goose_wire_model::U128, next: 3, b: 1 },
        goose_wire_model::Token { kind: goose_wire_model::F32, next: 4 },
        goose_wire_model::Token { kind: goose_wire_model::U8, next: 5 },
        goose_wire_model::Token { kind: goose_wire_model::SEQUENCE, next: 9, c: 2 },
        goose_wire_model::Token { kind: goose_wire_model::TAG, next: 8, a: 2, c: 1 },
        goose_wire_model::Token { kind: goose_wire_model::BYTES, next: 8, b: 9 },
        goose_wire_model::Token { kind: goose_wire_model::F32, next: 9, a: 0x80000000 },
        goose_wire_model::Token { kind: goose_wire_model::U8, next: 10, a: 1 }
    ] { assert(goose_wire_tape::append(owner, ws, token)); }
    assert(goose_wire_tape::finalize(owner, ws));
    for deterministic in [false, true] {
        assert(goose_wire_workspace::reset(ws));
        var output: u8[>..<] = [];
        assert(!goose_wire_cbor::encode_append(goose_wire_tape::root(owner), output, ws,
            goose_wire_cbor::Options { deterministic: deterministic }, goose_wire_model::Limits {}));
        assert(ws.error.category == goose_wire_error::Category.DuplicateField && ws.error.stage == goose_wire_error::Stage.Normalization);
        assert(output.len == 0 && ws.accounting.retained_tokens == 0);
    }
}
fn model_mappings() {
    model_fixture([goose_wire_model::Token { kind: goose_wire_model::NONE, next: 1 }], [], [0xF6]);
    model_fixture([goose_wire_model::Token { kind: goose_wire_model::UNIT_STRUCT, next: 1 }], [], [0xF6]);
    model_fixture([goose_wire_model::Token { kind: goose_wire_model::SOME, next: 2, c: 1 },
                   goose_wire_model::Token { kind: goose_wire_model::UNIT, next: 2 }], [], [0xF6]);
    model_fixture([goose_wire_model::Token { kind: goose_wire_model::NEWTYPE, next: 2, c: 1 },
                   goose_wire_model::Token { kind: goose_wire_model::U8, next: 2, a: 7 }], [], [0x07]);
    model_fixture([goose_wire_model::Token { kind: goose_wire_model::CHAR, next: 1, a: 0xA2 }], [], [0x62, 0xC2, 0xA2]);
    model_fixture([goose_wire_model::Token { kind: goose_wire_model::TUPLE_STRUCT, next: 3, c: 2 },
                   goose_wire_model::Token { kind: goose_wire_model::I8, next: 2, a: 0xFFFFFFFFFFFFFFFF, b: 0xFFFFFFFFFFFFFFFF },
                   goose_wire_model::Token { kind: goose_wire_model::BOOL, next: 3, a: 1 }], [], [0x82, 0x20, 0xF5]);
    model_fixture([goose_wire_model::Token { kind: goose_wire_model::STRUCT, next: 3, c: 1 },
                   goose_wire_model::Token { kind: goose_wire_model::TEXT, next: 2, a: 0, b: 1 },
                   goose_wire_model::Token { kind: goose_wire_model::U16, next: 3, a: 256 }], "x", [0xA1, 0x61, 0x78, 0x19, 0x01, 0x00]);
}
fn variants(kind: u8, payload: const goose_wire_model::Token[:], expected: const u8[:]) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, goose_wire_model::Limits {}, 0));
    assert(goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Model, 0));
    assert(goose_wire_tape::append_bytes(owner, ws, "Vx", 0));
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token {
        kind: kind, next: payload.len as u32 + 1, c: if kind == goose_wire_model::VARIANT_STRUCT { payload.len as u64 / 2 } else { payload.len as u64 } }));
    for token in payload { assert(goose_wire_tape::append(owner, ws, token)); }
    assert(goose_wire_tape::annotate(owner, ws, goose_wire_tape::Annotation { token: 0, variant_offset: 0, variant_length: 1 }));
    assert(goose_wire_tape::finalize(owner, ws));
    assert(goose_wire_workspace::reset(ws));
    var out: u8[>..<] = [];
    assert(goose_wire_cbor::encode_append(goose_wire_tape::root(owner), out, ws, goose_wire_cbor::Options {}, goose_wire_model::Limits {}));
    assert(out == expected);
}
fn limits_and_cursors() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_tape::DocumentOwner {};
    let consumed, ok = goose_wire_cbor::decode_next([0x00, 0x01], owner, ws, goose_wire_model::Limits {});
    assert(ok && consumed == 1 && ws.accounting.input_bytes == 1);
    assert(goose_wire_workspace::reset(ws));
    var limits = goose_wire_model::Limits {};
    limits.depth = 1;
    assert(!goose_wire_cbor::parse_document([0x81, 0x80], owner, ws, limits));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws));
    limits = goose_wire_model::Limits {};
    limits.string_bytes = 1;
    assert(!goose_wire_cbor::parse_document([0x7F, 0x61, 0x61, 0x61, 0x62, 0xFF], owner, ws, limits));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws));
    limits = goose_wire_model::Limits {};
    limits.members = 0;
    assert(!goose_wire_cbor::parse_document([0xA1, 0x00, 0x00], owner, ws, limits));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws));
    limits = goose_wire_model::Limits {};
    limits.work = 1;
    assert(!goose_wire_cbor::parse_document([0x00], owner, ws, limits));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws));
    limits = goose_wire_model::Limits {};
    limits.result_bytes = 31;
    assert(!goose_wire_cbor::parse_document([0x00], owner, ws, limits));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws));
    limits = goose_wire_model::Limits {};
    limits.input_bytes = 0;
    assert(!goose_wire_cbor::parse_document([0x00], owner, ws, limits));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws));
    limits = goose_wire_model::Limits {};
    limits.scratch_bytes = 1;
    assert(!goose_wire_cbor::parse_document([0x00], owner, ws, limits));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_cbor::parse_document([0x82, 0x00, 0x01], owner, ws, goose_wire_model::Limits {}));
    assert(goose_wire_workspace::reset(ws));
    limits = goose_wire_model::Limits {};
    limits.output_bytes = 2;
    var output: u8[>..<] = [0xAA];
    assert(!goose_wire_cbor::encode_append(goose_wire_tape::root(owner), output, ws, goose_wire_cbor::Options {}, limits));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && output.len == 1 && output[0] == 0xAA);
    assert(goose_wire_workspace::reset(ws));
    limits = goose_wire_model::Limits {};
    limits.depth = 0;
    assert(goose_wire_cbor::parse_document([0x00], owner, ws, limits));
    assert(goose_wire_workspace::reset(ws));
    output.resize(0, 0);
    assert(goose_wire_cbor::encode_append(goose_wire_tape::root(owner), output, ws, goose_wire_cbor::Options {}, limits));
    assert(output.len == 1 && output[0] == 0);
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_cbor::parse_document([0xA2, 0xF9, 0, 0, 0, 0xF9, 0x80, 0, 1], owner, ws, goose_wire_model::Limits {}));
    assert(ws.error.category == goose_wire_error::Category.DuplicateField && ws.error.offset == 5 && ws.error.has_token);
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_cbor::parse_document([0x63, 0x61, 0x62, 0x80], owner, ws, goose_wire_model::Limits {}));
    assert(ws.error.category == goose_wire_error::Category.InvalidText && ws.error.offset == 3);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, goose_wire_model::Limits {}, 0));
    assert(goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Model, 0));
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::MAP, next: 5, c: 2 }));
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::NONE, next: 2 }));
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::U8, next: 3, a: 0 }));
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::UNIT, next: 4 }));
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::U8, next: 5, a: 1 }));
    assert(goose_wire_tape::finalize(owner, ws));
    assert(goose_wire_workspace::reset(ws));
    output.resize(0, 0);
    assert(!goose_wire_cbor::encode_append(goose_wire_tape::root(owner), output, ws, goose_wire_cbor::Options {}, goose_wire_model::Limits {}));
    assert(ws.error.category == goose_wire_error::Category.DuplicateField && output.len == 0);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, goose_wire_model::Limits {}, 0));
    assert(goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Model, 0));
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::VARIANT_UNIT, next: 1 }));
    assert(goose_wire_tape::finalize(owner, ws));
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_cbor::encode_append(goose_wire_tape::root(owner), output, ws, goose_wire_cbor::Options {}, goose_wire_model::Limits {}));
    assert(ws.error.category == goose_wire_error::Category.APIState && output.len == 0);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, goose_wire_model::Limits {}, 0));
    assert(goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Model, 0));
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::SEQUENCE, next: 2, c: 1 }));
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::VARIANT_UNIT, next: 2 }));
    assert(goose_wire_tape::finalize(owner, ws) && goose_wire_workspace::reset(ws));
    var failed_graph = goose_wire_cbor::Output {};
    assert(!goose_wire_cbor::prepare_output(goose_wire_tape::root(owner), failed_graph, ws, goose_wire_cbor::Options {}, ws.limits));
    assert(ws.error.category == goose_wire_error::Category.APIState && !failed_graph.published);
    assert(ws.accounting.retained_tokens == 0 && ws.accounting.scratch_bytes == 0);
}
fn main() {
    appendix_c();
    major_types();
    invalid_input();
    floating_point();
    structural_keys();
    bignums();
    model_mappings();
    variants(goose_wire_model::VARIANT_UNIT, [], [0x61, 0x56]);
    variants(goose_wire_model::VARIANT_NEWTYPE, [goose_wire_model::Token { kind: goose_wire_model::U8, next: 2, a: 7 }], [0xA1, 0x61, 0x56, 0x07]);
    variants(goose_wire_model::VARIANT_TUPLE, [goose_wire_model::Token { kind: goose_wire_model::U8, next: 2, a: 7 }], [0xA1, 0x61, 0x56, 0x81, 0x07]);
    variants(goose_wire_model::VARIANT_STRUCT, [goose_wire_model::Token { kind: goose_wire_model::TEXT, next: 2, a: 1, b: 1 },
                                        goose_wire_model::Token { kind: goose_wire_model::U8, next: 3, a: 7 }], [0xA1, 0x61, 0x56, 0xA1, 0x61, 0x78, 0x07]);
    limits_and_cursors();
    print("CBOR exact fixtures, key equivalence, deterministic output and model mappings passed");
}
