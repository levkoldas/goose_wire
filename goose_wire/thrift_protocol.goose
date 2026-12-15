namespace goose_wire_thrift;
namespace w = goose_wire_workspace;
namespace m = goose_wire_model;
namespace e = goose_wire_error;
namespace j = goose_wire_json;
namespace n = goose_wire_number;
import std;
import binary;
import model;
import workspace;
import error;
import unicode;
import json_format;
import integer;
import number;

// https://github.com/apache/thrift/blob/master/doc/specs/thrift-compact-protocol.md
// https://github.com/apache/thrift/blob/master/doc/specs/thrift-binary-protocol.md
// https://github.com/apache/thrift/blob/master/lib/java/src/main/java/org/apache/thrift/protocol/TJSONProtocol.java
// TType numbers, not Compact nibbles. STRING is also the wire type of binary.
let STOP: u8 = 0;
let BOOL: u8 = 2;
let BYTE: u8 = 3;
let DOUBLE: u8 = 4;
let I16: u8 = 6;
let I32: u8 = 8;
let I64: u8 = 10;
let STRING: u8 = 11;
let STRUCT: u8 = 12;
let MAP: u8 = 13;
let SET: u8 = 14;
let LIST: u8 = 15;
let UUID: u8 = 16;
let CALL: u8 = 1;
let REPLY: u8 = 2;
let EXCEPTION: u8 = 3;
let ONEWAY: u8 = 4;
enum Protocol { Binary, Compact, JSON }
enum Unknown { Skip, Reject, Preserve }
struct Options {
    protocol: Protocol = Protocol.Binary,
    unknown: Unknown = Unknown.Skip,
    strict_read: bool = true,
    strict_write: bool = true
}
// Low-level cursors operate inside an active workspace, including a containing
// file format's operation. At each struct start set previous=0; pass the last
// Field.id to read_field/write_field. Compact bool fields have no payload:
// read_bool consumes Field.boolean; write_field takes the value directly.
struct Reader {
    ws: w::DecodeWorkspace&, protocol: Protocol = Protocol.Compact,
    at: i64 = 0, prepaid: bool = false
}
// Embedded cursors leave result ownership to their caller (e.g. a Parquet
// footer). Public tape writers own their appended suffix and bill it here.
struct Writer { out: u8[>..<]&, ws: w::DecodeWorkspace&, protocol: Protocol = Protocol.Compact, owned: bool = false }
struct Field { kind: u8 = STOP, id: i16 = 0, boolean: u8 = 0 }
struct Collection { key: u8 = STOP, value: u8 = STOP, count: u64 = 0 }
fn bad(r: Reader&, detail: const u8[:]) -> bool {
    return w::fail(r.ws, e::Category.Syntax, r.at as u64, detail);
}
fn mismatch(ws: w::DecodeWorkspace&, at: u64, detail: const u8[:]) -> bool {
    return w::fail(ws, e::Category.TypeMismatch, at, detail);
}
fn advance(input: const u8[:], r: Reader&, count: u64) -> bool {
    if r.at < 0 || r.at > input.len || count > (input.len - r.at) as u64 {
        return w::fail(r.ws, e::Category.UnexpectedEnd, input.len as u64, "truncated Thrift input");
    }
    if !w::work(r.ws, count, r.at as u64) || (!r.prepaid && !w::admit_input(r.ws, count, r.at as u64)) { return false; }
    r.at += count as i64;
    return true;
}
fn octet(input: const u8[:], r: Reader&) -> u8, bool {
    if !advance(input, r, 1) { return 0, false; }
    return input[r.at - 1], true;
}
fn fixed(input: const u8[:], r: Reader&, size: u32, little: bool = false) -> u64, bool {
    if size > 8 { return 0, bad(r, "invalid fixed width"); }
    let start = r.at;
    if !advance(input, r, size) { return 0, false; }
    var bits: u64 = 0;
    for i in size { bits = (bits << 8) | input[if little { r.at - 1 - i } else { start + i }]; }
    return bits, true;
}
fn read_varint(input: const u8[:], r: Reader&, bits: u32) -> u64, bool {
    var result: u64 = 0;
    var shift: u32 = 0;
    while shift < bits && bits <= 64 {
        let b, ok = octet(input, r);
        if !ok { return 0, false; }
        if bits - shift < 7 && b >= (1 as u64 << (bits - shift)) { break; }
        result |= ((b & 127) as u64) << shift;
        if b < 128 { return result, true; }
        shift += 7;
    }
    return 0, w::fail(r.ws, e::Category.Range, r.at as u64, "Compact varint exceeds declared width");
}
fn admit(p: Writer&, size: u64) -> bool {
    let at = p.out.len as u64;
    return w::admit_native_bytes(p.ws, at, size, at) && w::admit_output(p.ws, size, at) &&
        (!p.owned || w::reserve_result(p.ws, size, at));
}
fn emit(p: Writer&, bytes: const u8[:]) -> bool {
    if !admit(p, bytes.len as u64) { return false; }
    var pos: i64 = 0;
    while pos < bytes.len {
        let end = pos + min(256, bytes.len - pos);
        p.out.append(bytes[pos..end]);
        if !w::cancellation_probe(p.ws, (end - pos) as u64, p.out.len as u64) { return false; }
        pos = end;
    }
    return true;
}
fn put(p: Writer&, b: u8) -> bool {
    if !admit(p, 1) { return false; }
    p.out.push(b);
    return w::cancellation_probe(p.ws, 1, p.out.len as u64);
}
fn put_fixed(p: Writer&, value: u64, size: u32, little: bool = false) -> bool {
    if size > 8 { return mismatch(p.ws, p.out.len as u64, "invalid fixed width"); }
    var buf: u8[..8] = [];
    for i in size {
        let shift = (if little { i } else { size - 1 - i }) * 8;
        buf.push((value >> shift) as! u8);
    }
    return emit(p, buf);
}
fn write_varint(p: Writer&, value: u64) -> bool {
    var buf: u8[..10] = [];
    var x = value;
    while x >= 128 { buf.push((x as! u8) | 128); x >>= 7; }
    buf.push(x as u8);
    return emit(p, buf);
}
fn compact_code(kind: u8) -> u8 {
    let table: u8[17] = [0,0,1,3,7,0,4,0,5,0,6,8,12,11,10,9,13];
    return if kind <= UUID { table[kind] } else { 0 };
}
fn from_compact(code: u8) -> u8 {
    let table: u8[16] = [0,BOOL,BOOL,BYTE,I16,I32,I64,DOUBLE,STRING,LIST,SET,MAP,STRUCT,UUID,0,0];
    return table[code & 15];
}
fn json_type(kind: u8) -> const u8[:] {
    let names: const u8[:][17] = ["","","tf","i8","dbl","","i16","","i32","","i64","str","rec","map","set","lst","uid"];
    return if kind <= UUID { names[kind] } else { "" };
}
fn skip_space(input: const u8[:], r: Reader&) -> bool {
    if r.at < 0 || r.at > input.len { return w::fail(r.ws, e::Category.APIState, 0, "invalid Thrift cursor"); }
    while r.at < input.len && j::whitespace(input[r.at]) { if !advance(input, r, 1) { return false; } }
    return true;
}
fn syntax(input: const u8[:], r: Reader&, c: u8) -> bool {
    if !skip_space(input, r) { return false; }
    let b, ok = octet(input, r);
    return ok && (b == c || bad(r, "unexpected TJSON delimiter"));
}
fn separator(input: const u8[:], r: Reader&, c: u8) -> bool { return r.protocol != Protocol.JSON || syntax(input, r, c); }
fn punctuation(p: Writer&, c: u8) -> bool { return p.protocol != Protocol.JSON || put(p, c); }
// The only decoding scratch proportional to a JSON scalar is its unescaped
// content. No intermediate JSON tree, and no double conversion of i64 keys.
fn quoted(input: const u8[:], r: Reader&, buf: u8[>..<]&, maximum: u64) -> bool {
    if !syntax(input, r, '"') { return false; }
    let start = r.at;
    loop {
        if r.at == input.len { return w::fail(r.ws, e::Category.UnexpectedEnd, r.at as u64, "unterminated TJSON string"); }
        let c = input[r.at];
        if c == '"' { return advance(input, r, 1) && goose_wire_unicode::validate_text(buf, r.ws, start as u64); }
        if c < 32 { return bad(r, "control in TJSON string"); }
        if c == '\\' {
            var decoded: u8[..32] = [];
            let used = j::escape_run(input[r.at..r.at + min(32, input.len - r.at)], decoded);
            if used == 0 { return bad(r, "invalid TJSON escape"); }
            if !w::admit_extent(r.ws, buf.len as u64, decoded.len as u64, maximum, r.at as u64, "TJSON string too long") ||
               !advance(input, r, used as u64) || !w::reserve(r.ws, decoded.len as u64, r.at as u64) { return false; }
            buf.append(decoded);
        } else {
            let at = r.at;
            var end = at + 1;
            while end < input.len && end - at < 256 && input[end] >= 32 && input[end] != '"' && input[end] != '\\' { end++; }
            let count = (end - at) as u64;
            if !w::admit_extent(r.ws, buf.len as u64, count, maximum, at as u64, "TJSON string too long") ||
               !advance(input, r, count) || !w::reserve(r.ws, count, at as u64) { return false; }
            buf.append(input[at..end]);
            if !w::cancellation_probe(r.ws, count, at as u64) { return false; }
        }
    }
}
fn json_kind(input: const u8[:], r: Reader&) -> u8, bool {
    var buf: u8[>..<] = [];
    let ok = quoted(input, r, buf, 3);
    if !w::release_scratch(r.ws, buf.len as u64, r.at as u64) || !ok { return 0, false; }
    for k in 2..17 { if buf.len != 0 && json_type(k as u8) == buf { return k as u8, true; } }
    return 0, bad(r, "unknown TJSON type");
}
fn put_kind(p: Writer&, kind: u8) -> bool { return put(p, '"') && emit(p, json_type(kind)) && put(p, '"'); }
fn width(kind: u8) -> u32 {
    if kind == BYTE { return 8; }
    if kind == I16 { return 16; }
    if kind == I32 { return 32; }
    return 64;
}
fn fits(kind: u8, x: i64) -> bool {
    return kind == I64 || (kind == I32 && x >= -2147483648 && x <= 2147483647) ||
        (kind == I16 && x >= -32768 && x <= 32767) || (kind == BYTE && x >= -128 && x <= 127);
}
fn json_number(input: const u8[:], r: Reader&, key: bool, floating: bool) -> u64, bool {
    if !skip_space(input, r) { return 0, false; }
    let quoted_number = r.at < input.len && input[r.at] == '"';
    if key && !quoted_number { return 0, bad(r, "TJSON numeric key must be quoted"); }
    if quoted_number && !advance(input, r, 1) { return 0, false; }
    let start = r.at;
    while r.at < input.len && !j::delimiter(input[r.at]) && input[r.at] != ':' && input[r.at] != '"' {
        if !w::admit_extent(r.ws, (r.at - start) as u64, 1, r.ws.limits.numeric_bytes, start as u64, "TJSON number too long") || !advance(input, r, 1) { return 0, false; }
    }
    let text = input[start..r.at];
    if quoted_number {
        let end, ok = octet(input, r);
        if !ok || end != '"' { return 0, bad(r, "invalid numeric string"); }
        if floating {
            if text == "NaN" { return 0x7FF8000000000000, true; }
            if text == "Infinity" { return 0x7FF0000000000000, true; }
            if text == "-Infinity" { return 0xFFF0000000000000, true; }
        }
        if !key { return 0, bad(r, "unexpected quoted TJSON number"); }
    }
    if floating {
        let x, ok = n::parse_f64(text, r.ws, start as u64);
        return binary::bits_of_f64(x), ok;
    }
    if text.len == 0 || text.len > 20 || text[0] == '+' || (text.len > 1 && text[0] == '0') ||
       (text.len > 2 && text[0] == '-' && text[1] == '0') { return 0, bad(r, "invalid TJSON integer"); }
    let value, parsed = goose_wire_integer::parse_signed_decimal(text);
    let x, valid = goose_wire_integer::to_i64(value);
    if !parsed || !valid { return 0, w::fail(r.ws, e::Category.Range, start as u64, "invalid TJSON signed integer"); }
    return x as! u64, true;
}
fn read_integer(input: const u8[:], r: Reader&, kind: u8, key: bool = false) -> i64, bool {
    if !fits(kind, 0) { return 0, mismatch(r.ws, r.at as u64, "expected Thrift integer"); }
    if r.protocol == Protocol.JSON {
        let raw, ok = json_number(input, r, key, false);
        let x = raw as! i64;
        return x, ok && (fits(kind, x) || w::fail(r.ws, e::Category.Range, r.at as u64, "TJSON integer out of range"));
    }
    let bits = width(kind);
    if r.protocol == Protocol.Compact && kind != BYTE {
        let raw, ok = read_varint(input, r, bits);
        let value = (raw >> 1) as i64;
        return if raw & 1 == 0 { value } else { -1 - value }, ok;
    }
    let raw, ok = fixed(input, r, bits / 8);
    if kind == BYTE { return raw as! i8, ok; }
    if kind == I16 { return raw as! i16, ok; }
    if kind == I32 { return raw as! i32, ok; }
    return raw as! i64, ok;
}
fn write_integer(p: Writer&, kind: u8, value: i64, key: bool = false) -> bool {
    if !fits(kind, value) { return w::fail(p.ws, e::Category.Range, p.out.len as u64, "Thrift integer out of range"); }
    if p.protocol == Protocol.JSON {
        var text: u8[..22] = [];
        if key { text.push('"'); }
        format(text, value);
        if key { text.push('"'); }
        return emit(p, text);
    }
    if p.protocol == Protocol.Compact && kind != BYTE {
        let raw = (value as! u64) << 1;
        return write_varint(p, if value < 0 { raw ^ 0xFFFFFFFFFFFFFFFF } else { raw });
    }
    return put_fixed(p, value as! u64, width(kind) / 8);
}
fn read_bool(input: const u8[:], r: Reader&, field: Field, key: bool = false) -> bool, bool {
    if r.protocol == Protocol.JSON {
        let x, ok = read_integer(input, r, BYTE, key);
        return x == 1, ok && (x == 0 || x == 1 || bad(r, "invalid TJSON boolean"));
    }
    if r.protocol == Protocol.Compact && field.boolean != 0 { return field.boolean == 1, true; }
    let b, ok = octet(input, r);
    return b == 1, ok && (b == 1 || (r.protocol == Protocol.Binary && b == 0) || (r.protocol == Protocol.Compact && b == 2) || bad(r, "invalid Thrift boolean"));
}
fn write_bool(p: Writer&, value: bool, key: bool = false) -> bool {
    if p.protocol == Protocol.JSON { return write_integer(p, BYTE, if value { 1 } else { 0 }, key); }
    return put(p, if value { 1 } else if p.protocol == Protocol.Compact { 2 } else { 0 });
}
fn read_double_bits(input: const u8[:], r: Reader&, key: bool = false) -> u64, bool {
    if r.protocol == Protocol.JSON { return json_number(input, r, key, true); }
    return fixed(input, r, 8, r.protocol == Protocol.Compact);
}
fn write_double_bits(p: Writer&, bits: u64, key: bool = false) -> bool {
    if p.protocol != Protocol.JSON { return put_fixed(p, bits, 8, p.protocol == Protocol.Compact); }
    if bits & 0x7FFFFFFFFFFFFFFF > 0x7FF0000000000000 {
        if bits != 0x7FF8000000000000 {
            return w::fail(p.ws, e::Category.UnsupportedCapability, p.out.len as u64, "TJSON cannot retain a NaN payload or sign");
        }
        return emit(p, "\"NaN\"");
    }
    if bits == 0x7FF0000000000000 { return emit(p, "\"Infinity\""); }
    if bits == 0xFFF0000000000000 { return emit(p, "\"-Infinity\""); }
    var text: u8[..64] = [];
    if key { text.push('"'); }
    if !n::append_f64(text, binary::f64_of_bits(bits)) { return w::fail(p.ws, e::Category.Range, p.out.len as u64, "cannot render TJSON double"); }
    if key { text.push('"'); }
    return emit(p, text);
}
fn read_length(input: const u8[:], r: Reader&) -> u64, bool {
    if r.protocol == Protocol.Compact {
        let nbytes, ok = read_varint(input, r, 32);
        return nbytes, ok && (nbytes <= 0x7FFFFFFF || w::fail(r.ws, e::Category.InvalidLength, r.at as u64, "invalid Compact length"));
    }
    let x, ok = read_integer(input, r, I32);
    if !ok || x < 0 { return 0, w::fail(r.ws, e::Category.InvalidLength, r.at as u64, "negative Thrift length"); }
    return x as u64, true;
}
fn write_length(p: Writer&, count: u64) -> bool {
    if count > 0x7FFFFFFF { return w::fail(p.ws, e::Category.InvalidLength, p.out.len as u64, "Thrift size exceeds i32"); }
    if p.protocol == Protocol.Compact { return write_varint(p, count); }
    return write_integer(p, I32, count as i64);
}
// Borrowed view: no allocation for Parquet statistics, offsets or skipped bytes.
fn read_binary(input: const u8[:], r: Reader&) -> const u8[:], bool {
    if r.protocol == Protocol.JSON { return input[..0], bad(r, "JSON binary requires base64 decoding"); }
    let count, ok = read_length(input, r);
    let start = r.at;
    if !ok || !w::admit_extent(r.ws, 0, count, r.ws.limits.string_bytes, start as u64, "Thrift string limit") || !advance(input, r, count) { return input[..0], false; }
    return input[start..r.at], true;
}
fn write_binary(p: Writer&, bytes: const u8[:]) -> bool {
    if p.protocol == Protocol.JSON { return mismatch(p.ws, p.out.len as u64, "JSON binary requires base64 encoding"); }
    return w::admit_extent(p.ws, 0, bytes.len as u64, p.ws.limits.string_bytes, p.out.len as u64, "Thrift string limit") &&
        write_length(p, bytes.len as u64) && emit(p, bytes);
}
fn read_field(input: const u8[:], r: Reader&, previous: i16, first: bool = true) -> Field, bool {
    if r.protocol == Protocol.JSON {
        if !skip_space(input, r) { return Field {}, false; }
        if r.at < input.len && input[r.at] == '}' { return Field {}, advance(input, r, 1); }
        if !first && !syntax(input, r, ',') { return Field {}, false; }
        let id, ok = read_integer(input, r, I16, true);
        if !ok || !syntax(input, r, ':') || !syntax(input, r, '{') { return Field {}, false; }
        let kind, valid = json_kind(input, r);
        return Field { kind, id as i16 }, valid && syntax(input, r, ':');
    }
    let byte, ok = octet(input, r);
    if !ok || byte == STOP { return Field {}, ok; }
    if r.protocol == Protocol.Binary {
        if compact_code(byte) == 0 { return Field {}, bad(r, "invalid Binary field type"); }
        let id, valid = read_integer(input, r, I16);
        return Field { byte, id as i16 }, valid;
    }
    let kind = from_compact(byte);
    if kind == STOP { return Field {}, bad(r, "invalid Compact field type"); }
    let boolean: u8 = if kind == BOOL { byte & 15 } else { 0 };
    let delta = byte >> 4;
    if delta == 0 {
        let id, valid = read_integer(input, r, I16);
        return Field { kind, id as i16, boolean }, valid;
    }
    let id = previous as i32 + delta;
    if id > 32767 { return Field {}, w::fail(r.ws, e::Category.Range, r.at as u64, "Compact field id overflow"); }
    return Field { kind, id as i16, boolean }, true;
}
fn write_field(p: Writer&, previous: i16, id: i16, kind: u8, boolean: bool = false, first: bool = true) -> bool {
    var code = compact_code(kind);
    if code == 0 { return mismatch(p.ws, p.out.len as u64, "invalid Thrift field type"); }
    if p.protocol == Protocol.JSON {
        return (first || put(p, ',')) && write_integer(p, I16, id, true) && emit(p, ":{") && put_kind(p, kind) && put(p, ':');
    }
    if p.protocol == Protocol.Binary { return put(p, kind) && write_integer(p, I16, id); }
    if kind == BOOL && !boolean { code = 2; }
    let delta = id as i32 - previous;
    if delta > 0 && delta <= 15 { return put(p, (delta as u8 << 4) | code); }
    return put(p, code) && write_integer(p, I16, id);
}
fn write_stop(p: Writer&) -> bool { return put(p, if p.protocol == Protocol.JSON { '}' } else { 0 }); }
fn check_collection(ws: w::DecodeWorkspace&, at: u64, kind: u8, h: Collection, protocol: Protocol) -> bool {
    let map = kind == MAP;
    if !map && kind != LIST && kind != SET { return mismatch(ws, at, "expected Thrift collection"); }
    if h.count > 0x7FFFFFFF { return w::fail(ws, e::Category.InvalidLength, at, "Thrift collection count exceeds i32"); }
    if !w::admit_extent(ws, 0, h.count, if map { ws.limits.members } else { ws.limits.elements }, at, "Thrift collection limit") { return false; }
    if map && h.count == 0 && protocol == Protocol.Compact { return true; }
    if compact_code(h.value) == 0 || (map && compact_code(h.key) == 0) { return w::fail(ws, e::Category.Syntax, at, "invalid Thrift element type"); }
    if map && protocol == Protocol.JSON && h.key >= STRUCT && h.key <= LIST {
        return w::fail(ws, e::Category.UnsupportedCapability, at, "TJSON object keys must be scalar");
    }
    return true;
}
fn read_collection(input: const u8[:], r: Reader&, kind: u8) -> Collection, bool {
    var h = Collection {};
    if r.protocol == Protocol.Compact {
        if kind == MAP {
            let count, ok = read_length(input, r);
            if !ok { return h, false; }
            h.count = count;
            if count > 0 {
                let types, valid = octet(input, r);
                if !valid { return h, false; }
                h.key = from_compact(types >> 4); h.value = from_compact(types);
            }
        } else {
            let tag, ok = octet(input, r);
            if !ok { return h, false; }
            h.value = from_compact(tag); h.count = tag >> 4;
            if h.count == 15 {
                let count, valid = read_length(input, r);
                if !valid { return h, false; }
                h.count = count;
            }
        }
    } else {
        if !separator(input, r, '[') { return h, false; }
        if kind == MAP {
            let key, valid = read_kind(input, r);
            if !valid || !separator(input, r, ',') { return h, false; }
            h.key = key;
        }
        let value, valid = read_kind(input, r);
        if !valid || !separator(input, r, ',') { return h, false; }
        h.value = value;
        let count, ok = read_length(input, r);
        if !ok || (kind == MAP && (!separator(input, r, ',') || !separator(input, r, '{'))) { return h, false; }
        h.count = count;
    }
    if !check_collection(r.ws, r.at as u64, kind, h, r.protocol) { return h, false; }
    // Every element occupies at least one byte, even an empty record (STOP).
    if h.count * (if kind == MAP { 2 } else { 1 }) > (input.len - r.at) as u64 {
        return h, w::fail(r.ws, e::Category.UnexpectedEnd, r.at as u64, "Thrift count exceeds remaining input");
    }
    return h, true;
}
fn read_kind(input: const u8[:], r: Reader&) -> u8, bool {
    if r.protocol == Protocol.JSON { return json_kind(input, r); }
    return octet(input, r);
}
fn write_collection(p: Writer&, kind: u8, h: Collection) -> bool {
    if !check_collection(p.ws, p.out.len as u64, kind, h, p.protocol) { return false; }
    if p.protocol == Protocol.JSON {
        return put(p, '[') && (kind != MAP || (put_kind(p, h.key) && put(p, ','))) && put_kind(p, h.value) &&
            put(p, ',') && write_length(p, h.count) && (kind != MAP || emit(p, ",{"));
    }
    if p.protocol == Protocol.Binary { return (kind != MAP || put(p, h.key)) && put(p, h.value) && write_length(p, h.count); }
    let code = compact_code(h.value);
    if kind == MAP { return write_length(p, h.count) && (h.count == 0 || put(p, (compact_code(h.key) << 4) | code)); }
    if h.count < 15 { return put(p, (h.count as u8 << 4) | code); }
    return put(p, 240 | code) && write_length(p, h.count);
}

