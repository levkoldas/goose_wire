namespace goose_wire_flexbuffers;
import std;
import binary;
import model;
import error;
import workspace;
import unicode;
import tape;

// Wire tags and layout: https://flatbuffers.dev/flexbuffers/ and
// https://github.com/google/flatbuffers/blob/master/include/flatbuffers/flexbuffers.h
// (Type, Reference, Verifier). Type is in the top six bits of a packed byte.
let NULL: u8 = 0;
let INT: u8 = 1;
let UINT: u8 = 2;
let FLOAT: u8 = 3;
let KEY: u8 = 4;
let STRING: u8 = 5;
let INDIRECT_INT: u8 = 6;
let INDIRECT_UINT: u8 = 7;
let INDIRECT_FLOAT: u8 = 8;
let MAP: u8 = 9;
let VECTOR: u8 = 10;
let VECTOR_INT: u8 = 11;
let VECTOR_UINT: u8 = 12;
let VECTOR_FLOAT: u8 = 13;
let VECTOR_KEY: u8 = 14;
let VECTOR_STRING_DEPRECATED: u8 = 15;
let VECTOR_INT2: u8 = 16;
let VECTOR_UINT2: u8 = 17;
let VECTOR_FLOAT2: u8 = 18;
let VECTOR_INT3: u8 = 19;
let VECTOR_UINT3: u8 = 20;
let VECTOR_FLOAT3: u8 = 21;
let VECTOR_INT4: u8 = 22;
let VECTOR_UINT4: u8 = 23;
let VECTOR_FLOAT4: u8 = 24;
let BLOB: u8 = 25;
let BOOL: u8 = 26;
let VECTOR_BOOL: u8 = 36;

