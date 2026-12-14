import std;
import model;
import error;
import workspace;
import tape;
import msgpack;

// Exact bytes from MessagePack spec.md marker tables and timestamp pseudocode.
fn fixture(input: const u8[:], expected: const u8[:]) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_msgpack::parse_document(input, owner, ws, goose_wire_msgpack::Options {}));
    assert(owner.domain == goose_wire_model::Domain.Wire && owner.published);
    assert(ws.state == goose_wire_model::State.Complete);
    for token in owner.tokens {
        if token.kind >= goose_wire_model::I8 && token.kind <= goose_wire_model::I64 {
            assert(token.b == (if token.a >> 63 != 0 { 0xFFFFFFFFFFFFFFFF } else { 0 as u64 }));
        }
    }
    assert(goose_wire_workspace::reset(ws));
    var output: u8[>..<] = [];
    assert(goose_wire_msgpack::write_document(goose_wire_tape::root(owner), output, ws, goose_wire_msgpack::Options {}));
    assert(output == expected);
}
fn malformed(input: const u8[:], category: goose_wire_error::Category, offset: u64) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_tape::DocumentOwner {};
    assert(!goose_wire_msgpack::parse_document(input, owner, ws, goose_wire_msgpack::Options {}));
    assert(ws.error.category == category && ws.error.offset == offset);
    assert(!owner.published);
}
fn header(kind: u8, count: u64, expected: const u8[:]) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    ws.limits.string_bytes = 0xFFFFFFFF;
    ws.limits.elements = 0xFFFFFFFF;
    ws.limits.members = 0xFFFFFFFF;
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.MessagePack, ws.limits, 0));
    var out: u8[>..<] = [];
    assert(goose_wire_msgpack::header(out, kind, count, ws));
    assert(out == expected);
}
fn scalar(kind: u8, bits: u64, expected: const u8[:]) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, ws.limits, 0));
    assert(goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Model, 0));
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: kind, next: 1, a: bits }));
    assert(goose_wire_tape::finalize(owner, ws));
    assert(goose_wire_workspace::reset(ws));
    var output: u8[>..<] = [];
    assert(goose_wire_msgpack::write_document(goose_wire_tape::root(owner), output, ws, goose_wire_msgpack::Options {}));
    assert(output == expected);
}
fn main() {
    fixture([0xC0], [0xC0]);
    fixture([0xC2], [0xC2]);
    fixture([0xC3], [0xC3]);
    fixture([0], [0]);
    fixture([127], [127]);
    fixture([0xCC,128], [0xCC,128]);
    fixture([0xCC,255], [0xCC,255]);
    fixture([0xCD,1,0], [0xCD,1,0]);
    fixture([0xCD,255,255], [0xCD,255,255]);
    fixture([0xCE,0,1,0,0], [0xCE,0,1,0,0]);
    fixture([0xCE,255,255,255,255], [0xCE,255,255,255,255]);
    fixture([0xCF,0,0,0,1,0,0,0,0], [0xCF,0,0,0,1,0,0,0,0]);
    fixture([0xCF,255,255,255,255,255,255,255,255], [0xCF,255,255,255,255,255,255,255,255]);
    fixture([0xFF], [0xFF]);
    fixture([0xE0], [0xE0]);
    fixture([0xD0,0xDF], [0xD0,0xDF]);
    fixture([0xD0,0x80], [0xD0,0x80]);
    fixture([0xD1,0xFF,0x7F], [0xD1,0xFF,0x7F]);
    fixture([0xD1,0x80,0], [0xD1,0x80,0]);
    fixture([0xD2,0xFF,0xFF,0x7F,0xFF], [0xD2,0xFF,0xFF,0x7F,0xFF]);
    fixture([0xD2,0x80,0,0,0], [0xD2,0x80,0,0,0]);
    fixture([0xD3,0xFF,0xFF,0xFF,0xFF,0x7F,0xFF,0xFF,0xFF], [0xD3,0xFF,0xFF,0xFF,0xFF,0x7F,0xFF,0xFF,0xFF]);
    fixture([0xD3,0x80,0,0,0,0,0,0,0], [0xD3,0x80,0,0,0,0,0,0,0]);
    fixture([0xD3,0,0,0,0,0,0,0,1], [1]);
    fixture([0xD0,0xFF], [0xFF]);
    fixture([0xA0], [0xA0]);
    fixture([0xA3,0xE2,0x82,0xAC], [0xA3,0xE2,0x82,0xAC]);
    fixture([0xD9,1,0x61], [0xA1,0x61]);
    fixture([0xDA,0,1,0x61], [0xA1,0x61]);
    fixture([0xDB,0,0,0,1,0x61], [0xA1,0x61]);
    fixture([0xC4,2,0xC0,0xFF], [0xC4,2,0xC0,0xFF]);
    fixture([0xC5,0,1,0xFF], [0xC4,1,0xFF]);
    fixture([0xC6,0,0,0,1,0xFF], [0xC4,1,0xFF]);
    fixture([0xCA,0x80,0,0,0], [0xCA,0x80,0,0,0]);
    fixture([0xCA,0x7F,0x80,0,1], [0xCA,0x7F,0x80,0,1]);
    fixture([0xCB,0xFF,0xF0,0,0,0,0,0,1], [0xCB,0xFF,0xF0,0,0,0,0,0,1]);
    fixture([0x92,1,0x81,0xA1,0x61,0xC0], [0x92,1,0x81,0xA1,0x61,0xC0]);
    fixture([0xDC,0,1,0xC0], [0x91,0xC0]);
    fixture([0xDD,0,0,0,0], [0x90]);
    fixture([0xDE,0,1,0,1], [0x81,0,1]);
    fixture([0xDF,0,0,0,0], [0x80]);
    fixture([0xD4,0x80,0xFF], [0xD4,0x80,0xFF]);
    fixture([0xD5,127,1,2], [0xD5,127,1,2]);
    fixture([0xD6,0,1,2,3,4], [0xD6,0,1,2,3,4]);
    fixture([0xD7,0,1,2,3,4,5,6,7,8], [0xD7,0,1,2,3,4,5,6,7,8]);
    fixture([0xD8,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0], [0xD8,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0]);
    fixture([0xC7,0,0xFE], [0xC7,0,0xFE]);
    fixture([0xC8,0,1,1,42], [0xD4,1,42]);
    fixture([0xC9,0,0,0,2,1,42,43], [0xD5,1,42,43]);
    // Timestamp -1 seconds uses signed seconds only in the 96-bit form.
    fixture([0xC7,12,255,0,0,0,1,255,255,255,255,255,255,255,255], [0xC7,12,255,0,0,0,1,255,255,255,255,255,255,255,255]);
    fixture([0xD6,255,0,0,0,0], [0xD6,255,0,0,0,0]);
    fixture([0xD7,255,0,0,0,0,0,0,0,1], [0xD6,255,0,0,0,1]);
    fixture([0xC7,12,255,0,0,0,0,0,0,0,0,0,0,0,1], [0xD6,255,0,0,0,1]);
    fixture([0xD7,255,0,0,0,4,0,0,0,1], [0xD7,255,0,0,0,4,0,0,0,1]);
    malformed([0xC1], goose_wire_error::Category.Syntax, 0);
    malformed([], goose_wire_error::Category.UnexpectedEnd, 0);
    malformed([0,0], goose_wire_error::Category.Syntax, 1);
    malformed([0xD4,255,0], goose_wire_error::Category.InvalidLength, 0);
    malformed([0xC7,3,255], goose_wire_error::Category.InvalidLength, 0);
    malformed([0xD7,255,0xEE,0x6B,0x28,0,0,0,0,0], goose_wire_error::Category.Range, 2);
    malformed([0xC7,12,255,0x3B,0x9A,0xCA,0,0,0,0,0,0,0,0,0], goose_wire_error::Category.Range, 3);
    malformed([0xA1,0x80], goose_wire_error::Category.InvalidText, 1);
    malformed([0xA2,0xC0,0xAF], goose_wire_error::Category.InvalidText, 1);
    malformed([0xA3,0xED,0xA0,0x80], goose_wire_error::Category.InvalidText, 1);
    malformed([0xA4,0xF4,0x90,0x80,0x80], goose_wire_error::Category.InvalidText, 1);
    malformed([0xD9,2,0xC2], goose_wire_error::Category.UnexpectedEnd, 3);
    malformed([0xCC], goose_wire_error::Category.UnexpectedEnd, 1);
    malformed([0xCD,0], goose_wire_error::Category.UnexpectedEnd, 2);
    malformed([0xCE,0,0,0], goose_wire_error::Category.UnexpectedEnd, 4);
    malformed([0xCF,0,0,0,0,0,0,0], goose_wire_error::Category.UnexpectedEnd, 8);
    malformed([0xCA,0], goose_wire_error::Category.UnexpectedEnd, 2);
    malformed([0xCB,0], goose_wire_error::Category.UnexpectedEnd, 2);
    malformed([0xC4], goose_wire_error::Category.UnexpectedEnd, 1);
    malformed([0xC5,0], goose_wire_error::Category.UnexpectedEnd, 2);
    malformed([0xC6,0,0,0], goose_wire_error::Category.UnexpectedEnd, 4);
    malformed([0xC7,1], goose_wire_error::Category.UnexpectedEnd, 2);
    malformed([0xC8,0], goose_wire_error::Category.UnexpectedEnd, 2);
    malformed([0xC9,0,0,0], goose_wire_error::Category.UnexpectedEnd, 4);
    malformed([0xD4,1], goose_wire_error::Category.UnexpectedEnd, 2);
    malformed([0xDA,0], goose_wire_error::Category.UnexpectedEnd, 2);
    malformed([0xDB,0,0,0], goose_wire_error::Category.UnexpectedEnd, 4);
    malformed([0xDC,0], goose_wire_error::Category.UnexpectedEnd, 2);
    malformed([0xDD,0,0,0], goose_wire_error::Category.UnexpectedEnd, 4);
    malformed([0xDE,0], goose_wire_error::Category.UnexpectedEnd, 2);
    malformed([0xDF,0,0,0], goose_wire_error::Category.UnexpectedEnd, 4);
    malformed([0x91], goose_wire_error::Category.UnexpectedEnd, 1);
    malformed([0x81,0], goose_wire_error::Category.UnexpectedEnd, 2);
    malformed([0x82,0,0,0xD0,0,1], goose_wire_error::Category.DuplicateField, 3);
    malformed([0x82,0xCA,0,0,0,0,0,0xCB,0x80,0,0,0,0,0,0,0,1], goose_wire_error::Category.DuplicateField, 7);
    malformed([0x82,0xCA,0x7F,0xC0,0,0,0,0xCB,0x7F,0xF8,0,0,0,0,0,0,1], goose_wire_error::Category.DuplicateField, 7);
    malformed([0x82,0x91,1,0,0x91,0xCC,1,1], goose_wire_error::Category.DuplicateField, 4);
    malformed([0x82,0x82,1,2,3,4,0,0x82,3,4,1,2,1], goose_wire_error::Category.DuplicateField, 7);
    malformed([0x82,0xD4,0x80,1,0,0xD4,0x80,1,1], goose_wire_error::Category.DuplicateField, 5);
    // Integer and float are distinct; bytes and text are distinct; extension
    // signed code participates; NaN payload distinctions remain observable.
    fixture([0x82,0,0,0xCA,0,0,0,0,1], [0x82,0,0,0xCA,0,0,0,0,1]);
    fixture([0x82,0xA0,0,0xC4,0,1], [0x82,0xA0,0,0xC4,0,1]);
    fixture([0x82,0xD4,0x80,1,0,0xD4,0x81,1,1], [0x82,0xD4,0x80,1,0,0xD4,0x81,1,1]);
    header(goose_wire_model::TEXT, 31, [0xBF]);
    header(goose_wire_model::TEXT, 32, [0xD9,32]);
    header(goose_wire_model::TEXT, 255, [0xD9,255]);
    header(goose_wire_model::TEXT, 256, [0xDA,1,0]);
    header(goose_wire_model::TEXT, 65535, [0xDA,255,255]);
    header(goose_wire_model::TEXT, 65536, [0xDB,0,1,0,0]);
    header(goose_wire_model::TEXT, 0xFFFFFFFF, [0xDB,255,255,255,255]);
    header(goose_wire_model::BYTES, 0, [0xC4,0]);
    header(goose_wire_model::BYTES, 255, [0xC4,255]);
    header(goose_wire_model::BYTES, 256, [0xC5,1,0]);
    header(goose_wire_model::BYTES, 65535, [0xC5,255,255]);
    header(goose_wire_model::BYTES, 65536, [0xC6,0,1,0,0]);
    header(goose_wire_model::BYTES, 0xFFFFFFFF, [0xC6,255,255,255,255]);
    header(goose_wire_model::SEQUENCE, 15, [0x9F]);
    header(goose_wire_model::SEQUENCE, 16, [0xDC,0,16]);
    header(goose_wire_model::SEQUENCE, 65535, [0xDC,255,255]);
    header(goose_wire_model::SEQUENCE, 65536, [0xDD,0,1,0,0]);
    header(goose_wire_model::SEQUENCE, 0xFFFFFFFF, [0xDD,255,255,255,255]);
    header(goose_wire_model::MAP, 15, [0x8F]);
    header(goose_wire_model::MAP, 16, [0xDE,0,16]);
    header(goose_wire_model::MAP, 65535, [0xDE,255,255]);
    header(goose_wire_model::MAP, 65536, [0xDF,0,1,0,0]);
    header(goose_wire_model::MAP, 0xFFFFFFFF, [0xDF,255,255,255,255]);
    header(goose_wire_model::EXTENSION, 0, [0xC7,0]);
    header(goose_wire_model::EXTENSION, 1, [0xD4]);
    header(goose_wire_model::EXTENSION, 2, [0xD5]);
    header(goose_wire_model::EXTENSION, 4, [0xD6]);
    header(goose_wire_model::EXTENSION, 8, [0xD7]);
    header(goose_wire_model::EXTENSION, 16, [0xD8]);
    header(goose_wire_model::EXTENSION, 17, [0xC7,17]);
    header(goose_wire_model::EXTENSION, 255, [0xC7,255]);
    header(goose_wire_model::EXTENSION, 256, [0xC8,1,0]);
    header(goose_wire_model::EXTENSION, 65535, [0xC8,255,255]);
    header(goose_wire_model::EXTENSION, 65536, [0xC9,0,1,0,0]);
    header(goose_wire_model::EXTENSION, 0xFFFFFFFF, [0xC9,255,255,255,255]);
    malformed([0xDB,255,255,255,255], goose_wire_error::Category.LimitExceeded, 0);
    malformed([0xC6,255,255,255,255], goose_wire_error::Category.LimitExceeded, 0);
    malformed([0xC9,255,255,255,255], goose_wire_error::Category.LimitExceeded, 0);
    malformed([0xDD,255,255,255,255], goose_wire_error::Category.LimitExceeded, 0);
    malformed([0xDF,255,255,255,255], goose_wire_error::Category.LimitExceeded, 0);
    malformed([0xA3,0x61,0x80,0x61], goose_wire_error::Category.InvalidText, 2);
    malformed([0x82,0xCA,0x3F,0x80,0,0,0,0xCB,0x3F,0xF0,0,0,0,0,0,0,1], goose_wire_error::Category.DuplicateField, 7);
    scalar(goose_wire_model::CHAR, 0x1F642, [0xA4,0xF0,0x9F,0x99,0x82]);
    scalar(goose_wire_model::NONE, 0, [0xC0]);
    scalar(goose_wire_model::UNIT, 0, [0xC0]);
    scalar(goose_wire_model::UNIT_STRUCT, 0, [0x90]);
    model_profiles();
    limits_and_cursor();
    variant_fixture(goose_wire_model::VARIANT_UNIT, true, [0xA1,0x56]);
    variant_fixture(goose_wire_model::VARIANT_NEWTYPE, true, [0x81,0xA1,0x56,3]);
    variant_fixture(goose_wire_model::VARIANT_STRUCT, true, [0x81,0xA1,0x56,0x81,0xA1,0x78,3]);
    variant_fixture(goose_wire_model::VARIANT_STRUCT, false, [0x81,0xA1,0x56,0x91,3]);
    observations_and_normalization();
    projected_keys();
    compound_key_budget();
    print("MessagePack exact wire, boundary, semantic-key, timestamp and model fixtures passed");
}
fn model_profiles() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, ws.limits, 0));
    assert(goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Model, 0));
    assert(goose_wire_tape::append_bytes(owner, ws, "x", 0));
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::STRUCT, next: 4, c: 1 }));
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::TEXT, next: 2, a: 0, b: 1 }));
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::SOME, next: 4, c: 1 }));
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::U32, next: 4, a: 7 }));
    assert(goose_wire_tape::finalize(owner, ws));
    assert(goose_wire_workspace::reset(ws));
    var named: u8[>..<] = [];
    assert(goose_wire_msgpack::write_document(goose_wire_tape::root(owner), named, ws, goose_wire_msgpack::Options {}));
    assert(named == "\x81\xA1\x78\x07");
    assert(goose_wire_workspace::reset(ws));
    var positional: u8[>..<] = [];
    assert(goose_wire_msgpack::write_document(goose_wire_tape::root(owner), positional, ws, goose_wire_msgpack::Options { named_structs: false }));
    assert(positional == "\x91\x07");
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, ws.limits, 0));
    assert(goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Model, 0));
    assert(goose_wire_tape::append_bytes(owner, ws, "V", 0));
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::VARIANT_TUPLE, next: 2, c: 1 }));
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::U8, next: 2, a: 3 }));
    assert(goose_wire_tape::annotate(owner, ws, goose_wire_tape::Annotation { token: 0, variant_offset: 0, variant_length: 1 }));
    assert(goose_wire_tape::finalize(owner, ws));
    assert(goose_wire_workspace::reset(ws));
    var variant: u8[>..<] = [];
    assert(goose_wire_msgpack::write_document(goose_wire_tape::root(owner), variant, ws, goose_wire_msgpack::Options {}));
    assert(variant == "\x81\xA1\x56\x91\x03");
}
fn limits_and_cursor() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_tape::DocumentOwner {};
    var cursor: u64 = 0;
    assert(goose_wire_msgpack::parse_next([1,2], cursor, owner, ws, goose_wire_msgpack::Options {}));
    assert(cursor == 1 && owner.tokens[0].a == 1);
    assert(ws.accounting.input_bytes == 1);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_msgpack::parse_next([1,2], cursor, owner, ws, goose_wire_msgpack::Options {}));
    assert(cursor == 2 && owner.tokens[0].a == 2);
    assert(ws.accounting.input_bytes == 1);
    assert(goose_wire_workspace::reset(ws));
    ws.limits.depth = 1;
    assert(!goose_wire_msgpack::parse_document([0x91,0x90], owner, ws, goose_wire_msgpack::Options {}));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.error.offset == 1);
    assert(goose_wire_workspace::reset(ws));
    ws.limits = goose_wire_model::Limits {};
    ws.limits.members = 0;
    assert(!goose_wire_msgpack::parse_document([0x81,0,0], owner, ws, goose_wire_msgpack::Options {}));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws));
    ws.limits = goose_wire_model::Limits {};
    ws.limits.string_bytes = 1;
    assert(!goose_wire_msgpack::parse_document([0xA2,0x61,0x62], owner, ws, goose_wire_msgpack::Options {}));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws));
    ws.limits = goose_wire_model::Limits {};
    ws.limits.scratch_bytes = 12;
    assert(!goose_wire_msgpack::parse_document([0], owner, ws, goose_wire_msgpack::Options {}));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws));
    ws.limits = goose_wire_model::Limits {};
    ws.limits.result_bytes = 31;
    assert(!goose_wire_msgpack::parse_document([0], owner, ws, goose_wire_msgpack::Options {}));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws));
    ws.limits = goose_wire_model::Limits {};
    assert(goose_wire_msgpack::parse_document([0xA1,0x61], owner, ws, goose_wire_msgpack::Options {}));
    assert(goose_wire_workspace::reset(ws));
    ws.limits.output_bytes = 1;
    var output: u8[>..<] = [42];
    assert(!goose_wire_msgpack::write_document(goose_wire_tape::root(owner), output, ws, goose_wire_msgpack::Options {}));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && output == "\x2A");
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, goose_wire_model::Limits {}, 0));
    assert(goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Model, 0));
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::U128, next: 1, a: 1 }));
    assert(goose_wire_tape::finalize(owner, ws));
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_msgpack::write_document(goose_wire_tape::root(owner), output, ws, goose_wire_msgpack::Options {}));
    assert(ws.error.category == goose_wire_error::Category.UnsupportedCapability && output == "\x2A");
}
fn variant_fixture(kind: u8, named: bool, expected: const u8[:]) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, ws.limits, 0));
    assert(goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Model, 0));
    assert(goose_wire_tape::append_bytes(owner, ws, "Vx", 0));
    let unit = kind == goose_wire_model::VARIANT_UNIT;
    let fields = kind == goose_wire_model::VARIANT_STRUCT;
    let end: u32 = if unit { 1 } else if fields { 3 } else { 2 };
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: kind, next: end, c: if unit { 0 } else { 1 } }));
    if fields {
        assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::TEXT, next: 2, a: 1, b: 1 }));
    }
    if !unit {
        assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::U8, next: end, a: 3 }));
    }
    assert(goose_wire_tape::annotate(owner, ws, goose_wire_tape::Annotation { token: 0, variant_length: 1 }));
    assert(goose_wire_tape::finalize(owner, ws));
    assert(goose_wire_workspace::reset(ws));
    var output: u8[>..<] = [];
    assert(goose_wire_msgpack::write_document(goose_wire_tape::root(owner), output, ws, goose_wire_msgpack::Options { named_structs: named }));
    assert(output == expected);
}
fn model_map(tokens: const goose_wire_model::Token[:], names: const u8[:], annotations: const goose_wire_tape::Annotation[:],
             named: bool, expected: const u8[:]) {
    var owner = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, ws.limits, 0));
    assert(goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Model, 0));
    assert(goose_wire_tape::append_bytes(owner, ws, names, 0));
    for token in tokens { assert(goose_wire_tape::append(owner, ws, token)); }
    for name in annotations { assert(goose_wire_tape::annotate(owner, ws, name)); }
    assert(goose_wire_tape::finalize(owner, ws));
    assert(goose_wire_workspace::reset(ws));
    let options = goose_wire_msgpack::Options { named_structs: named };
    var output: u8[>..<] = [42];
    let ok = goose_wire_msgpack::write_document(goose_wire_tape::root(owner), output, ws, options);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.retained_tokens == 0);
    if expected.len == 0 {
        assert(!ok && output == "\x2A" && ws.accounting.output_bytes == 0);
        assert(ws.error.category == goose_wire_error::Category.DuplicateField && ws.error.stage == goose_wire_error::Stage.Normalization);
        assert(ws.error.has_token && ws.error.token < tokens.len);
    } else {
        assert(ok && output[1..] == expected);
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_msgpack::parse_document(output[1..], owner, ws, options));
        assert(owner.tokens[0].kind == goose_wire_model::MAP && owner.tokens[0].c == 2);
    }
}
fn projected_keys() {
    model_map([
        goose_wire_model::Token { kind: goose_wire_model::MAP, next: 6, c: 2 },
        goose_wire_model::Token { kind: goose_wire_model::NONE, next: 2 },
        goose_wire_model::Token { kind: goose_wire_model::U8, next: 3 },
        goose_wire_model::Token { kind: goose_wire_model::SOME, next: 5, c: 1 },
        goose_wire_model::Token { kind: goose_wire_model::UNIT, next: 5 },
        goose_wire_model::Token { kind: goose_wire_model::U8, next: 6, a: 1 }
    ], "", [], true, "");
    model_map([
        goose_wire_model::Token { kind: goose_wire_model::MAP, next: 5, c: 2 },
        goose_wire_model::Token { kind: goose_wire_model::CHAR, next: 2, a: 0x20AC },
        goose_wire_model::Token { kind: goose_wire_model::U8, next: 3 },
        goose_wire_model::Token { kind: goose_wire_model::TEXT, next: 4, b: 3 },
        goose_wire_model::Token { kind: goose_wire_model::U8, next: 5, a: 1 }
    ], "\xE2\x82\xAC", [], true, "");
    model_map([
        goose_wire_model::Token { kind: goose_wire_model::MAP, next: 5, c: 2 },
        goose_wire_model::Token { kind: goose_wire_model::UNIT_STRUCT, next: 2, a: 1 },
        goose_wire_model::Token { kind: goose_wire_model::U8, next: 3 },
        goose_wire_model::Token { kind: goose_wire_model::TUPLE, next: 4 },
        goose_wire_model::Token { kind: goose_wire_model::U8, next: 5, a: 1 }
    ], "", [], true, "");
    let variants = [
        goose_wire_model::Token { kind: goose_wire_model::MAP, next: 7, c: 2 },
        goose_wire_model::Token { kind: goose_wire_model::VARIANT_NEWTYPE, next: 3, c: 1 },
        goose_wire_model::Token { kind: goose_wire_model::U8, next: 3, a: 7 },
        goose_wire_model::Token { kind: goose_wire_model::U8, next: 4 },
        goose_wire_model::Token { kind: goose_wire_model::VARIANT_NEWTYPE, next: 6, a: 1, c: 1 },
        goose_wire_model::Token { kind: goose_wire_model::U8, next: 6, a: 7 },
        goose_wire_model::Token { kind: goose_wire_model::U8, next: 7, a: 1 }
    ];
    let names = [goose_wire_tape::Annotation { token: 1, variant_length: 1 },
                 goose_wire_tape::Annotation { token: 4, variant_offset: 1, variant_length: 1 }];
    model_map(variants, "AB", names, true, "\x82\x81\xA1A\x07\x00\x81\xA1B\x07\x01");
    model_map(variants, "AA", names, true, "");
    model_map([
        goose_wire_model::Token { kind: goose_wire_model::MAP, next: 8, c: 2 },
        goose_wire_model::Token { kind: goose_wire_model::VARIANT_NEWTYPE, next: 3, c: 1 },
        goose_wire_model::Token { kind: goose_wire_model::U8, next: 3, a: 7 },
        goose_wire_model::Token { kind: goose_wire_model::U8, next: 4 },
        goose_wire_model::Token { kind: goose_wire_model::MAP, next: 7, c: 1 },
        goose_wire_model::Token { kind: goose_wire_model::TEXT, next: 6, b: 1 },
        goose_wire_model::Token { kind: goose_wire_model::U8, next: 7, a: 7 },
        goose_wire_model::Token { kind: goose_wire_model::U8, next: 8, a: 1 }
    ], "A", names[..1], true, "");
    let positional = [
        goose_wire_model::Token { kind: goose_wire_model::MAP, next: 9, c: 2 },
        goose_wire_model::Token { kind: goose_wire_model::STRUCT, next: 5, c: 1 },
        goose_wire_model::Token { kind: goose_wire_model::TEXT, next: 3, b: 1 },
        goose_wire_model::Token { kind: goose_wire_model::NEWTYPE, next: 5, c: 1 },
        goose_wire_model::Token { kind: goose_wire_model::U8, next: 5, a: 7 },
        goose_wire_model::Token { kind: goose_wire_model::U8, next: 6 },
        goose_wire_model::Token { kind: goose_wire_model::SEQUENCE, next: 8, c: 1 },
        goose_wire_model::Token { kind: goose_wire_model::U8, next: 8, a: 7 },
        goose_wire_model::Token { kind: goose_wire_model::U8, next: 9, a: 1 }
    ];
    model_map(positional, "x", [], true, "\x82\x81\xA1x\x07\x00\x91\x07\x01");
    model_map(positional, "x", [], false, "");
}
fn compound_key_budget() {
    // Reversed pairs are the same key. All-pairs scans exceed this budget.
    var bytes: u8[>..<] = [0x82];
    for reverse in [false, true] {
        bytes.append("\xDE\x00\x80");
        for i in 0..128 {
            bytes.push((if reverse { 127 - i } else { i }) as u8);
            bytes.push(0);
        }
        bytes.push(0);
    }
    var owner = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    ws.limits.key_work = 5000;
    assert(!goose_wire_msgpack::parse_document(bytes, owner, ws, goose_wire_msgpack::Options {}));
    assert(ws.error.category == goose_wire_error::Category.DuplicateField && ws.error.offset == 261);
    assert(goose_wire_workspace::reset(ws));
    // Power-of-two counts should not degenerate into collision chains. The
    // values share a payload much larger than the whole key work budget.
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, ws.limits, 0));
    assert(goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Model, 0));
    var payload: u8[>..<] = [];
    payload.resize(2048, 42);
    assert(goose_wire_tape::append_bytes(owner, ws, payload, 0));
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::MAP, next: 513, c: 256 }));
    for i: u32 in 0..256 {
        assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::U8, next: 2 * i + 2, a: i }));
        assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: goose_wire_model::BYTES, next: 2 * i + 3, b: 2048 }));
    }
    assert(goose_wire_tape::finalize(owner, ws));
    var output: u8[>..<] = [];
    for limit in [16 as u64, 1600] {
        assert(goose_wire_workspace::reset(ws));
        ws.limits.key_work = limit;
        ws.limits.scratch_bytes = 14000;
        let ok = goose_wire_msgpack::write_document(goose_wire_tape::root(owner), output, ws, goose_wire_msgpack::Options {});
        if limit == 16 {
            assert(!ok && ws.error.category == goose_wire_error::Category.LimitExceeded && output.len == 0);
        } else {
            assert(ok && output[..3] == "\xDE\x01\x00" && output.len == 3 + 384 + 256 * 2051);
        }
        assert(ws.accounting.scratch_bytes == 0 && ws.accounting.retained_tokens == 0);
    }
}
fn observations_and_normalization() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_msgpack::parse_document([0xCA,0x7F,0x80,0,1], owner, ws, goose_wire_msgpack::Options {}));
    assert(owner.tokens[0].kind == goose_wire_model::F32 && owner.tokens[0].a == 0x7F800001);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_msgpack::parse_document([0xD4,0x80,42], owner, ws, goose_wire_msgpack::Options {}));
    let code, code_ok = goose_wire_msgpack::extension_code(goose_wire_tape::root(owner), ws);
    assert(code_ok && code == -128 && owner.bytes == "\x2A");
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_msgpack::parse_document([0xC7,12,255,0,0,0,1,255,255,255,255,255,255,255,255], owner, ws, goose_wire_msgpack::Options {}));
    let time, time_ok = goose_wire_msgpack::read_timestamp(goose_wire_tape::root(owner), ws);
    assert(time_ok && time.seconds == -1 && time.nanoseconds == 1);
    assert(goose_wire_workspace::reset(ws));
    // Raw timestamp payloads are distinct input extension keys, but shortest
    // timestamp output would collapse them: fail rather than emit duplicates.
    assert(goose_wire_msgpack::parse_document([0x82,0xD6,255,0,0,0,1,0,0xD7,255,0,0,0,0,0,0,0,1,1], owner, ws, goose_wire_msgpack::Options {}));
    assert(goose_wire_workspace::reset(ws));
    var output: u8[>..<] = [42];
    assert(!goose_wire_msgpack::write_document(goose_wire_tape::root(owner), output, ws, goose_wire_msgpack::Options {}));
    assert(ws.error.category == goose_wire_error::Category.DuplicateField && output == "\x2A");
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.MessagePack, ws.limits, 0));
    output.resize(0, 0);
    assert(goose_wire_msgpack::write_timestamp(output, goose_wire_msgpack::Timestamp { 0x100000000, 0 }, ws));
    assert(output == "\xD7\xFF\x00\x00\x00\x01\x00\x00\x00\x00");
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.MessagePack, ws.limits, 0));
    output.resize(0, 0);
    assert(goose_wire_msgpack::write_timestamp(output, goose_wire_msgpack::Timestamp { 0x400000000, 0 }, ws));
    assert(output == "\xC7\x0C\xFF\x00\x00\x00\x00\x00\x00\x00\x04\x00\x00\x00\x00");
}
