import std;
import capture_primitives;
import encode;
import model;
import workspace;
import error;
import tape;
import direct_json;
import direct_binary;

fn decimal<E>(encoder: E&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return goose_wire_encode::decimal(encoder, ws, "-123456789012345678901234567890.00e-7");
}
fn model_primitives() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_encode::begin(doc, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::TUPLE, true, 4, 0));
    assert(decimal(doc, ws));
    assert(goose_wire_encode::simple(doc, ws, 255));
    assert(goose_wire_encode::extension(doc, ws, -2, [0, 255]));
    assert(goose_wire_encode::bytes(doc, ws, [1, 2]));
    assert(goose_wire_encode::end_compound(doc, ws));
    assert(goose_wire_encode::finish(doc, ws));
    assert(doc.tokens[1].kind == goose_wire_model::DECIMAL);
    assert(doc.tokens[2].kind == goose_wire_model::SIMPLE && doc.tokens[2].a == 255);
    assert(doc.tokens[3].kind == goose_wire_model::EXTENSION && doc.tokens[3].flags == 254 && doc.tokens[3].b == 2 && doc.tokens[3].c == 0);
    assert(doc.decoded_text_bytes == 0);
}
fn json_decimal() {
    var encoder = goose_wire_direct_json::Encoder {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(decimal(encoder, ws));
    assert(goose_wire_encode::finish(encoder, ws));
    assert(encoder.output == "-123456789012345678901234567890.00e-7");
    assert(ws.accounting.model_tokens == 0 && ws.accounting.wire_tokens == 0);
    for text in ["01", "+1", "1.", "NaN", "1 2"] {
        var invalid = goose_wire_direct_json::Encoder {};
        var local = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_encode::begin(invalid, local, goose_wire_model::Limits {}));
        assert(!goose_wire_encode::decimal(invalid, local, text));
        assert(invalid.events == 0 && invalid.output.len == 0);
    }
    var budgeted = goose_wire_direct_json::Encoder {};
    var limited = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(budgeted, limited, goose_wire_model::Limits { numeric_bytes: 2 }));
    assert(!goose_wire_encode::decimal(budgeted, limited, "123"));
    assert(limited.error.category == goose_wire_error::Category.LimitExceeded && budgeted.events == 0);
}
fn binary_primitives() {
    var cbor = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::CBOR> {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(cbor, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::simple(cbor, ws, 255));
    assert(goose_wire_encode::finish(cbor, ws));
    assert(cbor.output == "\xF8\xFF" && ws.accounting.model_tokens == 0 && ws.accounting.wire_tokens == 0);
    var message = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::MessagePack> {};
    var other = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(message, other, goose_wire_model::Limits {}));
    assert(goose_wire_encode::extension(message, other, -2, [0, 255]));
    assert(goose_wire_encode::finish(message, other));
    assert(message.output == "\xD5\xFE\0\xFF");
    assert(other.accounting.model_tokens == 0 && other.accounting.wire_tokens == 0);
    var timestamp = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::MessagePack> {};
    var time_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(timestamp, time_ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::extension(timestamp, time_ws, -1, [0, 0, 0, 1]));
    assert(goose_wire_encode::finish(timestamp, time_ws));
    assert(timestamp.output == "\xD6\xFF\0\0\0\x01");
}
fn binary_decimal<P>(profile: P, text: const u8[:], expected: const u8[:]) {
    var encoder = goose_wire_direct_binary::Encoder<P> { profile: profile };
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::decimal(encoder, ws, text));
    assert(goose_wire_encode::finish(encoder, ws));
    assert(encoder.output == expected && ws.accounting.output_bytes == expected.len as u64);
    assert(ws.accounting.model_tokens == 0 && ws.accounting.wire_tokens == 0);
    assert(ws.accounting.result_bytes == expected.len as u64 && ws.accounting.scratch_bytes == 0);
    assert(ws.accounting.scratch_components.byte_spool == 0 && ws.accounting.scratch_components.normalization_metadata == 0);
}
fn rejected_decimal<P>(profile: P, text: const u8[:], category: goose_wire_error::Category,
                       limits: goose_wire_model::Limits = goose_wire_model::Limits {}) {
    var encoder = goose_wire_direct_binary::Encoder<P> { profile: profile };
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(encoder, ws, limits));
    assert(!goose_wire_encode::decimal(encoder, ws, text));
    assert(ws.error.category == category && encoder.events == 0 && encoder.pieces.len == 0 && encoder.output.len == 0);
}
fn exact_binary_decimals() {
    let cbor = goose_wire_direct_binary::CBOR {};
    let msgpack = goose_wire_direct_binary::MessagePack {};
    binary_decimal(cbor, "7", [7]);
    binary_decimal(msgpack, "7", [7]);
    binary_decimal(cbor, "-7", [0x26]);
    binary_decimal(msgpack, "-7", [0xF9]);
    binary_decimal(cbor, "18446744073709551615", [0x1B,255,255,255,255,255,255,255,255]);
    binary_decimal(msgpack, "18446744073709551615", [0xCF,255,255,255,255,255,255,255,255]);
    binary_decimal(cbor, "18446744073709551616", [0xC2,0x49,1,0,0,0,0,0,0,0,0]);
    for text in ["1.25", "1e0", "340282366920938463463374607431768211456", "-170141183460469231731687303715884105729"] {
        rejected_decimal(cbor, text, goose_wire_error::Category.UnsupportedCapability);
        rejected_decimal(msgpack, text, goose_wire_error::Category.UnsupportedCapability);
    }
    rejected_decimal(msgpack, "18446744073709551616", goose_wire_error::Category.UnsupportedCapability);
    rejected_decimal(msgpack, "-9223372036854775809", goose_wire_error::Category.UnsupportedCapability);
    rejected_decimal(goose_wire_direct_binary::Postcard {}, "7", goose_wire_error::Category.UnsupportedCapability);
    for text in ["01", "+1", "1.", "NaN", "1 2"] {
        rejected_decimal(cbor, text, goose_wire_error::Category.Syntax);
        rejected_decimal(msgpack, text, goose_wire_error::Category.Syntax);
    }
    rejected_decimal(cbor, "123", goose_wire_error::Category.LimitExceeded, goose_wire_model::Limits { numeric_bytes: 2 });
    rejected_decimal(msgpack, "123", goose_wire_error::Category.LimitExceeded, goose_wire_model::Limits { numeric_bytes: 2 });
}
fn unsupported() {
    var json = goose_wire_direct_json::Encoder {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(json, ws, goose_wire_model::Limits {}));
    assert(!goose_wire_encode::extension(json, ws, 1, [1]));
    assert(ws.error.category == goose_wire_error::Category.UnsupportedCapability && json.events == 0 && json.output.len == 0);
    var simple_json = goose_wire_direct_json::Encoder {};
    var simple_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(simple_json, simple_ws, goose_wire_model::Limits {}));
    assert(!goose_wire_encode::simple(simple_json, simple_ws, 255));
    assert(simple_json.events == 0 && simple_json.output.len == 0);
    var cbor = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::CBOR> {};
    var cbor_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(cbor, cbor_ws, goose_wire_model::Limits {}));
    assert(!goose_wire_encode::decimal(cbor, cbor_ws, "1.25"));
    assert(cbor.events == 0 && cbor.pieces.len == 0 && cbor.output.len == 0);
    var reserved = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::CBOR> {};
    var reserved_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(reserved, reserved_ws, goose_wire_model::Limits {}));
    assert(!goose_wire_encode::simple(reserved, reserved_ws, 31));
    assert(reserved.events == 0 && reserved_ws.error.category == goose_wire_error::Category.Syntax);
    var timestamp = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::MessagePack> {};
    var time_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(timestamp, time_ws, goose_wire_model::Limits {}));
    assert(!goose_wire_encode::extension(timestamp, time_ws, -1, [0]));
    assert(timestamp.events == 0 && time_ws.error.category == goose_wire_error::Category.InvalidLength);
}
fn main() {
    model_primitives();
    json_decimal();
    binary_primitives();
    exact_binary_decimals();
    unsupported();
}
