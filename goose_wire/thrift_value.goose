namespace goose_wire_thrift;
namespace w = goose_wire_workspace;
namespace m = goose_wire_model;
namespace e = goose_wire_error;
namespace a = goose_wire_tape;
namespace j = goose_wire_json;
namespace n = goose_wire_number;
namespace integer = goose_wire_integer;
import std;
import binary;
import base64;
import adapters;
import model;
import workspace;
import error;
import tape;
import integer;
import unicode;
import json_format;
import number;
import thrift_protocol;
import thrift_idl;

// Thrift records are maps. Without an IDL the keys are signed i16 field
// numbers; with an IDL they are names, except preserved unknowns. The wire
// type travels in flags, map key/value or sequence element types in a/b.
// This distinguishes empty collections, SET vs LIST and raw UUID vs binary.
fn descriptor(s: Schema&, id: i64, kind: u8) -> TypeDef {
    if id == RAW { return TypeDef { kind }; }
    return s.types[resolve(s, id)];
}
fn lookup(s: Schema&, t: TypeDef, id: i32, name: const u8[:], ws: w::DecodeWorkspace&) -> i64, bool {
    for i in t.start..(t.start + t.count) {
        if !w::key_work(ws, name.len as u64 + 1, 0) { return RAW, false; }
        let f = s.fields[i];
        if (name.len == 0 && f.id == id) || (name.len != 0 && spelling(s, f.name) == name) { return i, true; }
    }
    return RAW, true;
}
fn seen_id(ws: w::DecodeWorkspace&, base: i64, number: i16, at: u64) -> bool, bool {
    let id = number as! u16;
    if ws.indices.len - base > 32 {
        let index = base + (id >> 5);
        return ws.indices[index] & (1 as u32 << (id & 31)) != 0, w::key_work(ws, 1, at);
    }
    for other in ws.indices[base..] {
        if !w::key_work(ws, 1, at) { return false, false; }
        if id == other { return true, true; }
    }
    return false, true;
}
// Most records need a handful of ids. Switch to a fixed i16 bit set for wide
// structures; checks stay bounded even for maximally adversarial field order.
fn record_id(ws: w::DecodeWorkspace&, base: i64, number: i16, at: u64) -> bool {
    let seen, ok = seen_id(ws, base, number, at);
    if !ok || seen { return w::fail(ws, e::Category.DuplicateField, at, "duplicate Thrift field id"); }
    let id = number as! u16;
    if ws.indices.len - base < 32 {
        if !w::reserve_component(ws, m::MemoryComponent.DuplicateIndexes, 4, at) { return false; }
        ws.indices.push(id);
        return true;
    }
    if ws.indices.len - base == 32 {
        if !w::reserve_component(ws, m::MemoryComponent.DuplicateIndexes, (2048 - 32) * 4, at) { return false; }
        var saved: u32[..32] = [];
        saved.append(ws.indices[base..]);
        ws.indices.resize(base, 0);
        for i in 32 {
            ws.indices.resize(ws.indices.len + 64, 0);
            if !w::cancellation_probe(ws, 256, at) { return false; }
        }
        for v in saved { ws.indices[base + (v >> 5)] |= 1 as u32 << (v & 31); }
    }
    ws.indices[base + (id >> 5)] |= 1 as u32 << (id & 31);
    return true;
}
fn release_ids(ws: w::DecodeWorkspace&, base: i64, at: u64) -> bool {
    if !w::release_component_scratch(ws, m::MemoryComponent.DuplicateIndexes, (ws.indices.len - base) as u64 * 4, at) { return false; }
    ws.indices.resize(base, 0);
    return true;
}
fn required(s: Schema&, t: TypeDef, count: u64, ws: w::DecodeWorkspace&, base: i64, at: u64) -> bool {
    if (t.shape == Shape.Result || t.shape == Shape.Union || t.shape == Shape.VoidResult) && count > 1 {
        return w::fail(ws, e::Category.InvalidLength, at, "multiple Thrift union or result arms");
    }
    if (t.shape == Shape.Result || t.shape == Shape.Union) && count == 0 {
        return w::fail(ws, e::Category.MissingField, at, "missing Thrift union or result arm");
    }
    for i in t.start..(t.start + t.count) {
        if !w::work(ws, 1, at) { return false; }
        let f = s.fields[i];
        if f.presence != Presence.Required { continue; }
        let present, ok = seen_id(ws, base, f.id as i16, at);
        if !ok || !present { return w::fail(ws, e::Category.MissingField, at, "missing required Thrift field"); }
    }
    return true;
}
fn payload(doc: a::DocumentOwner&, token: m::Token) -> const u8[:] {
    return doc.bytes[(token.a as i64)..((token.a + token.b) as i64)];
}
fn token_for(kind: u8, x: i64) -> m::Token {
    let bits = integer::from_i64(x);
    let tag = if kind == BYTE { m::I8 } else if kind == I16 { m::I16 } else if kind == I32 { m::I32 } else { m::I64 };
    return m::Token { kind: tag, flags: kind, a: bits.lo, b: bits.hi };
}
fn leaf(doc: a::DocumentOwner&, r: Reader&, token: m::Token, start: u64) -> bool {
    if !a::admit_token_count(doc.tokens.len as u64, 1, r.ws, start) { return false; }
    var item = token;
    item.next = doc.tokens.len as u32 + 1;
    return a::append_span(doc, r.ws, item, start, r.at as u64);
}
fn text_leaf(doc: a::DocumentOwner&, r: Reader&, bytes: const u8[:], start: u64) -> bool {
    let token = m::Token { kind: m::TEXT, a: doc.bytes.len as u64, b: bytes.len as u64 };
    return w::admit_extent(r.ws, 0, token.b, r.ws.limits.string_bytes, start, "Thrift name limit") &&
        a::append_bytes(doc, r.ws, bytes, start, true) && leaf(doc, r, token, start);
}
// Java and C++ use unpadded base64; Python writes RFC 4648 padding. Decode
// in place in the already-admitted unescape buffer and validate unused bits.
fn unbase64(buf: u8[>..<]&, r: Reader&) -> bool {
    var digits = buf.len;
    while digits > 0 && buf.len - digits < 3 && buf[digits - 1] == '=' { digits--; }
    if digits % 4 == 1 || (digits != buf.len && (buf.len % 4 != 0 || buf.len - digits > 2)) { return bad(r, "invalid TJSON base64 padding"); }
    var bits: u32 = 0;
    var used: u32 = 0;
    var at: i64 = 0;
    for i in digits {
        if i % 256 == 0 && !w::work(r.ws, min(256, digits - i) as u64, r.at as u64) { return false; }
        let digit = base64::value(buf[i]);
        if digit == base64::INVALID { return bad(r, "invalid TJSON base64 digit"); }
        bits = (bits << 6) | digit;
        used += 6;
        if used >= 8 { used -= 8; buf[at] = (bits >> used) as! u8; at++; }
    }
    if bits & ((1 as u32 << used) - 1) != 0 { return bad(r, "nonzero unused TJSON base64 bits"); }
    buf.resize(at, 0);
    return true;
}
fn read_payload(input: const u8[:], r: Reader&, doc: a::DocumentOwner&, kind: u8, blob: bool, text: bool) -> bool {
    let at = r.at as u64;
    if r.protocol == Protocol.JSON {
        var buf: u8[>..<] = [];
        let limit = min(r.ws.limits.string_bytes, 0x7FFFFFFF);
        let max_text = if kind == UUID { 36 as u64 } else if blob { ((limit + 2) / 3) * 4 } else { limit };
        if !quoted(input, r, buf, max_text) { return false; }
        let reserved = buf.len as u64;
        if (kind == UUID && !unuuid(buf, r)) || (blob && !unbase64(buf, r)) { return false; }
        return w::admit_extent(r.ws, 0, buf.len as u64, limit, at, "TJSON payload limit") &&
            a::append_bytes(doc, r.ws, buf, at, text) && w::release_scratch(r.ws, reserved, at);
    }
    if kind == UUID {
        let start = r.at;
        return w::admit_extent(r.ws, 0, 16, r.ws.limits.string_bytes, at, "Thrift UUID limit") &&
            advance(input, r, 16) && a::append_bytes(doc, r.ws, input[start..r.at], at);
    }
    let bytes, ok = read_binary(input, r);
    return ok && (!text || goose_wire_unicode::validate_text(bytes, r.ws, at)) && a::append_bytes(doc, r.ws, bytes, at, text);
}
fn write_payload(p: Writer&, kind: u8, bytes: const u8[:], text: bool) -> bool {
    if !w::admit_extent(p.ws, 0, bytes.len as u64, min(p.ws.limits.string_bytes, 0x7FFFFFFF), p.out.len as u64, "Thrift payload limit") { return false; }
    if kind == UUID {
        if bytes.len != 16 { return w::fail(p.ws, e::Category.InvalidLength, p.out.len as u64, "UUID requires 16 bytes"); }
        if p.protocol != Protocol.JSON { return emit(p, bytes); }
        var buf: u8[..38] = [];
        buf.push('"');
        for b, i in bytes {
            if i == 4 || i == 6 || i == 8 || i == 10 { buf.push('-'); }
            buf.push(goose_wire_adapters::hex_symbol(b >> 4)); buf.push(goose_wire_adapters::hex_symbol(b & 15));
        }
        buf.push('"');
        return emit(p, buf);
    }
    if p.protocol != Protocol.JSON { return write_binary(p, bytes); }
    if text {
        let size, ok = j::checked_string_size(bytes, p.ws);
        return ok && admit(p, size) && goose_wire_unicode::append_json_string_cancellable(p.out, bytes, p.ws);
    }
    if !put(p, '"') { return false; }
    var pos: i64 = 0;
    while pos < bytes.len {
        let end = pos + min(192, bytes.len - pos);
        let size = ((end - pos + 2) / 3 * 4) as u64;
        if !admit(p, size) { return false; }
        while pos < end {
            let left = end - pos;
            let x = bytes[pos];
            let y: u8 = if left > 1 { bytes[pos + 1] } else { 0 };
            let z: u8 = if left > 2 { bytes[pos + 2] } else { 0 };
            p.out.push(base64::symbol(x >> 2));
            p.out.push(base64::symbol(((x & 3) << 4) | (y >> 4)));
            p.out.push(if left > 1 { base64::symbol(((y & 15) << 2) | (z >> 6)) } else { '=' });
            p.out.push(if left > 2 { base64::symbol(z & 63) } else { '=' });
            pos += min(3, left);
        }
        if !w::cancellation_probe(p.ws, size, 0) { return false; }
    }
    return put(p, '"');
}
fn scalar(input: const u8[:], r: Reader&, doc: a::DocumentOwner&, f: Field, t: TypeDef, raw: bool, key: bool) -> bool {
    let start = r.at as u64;
    var token = m::Token { kind: m::BOOL, flags: f.kind };
    if f.kind == BOOL {
        let value, ok = read_bool(input, r, f, key);
        if !ok { return false; }
        if value { token.a = 1; }
    } else if f.kind == DOUBLE {
        let bits, ok = read_double_bits(input, r, key);
        if !ok { return false; }
        token.kind = m::F64; token.a = bits;
    } else if f.kind == STRING || f.kind == UUID {
        let text = f.kind != UUID && t.shape != Shape.Blob && (!raw || r.protocol == Protocol.JSON);
        token.kind = if text { m::TEXT } else { m::BYTES };
        token.a = doc.bytes.len as u64;
        if !read_payload(input, r, doc, f.kind, t.shape == Shape.Blob, text) { return false; }
        token.b = doc.bytes.len as u64 - token.a;
    } else {
        let value, ok = read_integer(input, r, f.kind, key);
        if !ok { return false; }
        token = token_for(f.kind, value);
    }
    return leaf(doc, r, token, start);
}
fn numeric(doc: a::DocumentOwner&, token: m::Token, ws: w::DecodeWorkspace&) -> i64, bool {
    if token.kind >= m::I8 && token.kind <= m::I128 {
        let x, ok = integer::to_i64(integer::Int128 { token.a, token.b });
        if ok { return x, true; }
    } else if token.kind >= m::U8 && token.kind <= m::U128 {
        let x, ok = integer::to_i64(integer::UInt128 { token.a, token.b });
        if ok { return x, true; }
    } else if token.kind == m::DECIMAL {
        if !w::admit_extent(ws, 0, token.b, ws.limits.numeric_bytes, 0, "Thrift number limit") || !w::work(ws, token.b, 0) { return 0, false; }
        let bits, ok = integer::parse_signed_decimal(payload(doc, token));
        let x, valid = integer::to_i64(bits);
        if ok && valid { return x, true; }
    } else { return 0, mismatch(ws, 0, "expected Thrift integer"); }
    return 0, w::fail(ws, e::Category.Range, 0, "integer outside signed 64-bit range");
}
fn write_scalar(p: Writer&, s: Schema&, doc: a::DocumentOwner&, index: u32, t: TypeDef, raw: bool, key: bool) -> bool {
    let token = doc.tokens[index];
    if t.kind == BOOL {
        return (token.kind == m::BOOL || mismatch(p.ws, index, "expected Thrift bool")) && write_bool(p, token.a != 0, key);
    }
    if t.kind == STRING || t.kind == UUID {
        let text = token.kind == m::TEXT;
        if raw && t.kind == STRING && doc.format == m::Format.Thrift && (doc.profile & 3 == 3) != (p.protocol == Protocol.JSON) {
            return w::fail(p.ws, e::Category.UnsupportedCapability, index, "a Thrift schema must distinguish string from binary across JSON and binary protocols");
        }
        if (!text && token.kind != m::BYTES) || (text && (t.kind == UUID || t.shape == Shape.Blob)) ||
           (!raw && !text && t.kind == STRING && t.shape != Shape.Blob) { return mismatch(p.ws, index, "expected matching Thrift string/binary/uuid"); }
        return write_payload(p, t.kind, payload(doc, token), text);
    }
    if t.kind == DOUBLE {
        let bits, valid = float_value(doc, token, p.ws, index);
        return valid && write_double_bits(p, bits, key);
    }
    let value, valid = integer_value(doc, index, s, t, p.ws);
    return valid && write_integer(p, t.kind, value, key);
}
fn float_value(doc: a::DocumentOwner&, token: m::Token, ws: w::DecodeWorkspace&, index: u32) -> u64, bool {
    if token.kind == m::F64 { return token.a, true; }
    if token.kind == m::F32 { return binary::bits_of_f64(binary::f32_of_bits(token.a as u32)), true; }
    if token.kind == m::DECIMAL {
        let x, ok = n::parse_f64(payload(doc, token), ws);
        return binary::bits_of_f64(x), ok;
    }
    return 0, mismatch(ws, index, "expected Thrift double");
}
fn integer_value(doc: a::DocumentOwner&, index: u32, s: Schema&, t: TypeDef, ws: w::DecodeWorkspace&) -> i64, bool {
    let token = doc.tokens[index];
    if t.shape == Shape.Enum && (token.kind == m::TEXT || token.kind == m::VARIANT_UNIT) {
        var span = token;
        if token.kind == m::VARIANT_UNIT {
            let ann, found = a::annotation(a::ValueRef { doc, doc.epoch, index }, ws);
            if !found { return 0, mismatch(ws, index, "missing enum name"); }
            span.a = ann.variant_offset; span.b = ann.variant_length;
        }
        let name = payload(doc, span);
        let member, ok = lookup(s, t, 0, name, ws);
        if !ok || member == RAW || name.len == 0 { return 0, w::fail(ws, e::Category.UnknownVariant, index, "unknown Thrift enum name"); }
        return s.fields[member].id, true;
    }
    return numeric(doc, token, ws);
}
