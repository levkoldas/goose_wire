namespace goose_wire_transcode_events;
import std;
import binary;
import model;
import error;
import workspace;
import integer;
import number;
import json_format;
import cbor;
import tape;
import binary_items;

// Trusted native-feed observations only: no ValueRef or published document is
// manufactured here. A frame is one source container and its output position.
struct Frame {
    source: u32, kind: u8, children: u64 = 0, key: u32 = 0,
    byte_start: i64 = 0, in_key: bool = false, ordinal: u64 = 0
}
// Called after counting the child. Entire compound keys, including values of
// maps inside a key, participate in semantic equality and cannot be discarded.
fn retain_child(frame: const Frame&) -> bool {
    return frame.in_key || (frame.kind == goose_wire_model::MAP && frame.children % 2 != 0);
}
fn admit_child(frame: const Frame&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if frame.kind == goose_wire_model::SEQUENCE {
        return goose_wire_workspace::admit_extent(ws, frame.children, 1, ws.limits.elements, 0, "event array exceeds element limit");
    }
    if frame.kind == goose_wire_model::MAP && frame.children % 2 == 0 {
        return goose_wire_workspace::admit_extent(ws, frame.children / 2, 1, ws.limits.members, 0, "event map exceeds member limit");
    }
    return true;
}
// JSON's grammar checks its decoded-name index before reporting a close.
// For binary maps run the native structural comparator on the retained key
// projection once, including any maps embedded inside compound keys.
fn check_keys(frame: const Frame&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if frame.kind != goose_wire_model::MAP || frame.in_key || doc.format == goose_wire_model::Format.JSON { return true; }
    doc.tokens[frame.source].next = doc.tokens.len as u32;
    return goose_wire_binary_items::validate_binary(doc, ws, frame.source);
}
fn argument_size(value: u64) -> u64 {
    if value < 24 { return 1; }
    if value <= 255 { return 2; }
    if value <= 65535 { return 3; }
    if value <= 0xFFFFFFFF { return 5; }
    return 9;
}
fn signed_argument(token: goose_wire_model::Token) -> goose_wire_integer::UInt128, bool {
    let negative = if token.kind == goose_wire_model::I128 { token.b >> 63 != 0 } else { token.a >> 63 != 0 };
    let high = if token.kind == goose_wire_model::I128 { token.b } else if negative { 0xFFFFFFFFFFFFFFFF } else { 0 as u64 };
    return goose_wire_integer::UInt128 { if negative { ~token.a } else { token.a }, if negative { ~high } else { high } }, negative;
}
fn integer_size(argument: goose_wire_integer::UInt128) -> u64 {
    if argument.hi == 0 { return argument_size(argument.lo); }
    var bytes: u8[..16] = [];
    goose_wire_integer::write_u128be(bytes, argument);
    var start: i64 = 0;
    while bytes[start] == 0 { start++; }
    return (18 - start) as u64;
}
// Exact encoded size before invoking CBOR's native scratch-spool primitives.
fn cbor_size(token: goose_wire_model::Token, length: u64) -> u64, bool {
    if token.kind >= goose_wire_model::I8 && token.kind <= goose_wire_model::I128 {
        let argument, negative = signed_argument(token);
        return integer_size(argument), true;
    }
    if token.kind >= goose_wire_model::U8 && token.kind <= goose_wire_model::U128 {
        return integer_size(goose_wire_integer::UInt128 { token.a, token.b }), true;
    }
    if token.kind == goose_wire_model::TEXT || token.kind == goose_wire_model::BYTES {
        let header = argument_size(length);
        if !goose_wire_model::within(length, header, 0xFFFFFFFFFFFFFFFF) { return 0, false; }
        return header + length, true;
    }
    if token.kind == goose_wire_model::F16 { return 3, true; }
    if token.kind == goose_wire_model::F32 { return 5, true; }
    if token.kind == goose_wire_model::F64 { return 9, true; }
    if token.kind == goose_wire_model::TAG { return argument_size(token.a), true; }
    if token.kind == goose_wire_model::SIMPLE { return argument_size(token.a), token.a <= 255 && !(token.a >= 24 && token.a < 32); }
    if token.kind == goose_wire_model::NULL || token.kind == goose_wire_model::BOOL ||
       token.kind == goose_wire_model::SEQUENCE || token.kind == goose_wire_model::MAP { return 1, true; }
    return 0, false;
}
fn cbor_token(token: goose_wire_model::Token, bytes: const u8[:], out: u8[>..<]&,
              ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if token.kind >= goose_wire_model::I8 && token.kind <= goose_wire_model::I128 {
        let argument, negative = signed_argument(token);
        return goose_wire_cbor::emit_integer(out, ws, argument, negative);
    }
    if token.kind >= goose_wire_model::U8 && token.kind <= goose_wire_model::U128 {
        return goose_wire_cbor::emit_integer(out, ws, goose_wire_integer::UInt128 { token.a, token.b }, false);
    }
    if token.kind == goose_wire_model::TEXT || token.kind == goose_wire_model::BYTES {
        return goose_wire_cbor::emit_argument(out, ws, if token.kind == goose_wire_model::TEXT { 3 } else { 2 }, bytes.len as u64) &&
            goose_wire_cbor::emit(out, ws, bytes);
    }
    if token.kind == goose_wire_model::F16 || token.kind == goose_wire_model::F32 || token.kind == goose_wire_model::F64 {
        return goose_wire_cbor::emit_float(out, ws, token, false);
    }
    if token.kind == goose_wire_model::TAG { return goose_wire_cbor::emit_argument(out, ws, 6, token.a); }
    if token.kind == goose_wire_model::SIMPLE { return goose_wire_cbor::emit_argument(out, ws, 7, token.a); }
    if token.kind == goose_wire_model::NULL { return goose_wire_cbor::emit_byte(out, ws, 0xF6); }
    if token.kind == goose_wire_model::BOOL { return goose_wire_cbor::emit_byte(out, ws, if token.a == 0 { 0xF4 } else { 0xF5 }); }
    if token.kind == goose_wire_model::SEQUENCE || token.kind == goose_wire_model::MAP {
        return goose_wire_cbor::emit_byte(out, ws, if token.kind == goose_wire_model::SEQUENCE { 0x9F } else { 0xBF });
    }
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "source kind requires an explicit CBOR representation adapter");
}
fn json_scalar(token: goose_wire_model::Token, bytes: const u8[:], out: u8[>..<]&,
               ws: goose_wire_workspace::DecodeWorkspace&, options: goose_wire_json::WriteOptions, depth: u64) -> bool {
    if token.kind >= goose_wire_model::I8 && token.kind <= goose_wire_model::U128 {
        return goose_wire_json::write_integer(token, out, ws, false);
    }
    if token.kind == goose_wire_model::TEXT { return goose_wire_json::write_string(bytes, out, ws); }
    if token.kind == goose_wire_model::DECIMAL { return goose_wire_json::write_decimal(bytes, out, ws, options); }
    if token.kind == goose_wire_model::BOOL { return goose_wire_json::emit(out, if token.a == 0 { "false" } else { "true" }, ws); }
    if token.kind == goose_wire_model::NULL { return goose_wire_json::emit(out, "null", ws); }
    if token.kind == goose_wire_model::F16 || token.kind == goose_wire_model::F32 || token.kind == goose_wire_model::F64 {
        var text: u8[..128] = [];
        let valid = if token.kind == goose_wire_model::F16 { goose_wire_number::append_f32(text, goose_wire_number::widen_half(token.a as u16)) }
            else if token.kind == goose_wire_model::F32 { goose_wire_number::append_f32(text, binary::f32_of_bits(token.a as u32)) }
            else { goose_wire_number::append_f64(text, binary::f64_of_bits(token.a)) };
        if !valid { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "JSON cannot encode nonfinite floats"); }
        return goose_wire_json::emit(out, text, ws);
    }
    if token.kind == goose_wire_model::BYTES {
        ws.accounting.max_depth = max(ws.accounting.max_depth, (depth + 1) as u32);
        if !goose_wire_json::emit_byte(out, '[', ws) { return false; }
        for byte, index in bytes {
            if index != 0 && !goose_wire_json::emit_byte(out, ',', ws) { return false; }
            if !goose_wire_json::newline(out, ws, options, depth + 1) { return false; }
            var text: u8[..3] = [];
            format(text, byte);
            if !goose_wire_json::emit(out, text, ws) { return false; }
        }
        if bytes.len != 0 && !goose_wire_json::newline(out, ws, options, depth) { return false; }
        return goose_wire_json::emit_byte(out, ']', ws);
    }
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "source kind requires an explicit JSON representation adapter");
}
fn json_prefix(frame: Frame, token: goose_wire_model::Token, out: u8[>..<]&,
               ws: goose_wire_workspace::DecodeWorkspace&, options: goose_wire_json::WriteOptions, depth: u64) -> bool {
    if frame.kind == goose_wire_model::MAP && frame.children % 2 != 0 {
        return goose_wire_json::emit_byte(out, ':', ws) &&
            (options.style != goose_wire_json::Style.Pretty || goose_wire_json::emit_byte(out, ' ', ws));
    }
    if frame.kind == goose_wire_model::MAP && token.kind != goose_wire_model::TEXT {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "JSON keys require an explicit reversible text adapter");
    }
    if frame.children != 0 && !goose_wire_json::emit_byte(out, ',', ws) { return false; }
    return goose_wire_json::newline(out, ws, options, depth);
}