struct Options {
    share_keys: bool = true,
    share_strings: bool = true,
    infer_vectors: bool = true,
    preserve_types: bool = true
}
fn profile(options: Options) -> u64 {
    var id: u64 = 0;
    if options.share_keys { id |= 1; }
    if options.share_strings { id |= 2; }
    if options.infer_vectors { id |= 4; }
    if options.preserve_types { id |= 8; }
    return id;
}
fn is_inline(kind: u8) -> bool { kind <= FLOAT || kind == BOOL }
fn is_fixed(kind: u8) -> bool { kind >= VECTOR_INT2 && kind <= VECTOR_FLOAT4 }
fn is_container(kind: u8) -> bool { kind >= MAP && kind <= VECTOR_FLOAT4 || kind == VECTOR_BOOL }
fn fixed_size(kind: u8) -> u64 {
    if !is_fixed(kind) { return 0; }
    return 2 + (kind - VECTOR_INT2) / 3;
}
fn element_type(kind: u8) -> u8 {
    if is_fixed(kind) { return INT + (kind - VECTOR_INT2) % 3; }
    if kind >= VECTOR_INT && kind <= VECTOR_STRING_DEPRECATED || kind == VECTOR_BOOL { return kind - VECTOR; }
    return NULL;
}
fn valid_width(width: u64) -> bool { width == 1 || width == 2 || width == 4 || width == 8 }
fn min_width(value: u64) -> u8 {
    if value <= 255 { return 1; }
    if value <= 65535 { return 2; }
    return if value <= 0xFFFFFFFF { 4 } else { 8 };
}
fn prefix(kind: u8) -> u64 {
    if kind == MAP { return 3; }
    return if is_fixed(kind) { 0 } else { 1 };
}
// Called only for a checked slot, prefix or indirect scalar.
fn word(input: const u8[:], at: u64, width: u8) -> u64 {
    if width == 1 { return input[at as i64]; }
    if width == 2 { return binary::u16le(input, at as i64); }
    if width == 4 { return binary::u32le(input, at as i64); }
    return binary::u64le(input, at as i64);
}
fn compare_bytes(a: const u8[:], b: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> i32, bool {
    if !goose_wire_workspace::key_work(ws, 1, offset) { return 0, false; }
    let n = min(a.len, b.len);
    var i: i64 = 0;
    // Big-endian words preserve unsigned byte order even on little-endian hosts.
    while n - i >= 8 {
        if !goose_wire_workspace::key_work(ws, 8, offset) { return 0, false; }
        let x = binary::u64be(a, i);
        let y = binary::u64be(b, i);
        if !goose_wire_workspace::cancellation_probe(ws, 8, offset) { return 0, false; }
        if x != y { return if x < y { -1 } else { 1 }, true; }
        i += 8;
    }
    let tail = (n - i) as u64;
    if !goose_wire_workspace::key_work(ws, tail, offset) { return 0, false; }
    var result: i32 = if a.len < b.len { -1 } else if a.len > b.len { 1 } else { 0 };
    while i < n {
        if a[i] != b[i] { result = if a[i] < b[i] { -1 } else { 1 }; break; }
        i++;
    }
    return result, goose_wire_workspace::cancellation_probe(ws, tail + 1, offset);
}

// Like https://github.com/google/flatbuffers/blob/master/rust/flexbuffers/src/reader/mod.rs
// views borrow the input and follow offsets on demand. No unchecked pointer
// casts, reachable-tree expansion or allocation is needed to open a root.
// A View needs stable storage (Goose §5.2). For grow-shrink slices use
// root_node/read_at/read_key with the same input and offset-only Node.
struct View { input: const u8[:], node: Node = Node {} }
struct Node {
    kind: u8 = NULL, width: u8 = 1,
    start: u64 = 0, count: u64 = 0, bits: u64 = 0, depth: u32 = 0
}
fn as_int(v: Node) -> i64, bool { return v.bits as! i64, v.kind == INT || v.kind == INDIRECT_INT; }
fn as_uint(v: Node) -> u64, bool { return v.bits, v.kind == UINT || v.kind == INDIRECT_UINT; }
fn as_bool(v: Node) -> bool, bool { return v.bits == 1, v.kind == BOOL; }
fn as_float(v: Node) -> f64, bool {
    if v.kind != FLOAT && v.kind != INDIRECT_FLOAT { return 0.0, false; }
    if v.width == 4 { return binary::f32_of_bits(v.bits as! u32), true; }
    return binary::f64_of_bits(v.bits), v.width == 8;
}
// Raw little-endian vector slots (without prefix or type table), or the
// exact text/key/blob payload. In particular a blob need not be valid UTF-8.
fn payload(view: View) -> const u8[:], bool { return payload(view.input, view.node); }
fn payload(input: const u8[:], v: Node) -> const u8[:], bool {
    let vector = is_container(v.kind);
    let width: u64 = if vector { v.width } else { 1 };
    if (!vector && v.kind != KEY && v.kind != STRING && v.kind != BLOB) || !valid_width(width) ||
       v.start > input.len as u64 || v.count > (input.len as u64 - v.start) / width {
        return input[..0], false;
    }
    return input[(v.start as i64)..((v.start + v.count * width) as i64)], true;
}
fn invalid(ws: goose_wire_workspace::DecodeWorkspace&, offset: u64, detail: const u8[:]) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, offset, detail);
}
fn bad_length(ws: goose_wire_workspace::DecodeWorkspace&, offset: u64, detail: const u8[:]) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, offset, detail);
}
fn key_size(input: const u8[:], at: u64, bound: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> u64, bool {
    var p = at;
    while p < bound {
        let n = min(bound - p, if p == at { 8 } else { 128 });
        if !goose_wire_workspace::key_work(ws, n, p) { return 0, false; }
        let zero = position(input[(p as i64)..((p + n) as i64)], 0);
        if !goose_wire_workspace::cancellation_probe(ws, n, p) { return 0, false; }
        if zero >= 0 { return p - at + zero as u64, true; }
        p += n;
        if p - at > ws.limits.string_bytes {
            return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, at, "FlexBuffers key too long");
        }
    }
    return 0, bad_length(ws, at, "unterminated FlexBuffers key");
}
// https://github.com/google/flatbuffers/issues/5627: tag 15 omitted each
// string's length width. Never silently truncate at an embedded NUL. A
// minimal aligned prefix and terminator must select one unique extent.
fn string_width(input: const u8[:], at: u64, bound: u64) -> u8 {
    var width: u8 = 1;
    var found: u8 = 0;
    while width <= 8 && width <= at && at % width == 0 {
        let n = word(input, at - width, width);
        if n < bound - at && min_width(n) == width && input[(at + n) as i64] == 0 {
            if found != 0 { return 0; }
            found = width;
        }
        width *= 2;
    }
    return found;
}
// Validate both the separate key-vector prefix and its entire slot table.
fn map_keys(input: const u8[:], v: Node, ws: goose_wire_workspace::DecodeWorkspace&) -> u64, u8, bool {
    if v.kind != MAP || !valid_width(v.width) || v.start > input.len as u64 || v.start < 3 * v.width {
        return 0, 0, bad_length(ws, v.start, "missing FlexBuffers map prefix");
    }
    let p = v.start - 3 * v.width;
    let distance = word(input, p, v.width);
    let width = word(input, p + v.width, v.width);
    if !valid_width(width) || distance > p || p - distance < width || (p - distance) % width != 0 ||
       v.count > distance / width || word(input, p - distance - width, width as u8) != v.count {
        return 0, 0, bad_length(ws, p, "invalid FlexBuffers map key vector");
    }
    return p - distance, width as u8, true;
}
fn table_fits(v: Node, bound: u64) -> bool {
    if !is_container(v.kind) || !valid_width(v.width) ||
       v.start > bound || v.start < prefix(v.kind) * v.width { return false; }
    let stride: u64 = if v.kind == MAP || v.kind == VECTOR { v.width + 1 } else { v.width };
    return v.count <= (bound - v.start) / stride;
}
// bound is the first byte of the enclosing object, not just the current
// slot. Every referenced object must end before it. This forbids cycles and
// overlapping parents, while allowing a zero offset for an empty object.
fn resolve(input: const u8[:], slot: u64, parent: u8, kind: u8, width: u8,
           bound: u64, depth: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> Node, bool {
    let none = Node {};
    if !valid_width(parent) || bound > slot || !goose_wire_model::within(slot, parent, input.len as u64) || slot % parent != 0 {
        return none, bad_length(ws, slot, "invalid FlexBuffers slot extent or alignment");
    }
    if !goose_wire_workspace::work(ws, parent, slot) { return none, false; }
    let raw = word(input, slot, parent);
    var v = Node { kind: kind, width: width, start: slot, depth: depth };
    if kind > BOOL && kind != VECTOR_BOOL { return none, invalid(ws, slot, "unknown FlexBuffers type"); }
    if is_inline(kind) {
        // The packed byte describes an offset's child width. Inline values
        // occupy the parent slot regardless of those two low bits.
        v.width = parent;
        v.bits = raw;
    } else {
        if raw > slot || slot - raw > bound { return none, bad_length(ws, slot, "invalid FlexBuffers backward offset"); }
        v.start = slot - raw;
        if kind == STRING && width == 0 {
            v.width = string_width(input, v.start, bound);
            if v.width == 0 { return none, invalid(ws, v.start, "missing or ambiguous deprecated string vector length"); }
        }
        if !valid_width(v.width) || v.start % v.width != 0 || kind == KEY && v.width != 1 {
            return none, invalid(ws, slot, "invalid FlexBuffers target alignment");
        }
    }
    if is_inline(kind) || kind >= INDIRECT_INT && kind <= INDIRECT_FLOAT {
        if !is_inline(kind) {
            if v.width > bound - v.start { return none, bad_length(ws, slot, "truncated indirect scalar"); }
            v.bits = word(input, v.start, v.width);
        }
        if (kind == FLOAT || kind == INDIRECT_FLOAT) && v.width < 4 { return none, invalid(ws, slot, "invalid float width"); }
        if kind == BOOL && v.bits > 1 || kind == NULL && v.bits != 0 { return none, invalid(ws, slot, "invalid boolean or null payload"); }
        if (kind == INT || kind == INDIRECT_INT) && v.width < 8 {
            let shift = v.width as u32 * 8;
            if v.bits >> (shift - 1) != 0 { v.bits |= 0xFFFFFFFFFFFFFFFF << shift; }
        }
    } else if kind == KEY || kind == STRING || kind == BLOB {
        if kind == KEY {
            let n, ok = key_size(input, v.start, bound, ws);
            if !ok { return none, false; }
            v.count = n;
        } else {
            if v.start < v.width { return none, bad_length(ws, slot, "missing payload size"); }
            v.count = word(input, v.start - v.width, v.width);
            if v.count > bound - v.start || kind == STRING && (v.count == bound - v.start || input[(v.start + v.count) as i64] != 0) {
                return none, bad_length(ws, slot, "invalid payload extent or string terminator");
            }
        }
        if v.count > ws.limits.string_bytes { return none, goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, v.start, "FlexBuffers payload limit exceeded"); }
        if kind != BLOB && !goose_wire_unicode::validate_text(input[(v.start as i64)..((v.start + v.count) as i64)], ws, v.start) { return none, false; }
    } else {
        if !goose_wire_workspace::admit_depth(ws, depth, 1, slot) { return none, false; }
        v.depth++;
        if element_type(kind) == FLOAT && width < 4 { return none, invalid(ws, slot, "invalid float vector width"); }
        if is_fixed(kind) { v.count = fixed_size(kind); }
        else {
            if v.start < width { return none, bad_length(ws, slot, "missing vector length"); }
            v.count = word(input, v.start - width, width);
        }
        if !table_fits(v, bound) { return none, bad_length(ws, slot, "FlexBuffers table exceeds available bytes"); }
        if kind == MAP {
            let keys, key_width, valid = map_keys(input, v, ws);
            if !valid { return none, false; }
        }
        let limit = if kind == MAP { ws.limits.members } else { ws.limits.elements };
        if v.count > limit { return none, goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, slot, "FlexBuffers container count exceeded"); }
        ws.accounting.max_depth = max(ws.accounting.max_depth, v.depth);
    }
    return v, goose_wire_workspace::cancellation_probe(ws, parent, slot);
}
fn open_root(input: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> Node, bool {
    if !goose_wire_workspace::admit_input(ws, input.len as u64, 0) || !goose_wire_workspace::work(ws, 2, 0) { return Node {}, false; }
    if input.len < 3 { return Node {}, goose_wire_workspace::fail(ws, goose_wire_error::Category.UnexpectedEnd, input.len as u64, "missing FlexBuffers root"); }
    let parent = input[input.len - 1];
    if !valid_width(parent) { return Node {}, invalid(ws, input.len as u64 - 1, "invalid root width"); }
    if parent > input.len as u64 - 2 { return Node {}, goose_wire_workspace::fail(ws, goose_wire_error::Category.UnexpectedEnd, 0, "truncated FlexBuffers root"); }
    let packed = input[input.len - 2];
    let slot = input.len as u64 - 2 - parent;
    return resolve(input, slot, parent, packed >> 2, 1 << (packed & 3), slot, 0, ws);
}
// Lazy root: validates the root and its immediate tables. Use checked_view
// to validate the whole graph including key ordering before random access.
fn root_view(input: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> View, bool {
    let v, ok = root_node(input, ws);
    return View { input, v }, ok;
}
fn at(v: View, index: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> View, bool {
    let node, ok = read_at(v.input, v.node, index, ws);
    return View { v.input, node }, ok;
}
fn read_at(input: const u8[:], v: Node, index: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> Node, bool {
    if !table_fits(v, input.len as u64) || index >= v.count {
        return Node {}, goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, v.start, "FlexBuffers index outside vector");
    }
    let slot = v.start + index * v.width;
    var kind = element_type(v.kind);
    var width = v.width;
    if kind == NULL {
        let packed = input[(v.start + v.count * v.width + index) as i64];
        kind = packed >> 2;
        width = 1 << (packed & 3);
    } else if kind == KEY { width = 1; }
    else if kind == STRING { width = 0; }
    return resolve(input, slot, v.width, kind, width, v.start - prefix(v.kind) * v.width, v.depth, ws);
}
fn key_at(v: View, index: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> View, bool {
    let node, ok = read_key(v.input, v.node, index, ws);
    return View { v.input, node }, ok;
}
fn read_key(input: const u8[:], v: Node, index: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> Node, bool {
    let keys, width, ok = map_keys(input, v, ws);
    if !ok { return Node {}, false; }
    if index >= v.count { return Node {}, goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, v.start, "FlexBuffers index outside map"); }
    return resolve(input, keys + index * width, width, KEY, 1, keys - width, v.depth, ws);
}
// A missing key returns false with no error, distinct from a present null.
fn lookup(v: View, name: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> View, bool {
    if v.node.kind != MAP { return View { v.input }, goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, v.node.start, "expected FlexBuffers map"); }
    var low: u64 = 0;
    var high = v.node.count;
    while low < high {
        let mid = low + (high - low) / 2;
        let key, valid = key_at(v, mid, ws);
        if !valid { return View { v.input }, false; }
        let bytes, available = payload(key);
        if !available { return View { v.input }, bad_length(ws, key.node.start, "invalid key range"); }
        let order, ok = compare_bytes(bytes, name, ws, key.node.start);
        if !ok { return View { v.input }, false; }
        if order == 0 { return at(v, mid, ws); }
        if order < 0 { low = mid + 1; } else { high = mid; }
    }
    return View { v.input }, false;
}

// Each occurrence is billed separately, including edges to shared objects.
// Wire tags in flags preserve storage choices without inventing Model types.
enum Target { Verify, Record { doc: goose_wire_tape::DocumentOwner& } }
fn visit(input: const u8[:], v: Node, target: Target, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if is_container(v.kind) {
        // resolve checked the full extent, alignment, depth and float width.
        // Numeric slots admit every bit pattern. Bill shared payloads on each
        // visit, but do not allocate a frame or decode unused scalar values.
        match target {
            Verify => {
                let kind = element_type(v.kind);
                if v.count == 0 || kind >= INT && kind <= FLOAT {
                    return goose_wire_workspace::work(ws, v.count * v.width + 1, v.start);
                }
            },
            Record _ => {},
        }
        let index = match target { Verify => 0 as u32, Record r => r.doc.tokens.len as u32, };
        if !goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame {
            kind: v.kind, state: v.width, token: index, count: v.count, position: v.start }, v.start) { return false; }
    }
    match target {
        Verify => true,
        Record r => record_node(input, v, r.doc, ws),
    }
}
fn record_node(input: const u8[:], v: Node, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let index = doc.tokens.len as u32;
    if !goose_wire_tape::admit_token_count(index, 1, ws, v.start) { return false; }
    var t = goose_wire_model::Token { kind: goose_wire_model::NULL, flags: v.kind, next: index + 1, a: v.bits };
    var start = v.start;
    var end = v.start + v.width;
    if v.kind == INT || v.kind == INDIRECT_INT {
        t.kind = goose_wire_model::I64;
        if t.a >> 63 != 0 { t.b = 0xFFFFFFFFFFFFFFFF; }
    } else if v.kind == UINT || v.kind == INDIRECT_UINT { t.kind = goose_wire_model::U64; }
    else if v.kind == FLOAT || v.kind == INDIRECT_FLOAT { t.kind = if v.width == 4 { goose_wire_model::F32 } else { goose_wire_model::F64 }; }
    else if v.kind == BOOL { t.kind = goose_wire_model::BOOL; }
    else if v.kind == KEY || v.kind == STRING || v.kind == BLOB {
        t.kind = if v.kind == BLOB { goose_wire_model::BYTES } else { goose_wire_model::TEXT };
        t.a = doc.bytes.len as u64;
        t.b = v.count;
        if !goose_wire_tape::append_bytes(doc, ws, input[(v.start as i64)..((v.start + v.count) as i64)], v.start, v.kind != BLOB) { return false; }
        if v.kind != KEY { start -= v.width; }
        end = v.start + v.count;
        if v.kind != BLOB { end++; }
    } else if is_container(v.kind) {
        t.kind = if v.kind == MAP { goose_wire_model::MAP } else { goose_wire_model::SEQUENCE };
        t.c = v.count;
        start -= prefix(v.kind) * v.width;
        end = v.start + v.count * v.width;
        if v.kind == MAP || v.kind == VECTOR { end += v.count; }
    }
    if index == 0 { start = 0; end = input.len as u64; }
    return goose_wire_tape::append_span(doc, ws, t, start, end);
}
fn walk(input: const u8[:], root: Node, target: Target, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let base = ws.frames.len;
    if !visit(input, root, target, ws) { return false; }
    while ws.frames.len > base {
        let top = ws.frames.len - 1;
        let f = ws.frames[top];
        if f.mark == f.count {
            if !goose_wire_workspace::work(ws, 1, f.position) { return false; }
            match target {
                Verify => {},
                Record r => {
                    let doc .= r.doc;
                    doc.tokens[f.token].next = doc.tokens.len as u32;
                },
            }
            ws.frames.pop();
            if !goose_wire_workspace::release_scratch(ws, 30, f.position) { return false; }
            continue;
        }
        let parent = Node { kind: f.kind, width: f.state, start: f.position,
                            count: f.count, depth: (ws.frames.len - base) as u32 };
        ws.frames[top].mark++;
        if f.kind == MAP {
            let key, ok = read_key(input, parent, f.mark, ws);
            if !ok { return false; }
            if f.mark != 0 {
                // Previous key was already checked. Compare up to and including
                // its NUL, without scanning or validating it a second time.
                let keys, width, valid = map_keys(input, parent, ws);
                if !valid { return false; }
                let prev = keys + (f.mark - 1) * width;
                let address = prev - word(input, prev, width);
                let a = input[(address as i64)..((keys - width) as i64)];
                let b = input[(key.start as i64)..((key.start + key.count + 1) as i64)];
                let comparison, compared = compare_bytes(a[..min(a.len, b.len)], b, ws, key.start);
                if !compared { return false; }
                if comparison == 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, key.start, "duplicate FlexBuffers key"); }
                if comparison > 0 { return invalid(ws, key.start, "FlexBuffers map keys not sorted"); }
            }
            if !visit(input, key, target, ws) { return false; }
        }
        let child, ok = read_at(input, parent, f.mark, ws);
        if !ok || !visit(input, child, target, ws) { return false; }
    }
    return true;
}
fn traverse(input: const u8[:], root: Node, target: Target, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let saved = goose_wire_workspace::mark(ws);
    let success = walk(input, root, target, ws);
    if !success && ws.error.path.len == 0 {
        for f in ws.frames[saved.frames..] {
            if ws.error.path.len == 128 || f.mark == 0 { break; }
            ws.error.path.push(goose_wire_error::Segment { kind: if f.kind == MAP { goose_wire_error::SegmentKind.Key } else { goose_wire_error::SegmentKind.Index }, id: f.mark - 1 });
        }
    }
    return goose_wire_workspace::restore(ws, saved) && success;
}
fn root_node(input: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, verify: bool = false) -> Node, bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.FlexBuffers, ws.limits, 0) { return Node {}, false; }
    let root, ok = open_root(input, ws);
    if !ok || verify && !traverse(input, root, Target.Verify, ws) { return Node {}, false; }
    ws.state = goose_wire_model::State.Complete;
    return root, true;
}
fn checked_view(input: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> View, bool {
    let root, ok = root_node(input, ws, true);
    return View { input, root }, ok;
}
fn parse_document(input: const u8[:], doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
                  options: Options = Options {}) -> bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.FlexBuffers, ws.limits, profile(options)) ||
       !goose_wire_tape::begin(doc, ws, goose_wire_model::Domain.Wire, ws.options_id) { return false; }
    let root, ok = open_root(input, ws);
    if !ok || !traverse(input, root, Target.Record { doc }, ws) || !goose_wire_tape::finalize(doc, ws) {
        goose_wire_tape::reset(doc, ws);
        return false;
    }
    doc.validation_flags = goose_wire_tape::VALID_SYNTAX | goose_wire_tape::VALID_UTF8 | goose_wire_tape::VALID_DUPLICATE_KEYS;
    ws.state = goose_wire_model::State.Complete;
    return true;
}
