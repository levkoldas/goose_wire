namespace goose_wire_protobuf;
import std;
import model;
import error;
import workspace;

// https://protobuf.dev/programming-guides/encoding/ and
// https://github.com/protocolbuffers/protobuf-go/blob/master/encoding/protowire/wire.go
// A Field borrows no memory. [start,next) is the exact record, [payload,end)
// excludes the tag, length and (for groups) the matching end tag. Offsets are
// relative to the supplied input, even when starting with a nonzero cursor.
let VARINT: u8 = 0;
let FIXED64: u8 = 1;
let LENGTH: u8 = 2;
let GROUP: u8 = 3;
let END_GROUP: u8 = 4;
let FIXED32: u8 = 5;
let MAX_FIELD: u32 = 536870911;
let MAX_MESSAGE: u64 = 2147483647;
// Also cap recursion when callers opt into a very large logical depth limit.
let MAX_NESTING: u32 = 100;
struct Field {
    number: u32 = 0, wire: u8 = 0, bits: u64 = 0,
    start: i64 = 0, payload: i64 = 0, end: i64 = 0, next: i64 = 0
}
fn begin(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return goose_wire_workspace::begin(ws, goose_wire_model::Format.Protobuf, ws.limits, 0);
}
fn syntax(ws: goose_wire_workspace::DecodeWorkspace&, at: i64, detail: const u8[:]) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, at as u64, detail);
}
fn limit(ws: goose_wire_workspace::DecodeWorkspace&, at: i64, detail: const u8[:]) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, at as u64, detail);
}
fn truncated(ws: goose_wire_workspace::DecodeWorkspace&, at: i64) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnexpectedEnd, at as u64, "truncated protobuf field");
}
fn depth_ok(ws: goose_wire_workspace::DecodeWorkspace&, depth: u32, at: i64) -> bool {
    if depth > min(MAX_NESTING, ws.limits.depth) { return limit(ws, at, "protobuf recursion limit exceeded"); }
    ws.accounting.max_depth = max(ws.accounting.max_depth, depth);
    return goose_wire_workspace::work(ws, 1, at as u64);
}
fn consume_varint(data: const u8[:], at: i64&, ws: goose_wire_workspace::DecodeWorkspace&) -> u64, bool {
    if at < 0 || at > data.len { return 0, syntax(ws, 0, "invalid protobuf varint offset"); }
    if !goose_wire_workspace::work(ws, 1, at as u64) { return 0, false; }
    var result: u64 = 0;
    var shift: u32 = 0;
    loop {
        if at >= data.len { return 0, truncated(ws, data.len); }
        let byte = data[at];
        if shift == 63 && byte > 1 { return 0, syntax(ws, at, "protobuf varint overflow"); }
        result |= ((byte & 127) as u64) << shift;
        at++;
        if byte < 128 { return result, true; }
        shift += 7;
    }
}
fn consume_bits(data: const u8[:], at: i64&, wire: u8, ws: goose_wire_workspace::DecodeWorkspace&) -> u64, bool {
    if wire == VARINT { return consume_varint(data, at, ws); }
    if at < 0 || at > data.len { return 0, syntax(ws, 0, "invalid protobuf number offset"); }
    if wire != FIXED32 && wire != FIXED64 { return 0, syntax(ws, at, "expected a numeric wire type"); }
    let count: i64 = if wire == FIXED32 { 4 } else { 8 };
    if data.len - at < count { return 0, truncated(ws, data.len); }
    if !goose_wire_workspace::work(ws, count as u64, at as u64) { return 0, false; }
    var result: u64 = 0;
    for i in count { result |= (data[at + i] as u64) << (i * 8); }
    at += count;
    return result, true;
}
recursive fn scan_field(data: const u8[:], start: i64, depth: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> Field, bool {
    if start < 0 || start > data.len { return Field {}, syntax(ws, 0, "invalid protobuf field offset"); }
    var at = start;
    let tag, ok = consume_varint(data, at, ws);
    if !ok { return Field {}, false; }
    if tag < 8 || tag > 0xFFFFFFFF || (tag & 7) > 5 || at - start > 5 {
        return Field {}, syntax(ws, start, "invalid protobuf tag");
    }
    var f = Field { number: (tag >> 3) as u32, wire: (tag & 7) as u8, start: start, payload: at };
    if f.wire == LENGTH {
        let n, valid = consume_varint(data, at, ws);
        if !valid { return Field {}, false; }
        if n > MAX_MESSAGE || at - f.payload > 5 { return Field {}, syntax(ws, f.payload, "invalid protobuf length"); }
        if n > (data.len - at) as u64 { return Field {}, truncated(ws, data.len); }
        f.payload = at;
        at += n as i64;
    } else if f.wire == GROUP {
        if !depth_ok(ws, depth + 1, start) { return Field {}, false; }
        loop {
            let child, valid = scan_field(data, at, depth + 1, ws);
            if !valid { return Field {}, false; }
            if child.wire == END_GROUP {
                if child.number != f.number { return Field {}, syntax(ws, at, "mismatched protobuf end group"); }
                f.end = at;
                f.next = child.next;
                return f, true;
            }
            at = child.next;
        }
    } else if f.wire != END_GROUP {
        let bits, valid = consume_bits(data, at, f.wire, ws);
        if !valid { return Field {}, false; }
        f.bits = bits;
    }
    f.end = at; f.next = at;
    return f, true;
}
// For embedded metadata pass admitted=true when the enclosing reader already
// charged the input. Call while cursor < data.len. Failure leaves cursor intact.
fn read_field(data: const u8[:], cursor: i64&, ws: goose_wire_workspace::DecodeWorkspace&, admitted: bool = false) -> Field, bool {
    if cursor < 0 || cursor > data.len { return Field {}, syntax(ws, 0, "invalid protobuf cursor"); }
    let f, ok = scan_field(data, cursor, 0, ws);
    if !ok { return Field {}, false; }
    if f.wire == END_GROUP { return Field {}, syntax(ws, cursor, "unexpected protobuf end group"); }
    if !admitted && !goose_wire_workspace::admit_input(ws, (f.next - cursor) as u64, cursor as u64) { return Field {}, false; }
    cursor = f.next;
    return f, true;
}
fn read_packed(data: const u8[:], cursor: i64&, wire: u8, ws: goose_wire_workspace::DecodeWorkspace&) -> u64, bool {
    if cursor < 0 || cursor > data.len { return 0, syntax(ws, 0, "invalid packed cursor"); }
    var at = cursor;
    let value, ok = consume_bits(data, at, wire, ws);
    if ok { cursor = at; }
    return value, ok;
}
fn zigzag(value: i64) -> u64 { ((value as! u64) << 1) ^ ((value >> 63) as! u64) }
fn unzigzag(value: u64) -> i64 {
    let n = (value >> 1) as i64;
    return if (value & 1) == 0 { n } else { ~n };
}
fn append_varint<A>(buf: A&, bits: u64) {
    var rest = bits;
    while rest >= 128 { buf.push(((rest & 127) | 128) as u8); rest >>= 7; }
    buf.push(rest as u8);
}
// Foreign enclosing codecs (notably ORC) own result accounting for their
// metadata. A standalone protobuf operation owns exactly its appended bytes.
fn release_output(ws: goose_wire_workspace::DecodeWorkspace&, amount: u64) {
    if ws.output_is_scratch {
        assert(goose_wire_workspace::release_component_scratch(ws, goose_wire_model::MemoryComponent.ByteSpool, amount, 0));
    } else if ws.format == goose_wire_model::Format.Protobuf {
        assert(goose_wire_workspace::release_result(ws, amount, 0));
    }
}
fn rollback_output(out: u8[>..<]&, start: i64, ws: goose_wire_workspace::DecodeWorkspace&) {
    release_output(ws, (out.len - start) as u64);
    out.resize(start, 0);
}
fn output(out: u8[>..<]&, data: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let start = out.len;
    if !goose_wire_workspace::admit_native_bytes(ws, start as u64, data.len as u64, start as u64) { return false; }
    if ws.output_is_scratch {
        if !goose_wire_workspace::work(ws, data.len as u64, start as u64) ||
           !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.ByteSpool, data.len as u64, start as u64) { return false; }
    } else {
        if !goose_wire_workspace::admit_output(ws, data.len as u64, start as u64) { return false; }
        if ws.format == goose_wire_model::Format.Protobuf &&
           !goose_wire_workspace::reserve_result(ws, data.len as u64, start as u64) { return false; }
    }
    var at: i64 = 0;
    while at < data.len {
        let end = at + min(256, data.len - at);
        out.append(data[at..end]);
        if !goose_wire_workspace::cancellation_probe(ws, (end - at) as u64, at as u64) {
            release_output(ws, data.len as u64);
            out.resize(start, 0);
            return false;
        }
        at = end;
    }
    return true;
}
fn check_number(number: u32, ws: goose_wire_workspace::DecodeWorkspace&, at: i64) -> bool {
    if number == 0 || number > MAX_FIELD { return syntax(ws, at, "protobuf field number out of range"); }
    return true;
}
fn emit_bits(out: u8[>..<]&, number: u32, wire: u8, bits: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var buf: u8[..15] = [];
    if number != 0 { append_varint(buf, ((number as u64) << 3) | wire); }
    if wire == VARINT { append_varint(buf, bits); }
    else if wire == FIXED64 || wire == FIXED32 {
        if wire == FIXED32 && bits > 0xFFFFFFFF { return syntax(ws, out.len, "fixed32 overflow"); }
        let count: i64 = if wire == FIXED32 { 4 } else { 8 };
        for i in count { buf.push(((bits >> (i * 8)) & 255) as u8); }
    } else { return syntax(ws, out.len, "expected numeric wire type"); }
    return output(out, buf, ws);
}
fn write_field(out: u8[>..<]&, number: u32, wire: u8, bits: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return check_number(number, ws, out.len) && emit_bits(out, number, wire, bits, ws);
}
fn write_bytes(out: u8[>..<]&, number: u32, data: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !check_number(number, ws, out.len) { return false; }
    if data.len as u64 > MAX_MESSAGE { return limit(ws, out.len, "protobuf byte field exceeds 2 GiB"); }
    var buf: u8[..10] = [];
    append_varint(buf, ((number as u64) << 3) | LENGTH);
    append_varint(buf, data.len as u64);
    let start = out.len;
    if !output(out, buf, ws) || !output(out, data, ws) { rollback_output(out, start, ws); return false; }
    return true;
}
