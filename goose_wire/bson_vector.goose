namespace goose_wire_bson_vector;
import std;
import binary;
import model;
import workspace;
import tape;
import encode;
import bson;

// https://github.com/mongodb/specifications/blob/master/source/bson-binary-vector/bson-binary-vector.md
// The raw BSON codec preserves arbitrary subtype 9 bytes (including future
// dtypes). Only explicit vector projections interpret and validate metadata.
let INT8: u8 = 0x03;
let PACKED_BIT: u8 = 0x10;
let FLOAT32: u8 = 0x27;
fn valid_padding(bytes: const u8[:], padding: u8) -> bool {
    if padding == 0 { return true; }
    return padding <= 7 && bytes.len != 0 && (bytes[bytes.len - 1] & ((1 as u8 << padding) - 1)) == 0;
}
// Zero-copy view: dtype, ignored low-order bits, little-endian data, success.
fn read(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> u8, u8, const u8[:], bool {
    let subtype, payload, ok = goose_wire_bson::read_binary(value, ws);
    if !ok { return 0, 0, "", false; }
    if subtype != goose_wire_bson::VECTOR { return 0, 0, "", goose_wire_bson::mismatch(ws); }
    if payload.len < 2 { return 0, 0, "", goose_wire_bson::invalid_length(ws, 0); }
    let dtype = payload[0];
    let padding = payload[1];
    let bytes = payload[2..];
    if dtype != INT8 && dtype != PACKED_BIT && dtype != FLOAT32 { return 0, 0, "", goose_wire_bson::mismatch(ws); }
    if (dtype == FLOAT32 && bytes.len % 4 != 0) || (dtype != PACKED_BIT && padding != 0) || !valid_padding(bytes, padding) {
        return 0, 0, "", goose_wire_bson::invalid_length(ws, 0);
    }
    let count = if dtype == FLOAT32 { bytes.len as u64 / 4 } else if dtype == INT8 { bytes.len as u64 }
        else { bytes.len as u64 * 8 - padding };
    if !goose_wire_bson::string_limit(ws, payload.len as u64, 0) || !goose_wire_bson::count_limit(ws, true, count, 0) { return 0, 0, "", false; }
    return dtype, padding, bytes, true;
}
// Decode unaligned little-endian elements directly into the caller's result.
// Packed bits already have their native byte representation in read().
fn unpack_item(out: i8[>..<]&, bytes: const u8[:], at: i64) { out.push(bytes[at] as! i8); }
fn unpack_item(out: f32[>..<]&, bytes: const u8[:], at: i64) {
    out.push(binary::f32_of_bits(binary::u32le(bytes, at)));
}
fn unpack<T>(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&, out: T[>..<]&) -> bool {
    let dtype, padding, bytes, ok = read(value, ws);
    if !ok { return false; }
    let expected, width = layout(out[..]);
    if dtype != expected { return goose_wire_bson::mismatch(ws); }
    let size = bytes.len as u64;
    if !goose_wire_workspace::admit_extent(ws, out.len as u64, size / width as u64, 0x7FFFFFFFFFFFFFFF / width as u64,
            0, "vector result length overflow") ||
       !goose_wire_workspace::work(ws, size, 0) || !goose_wire_workspace::reserve_result(ws, size, 0) { return false; }
    let start = out.len;
    var at: i64 = 0;
    while at < bytes.len {
        let count = min(256, bytes.len - at);
        let end = at + count;
        while at < end { unpack_item(out, bytes, at); at += width; }
        if !goose_wire_workspace::cancellation_probe(ws, count as u64, at as u64) {
            out.resize(start, 0);
            goose_wire_workspace::release_result(ws, size, 0);
            return false;
        }
    }
    return true;
}
fn header(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, dtype: u8,
          padding: u8, elements: u64, size: u64) -> bool {
    if size > 0x7FFFFFFD { return goose_wire_bson::invalid_length(ws, 0); }
    if !goose_wire_bson::count_limit(ws, true, elements, 0) || !goose_wire_bson::string_limit(ws, size + 2, 0) ||
       !goose_wire_encode::accept(doc, ws) || !goose_wire_tape::admit_token_count(doc.tokens.len as u64, 1, ws, 0) { return false; }
    let start = doc.bytes.len as u64;
    if !goose_wire_tape::append_bytes(doc, ws, [dtype, padding], 0) { return false; }
    return goose_wire_tape::append(doc, ws, goose_wire_model::Token { kind: goose_wire_model::BYTES,
        flags: goose_wire_bson::VECTOR, next: doc.tokens.len as u32 + 1, a: start, b: size + 2 });
}
fn append_packed(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
                 bytes: const u8[:], padding: u8 = 0) -> bool {
    if bytes.len > 0x7FFFFFFD || !valid_padding(bytes, padding) { return goose_wire_bson::invalid_length(ws, 0); }
    return header(doc, ws, PACKED_BIT, padding, bytes.len as u64 * 8 - padding, bytes.len as u64) &&
        goose_wire_tape::append_bytes(doc, ws, bytes, 0);
}
fn pack(buffer: u8[..256]&, value: i8) { buffer.push(value as! u8); }
fn pack(buffer: u8[..256]&, value: f32) { goose_wire_bson::put32(buffer, binary::bits_of_f32(value)); }
fn layout(values: const i8[:]) -> u8, i64 { return INT8, 1; }
fn layout(values: const f32[:]) -> u8, i64 { return FLOAT32, 4; }
fn numeric<T>(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
              values: const T[:]) -> bool {
    let dtype, width = layout(values);
    if values.len > 0x7FFFFFFD / width { return goose_wire_bson::invalid_length(ws, 0); }
    if !header(doc, ws, dtype, 0, values.len as u64, (values.len * width) as u64) { return false; }
    var buffer: u8[..256] = [];
    var at: i64 = 0;
    while at < values.len {
        let end = min(values.len, at + 256 / width);
        let count = (end - at) as u64;
        if !goose_wire_workspace::work(ws, count, 0) { return false; }
        buffer.resize(0, 0);
        for value in values[at..end] { pack(buffer, value); }
        if !goose_wire_workspace::cancellation_probe(ws, count, 0) ||
           !goose_wire_tape::append_bytes(doc, ws, buffer, 0) { return false; }
        at = end;
    }
    return true;
}
fn append_int8(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, values: const i8[:]) -> bool {
    return numeric(doc, ws, values);
}
fn append_float32(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, values: const f32[:]) -> bool {
    return numeric(doc, ws, values);
}
