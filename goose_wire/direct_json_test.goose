import std;
import binary;
import direct_json;
import encode;
import model;
import integer;
import workspace;
import error;
import json_format;

struct Record { name: u8[], score: i16 }
// Handwritten typed codec: the backend is a statically selected overload, not a
// recorder, ValueRef, runtime visitor, or dynamic dispatch table.
fn encode_record<E>(value: const Record&, encoder: E&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let index = goose_wire_encode::position(encoder);
    if !goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::STRUCT, true, 2, 7) ||
       !goose_wire_encode::identity(encoder, ws, index, "Record", "") ||
       !goose_wire_encode::text(encoder, ws, "name") || !goose_wire_encode::text(encoder, ws, value.name) ||
       !goose_wire_encode::text(encoder, ws, "score") || !goose_wire_encode::signed(encoder, ws, goose_wire_model::I16, value.score) {
        return false;
    }
    return goose_wire_encode::end_compound(encoder, ws);
}
fn restart(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&,
           limits: goose_wire_model::Limits = goose_wire_model::Limits {}) {
    assert(goose_wire_workspace::reset(ws));
    encoder.options = goose_wire_json::WriteOptions {};
    assert(goose_wire_encode::begin(encoder, ws, limits));
}
fn finished(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, expected: const u8[:]) {
    assert(goose_wire_encode::finish(encoder, ws));
    assert(encoder.output == expected);
    assert(ws.accounting.tokens == 0 && ws.tokens.len == 0);
    assert(ws.frames.len == 0 && encoder.keys.len == 0 && ws.accounting.scratch_bytes == 0);
    assert(ws.accounting.output_bytes == encoder.output.len as u64);
    assert(ws.accounting.result_bytes == encoder.output.len as u64);
    assert(ws.state == goose_wire_model::State.Complete);
}
fn primitives() {
    var encoder = goose_wire_direct_json::Encoder {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::SEQUENCE, true, 22, 0));
    assert(goose_wire_encode::boolean(encoder, ws, true));
    assert(goose_wire_encode::signed(encoder, ws, goose_wire_model::I8, -128));
    assert(goose_wire_encode::signed(encoder, ws, goose_wire_model::I16, -32768));
    assert(goose_wire_encode::signed(encoder, ws, goose_wire_model::I32, -2147483648));
    assert(goose_wire_encode::signed(encoder, ws, goose_wire_model::I64, -9223372036854775807 - 1));
    assert(goose_wire_encode::signed128(encoder, ws, goose_wire_integer::Int128 { 0, 0x8000000000000000 }));
    assert(goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U8, goose_wire_integer::UInt128 { 255, 0 }));
    assert(goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U16, goose_wire_integer::UInt128 { 65535, 0 }));
    assert(goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U32, goose_wire_integer::UInt128 { 4294967295, 0 }));
    assert(goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U64, goose_wire_integer::UInt128 { 0xFFFFFFFFFFFFFFFF, 0 }));
    assert(goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U128, goose_wire_integer::UInt128 { 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF }));
    assert(goose_wire_encode::float32(encoder, ws, 1.25));
    assert(goose_wire_encode::float64(encoder, ws, -2.5));
    assert(goose_wire_encode::scalar(encoder, ws, goose_wire_model::F16, 0x3E00, 0));
    assert(goose_wire_encode::character(encoder, ws, 0x1F600));
    assert(goose_wire_encode::text(encoder, ws, "\"\\\n\t\r\x08\x0C\0"));
    let bytes: u8[3] = [0, 128, 255];
    assert(goose_wire_encode::bytes(encoder, ws, bytes));
    assert(goose_wire_encode::none(encoder, ws));
    assert(goose_wire_encode::unit(encoder, ws));
    let named = goose_wire_encode::position(encoder);
    assert(goose_wire_encode::scalar(encoder, ws, goose_wire_model::UNIT_STRUCT, 4, 0));
    assert(goose_wire_encode::identity(encoder, ws, named, "Empty", ""));
    assert(goose_wire_encode::boolean(encoder, ws, false));
    assert(goose_wire_encode::text(encoder, ws, ""));
    assert(goose_wire_encode::end_compound(encoder, ws));
    finished(encoder, ws, "[true,-128,-32768,-2147483648,-9223372036854775808,-170141183460469231731687303715884105728,255,65535,4294967295,18446744073709551615,340282366920938463463374607431768211455,1.25,-2.5,1.5,\"😀\",\"\\\"\\\\\\n\\t\\r\\b\\f\\u0000\",[0,128,255],null,null,null,false,\"\"]");
}
fn compounds() {
    var encoder = goose_wire_direct_json::Encoder {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::SEQUENCE, false, 999, 0));
    let wrappers: u8[2] = [goose_wire_model::SOME, goose_wire_model::NEWTYPE];
    for kind in wrappers {
        let index = goose_wire_encode::position(encoder);
        assert(goose_wire_encode::begin_compound(encoder, ws, kind, false, 0, 1));
        if kind == goose_wire_model::NEWTYPE { assert(goose_wire_encode::identity(encoder, ws, index, "Wrapped", "")); }
        assert(goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U8, goose_wire_integer::UInt128 { 7, 0 }));
        assert(goose_wire_encode::end_compound(encoder, ws));
    }
    let sequences: u8[3] = [goose_wire_model::SEQUENCE, goose_wire_model::TUPLE, goose_wire_model::TUPLE_STRUCT];
    for kind in sequences {
        let index = goose_wire_encode::position(encoder);
        assert(goose_wire_encode::begin_compound(encoder, ws, kind, true, 1, 2));
        if kind == goose_wire_model::TUPLE_STRUCT { assert(goose_wire_encode::identity(encoder, ws, index, "Tuple", "")); }
        assert(goose_wire_encode::unit(encoder, ws));
        assert(goose_wire_encode::end_compound(encoder, ws));
    }
    let maps: u8[2] = [goose_wire_model::MAP, goose_wire_model::STRUCT];
    for kind in maps {
        let index = goose_wire_encode::position(encoder);
        assert(goose_wire_encode::begin_compound(encoder, ws, kind, true, 1, 3));
        if kind == goose_wire_model::STRUCT { assert(goose_wire_encode::identity(encoder, ws, index, "Struct", "")); }
        assert(goose_wire_encode::text(encoder, ws, "key"));
        // Nested objects may reuse a parent's name without colliding.
        assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::MAP, true, 1, 0));
        assert(goose_wire_encode::text(encoder, ws, "key"));
        assert(goose_wire_encode::unit(encoder, ws));
        assert(goose_wire_encode::end_compound(encoder, ws));
        assert(goose_wire_encode::end_compound(encoder, ws));
    }
    let unit = goose_wire_encode::position(encoder);
    assert(goose_wire_encode::scalar(encoder, ws, goose_wire_model::VARIANT_UNIT, 91, 1));
    assert(goose_wire_encode::identity(encoder, ws, unit, "Event", "idle"));
    let variants: u8[3] = [goose_wire_model::VARIANT_NEWTYPE, goose_wire_model::VARIANT_TUPLE, goose_wire_model::VARIANT_STRUCT];
    for kind in variants {
        let index = goose_wire_encode::position(encoder);
        assert(goose_wire_encode::begin_compound(encoder, ws, kind, true, 1, 999));
        assert(goose_wire_encode::identity(encoder, ws, index, "Event", "renamed"));
        if kind == goose_wire_model::VARIANT_STRUCT { assert(goose_wire_encode::text(encoder, ws, "value")); }
        assert(goose_wire_encode::boolean(encoder, ws, true));
        assert(goose_wire_encode::end_compound(encoder, ws));
    }
    assert(goose_wire_encode::end_compound(encoder, ws));
    finished(encoder, ws, "[7,7,[null],[null],[null],{\"key\":{\"key\":null}},{\"key\":{\"key\":null}},\"idle\",{\"renamed\":true},{\"renamed\":[true]},{\"renamed\":{\"value\":true}}]");
}
fn typed_and_pretty() {
    let value = Record { "Ada", -7 };
    var encoder = goose_wire_direct_json::Encoder {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var out: u8[>..<] = [];
    out.append("prefix:");
    assert(goose_wire_direct_json::write(encoder, value, out, ws, goose_wire_model::Limits {}, encode_record));
    assert(out == "prefix:{\"name\":\"Ada\",\"score\":-7}");
    assert(ws.accounting.tokens == 0 && ws.tokens.len == 0);
    assert(goose_wire_workspace::reset(ws));
    encoder.options = goose_wire_json::WriteOptions { style: goose_wire_json::Style.Pretty, indent: 2 };
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(encode_record(value, encoder, ws));
    finished(encoder, ws, "{\n  \"name\": \"Ada\",\n  \"score\": -7\n}");
    assert(!goose_wire_encode::unit(encoder, ws));
    assert(ws.error.category == goose_wire_error::Category.APIState);
    restart(encoder, ws);
    encoder.options.style = goose_wire_json::Style.Pretty;
    assert(!goose_wire_encode::unit(encoder, ws));
    assert(ws.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_workspace::reset(ws));
    encoder.options = goose_wire_json::WriteOptions { style: goose_wire_json::Style.Pretty, indent: 1 };
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::VARIANT_STRUCT, true, 1, 5));
    assert(goose_wire_encode::identity(encoder, ws, 0, "Event", "named"));
    assert(goose_wire_encode::text(encoder, ws, "bytes"));
    let bytes: u8[2] = [1, 2];
    assert(goose_wire_encode::bytes(encoder, ws, bytes));
    assert(goose_wire_encode::end_compound(encoder, ws));
    finished(encoder, ws, "{\n \"named\": {\n  \"bytes\": [\n   1,\n   2\n  ]\n }\n}");
    assert(goose_wire_workspace::reset(ws));
    encoder.options = goose_wire_json::WriteOptions { style: goose_wire_json::Style.JCS };
    let previous = encoder.output.len;
    assert(!goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(ws.error.category == goose_wire_error::Category.UnsupportedCapability && encoder.output.len == previous);
    assert(goose_wire_workspace::reset(ws));
    encoder.options = goose_wire_json::WriteOptions {};
    let invalid: u8[1] = [0xFF];
    let bad = Record { invalid, 0 };
    assert(!goose_wire_direct_json::write(encoder, bad, out, ws, goose_wire_model::Limits {}, encode_record));
    assert(out == "prefix:{\"name\":\"Ada\",\"score\":-7}");
    assert(ws.error.category == goose_wire_error::Category.InvalidText);
}
fn malformed_protocol() {
    var encoder = goose_wire_direct_json::Encoder {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(!goose_wire_encode::finish(encoder, ws));
    assert(ws.error.category == goose_wire_error::Category.APIState);
    restart(encoder, ws);
    assert(!goose_wire_encode::end_compound(encoder, ws));
    restart(encoder, ws);
    assert(goose_wire_encode::unit(encoder, ws));
    assert(!goose_wire_encode::unit(encoder, ws));
    restart(encoder, ws);
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::SEQUENCE, true, 1, 0));
    assert(!goose_wire_encode::end_compound(encoder, ws));
    assert(ws.error.category == goose_wire_error::Category.InvalidLength);
    restart(encoder, ws);
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::SEQUENCE, true, 0, 0));
    assert(!goose_wire_encode::unit(encoder, ws));
    restart(encoder, ws);
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::MAP, false, 0, 0));
    assert(goose_wire_encode::text(encoder, ws, "key"));
    assert(!goose_wire_encode::end_compound(encoder, ws));
    assert(ws.error.category == goose_wire_error::Category.InvalidLength);
    restart(encoder, ws);
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::MAP, true, 1, 0));
    assert(!goose_wire_encode::boolean(encoder, ws, false));
    assert(ws.error.category == goose_wire_error::Category.UnsupportedCapability);
    restart(encoder, ws);
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::MAP, true, 1, 0));
    assert(!goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::SEQUENCE, true, 0, 0));
    restart(encoder, ws);
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::STRUCT, false, 0, 0));
    assert(goose_wire_encode::text(encoder, ws, "unknown\n\"\\"));
    assert(goose_wire_encode::unit(encoder, ws));
    assert(!goose_wire_encode::text(encoder, ws, "unknown\n\"\\"));
    assert(ws.error.category == goose_wire_error::Category.DuplicateField);
    restart(encoder, ws);
    assert(!goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::SOME, true, 0, 0));
    assert(ws.error.category == goose_wire_error::Category.InvalidLength);
    restart(encoder, ws);
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::NEWTYPE, false, 0, 0));
    assert(!goose_wire_encode::end_compound(encoder, ws));
    restart(encoder, ws);
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::SOME, false, 0, 0));
    assert(goose_wire_encode::unit(encoder, ws));
    assert(!goose_wire_encode::none(encoder, ws));
    restart(encoder, ws);
    assert(goose_wire_encode::scalar(encoder, ws, goose_wire_model::VARIANT_UNIT, 7, 2));
    assert(!goose_wire_encode::finish(encoder, ws));
    assert(ws.error.category == goose_wire_error::Category.APIState);
    restart(encoder, ws);
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::VARIANT_TUPLE, true, 0, 3));
    assert(!goose_wire_encode::end_compound(encoder, ws));
    restart(encoder, ws);
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::VARIANT_STRUCT, true, 0, 3));
    assert(!goose_wire_encode::identity(encoder, ws, 1, "E", "V"));
    restart(encoder, ws);
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::TUPLE_STRUCT, true, 0, 3));
    assert(goose_wire_encode::identity(encoder, ws, 0, "T", ""));
    assert(!goose_wire_encode::identity(encoder, ws, 0, "T", ""));
    restart(encoder, ws);
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::SEQUENCE, false, 0, 0));
    assert(!goose_wire_encode::finish(encoder, ws));
    restart(encoder, ws);
    assert(!goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::MAP, false, 0x8000000000000000, 0));
    assert(ws.error.category == goose_wire_error::Category.Range);
}
fn invalid_values_and_limits() {
    var encoder = goose_wire_direct_json::Encoder {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(!goose_wire_encode::signed(encoder, ws, goose_wire_model::I8, 128));
    assert(ws.error.category == goose_wire_error::Category.Range);
    restart(encoder, ws);
    assert(!goose_wire_encode::scalar(encoder, ws, goose_wire_model::I16, 32768, 0));
    restart(encoder, ws);
    assert(!goose_wire_encode::scalar(encoder, ws, goose_wire_model::I64, 1, 1));
    restart(encoder, ws);
    assert(!goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U8, goose_wire_integer::UInt128 { 256, 0 }));
    restart(encoder, ws);
    assert(!goose_wire_encode::scalar(encoder, ws, goose_wire_model::U64, 0, 1));
    restart(encoder, ws);
    assert(!goose_wire_encode::scalar(encoder, ws, goose_wire_model::BOOL, 2, 0));
    restart(encoder, ws);
    assert(!goose_wire_encode::character(encoder, ws, 0xD800));
    assert(ws.error.category == goose_wire_error::Category.InvalidText);
    let invalid: u8[3] = [0xED, 0xA0, 0x80];
    restart(encoder, ws);
    assert(!goose_wire_encode::text(encoder, ws, invalid));
    restart(encoder, ws);
    assert(goose_wire_encode::scalar(encoder, ws, goose_wire_model::VARIANT_UNIT, 1, 0));
    assert(!goose_wire_encode::identity(encoder, ws, 0, "E", invalid));
    restart(encoder, ws);
    assert(!goose_wire_encode::float64(encoder, ws, binary::f64_of_bits(0x7FF0000000000000)));
    assert(ws.error.category == goose_wire_error::Category.Range);
    restart(encoder, ws);
    assert(!goose_wire_encode::float32(encoder, ws, binary::f32_of_bits(0x7FC00000)));
    restart(encoder, ws);
    assert(!goose_wire_encode::scalar(encoder, ws, goose_wire_model::F16, 0x10000, 0));
    restart(encoder, ws);
    assert(!goose_wire_encode::scalar(encoder, ws, goose_wire_model::F32, 0x100000000, 0));
    restart(encoder, ws);
    assert(!goose_wire_encode::scalar(encoder, ws, goose_wire_model::DECIMAL, 0, 0));
    assert(ws.error.category == goose_wire_error::Category.UnsupportedCapability);
    restart(encoder, ws, goose_wire_model::Limits { work: 0 });
    assert(!goose_wire_encode::unit(encoder, ws));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
    restart(encoder, ws, goose_wire_model::Limits { output_bytes: 3 });
    assert(!goose_wire_encode::unit(encoder, ws));
    assert(encoder.output.len == 0);
    restart(encoder, ws, goose_wire_model::Limits { result_bytes: 3 });
    assert(!goose_wire_encode::unit(encoder, ws));
    restart(encoder, ws, goose_wire_model::Limits { string_bytes: 1 });
    assert(!goose_wire_encode::text(encoder, ws, "ab"));
    restart(encoder, ws, goose_wire_model::Limits { numeric_bytes: 1 });
    assert(!goose_wire_encode::signed(encoder, ws, goose_wire_model::I16, -10));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
    restart(encoder, ws, goose_wire_model::Limits { depth: 1 });
    assert(!goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::VARIANT_TUPLE, true, 0, 0));
    restart(encoder, ws, goose_wire_model::Limits { scratch_bytes: 30 });
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::MAP, true, 1, 0));
    assert(!goose_wire_encode::text(encoder, ws, "key"));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
    restart(encoder, ws, goose_wire_model::Limits { elements: 1 });
    let bytes: u8[2] = [0, 1];
    assert(!goose_wire_encode::bytes(encoder, ws, bytes));
    restart(encoder, ws, goose_wire_model::Limits { members: 1 });
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::MAP, false, 0, 0));
    assert(goose_wire_encode::text(encoder, ws, "one"));
    assert(goose_wire_encode::unit(encoder, ws));
    assert(!goose_wire_encode::text(encoder, ws, "two"));
    restart(encoder, ws);
    ws.cancelled = true;
    assert(!goose_wire_encode::unit(encoder, ws));
    assert(ws.error.category == goose_wire_error::Category.Cancelled);
    restart(encoder, ws);
    var other = goose_wire_workspace::DecodeWorkspace {};
    assert(!goose_wire_encode::unit(encoder, other));
    assert(other.error.category == goose_wire_error::Category.APIState);
}
fn wide_object() {
    var encoder = goose_wire_direct_json::Encoder {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    restart(encoder, ws, goose_wire_model::Limits { work: 250000, key_work: 160000 });
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::MAP, false, 0, 0));
    for i in 1024 {
        var key: u8[>..] = [];
        format(key, "name\n", 100000 + i);
        assert(goose_wire_encode::text(encoder, ws, key));
        if i == 512 {
            assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::MAP, true, 1, 0));
            assert(goose_wire_encode::text(encoder, ws, key));
            assert(goose_wire_encode::unit(encoder, ws));
            assert(goose_wire_encode::end_compound(encoder, ws));
        } else { assert(goose_wire_encode::unit(encoder, ws)); }
    }
    assert(!goose_wire_encode::text(encoder, ws, "name\n100512"));
    assert(ws.error.category == goose_wire_error::Category.DuplicateField);
    assert(!goose_wire_encode::abort(encoder, ws));
    assert(encoder.output.len == 0 && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    restart(encoder, ws, goose_wire_model::Limits { key_work: 0 });
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::MAP, true, 2, 0));
    assert(goose_wire_encode::text(encoder, ws, "a") && goose_wire_encode::unit(encoder, ws));
    assert(!goose_wire_encode::text(encoder, ws, "b") && ws.error.category == goose_wire_error::Category.LimitExceeded);
}
fn main() {
    wide_object();
    primitives();
    compounds();
    typed_and_pretty();
    malformed_protocol();
    invalid_values_and_limits();
    print("direct typed JSON primitives, compounds, variants, pretty output and protocol checks passed");
}
