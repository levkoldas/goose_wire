namespace goose_wire_avro;
import std;
import avro_schema;
import model;
import workspace;
import error;
import json_format;
import numeric_limb;

// https://avro.apache.org/docs/1.12.0/specification/#binary-encoding
// Cursor is local until a complete value succeeds. The enclosing operation
// admits exactly the input it consumes, not the uncompressed block a second time.
fn need(input: const u8[:], at: i64, n: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if n < 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, at as u64, "negative Avro length"); }
    if n > input.len - at { return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnexpectedEnd, input.len as u64, "truncated Avro datum"); }
    return goose_wire_workspace::work(ws, n as u64, at as u64);
}
fn get_long(input: const u8[:], at: i64&, ws: goose_wire_workspace::DecodeWorkspace&, bits: u32 = 64) -> i64, bool {
    var value: u64 = 0; var shift: u32 = 0;
    while shift < bits {
        if !need(input, at, 1, ws) { return 0, false; }
        let b = input[at]; at++;
        let payload = (b & 127) as u64;
        if bits - shift < 7 && payload >= (1 as u64 << (bits - shift)) { break; }
        value |= payload << shift;
        if b < 128 {
            let positive = (value >> 1) as i64;
            return if value & 1 == 0 { positive } else { -1 - positive }, true;
        }
        shift += 7;
    }
    return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, (at - 1) as u64, "Avro varint exceeds its declared width");
}
fn get_le(input: const u8[:], at: i64&, n: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> u64, bool {
    if !need(input, at, n, ws) { return 0, false; }
    var v: u64 = 0;
    for j in n { v |= input[at + j] as u64 << (j * 8); }
    at += n;
    return v, true;
}
fn get_span(input: const u8[:], at: i64&, ws: goose_wire_workspace::DecodeWorkspace&, fixed: i64 = -1) -> Span, bool {
    var count = fixed;
    if fixed < 0 {
        let n, ok = get_long(input, at, ws);
        if !ok { return Span {}, false; }
        count = n;
    }
    if !need(input, at, count, ws) || !goose_wire_workspace::admit_extent(ws, 0, count as u64, ws.limits.string_bytes, at as u64, "Avro string limit") { return Span {}, false; }
    let begin = at; at += count;
    return Span { begin, at }, true;
}
struct Block { count: i64 = 0, end: i64 = -1 }
// Never allocate based on a count. Nulls, empty records and fixed(0) can be
// zero bytes; cap the *cumulative* item count even in sized blocks. See
// https://github.com/apache/avro/blob/main/lang/java/avro/src/main/java/org/apache/avro/SystemLimitException.java
fn next_block(input: const u8[:], at: i64&, total: u64, limit: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> Block, bool {
    let signed, ok = get_long(input, at, ws);
    if !ok { return Block {}, false; }
    var batch = Block { count: signed };
    if signed < 0 {
        if signed == (-9223372036854775807 - 1) { return batch, goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, at as u64, "Avro block count overflow"); }
        batch.count = -signed;
        let n, valid = get_long(input, at, ws);
        if !valid || !need(input, at, n, ws) { return batch, false; }
        batch.end = at + n;
    }
    return batch, goose_wire_workspace::admit_extent(ws, total, batch.count as u64, limit, at as u64, "Avro collection item limit");
}
fn block_end(batch: Block, at: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return batch.end == -1 || batch.end == at || goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, at as u64, "wrong Avro collection block size");
}
fn emit(out: u8[>..<]&, text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !ws.output_is_scratch {
        return goose_wire_workspace::reserve_result(ws, text.len as u64, out.len as u64) && goose_wire_json::emit(out, text, ws);
    }
    return goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.ByteSpool, text.len as u64, 0) && copy_chunks(out, text, ws);
}
fn emit_string(text: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let count, ok = goose_wire_json::checked_string_size(text, ws);
    return ok && goose_wire_workspace::reserve_result(ws, count, out.len as u64) &&
        goose_wire_json::append_string_validated(text, out, ws, count);
}
fn rollback_output(out: u8[>..<]&, start: i64, before: u64, ws: goose_wire_workspace::DecodeWorkspace&) {
    out.resize(start, 0);
    assert(goose_wire_workspace::release_result(ws, ws.accounting.result_bytes - before, 0));
}
fn put_long(out: u8[>..<]&, n: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var z: u64 = if n >= 0 { n as u64 << 1 } else { ((-1 - n) as u64 << 1) | 1 };
    var bytes: u8[..10] = [];
    while z >= 128 { bytes.push((z & 127) as u8 | 128); z >>= 7; }
    bytes.push(z as u8);
    return emit(out, bytes, ws);
}
fn put_le(out: u8[>..<]&, value: u64, width: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var bytes: u8[..8] = [];
    for i in width { bytes.push(((value >> (8 * i)) & 255) as u8); }
    return emit(out, bytes, ws);
}
fn put_bytes(out: u8[>..<]&, text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return goose_wire_workspace::admit_extent(ws, 0, text.len as u64, ws.limits.string_bytes, 0, "Avro string limit") &&
           put_long(out, text.len, ws) && emit(out, text, ws);
}
fn logical_integer(t: Type, value: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if t.logical == Logical.TimeMillis && (value < 0 || value >= 86400000) ||
       t.logical == Logical.TimeMicros && (value < 0 || value >= 86400000000) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "Avro time outside a single day");
    }
    return true;
}
fn uuid_text(text: const u8[:]) -> bool {
    if text.len != 36 { return false; }
    for c, i in text {
        if i == 8 || i == 13 || i == 18 || i == 23 { if c != '-' { return false; } }
        else if !(c >= '0' && c <= '9' || c >= 'A' && c <= 'F' || c >= 'a' && c <= 'f') { return false; }
    }
    return true;
}
// Require |coefficient| < 10^precision. Compare with an exact base-2^32
// boundary only when byte length alone cannot settle the answer. The signed
// negative case compares one's complement to 10^p - 1 (no large negation).
fn decimal_fits(bytes: const u8[:], precision: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if bytes.len == 0 { return false; }
    let negative = bytes[0] >= 128;
    let mask: u8 = if negative { 255 } else { 0 };
    var i: i64 = 0;
    while i < bytes.len && bytes[i] == mask {
        if !goose_wire_workspace::work(ws, 1, i as u64) { return false; }
        i++;
    }
    let len = bytes.len - i;
    if len <= precision / 3 { return true; }
    if len > precision / 2 + 1 { return false; }
    let saved = goose_wire_workspace::mark(ws);
    defer assert(goose_wire_workspace::restore(ws, saved));
    if !goose_wire_workspace::reserve_array(ws, (precision / 8 + 4) as u64, 4, 0) { return false; }
    var bound: u32[>..<] = []; bound.push(1);
    if !goose_wire_numeric_limb::power5(bound, precision, ws, 0) || !goose_wire_numeric_limb::shift(bound, precision, ws, 0) { return false; }
    if negative {
        var limb: i64 = 0;
        while bound[limb] == 0 {
            if !goose_wire_workspace::work(ws, 1, 0) { return false; }
            bound[limb] = 0xFFFFFFFF; limb++;
        }
        bound[limb]--;
    }
    var pos = max(len, bound.len * 4);
    while pos > 0 {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        pos--;
        let x: u8 = if pos < len { bytes[bytes.len - 1 - pos] ^ mask } else { 0 };
        let y: u8 = if pos / 4 < bound.len { ((bound[pos / 4] >> (8 * (pos % 4))) & 255) as u8 } else { 0 };
        if x != y { return x < y; }
    }
    return false;
}
// Java BigDecimalConversion: a bytes sub-datum and signed int scale, both
// inside the outer bytes. Duration uses three unsigned little-endian words.
// https://github.com/apache/avro/blob/main/lang/java/avro/src/main/java/org/apache/avro/Conversions.java
fn big_decimal(bytes: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> Span, i32, bool {
    var at: i64 = 0;
    let magnitude, ok = get_span(bytes, at, ws);
    if !ok { return Span {}, 0, false; }
    let scale, valid = get_long(bytes, at, ws, 32);
    if !valid { return Span {}, 0, false; }
    if at != bytes.len || magnitude.start == magnitude.end { return Span {}, 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, at as u64, "invalid big-decimal payload"); }
    return magnitude, scale as i32, true;
}
struct Duration { months: u32, days: u32, millis: u32 }
fn duration(bytes: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> Duration, bool {
    if bytes.len != 12 { return Duration { 0, 0, 0 }, goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "invalid duration length"); }
    var at: i64 = 0;
    let months, a = get_le(bytes, at, 4, ws); let days, b = get_le(bytes, at, 4, ws); let ms, c = get_le(bytes, at, 4, ws);
    return Duration { months as u32, days as u32, ms as u32 }, a && b && c;
}
fn duration_bytes(value: Duration) -> u8[12] {
    var bytes: u8[12] = [0; 12];
    for i in 0..4 {
        bytes[i] = ((value.months >> (8 * i)) & 255) as u8;
        bytes[4 + i] = ((value.days >> (8 * i)) & 255) as u8;
        bytes[8 + i] = ((value.millis >> (8 * i)) & 255) as u8;
    }
    return bytes;
}
fn logical_bytes(t: Type, text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if t.logical == Logical.UUID && t.kind == Kind.String && !uuid_text(text) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, 0, "invalid UUID spelling"); }
    if t.logical == Logical.Decimal && !decimal_fits(text, t.precision, ws) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "decimal exceeds declared precision"); }
    if t.logical == Logical.BigDecimal { let value, scale, ok = big_decimal(text, ws); return ok; }
    return true;
}