// https://github.com/apache/thrift/blob/master/lib/java/src/main/java/org/apache/thrift/protocol/TProtocolUtil.java
// Unknown values are subject to the same limits as materialized values. The
// absolute ceiling also bounds native stack usage with a permissive caller.
fn enter(ws: w::DecodeWorkspace&, depth: u32, at: u64) -> bool {
    if !w::admit_extent(ws, depth, 1, min(ws.limits.depth, 256), at, "Thrift nesting limit") { return false; }
    ws.accounting.max_depth = max(ws.accounting.max_depth, depth + 1);
    return w::work(ws, 1, at);
}
struct Container {
    kind: u8, header: Collection = Collection {}, previous: i16 = 0, position: u64 = 0
}
fn compound(k: u8) -> bool { return k >= STRUCT && k <= LIST; }
fn open_container(input: const u8[:], r: Reader&, c: Container&, depth: u32) -> bool {
    if !enter(r.ws, depth, r.at as u64) { return false; }
    if c.kind == STRUCT { return separator(input, r, '{'); }
    let h, ok = read_collection(input, r, c.kind);
    c.header = h;
    return ok;
}
fn next_child(input: const u8[:], r: Reader&, c: Container&) -> Field, bool, bool {
    if c.kind == STRUCT {
        if c.position != 0 && !separator(input, r, '}') { return Field {}, false, false; }
        let f, ok = read_field(input, r, c.previous, c.position == 0);
        if !ok || f.kind == STOP { return f, false, ok; }
        if !w::admit_extent(r.ws, c.position, 1, r.ws.limits.members, r.at as u64, "Thrift member limit") { return f, false, false; }
        c.previous = f.id;
        c.position++;
        return f, false, true;
    }
    let map = c.kind == MAP;
    if c.position == c.header.count * (if map { 2 } else { 1 }) {
        return Field {}, false, (!map || separator(input, r, '}')) && separator(input, r, ']');
    }
    let key = map && c.position % 2 == 0;
    if !key || c.position > 0 {
        if !separator(input, r, if map && !key { ':' } else { ',' }) { return Field {}, false, false; }
    }
    c.position++;
    return Field { if key { c.header.key } else { c.header.value } }, key, true;
}
fn unuuid(buf: u8[>..<]&, r: Reader&) -> bool {
    if buf.len != 36 { return bad(r, "expected TJSON UUID"); }
    var pos: i64 = 0;
    for i in 16 {
        if i == 4 || i == 6 || i == 8 || i == 10 {
            if buf[pos] != '-' { return bad(r, "invalid UUID separator"); }
            pos++;
        }
        let h = ascii::hex_value(buf[pos]);
        let l = ascii::hex_value(buf[pos + 1]);
        if h < 0 || l < 0 { return bad(r, "invalid UUID digit"); }
        buf[i] = (h * 16 + l) as u8;
        pos += 2;
    }
    buf.resize(16, 0);
    return true;
}
fn skip_scalar(input: const u8[:], r: Reader&, field: Field, key: bool) -> bool {
    let k = field.kind;
    if k == BOOL { let value, ok = read_bool(input, r, field, key); return ok; }
    if k == DOUBLE { let bits, ok = read_double_bits(input, r, key); return ok; }
    if fits(k, 0) { let x, ok = read_integer(input, r, k, key); return ok; }
    if k == STRING || k == UUID {
        if r.protocol == Protocol.JSON {
            var buf: u8[>..<] = [];
            let ok = quoted(input, r, buf, if k == UUID { 36 } else { r.ws.limits.string_bytes });
            let reserved = buf.len as u64;
            let valid = ok && (k != UUID || unuuid(buf, r) && w::admit_extent(r.ws, 0, 16, r.ws.limits.string_bytes, r.at as u64, "Thrift UUID limit"));
            return w::release_scratch(r.ws, reserved, r.at as u64) && valid;
        }
        if k == UUID { return w::admit_extent(r.ws, 0, 16, r.ws.limits.string_bytes, r.at as u64, "Thrift UUID limit") && advance(input, r, 16); }
        let bytes, ok = read_binary(input, r);
        return ok;
    }
    return bad(r, "invalid Thrift scalar type");
}
fn skip(input: const u8[:], r: Reader&, field: Field, depth: u32 = 0, key: bool = false) -> bool {
    if !compound(field.kind) { return skip_scalar(input, r, field, key); }
    let saved = w::mark(r.ws);
    var stack: Container[>..<] = [];
    var current = Container { field.kind };
    var ok = open_container(input, r, current, depth);
    while ok {
        let child, is_key, valid = next_child(input, r, current);
        if !valid { ok = false; break; }
        if child.kind == STOP {
            if stack.len == 0 { break; }
            current = stack.pop();
            ok = w::release_scratch(r.ws, storage_size(current), r.at as u64);
        } else if compound(child.kind) {
            if !w::reserve(r.ws, storage_size(current), r.at as u64) { ok = false; break; }
            stack.push(current);
            current = Container { child.kind };
            ok = open_container(input, r, current, depth + stack.len as u32);
        } else { ok = skip_scalar(input, r, child, is_key); }
    }
    return w::restore(r.ws, saved) && ok;
}
