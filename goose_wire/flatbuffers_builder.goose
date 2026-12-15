// End-relative offsets, trimmed vtables and signed reuse follow
// https://github.com/google/flatbuffers/blob/master/include/flatbuffers/flatbuffer_builder.h
// The caller's uncommitted suffix is the backwards buffer. No second message
// allocation: reverse it once at commit, or drop the suffix on any failure.
// Use `defer discard(b);` immediately after begin_build for early returns.
namespace goose_wire_flatbuffers;
namespace W = goose_wire_workspace;
namespace M = goose_wire_model;
namespace E = goose_wire_error;
import std;
import model;
import error;
import workspace;
import unicode;

struct VtableEntry { offset: u32, prior: u32 }
struct BuiltObject { offset: u32, depth: u32, table: bool }
root struct Builder {
    out: u8[>..<]&, ws: W::DecodeWorkspace&,
    base: i64 = 0, live: bool = false, embedded: bool = false, generation: u64 = 0,
    result: u64 = 0,
    alignment: u32 = 4, nested: bool = false, end: u32 = 0, depth: u32 = 0,
    slots: u32[>..<] = [], used: u32 = 0,
    heads: u32[256] = [0; 256], vtables: VtableEntry[>..<] = [],
    objects: BuiltObject[>..<] = [], scratch: u64 = 0, slot_capacity: u32 = 0
}
fn begin_build(b: Builder&, embedded: bool = false) -> bool {
    if b.live { return W::fail(b.ws, E::Category.APIState, 0, "builder already active"); }
    if embedded {
        if b.ws.state != M::State.Active { return W::fail(b.ws, E::Category.APIState, 0, "embedded builder needs active operation"); }
    } else if !W::begin(b.ws, M::Format.FlatBuffers, b.ws.limits, 0) { return false; }
    b.base = b.out.len;
    b.live = true;
    b.embedded = embedded;
    b.generation = b.ws.generation;
    b.alignment = 4;
    b.nested = false;
    return true;
}
fn close_build(b: Builder&) {
    if b.generation == b.ws.generation { assert(W::release_scratch(b.ws, b.scratch, 0)); }
    b.scratch = 0;
    b.result = 0;
    b.slot_capacity = 0;
    b.live = false;
    b.slots.resize(0, 0);
    b.heads = [0; 256];
    b.vtables.resize(0, VtableEntry { 0, 0 });
    b.objects.resize(0, BuiltObject { 0, 0, false });
}
fn discard(b: Builder&) {
    if !b.live { return; }
    if b.out.len >= b.base { b.out.resize(b.base, 0); }
    if b.generation == b.ws.generation { assert(W::release_result(b.ws, b.result, 0)); }
    if b.generation == b.ws.generation && b.ws.state == M::State.Active {
        W::fail(b.ws, E::Category.Cancelled, 0, "FlatBuffers construction abandoned");
    }
    close_build(b);
}
fn active(b: Builder&, nested: bool) -> bool {
    if !b.live || b.generation != b.ws.generation || b.ws.state != M::State.Active || b.nested != nested ||
       b.out.len < b.base || (b.out.len - b.base) as u64 > MAX_BUFFER {
        return W::fail(b.ws, E::Category.APIState, 0, "wrong FlatBuffers construction state");
    }
    return tick(b.ws, 0);
}
fn used_bytes(b: Builder&) -> u32 { (b.out.len - b.base) as u32 }
fn metadata(b: Builder&, amount: u64) -> bool {
    if !W::reserve(b.ws, amount, used_bytes(b)) { return false; }
    b.scratch += amount;
    return true;
}
fn allocate_output(b: Builder&, amount: u64) -> bool {
    let at = used_bytes(b);
    if !W::admit_extent(b.ws, at, amount, MAX_BUFFER, at, "FlatBuffers exceeds signed offset domain") ||
       !W::admit_native_bytes(b.ws, b.out.len as u64, amount, at) || !W::admit_output(b.ws, amount, at) { return false; }
    // Embedded builders feed a surrounding protocol which owns the result.
    // For standalone output admit the entire block before its first mutation,
    // including bytes still to copy if cancellation interrupts a bulk append.
    if !b.embedded && amount != 0 {
        if !W::reserve_result(b.ws, amount, at) { return false; }
        b.result += amount;
    }
    return true;
}
fn align_back(b: Builder&, alignment: u32, following: u32) -> bool {
    if !layout(alignment, alignment) { return malformed(b.ws, used_bytes(b), "invalid builder alignment"); }
    let tail = (used_bytes(b) as u64 + following) % alignment;
    let padding = (alignment - tail) % alignment;
    b.alignment = max(b.alignment, alignment);
    if padding == 0 { return true; }
    if !allocate_output(b, padding) { return false; }
    for i in padding { b.out.push(0); }
    return W::cancellation_probe(b.ws, padding, used_bytes(b));
}
fn prepend_bits(b: Builder&, bits: u64, width: u32) -> bool {
    if !fits_bits(bits, width) { return W::fail(b.ws, E::Category.Range, used_bytes(b), "scalar outside encoded width"); }
    if !allocate_output(b, width) { return false; }
    var i = width;
    while i != 0 { i--; b.out.push((bits >> (i * 8)) as! u8); }
    return W::cancellation_probe(b.ws, width, used_bytes(b));
}
fn prepend_bytes(b: Builder&, bytes: const u8[:]) -> bool {
    if !allocate_output(b, bytes.len as u64) { return false; }
    var end = bytes.len;
    while end > 0 {
        let n = min(end, 256);
        for i in n { b.out.push(bytes[end - 1 - i]); }
        end -= n;
        if !W::cancellation_probe(b.ws, n as u64, used_bytes(b)) { return false; }
    }
    return true;
}
fn remember(b: Builder&, depth: u32, table: bool) -> u32, bool {
    let at = used_bytes(b);
    if !W::admit_depth(b.ws, 0, depth, at) { return 0, false; }
    b.ws.accounting.max_depth = max(b.ws.accounting.max_depth, depth);
    let item = BuiltObject { at, depth, table };
    if !metadata(b, storage_size(item)) { return 0, false; }
    b.objects.push(item);
    return at, true;
}
// Binary search the monotonically increasing end-relative object handles.
// In particular, no forward/self reference can be manufactured inside a table.
fn lookup(b: Builder&, offset: u32, require_table: bool = false) -> u32, bool {
    var lo: i64 = 0;
    var hi = b.objects.len;
    while lo < hi {
        let mid = lo + (hi - lo) / 2;
        if !tick(b.ws, offset) { return 0, false; }
        if b.objects[mid].offset < offset { lo = mid + 1; } else { hi = mid; }
    }
    if lo == b.objects.len || b.objects[lo].offset != offset || (require_table && !b.objects[lo].table) || offset > used_bytes(b) {
        return 0, W::fail(b.ws, E::Category.APIState, offset, "invalid FlatBuffers object handle");
    }
    return b.objects[lo].depth, true;
}
fn create_string(b: Builder&, text: const u8[:], validate_utf8: bool = true) -> u32, bool {
    if !active(b, false) || !W::admit_extent(b.ws, 0, text.len as u64, min(b.ws.limits.string_bytes, MAX_BUFFER), 0, "string byte limit exceeded") ||
       (validate_utf8 && !goose_wire_unicode::validate_text(text, b.ws)) || !align_back(b, 4, text.len as u32 + 1) ||
       !prepend_bits(b, 0, 1) || !prepend_bytes(b, text) || !prepend_bits(b, text.len as u64, 4) { return 0, false; }
    return remember(b, 0, false);
}
// Little-endian scalar/struct elements, including all inline padding. This
// also accepts Arrow FieldNode and Buffer (stride 16, alignment 8).
fn create_vector(b: Builder&, bytes: const u8[:], stride: u32, alignment: u32) -> u32, bool {
    if !active(b, false) { return 0, false; }
    if !layout(stride, alignment) || bytes.len % stride != 0 { return 0, malformed(b.ws, used_bytes(b), "invalid inline vector layout"); }
    let count = bytes.len as u64 / stride;
    if !W::admit_extent(b.ws, 0, count, b.ws.limits.elements, 0, "vector element limit exceeded") ||
       !W::admit_extent(b.ws, 0, bytes.len as u64, MAX_BUFFER, 0, "oversized vector") ||
       !align_back(b, max(4, alignment), bytes.len as u32) || !prepend_bytes(b, bytes) || !prepend_bits(b, count, 4) { return 0, false; }
    return remember(b, 1, false);
}
fn create_offsets(b: Builder&, offsets: const u32[:], allow_none: bool = false) -> u32, bool {
    if !active(b, false) || !W::admit_extent(b.ws, 0, offsets.len as u64, min(MAX_BUFFER / 4, b.ws.limits.elements), 0, "offset vector limit exceeded") ||
       !align_back(b, 4, 0) { return 0, false; }
    var depth: u32 = 1;
    var i = offsets.len;
    while i > 0 {
        i--;
        let offset = offsets[i];
        if allow_none && offset == 0 {
            if !prepend_bits(b, 0, 4) { return 0, false; }
            continue;
        }
        let child_depth, valid = lookup(b, offset);
        if !valid || !prepend_bits(b, used_bytes(b) + 4 - offset, 4) { return 0, false; }
        depth = max(depth, child_depth + 1);
    }
    if !prepend_bits(b, offsets.len as u64, 4) { return 0, false; }
    return remember(b, depth, false);
}
// Standalone struct for an advanced union. Table struct fields use add_struct.
fn create_struct(b: Builder&, bytes: const u8[:], alignment: u32) -> u32, bool {
    if !active(b, false) { return 0, false; }
    if bytes.len as u64 > MAX_BUFFER || !layout(bytes.len as u32, alignment) { return 0, malformed(b.ws, 0, "invalid union struct layout"); }
    if !align_back(b, alignment, 0) || !prepend_bytes(b, bytes) { return 0, false; }
    return remember(b, 1, false);
}
fn start_table(b: Builder&, fields: u32) -> bool {
    if !active(b, false) || !W::admit_extent(b.ws, 0, fields, min(b.ws.limits.members, MAX_FIELDS), 0, "too many vtable fields") { return false; }
    if fields > b.slot_capacity {
        if !metadata(b, (fields as u64 - b.slot_capacity) * 4) { return false; }
        b.slot_capacity = fields;
    }
    b.slots.resize(0, 0);
    while b.slots.len < fields {
        let n = min(256, fields - b.slots.len);
        if !W::work(b.ws, n as u64, 0) { return false; }
        b.slots.resize(b.slots.len + n, 0);
        if !W::cancellation_probe(b.ws, n as u64, 0) { return false; }
    }
    b.nested = true;
    b.used = 0;
    b.depth = 1;
    b.end = used_bytes(b);
    return true;
}
fn slot(b: Builder&, id: u32) -> bool {
    if !active(b, true) { return false; }
    if id >= b.slots.len { return W::fail(b.ws, E::Category.UnknownField, id, "field id outside declared table"); }
    if b.slots[id] != 0 { return W::fail(b.ws, E::Category.DuplicateField, id, "field set twice"); }
    return true;
}
fn set_slot(b: Builder&, id: u32) -> bool {
    b.slots[id] = used_bytes(b);
    b.used = max(b.used, id + 1);
    return true;
}
// Supply raw two's complement or IEEE bits. Explicit presence is the default;
// pass force=false and the schema default for elision. Never elide optional 0.
fn add_scalar(b: Builder&, id: u32, width: u32, bits: u64, default_bits: u64 = 0, force: bool = true) -> bool {
    if !slot(b, id) { return false; }
    if !fits_bits(default_bits, width) || !fits_bits(bits, width) { return W::fail(b.ws, E::Category.Range, id, "scalar outside field width"); }
    if !force && bits == default_bits { b.slots[id] = 0xFFFFFFFF; return true; }
    return align_back(b, width, 0) && prepend_bits(b, bits, width) && set_slot(b, id);
}
fn add_offset(b: Builder&, id: u32, offset: u32) -> bool {
    if !slot(b, id) { return false; }
    let depth, ok = lookup(b, offset);
    if !ok || !align_back(b, 4, 0) { return false; }
    b.depth = max(b.depth, depth + 1);
    return prepend_bits(b, used_bytes(b) + 4 - offset, 4) && set_slot(b, id);
}
fn add_struct(b: Builder&, id: u32, bytes: const u8[:], alignment: u32) -> bool {
    if !slot(b, id) { return false; }
    if bytes.len > 65531 || !layout(bytes.len as u32, alignment) { return malformed(b.ws, id, "invalid inline struct layout"); }
    return align_back(b, alignment, 0) && prepend_bytes(b, bytes) && set_slot(b, id);
}
fn add_union(b: Builder&, id: u32, tag: u8, offset: u32) -> bool {
    if id == 0 || (tag == 0) != (offset == 0) { return malformed(b.ws, id, "unpaired union tag and value"); }
    if tag == 0 {
        if !slot(b, id - 1) || !slot(b, id) { return false; }
        b.slots[id - 1] = 0xFFFFFFFF;
        b.slots[id] = 0xFFFFFFFF;
        return true;
    }
    return add_offset(b, id, offset) && add_scalar(b, id - 1, 1, tag);
}
fn vword(b: Builder&, at: u32, index: u32) -> u32 {
    let pos = b.base + at - index * 2;
    return b.out[pos - 1] | (b.out[pos - 2] as u32 << 8);
}
// Index by a small fixed hash directory; equality is always checked against
// the actual vtable, including object size. All collision probes cost work.
fn vtable_for(b: Builder&, size: u32, at: u32) -> u32, bool {
    let size_bytes = 4 + 2 * b.used;
    var hash: u32 = size ^ size_bytes;
    for i in b.used {
        if !tick(b.ws, at) { return 0, false; }
        let value = b.slots[i];
        let delta: u32 = if value == 0 || value == 0xFFFFFFFF { 0 } else { at - value };
        b.slots[i] = delta;
        hash = ((hash as u64 * 16777619) as! u32) ^ delta;
    }
    let bucket = (hash ^ (hash >> 16)) & 255;
    var link = b.heads[bucket];
    while link != 0 {
        if !tick(b.ws, at) { return 0, false; }
        let item = b.vtables[link - 1];
        link = item.prior;
        if vword(b, item.offset, 0) != size_bytes || vword(b, item.offset, 1) != size { continue; }
        var equal = true;
        for i in b.used {
            if !tick(b.ws, at) { return 0, false; }
            if vword(b, item.offset, i + 2) != b.slots[i] { equal = false; break; }
        }
        if equal { return item.offset, true; }
    }
    var i = b.used;
    while i != 0 { i--; if !prepend_bits(b, b.slots[i], 2) { return 0, false; } }
    if !prepend_bits(b, size, 2) || !prepend_bits(b, size_bytes, 2) { return 0, false; }
    let entry = VtableEntry { used_bytes(b), b.heads[bucket] };
    if !metadata(b, storage_size(entry)) { return 0, false; }
    b.vtables.push(entry);
    b.heads[bucket] = b.vtables.len as u32;
    return entry.offset, true;
}
fn end_table(b: Builder&) -> u32, bool {
    if !active(b, true) || !align_back(b, 4, 0) || !prepend_bits(b, 0, 4) { return 0, false; }
    let at = used_bytes(b);
    let size = at - b.end;
    if size > 65535 { return 0, W::fail(b.ws, E::Category.InvalidLength, at, "inline table exceeds u16"); }
    let offset, ok = remember(b, b.depth, true);
    if !ok { return 0, false; }
    let vt, valid = vtable_for(b, size, at);
    if !valid { return 0, false; }
    let delta = (vt as i64 - at) as! u32;
    for i in 4 { b.out[b.base + at - 1 - i] = (delta >> (i * 8)) as! u8; }
    b.nested = false;
    return offset, true;
}
fn finish(b: Builder&, root: u32, options: Options = Options {}) -> bool {
    defer discard(b);
    if !active(b, false) { return false; }
    let depth, valid = lookup(b, root, true);
    if !valid { return false; }
    if options.identifier.len != 0 && options.identifier.len != 4 {
        return W::fail(b.ws, E::Category.InvalidLength, 0, "file identifier must be four bytes");
    }
    let header: u32 = if options.size_prefixed { 8 } else { 4 };
    if !align_back(b, b.alignment, header + options.identifier.len as u32) ||
       !prepend_bytes(b, options.identifier) || !prepend_bits(b, used_bytes(b) + 4 - root, 4) ||
       (options.size_prefixed && !prepend_bits(b, used_bytes(b), 4)) { return false; }
    let pairs = (b.out.len - b.base) / 2;
    if !W::work(b.ws, pairs as u64, 0) { return false; }
    var i: i64 = 0;
    while i < pairs {
        let n = min(128, pairs - i);
        for j in i..i + n {
            let tmp = b.out[b.base + j];
            b.out[b.base + j] = b.out[b.out.len - 1 - j];
            b.out[b.out.len - 1 - j] = tmp;
        }
        i += n;
        if !W::cancellation_probe(b.ws, n as u64 * 2, i as u64) { return false; }
    }
    close_build(b);
    if !b.embedded { b.ws.state = M::State.Complete; }
    return true;
}
