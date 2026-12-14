import std;
import model;
import error;
import workspace;
import encode;
import direct_binary;
import integer;

var hook_calls: u32 = 0;
fn hooked<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    hook_calls++;
    return goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U16, goose_wire_integer::from_u64(256));
}
fn scalar<P>(profile: P, kind: u8, a: u64, b: u64, expected: const u8[:]) {
    var encoder = goose_wire_direct_binary::Encoder<P> { profile: profile };
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::scalar(encoder, ws, kind, a, b));
    assert(goose_wire_encode::position(encoder) == 1);
    assert(goose_wire_encode::finish(encoder, ws));
    assert(encoder.output == expected);
    assert(ws.tokens.len == 0 && ws.accounting.tokens == 0);
    assert(ws.accounting.output_bytes == expected.len as u64);
    assert(ws.accounting.result_bytes == expected.len as u64);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.scratch_components.byte_spool == 0 &&
        ws.accounting.scratch_components.normalization_metadata == 0);
}
fn sequence<P>(profile: P, expected: const u8[:]) {
    var encoder = goose_wire_direct_binary::Encoder<P> { profile: profile };
    var ws = goose_wire_workspace::DecodeWorkspace {};
    hook_calls = 0;
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::SEQUENCE, false, 999, 0));
    assert(hooked(encoder, ws));
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::TUPLE, true, 2, 0));
    assert(goose_wire_encode::boolean(encoder, ws, true));
    assert(goose_wire_encode::text(encoder, ws, "x"));
    assert(goose_wire_encode::end_compound(encoder, ws));
    assert(goose_wire_encode::end_compound(encoder, ws));
    assert(goose_wire_encode::finish(encoder, ws));
    assert(encoder.output == expected && hook_calls == 1);
    assert(ws.accounting.model_tokens == 0 && ws.tokens.len == 0);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.scratch_components.byte_spool == 0 &&
        ws.accounting.scratch_components.normalization_metadata == 0);
    assert(ws.accounting.result_bytes == expected.len as u64 && ws.accounting.output_bytes == expected.len as u64);
}
fn byte_shapes<P>(profile: P, expected: const u8[:]) {
    var encoder = goose_wire_direct_binary::Encoder<P> { profile: profile };
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::TUPLE, true, 2, 0));
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::SEQUENCE, true, 2, 0));
    assert(goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U8, goose_wire_integer::from_u64(128)));
    assert(goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U8, goose_wire_integer::from_u64(255)));
    assert(goose_wire_encode::end_compound(encoder, ws));
    assert(goose_wire_encode::bytes(encoder, ws, [128,255]));
    assert(goose_wire_encode::end_compound(encoder, ws));
    assert(goose_wire_encode::finish(encoder, ws));
    assert(encoder.output == expected);
}
fn structure<P>(profile: P, expected: const u8[:]) {
    var encoder = goose_wire_direct_binary::Encoder<P> { profile: profile };
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::STRUCT, true, 1, 5));
    assert(goose_wire_encode::identity(encoder, ws, 0, "Record", ""));
    assert(goose_wire_encode::text(encoder, ws, "x"));
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::SOME, true, 1, 0));
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::NEWTYPE, true, 1, 8));
    assert(goose_wire_encode::identity(encoder, ws, 3, "Number", ""));
    assert(goose_wire_encode::signed(encoder, ws, goose_wire_model::I16, -2));
    assert(goose_wire_encode::end_compound(encoder, ws));
    assert(goose_wire_encode::end_compound(encoder, ws));
    let closed = goose_wire_encode::end_compound(encoder, ws);
    if !closed { print("direct struct: ", goose_wire_error::name(ws.error.category), ": ", ws.error.detail); }
    assert(closed);
    assert(goose_wire_encode::finish(encoder, ws));
    assert(encoder.output == expected && ws.accounting.model_tokens == 0);
}
fn variants<P>(profile: P, expected: const u8[:]) {
    var encoder = goose_wire_direct_binary::Encoder<P> { profile: profile };
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::TUPLE, true, 4, 0));
    let unit = goose_wire_encode::position(encoder);
    assert(goose_wire_encode::scalar(encoder, ws, goose_wire_model::VARIANT_UNIT, 2, 9));
    assert(goose_wire_encode::identity(encoder, ws, unit, "Event", "A"));
    let newtype = goose_wire_encode::position(encoder);
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::VARIANT_NEWTYPE, true, 1, 3));
    assert(goose_wire_encode::identity(encoder, ws, newtype, "Event", "B"));
    assert(goose_wire_encode::boolean(encoder, ws, true));
    assert(goose_wire_encode::end_compound(encoder, ws));
    let tuple = goose_wire_encode::position(encoder);
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::VARIANT_TUPLE, false, 0, 4));
    assert(goose_wire_encode::identity(encoder, ws, tuple, "Event", "C"));
    assert(goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U8, goose_wire_integer::from_u64(7)));
    assert(goose_wire_encode::end_compound(encoder, ws));
    let record = goose_wire_encode::position(encoder);
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::VARIANT_STRUCT, true, 1, 5));
    assert(goose_wire_encode::identity(encoder, ws, record, "Event", "D"));
    assert(goose_wire_encode::text(encoder, ws, "x"));
    assert(goose_wire_encode::none(encoder, ws));
    assert(goose_wire_encode::end_compound(encoder, ws));
    assert(goose_wire_encode::end_compound(encoder, ws));
    assert(goose_wire_encode::finish(encoder, ws));
    assert(encoder.output == expected);
}
fn duplicate_fields<P>(profile: P) {
    var encoder = goose_wire_direct_binary::Encoder<P> { profile: profile };
    var ws = goose_wire_workspace::DecodeWorkspace {};
    encoder.output.append([42]);
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::STRUCT, true, 2, 0));
    assert(goose_wire_encode::text(encoder, ws, "x"));
    assert(goose_wire_encode::unit(encoder, ws));
    assert(goose_wire_encode::text(encoder, ws, "x"));
    assert(goose_wire_encode::unit(encoder, ws));
    assert(!goose_wire_encode::end_compound(encoder, ws));
    assert(ws.error.category == goose_wire_error::Category.DuplicateField);
    assert(encoder.output == "\x2A");
}
fn duplicate_float<P>(profile: P) {
    var encoder = goose_wire_direct_binary::Encoder<P> { profile: profile };
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::MAP, true, 2, 0));
    assert(goose_wire_encode::scalar(encoder, ws, goose_wire_model::F32, 0, 0));
    assert(goose_wire_encode::unit(encoder, ws));
    assert(goose_wire_encode::scalar(encoder, ws, goose_wire_model::F64, 0x8000000000000000, 0));
    assert(goose_wire_encode::unit(encoder, ws));
    assert(!goose_wire_encode::end_compound(encoder, ws));
    assert(ws.error.category == goose_wire_error::Category.DuplicateField);
}
fn protocol<P>(profile: P) {
    var encoder = goose_wire_direct_binary::Encoder<P> { profile: profile };
    var ws = goose_wire_workspace::DecodeWorkspace {};
    encoder.output.append([42]);
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::MAP, false, 0, 0));
    assert(goose_wire_encode::text(encoder, ws, "x"));
    assert(!goose_wire_encode::end_compound(encoder, ws));
    assert(ws.error.category == goose_wire_error::Category.InvalidLength && encoder.output == "\x2A");
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::TUPLE, true, 1, 0));
    assert(goose_wire_encode::unit(encoder, ws));
    assert(!goose_wire_encode::unit(encoder, ws));
    assert(ws.error.category == goose_wire_error::Category.InvalidLength && encoder.output == "\x2A");
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::VARIANT_NEWTYPE, true, 1, 0));
    assert(!goose_wire_encode::unit(encoder, ws));
    assert(ws.error.category == goose_wire_error::Category.APIState && encoder.output == "\x2A");
    assert(goose_wire_workspace::reset(ws));
    var limits = goose_wire_model::Limits {};
    limits.result_bytes = 0;
    assert(goose_wire_encode::begin(encoder, ws, limits));
    assert(goose_wire_encode::boolean(encoder, ws, true));
    assert(!goose_wire_encode::finish(encoder, ws));
    assert(encoder.output == "\x2A" && ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws));
    // Measure the preparation work in a separate abandoned operation, then
    // select the failure budget before beginning the operation under test.
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::TUPLE, true, 2, 0));
    assert(goose_wire_encode::boolean(encoder, ws, true));
    assert(goose_wire_encode::boolean(encoder, ws, false));
    assert(goose_wire_encode::end_compound(encoder, ws));
    let preparation_work = ws.accounting.work;
    assert(!goose_wire_encode::abort(encoder, ws));
    assert(ws.error.category == goose_wire_error::Category.Cancelled);
    assert(goose_wire_workspace::reset(ws));
    limits = goose_wire_model::Limits {};
    limits.work = preparation_work + 4;
    assert(goose_wire_encode::begin(encoder, ws, limits));
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::TUPLE, true, 2, 0));
    assert(goose_wire_encode::boolean(encoder, ws, true));
    assert(goose_wire_encode::boolean(encoder, ws, false));
    assert(goose_wire_encode::end_compound(encoder, ws));
    // Exhaust traversal work after at least one scalar has been appended.
    assert(!goose_wire_encode::finish(encoder, ws));
    assert(encoder.output == "\x2A" && ws.error.category == goose_wire_error::Category.LimitExceeded);
}
fn mapping<P>(profile: P, expected: const u8[:]) {
    var encoder = goose_wire_direct_binary::Encoder<P> { profile: profile };
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var limits = goose_wire_model::Limits {};
    limits.result_bytes = expected.len as u64;
    assert(goose_wire_encode::begin(encoder, ws, limits));
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::MAP, false, 100, 0));
    assert(goose_wire_encode::text(encoder, ws, "x"));
    assert(goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U16, goose_wire_integer::from_u64(256)));
    assert(goose_wire_encode::end_compound(encoder, ws));
    assert(goose_wire_encode::finish(encoder, ws));
    assert(encoder.output == expected && ws.accounting.model_tokens == 0);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::boolean(encoder, ws, true));
    assert(goose_wire_encode::finish(encoder, ws));
    assert(encoder.output[..expected.len] == expected);
    assert(encoder.output.len == expected.len + 1);
}
fn compound_duplicates<P>(profile: P) {
    var encoder = goose_wire_direct_binary::Encoder<P> { profile: profile };
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::MAP, true, 2, 0));
    for i in 0..2 {
        assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::MAP, true, 2, 0));
        assert(goose_wire_encode::text(encoder, ws, if i == 0 { "a" } else { "b" }));
        assert(goose_wire_encode::boolean(encoder, ws, true));
        assert(goose_wire_encode::text(encoder, ws, if i == 0 { "b" } else { "a" }));
        assert(goose_wire_encode::boolean(encoder, ws, true));
        assert(goose_wire_encode::end_compound(encoder, ws));
        assert(goose_wire_encode::unit(encoder, ws));
    }
    assert(!goose_wire_encode::end_compound(encoder, ws));
    assert(ws.error.category == goose_wire_error::Category.DuplicateField);
}
fn unsupported_tag<P>(profile: P) {
    var encoder = goose_wire_direct_binary::Encoder<P> { profile: profile };
    var ws = goose_wire_workspace::DecodeWorkspace {};
    encoder.output.append("prefix");
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(!goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::TAG, true, 1, 42));
    assert(ws.error.category == goose_wire_error::Category.UnsupportedCapability && goose_wire_encode::position(encoder) == 0);
    assert(!goose_wire_encode::unit(encoder, ws) && !goose_wire_encode::finish(encoder, ws));
    assert(encoder.output == "prefix" && ws.accounting.output_bytes == 0);
}
fn supported_tag() {
    var encoder = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::CBOR> {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::TAG, true, 1, 42));
    assert(goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U8, goose_wire_integer::from_u64(7)));
    assert(goose_wire_encode::end_compound(encoder, ws) && goose_wire_encode::finish(encoder, ws));
    assert(encoder.output == "\xD8\x2A\x07");
}
fn main() {
    let cbor = goose_wire_direct_binary::CBOR {};
    let msgpack = goose_wire_direct_binary::MessagePack {};
    let positional = goose_wire_direct_binary::MessagePack { named_structs: false };
    let postcard = goose_wire_direct_binary::Postcard {};
    scalar(cbor, goose_wire_model::I8, 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF, [0x20]);
    scalar(cbor, goose_wire_model::I16, 0xFFFFFFFFFFFFFEFF, 0xFFFFFFFFFFFFFFFF, [0x39,1,0]);
    scalar(cbor, goose_wire_model::I32, 0xFFFFFFFFFFFF0000, 0xFFFFFFFFFFFFFFFF, [0x39,255,255]);
    scalar(cbor, goose_wire_model::I64, 0x8000000000000000, 0xFFFFFFFFFFFFFFFF, [0x3B,127,255,255,255,255,255,255,255]);
    scalar(cbor, goose_wire_model::I128, 0, 0x8000000000000000, [0xC3,0x50,127,255,255,255,255,255,255,255,255,255,255,255,255,255,255,255]);
    scalar(cbor, goose_wire_model::U8, 255, 0, [0x18,255]);
    scalar(cbor, goose_wire_model::U16, 256, 0, [0x19,1,0]);
    scalar(cbor, goose_wire_model::U32, 65536, 0, [0x1A,0,1,0,0]);
    scalar(cbor, goose_wire_model::U64, 0x100000000, 0, [0x1B,0,0,0,1,0,0,0,0]);
    scalar(cbor, goose_wire_model::U128, 0, 1, [0xC2,0x49,1,0,0,0,0,0,0,0,0]);
    scalar(msgpack, goose_wire_model::I8, 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF, [0xFF]);
    scalar(msgpack, goose_wire_model::I16, 0xFFFFFFFFFFFFFEFF, 0xFFFFFFFFFFFFFFFF, [0xD1,254,255]);
    scalar(msgpack, goose_wire_model::I32, 0xFFFFFFFFFFFF0000, 0xFFFFFFFFFFFFFFFF, [0xD2,255,255,0,0]);
    scalar(msgpack, goose_wire_model::I64, 0x8000000000000000, 0xFFFFFFFFFFFFFFFF, [0xD3,128,0,0,0,0,0,0,0]);
    scalar(msgpack, goose_wire_model::U8, 255, 0, [0xCC,255]);
    scalar(msgpack, goose_wire_model::U16, 256, 0, [0xCD,1,0]);
    scalar(msgpack, goose_wire_model::U32, 65536, 0, [0xCE,0,1,0,0]);
    scalar(msgpack, goose_wire_model::U64, 0x100000000, 0, [0xCF,0,0,0,1,0,0,0,0]);
    scalar(postcard, goose_wire_model::I8, 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF, [255]);
    scalar(postcard, goose_wire_model::I16, 0xFFFFFFFFFFFFFEFF, 0xFFFFFFFFFFFFFFFF, [129,4]);
    scalar(postcard, goose_wire_model::I32, 0xFFFFFFFFFFFF0000, 0xFFFFFFFFFFFFFFFF, [255,255,7]);
    scalar(postcard, goose_wire_model::I64, 0x8000000000000000, 0xFFFFFFFFFFFFFFFF, [255,255,255,255,255,255,255,255,255,1]);
    scalar(postcard, goose_wire_model::I128, 0, 0x8000000000000000, [255,255,255,255,255,255,255,255,255,255,255,255,255,255,255,255,255,255,3]);
    scalar(postcard, goose_wire_model::U8, 255, 0, [255]);
    scalar(postcard, goose_wire_model::U16, 256, 0, [128,2]);
    scalar(postcard, goose_wire_model::U32, 65536, 0, [128,128,4]);
    scalar(postcard, goose_wire_model::U64, 0x100000000, 0, [128,128,128,128,16]);
    scalar(postcard, goose_wire_model::U128, 0, 1, [128,128,128,128,128,128,128,128,128,2]);
    scalar(cbor, goose_wire_model::CHAR, 0x1F600, 0, [0x64,240,159,152,128]);
    scalar(msgpack, goose_wire_model::CHAR, 0x1F600, 0, [0xA4,240,159,152,128]);
    scalar(postcard, goose_wire_model::CHAR, 0x1F600, 0, [4,240,159,152,128]);
    scalar(cbor, goose_wire_model::F32, 0x3F800000, 0, [0xFA,63,128,0,0]);
    scalar(msgpack, goose_wire_model::F64, 0x3FF0000000000000, 0, [0xCB,63,240,0,0,0,0,0,0]);
    scalar(postcard, goose_wire_model::F32, 0x3F800000, 0, [0,0,128,63]);
    scalar(msgpack, goose_wire_model::UNIT_STRUCT, 8, 0, [0x90]);
    scalar(postcard, goose_wire_model::UNIT_STRUCT, 8, 0, []);
    sequence(cbor, [0x9F,0x19,1,0,0x82,0xF5,0x61,120,0xFF]);
    sequence(msgpack, [0x92,0xCD,1,0,0x92,0xC3,0xA1,120]);
    sequence(postcard, [2,128,2,1,1,120]);
    byte_shapes(cbor, [0x82,0x82,0x18,128,0x18,255,0x42,128,255]);
    byte_shapes(msgpack, [0x92,0x92,0xCC,128,0xCC,255,0xC4,2,128,255]);
    byte_shapes(postcard, [2,128,255,2,128,255]);
    structure(cbor, [0xA1,0x61,120,0x21]);
    structure(msgpack, [0x81,0xA1,120,0xFE]);
    structure(positional, [0x91,0xFE]);
    structure(postcard, [1,3]);
    variants(cbor, [0x84,0x61,65,0xA1,0x61,66,0xF5,0xA1,0x61,67,0x9F,7,0xFF,0xA1,0x61,68,0xA1,0x61,120,0xF6]);
    variants(msgpack, [0x94,0xA1,65,0x81,0xA1,66,0xC3,0x81,0xA1,67,0x91,7,0x81,0xA1,68,0x81,0xA1,120,0xC0]);
    variants(positional, [0x94,0xA1,65,0x81,0xA1,66,0xC3,0x81,0xA1,67,0x91,7,0x81,0xA1,68,0x91,0xC0]);
    variants(postcard, [2,3,1,4,7,5,0]);
    duplicate_fields(cbor); duplicate_fields(msgpack); duplicate_fields(positional); duplicate_fields(postcard);
    duplicate_float(cbor); duplicate_float(msgpack);
    compound_duplicates(cbor); compound_duplicates(msgpack);
    mapping(cbor, [0xBF,0x61,120,0x19,1,0,0xFF]);
    mapping(msgpack, [0x81,0xA1,120,0xCD,1,0]);
    mapping(positional, [0x81,0xA1,120,0xCD,1,0]);
    mapping(postcard, [1,1,120,128,2]);
    protocol(cbor); protocol(msgpack); protocol(postcard);
    supported_tag(); unsupported_tag(msgpack); unsupported_tag(postcard);
    var encoder = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::Postcard> {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::MAP, true, 1, 0));
    assert(goose_wire_encode::float32(encoder, ws, 0.0));
    assert(goose_wire_encode::unit(encoder, ws));
    assert(!goose_wire_encode::end_compound(encoder, ws));
    assert(ws.error.category == goose_wire_error::Category.UnsupportedCapability);
    var packed = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::MessagePack> {};
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_encode::begin(packed, ws, goose_wire_model::Limits {}));
    assert(!goose_wire_encode::unsigned(packed, ws, goose_wire_model::U128, goose_wire_integer::from_u64(1)));
    assert(ws.error.category == goose_wire_error::Category.UnsupportedCapability);
    print("direct CBOR, MessagePack and Postcard encoding contracts passed");
}
