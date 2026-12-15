// FlatBuffers, standard 32-bit uoffset_t profile. Layout and evolution:
// https://flatbuffers.dev/internals/ and https://flatbuffers.dev/schema/
// https://github.com/google/flatbuffers/blob/master/include/flatbuffers/verifier.h
// A view borrows exactly the frame, never the following body (Arrow IPC) or
// frame. Unlike an unchecked generated accessor every hop validates its own
// range. A missing field is (0,true); malformed input is always (_,false).
namespace goose_wire_flatbuffers;
namespace W = goose_wire_workspace;
namespace M = goose_wire_model;
namespace E = goose_wire_error;
import std;
import binary;
import model;
import error;
import workspace;
import unicode;
import flatbuffers_builder;

let MAX_BUFFER: u64 = 0x7FFFFFFF;
let MAX_FIELDS: u32 = 32765;
struct Options {
    size_prefixed: bool = false,
    identifier: const u8[:] = "",
    force_defaults: bool = false,
    emit_defaults: bool = false
}
// Views need stable storage (fixed, frozen, or grow-only [>..]); Goose §5.2
// forbids storing references into grow-shrink buffers in struct fields.
struct Table {
    data: const u8[:], at: u32 = 0, vtable: u32 = 0,
    size: u32 = 0, slots: u32 = 0
}
struct Vector {
    data: const u8[:], start: u32 = 0, count: u32 = 0, stride: u32 = 0
}
fn tick(ws: W::DecodeWorkspace&, at: u32) -> bool {
    return W::work(ws, 1, at) && W::cancellation_probe(ws, 1, at);
}
fn malformed(ws: W::DecodeWorkspace&, at: u32, detail: const u8[:]) -> bool {
    return W::fail(ws, E::Category.Syntax, at, detail);
}
fn layout(size: u32, alignment: u32) -> bool {
    size != 0 && alignment != 0 && alignment <= 256 && (alignment & (alignment - 1)) == 0 && size % alignment == 0
}
fn scalar_size(width: u32) -> bool { width == 1 || width == 2 || width == 4 || width == 8 }
fn fits_bits(bits: u64, width: u32) -> bool {
    scalar_size(width) && (width == 8 || bits < (1 as u64 << (width * 8)))
}
fn extent(data: const u8[:], at: u32, size: u32, alignment: u32, ws: W::DecodeWorkspace&) -> bool {
    if !layout(size, alignment) || at % alignment != 0 {
        return malformed(ws, at, "invalid FlatBuffers layout or alignment");
    }
    if !M::within(at, size, min(MAX_BUFFER, data.len as u64)) {
        return W::fail(ws, E::Category.UnexpectedEnd, at, "FlatBuffers object outside frame");
    }
    return true;
}
fn read_bits(data: const u8[:], at: u32, width: u32, ws: W::DecodeWorkspace&) -> u64, bool {
    if !scalar_size(width) { return 0, malformed(ws, at, "invalid scalar width"); }
    if !extent(data, at, width, width, ws) || !tick(ws, at) { return 0, false; }
    if width == 8 { return binary::u64le(data, at), true; }
    if width == 4 { return binary::u32le(data, at), true; }
    if width == 2 { return binary::u16le(data, at), true; }
    return data[at], true;
}
// A referenced object is out of line: it cannot start in the enclosing
// table's inline fields or another slot of the enclosing offset vector.
fn indirect(data: const u8[:], at: u32, ws: W::DecodeWorkspace&, inline_end: u64 = 0) -> u32, bool {
    if !extent(data, at, 4, 4, ws) || !tick(ws, at) { return 0, false; }
    let delta = binary::u32le(data, at);
    let target = at as u64 + delta;
    if delta < 4 || target < inline_end || target >= min(MAX_BUFFER, data.len as u64) {
        return 0, malformed(ws, at, "invalid forward FlatBuffers offset");
    }
    return target as u32, true;
}
fn table_at(data: const u8[:], at: u32, ws: W::DecodeWorkspace&) -> Table, bool {
    let empty = Table { data };
    if !extent(data, at, 4, 4, ws) || !tick(ws, at) { return empty, false; }
    // A deduplicated vtable can be on either side. Widen *before* subtracting.
    let v = at as i64 - (binary::u32le(data, at) as! i32);
    if v < 0 || v > 0x7FFFFFFF { return empty, malformed(ws, at, "invalid vtable displacement"); }
    let vt = v as u32;
    if !extent(data, vt, 4, 2, ws) { return empty, false; }
    let length = binary::u16le(data, vt) as u32;
    let size = binary::u16le(data, vt + 2) as u32;
    if length < 4 || length % 2 != 0 || size < 4 ||
       (vt < at + size && at < vt + length) {
        return empty, malformed(ws, vt, "invalid vtable or overlapping table");
    }
    if !extent(data, vt, length, 2, ws) || !extent(data, at, size, 1, ws) { return empty, false; }
    let slots = (length - 4) / 2;
    if slots > ws.limits.members { return empty, W::fail(ws, E::Category.LimitExceeded, vt, "vtable field limit exceeded"); }
    return Table { data, at, vt, size, slots }, true;
}
// For callers already driving a workspace (e.g. Arrow metadata).
fn root_table(data: const u8[:], ws: W::DecodeWorkspace&, options: Options = Options {}) -> Table, bool {
    let empty = Table { data };
    if data.len as u64 > MAX_BUFFER { return empty, W::fail(ws, E::Category.LimitExceeded, 0, "FlatBuffers frame exceeds signed offset domain"); }
    var start: u32 = 0;
    if options.size_prefixed {
        if !extent(data, 0, 4, 4, ws) { return empty, false; }
        if binary::u32le(data, 0) != data.len - 4 {
            return empty, W::fail(ws, E::Category.InvalidLength, 0, "FlatBuffers size prefix mismatch");
        }
        start = 4;
    }
    var header = start + 4;
    if options.identifier.len != 0 {
        if options.identifier.len != 4 { return empty, W::fail(ws, E::Category.InvalidLength, header, "file identifier must be four bytes"); }
        if !extent(data, header, 4, 4, ws) { return empty, false; }
        if data[header..header + 4] != options.identifier { return empty, W::fail(ws, E::Category.TypeMismatch, header, "wrong FlatBuffers file identifier"); }
        header += 4;
    }
    let at, found = indirect(data, start, ws);
    if !found { return empty, false; }
    let table, valid = table_at(data, at, ws);
    if !valid { return empty, false; }
    if at < header || table.vtable < header { return empty, malformed(ws, at, "root overlaps header"); }
    return table, true;
}
// Checks the envelope/root only. Use verify for a schema-directed full walk.
fn open(data: const u8[:], ws: W::DecodeWorkspace&, options: Options = Options {}) -> Table, bool {
    if !W::begin(ws, M::Format.FlatBuffers, ws.limits, 0) || !W::admit_input(ws, data.len as u64, 0) { return Table { data }, false; }
    let table, ok = root_table(data, ws, options);
    if ok { ws.state = M::State.Complete; }
    return table, ok;
}
fn field(table: Table, id: u32, width: u32, alignment: u32, ws: W::DecodeWorkspace&) -> u32, bool {
    if !tick(ws, table.at) { return 0, false; }
    if id >= table.slots { return 0, true; }
    if table.slots > MAX_FIELDS || table.vtable > 0x7FFFFFFF || table.at > 0x7FFFFFFF {
        return 0, malformed(ws, table.at, "invalid table view");
    }
    let entry = table.vtable + 4 + id * 2;
    if !extent(table.data, entry, 2, 2, ws) { return 0, false; }
    let delta = binary::u16le(table.data, entry) as u32;
    if delta == 0 { return 0, true; }
    if delta < 4 || !M::within(delta, width, table.size) { return 0, malformed(ws, entry, "field outside table"); }
    if !extent(table.data, table.at + delta, width, alignment, ws) { return 0, false; }
    return table.at + delta, true;
}
fn scalar(table: Table, id: u32, width: u32, default_bits: u64, ws: W::DecodeWorkspace&) -> u64, bool {
    if !fits_bits(default_bits, width) { return 0, W::fail(ws, E::Category.Range, table.at, "scalar default outside width"); }
    let at, valid = field(table, id, width, width, ws);
    if !valid { return 0, false; }
    if at == 0 { return default_bits, true; }
    return read_bits(table.data, at, width, ws);
}
fn target(table: Table, id: u32, ws: W::DecodeWorkspace&) -> u32, bool {
    let at, ok = field(table, id, 4, 4, ws);
    if !ok || at == 0 { return 0, ok; }
    return indirect(table.data, at, ws, table.at as u64 + table.size);
}
fn child(table: Table, id: u32, ws: W::DecodeWorkspace&) -> Table, bool {
    let at, ok = target(table, id, ws);
    if !ok || at == 0 { return Table { table.data }, ok; }
    return table_at(table.data, at, ws);
}
fn vector_at(data: const u8[:], at: u32, width: u32, alignment: u32, ws: W::DecodeWorkspace&) -> Vector, bool {
    let empty = Vector { data };
    if !extent(data, at, 4, 4, ws) || !tick(ws, at) { return empty, false; }
    let count = binary::u32le(data, at);
    if count > ws.limits.elements { return empty, W::fail(ws, E::Category.LimitExceeded, at, "vector element limit exceeded"); }
    let start = at + 4;
    if !layout(width, alignment) || (count != 0 && start % alignment != 0) { return empty, malformed(ws, at, "invalid vector alignment"); }
    if !M::within(start, count as u64 * width, min(MAX_BUFFER, data.len as u64)) {
        return empty, W::fail(ws, E::Category.UnexpectedEnd, at, "vector outside frame");
    }
    return Vector { data, start, count, width }, true;
}
fn vector(table: Table, id: u32, width: u32, alignment: u32, ws: W::DecodeWorkspace&) -> Vector, bool {
    let at, ok = target(table, id, ws);
    if !ok || at == 0 { return Vector { table.data }, ok; }
    return vector_at(table.data, at, width, alignment, ws);
}
fn element(v: Vector, index: u32, ws: W::DecodeWorkspace&) -> u32, bool {
    if index >= v.count || v.stride == 0 || !M::within(v.start, (index as u64 + 1) * v.stride, min(MAX_BUFFER, v.data.len as u64)) {
        return 0, W::fail(ws, E::Category.Range, v.start, "vector index outside bounds");
    }
    return v.start + index * v.stride, tick(ws, v.start);
}
fn element_target(v: Vector, index: u32, ws: W::DecodeWorkspace&) -> u32, bool {
    if v.stride != 4 { return 0, malformed(ws, v.start, "expected offset vector"); }
    let at, ok = element(v, index, ws);
    if !ok { return 0, false; }
    return indirect(v.data, at, ws, v.start as u64 + v.count as u64 * v.stride);
}
fn element_table(v: Vector, index: u32, ws: W::DecodeWorkspace&) -> Table, bool {
    let at, ok = element_target(v, index, ws);
    if !ok { return Table { v.data }, false; }
    return table_at(v.data, at, ws);
}
// Only disable UTF-8 for external protocols specifying opaque strings (Arrow metadata).
fn string_at(data: const u8[:], at: u32, ws: W::DecodeWorkspace&, validate_utf8: bool = true) -> const u8[:], bool {
    if !extent(data, at, 4, 4, ws) || !tick(ws, at) { return data[..0], false; }
    let count = binary::u32le(data, at);
    if count > ws.limits.string_bytes { return data[..0], W::fail(ws, E::Category.LimitExceeded, at, "string byte limit exceeded"); }
    let start = at + 4;
    if !M::within(start, count as u64 + 1, min(MAX_BUFFER, data.len as u64)) {
        return data[..0], W::fail(ws, E::Category.UnexpectedEnd, at, "string outside frame");
    }
    if data[start + count] != 0 { return data[..0], malformed(ws, start + count, "missing FlatBuffers string terminator"); }
    let text = data[start..start + count];
    if validate_utf8 && !goose_wire_unicode::validate_text(text, ws, start) { return data[..0], false; }
    return text, true;
}
fn string_field(table: Table, id: u32, ws: W::DecodeWorkspace&, validate_utf8: bool = true) -> const u8[:], bool {
    let at, ok = target(table, id, ws);
    if !ok || at == 0 { return table.data[..0], ok; }
    return string_at(table.data, at, ws, validate_utf8);
}
