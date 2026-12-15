namespace goose_wire_flexbuffers;
import std;
import binary;
import model;
import error;
import workspace;
import tape;
import unicode;
import number;
import flexbuffers_view;
import avl;

// https://github.com/google/flatbuffers/blob/master/include/flatbuffers/flexbuffers.h
// Builder::Value::ElemWidth, CreateVector, Finish. Values hold either scalar
// bits or a document-relative address. Only unfinished siblings are retained.
let AUTO: u8 = 255;
let WRAPPER: u8 = 254;
struct Value { kind: u8 = NULL, width: u8 = 1, bits: u64 = 0, size: u64 = 0 }
struct Entry { start: u64, size: u64, left: u32 = 0, right: u32 = 0, height: u8 = 1 }
// Keep out exclusively borrowed until finish. Errors roll it back to the
// original length, including errors after many successful builder calls.
root struct Builder {
    out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
    options: Options = Options {},
    values: Value[>..<] = [], pool: Entry[>..<] = [], keys: u32 = 0, strings: u32 = 0,
    base: i64 = 0, active: bool = false, generation: u64 = 0,
    reserved: u64 = 0,
    saved: goose_wire_workspace::Mark = goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 }
}
fn begin(b: Builder&) -> bool {
    if b.active { return reject(b, goose_wire_error::Category.APIState, "FlexBuffers builder already active"); }
    if !goose_wire_workspace::begin(b.ws, goose_wire_model::Format.FlexBuffers, b.ws.limits, profile(b.options)) { return false; }
    b.saved = goose_wire_workspace::mark(b.ws);
    b.base = b.out.len;
    b.reserved = 0;
    b.generation = b.ws.generation;
    b.active = true;
    return true;
}
fn release(b: Builder&, commit: bool) -> bool {
    if !b.active { return false; }
    b.active = false;
    b.values.resize(0, Value {});
    b.pool.resize(0, Entry { 0, 0 });
    b.keys = 0;
    b.strings = 0;
    let cleaned = b.generation == b.ws.generation && goose_wire_workspace::restore(b.ws, b.saved);
    if !commit || !cleaned {
        b.out.resize(b.base, 0);
        if b.generation == b.ws.generation && !goose_wire_workspace::release_result(b.ws, b.reserved, 0) { return false; }
        return false;
    }
    b.ws.error.has_token = false;
    b.ws.state = goose_wire_model::State.Complete;
    return true;
}
fn reject(b: Builder&, category: goose_wire_error::Category, detail: const u8[:]) -> bool {
    goose_wire_workspace::fail(b.ws, category, 0, detail);
    return release(b, false);
}
fn active(b: Builder&) -> bool {
    if !b.active || b.ws.state != goose_wire_model::State.Active || b.generation != b.ws.generation ||
       b.ws.options_id != profile(b.options) || b.ws.format != goose_wire_model::Format.FlexBuffers {
        return reject(b, goose_wire_error::Category.APIState, "inactive or stale FlexBuffers builder");
    }
    return true;
}
fn abort(b: Builder&) -> bool {
    if !active(b) { return false; }
    return reject(b, goose_wire_error::Category.Cancelled, "FlexBuffers build aborted");
}
fn offset(b: Builder&) -> u64 { (b.out.len - b.base) as u64 }
fn admit(b: Builder&, n: u64) -> bool {
    let at = offset(b);
    if !goose_wire_workspace::admit_native_bytes(b.ws, b.out.len as u64, n, at) ||
       !goose_wire_workspace::admit_output(b.ws, n, at) ||
       !goose_wire_workspace::reserve_result(b.ws, n, at) { return false; }
    // A block copy may be cancelled after admission but before its last byte.
    b.reserved += n;
    return true;
}
fn padding(at: u64, width: u8) -> u64 { (0 - at) & (width as u64 - 1) }
fn align(b: Builder&, width: u8) -> bool {
    let n = padding(offset(b), width);
    if n == 0 { return true; }
    if !admit(b, n) { return false; }
    for i in n { b.out.push(0); }
    return true;
}
fn emit(b: Builder&, bits: u64, width: u8) -> bool {
    if !admit(b, width) { return false; }
    var remaining = bits;
    for i in width { b.out.push(remaining as! u8); remaining >>= 8; }
    return goose_wire_workspace::cancellation_probe(b.ws, width, offset(b));
}
fn emit_bytes(b: Builder&, data: const u8[:]) -> bool {
    if !admit(b, data.len as u64) { return false; }
    var i: i64 = 0;
    while i < data.len {
        let n = min(256, data.len - i);
        b.out.append(data[i..i + n]);
        i += n;
        if !goose_wire_workspace::cancellation_probe(b.ws, n as u64, offset(b)) { return false; }
    }
    return true;
}
fn packed_type(v: Value, parent: u8) -> u8 {
    let w = if is_inline(v.kind) { parent } else { v.width };
    let code: u8 = if w == 1 { 0 } else if w == 2 { 1 } else if w == 4 { 2 } else { 3 };
    return (v.kind << 2) | code;
}
fn slot_width(v: Value, base: u64, index: u64, minimum: u8) -> u8 {
    if is_inline(v.kind) { return max(minimum, v.width); }
    var width = minimum;
    while width < 8 {
        // Count and sibling size are admitted before this multiplication.
        let distance = base - v.bits + padding(base, width) + index * width;
        if min_width(distance) <= width { break; }
        width *= 2;
    }
    return width;
}
fn emit_value(b: Builder&, v: Value, width: u8) -> bool {
    if !is_inline(v.kind) { return emit(b, offset(b) - v.bits, width); }
    if v.kind == FLOAT && v.width == 4 && width == 8 {
        // Widen NaNs without quieting signalling payloads in the FPU.
        if (v.bits & 0x7F800000) == 0x7F800000 {
            return emit(b, ((v.bits & 0x80000000) << 32) | 0x7FF0000000000000 | ((v.bits & 0x7FFFFF) << 29), 8);
        }
        return emit(b, binary::bits_of_f64(binary::f32_of_bits(v.bits as u32)), 8);
    }
    return emit(b, v.bits, width);
}
fn want_key(b: Builder&) -> bool {
    if b.ws.frames.len == b.saved.frames { return false; }
    let f = b.ws.frames[b.ws.frames.len - 1];
    if f.kind == WRAPPER { return f.state == 1; }
    return f.kind == MAP && (b.values.len as u64 - f.position) % 2 == 0;
}
fn accept(b: Builder&, kind: u8) -> bool {
    if !active(b) { return false; }
    if b.ws.frames.len == b.saved.frames {
        if b.values.len == 0 { return true; }
        return reject(b, goose_wire_error::Category.InvalidLength, "FlexBuffers requires one root");
    }
    let f = b.ws.frames[b.ws.frames.len - 1];
    let n = b.values.len as u64 - f.position;
    if want_key(b) && kind != KEY { return reject(b, goose_wire_error::Category.TypeMismatch, "FlexBuffers map key must be text"); }
    if f.kind == MAP && n / 2 >= b.ws.limits.members || f.kind != MAP && f.kind != WRAPPER && n >= b.ws.limits.elements {
        return reject(b, goose_wire_error::Category.LimitExceeded, "FlexBuffers container count exceeded");
    }
    if is_fixed(f.kind) && n >= fixed_size(f.kind) { return reject(b, goose_wire_error::Category.InvalidLength, "too many fixed vector elements"); }
    if element_type(f.kind) != NULL && element_type(f.kind) != kind {
        return reject(b, goose_wire_error::Category.TypeMismatch, "wrong FlexBuffers typed vector element");
    }
    return true;
}
fn push(b: Builder&, v: Value) -> bool {
    if !goose_wire_workspace::reserve(b.ws, storage_size(v), offset(b)) { return release(b, false); }
    b.values.push(v);
    if !goose_wire_workspace::cancellation_probe(b.ws, 1, offset(b)) { return release(b, false); }
    return true;
}
fn scalar(b: Builder&, v: Value, indirect: bool) -> bool {
    if !indirect { return accept(b, v.kind) && push(b, v); }
    let kind: u8 = v.kind + 5;
    if !accept(b, kind) { return false; }
    if !align(b, v.width) || !emit(b, v.bits, v.width) { return release(b, false); }
    return push(b, Value { kind, v.width, offset(b) - v.width });
}
fn put_int(b: Builder&, value: i64, indirect: bool = false) -> bool {
    let raw = value as! u64;
    let magnitude = if value < 0 { ~raw } else { raw };
    return scalar(b, Value { INT, min_width(magnitude << 1), raw }, indirect);
}
fn put_uint(b: Builder&, value: u64, indirect: bool = false) -> bool {
    return scalar(b, Value { UINT, min_width(value), value }, indirect);
}
fn put_float32(b: Builder&, value: f32, indirect: bool = false) -> bool {
    return scalar(b, Value { FLOAT, 4, binary::bits_of_f32(value) }, indirect);
}
fn put_float(b: Builder&, value: f64, indirect: bool = false) -> bool {
    let bits = binary::bits_of_f64(value);
    if (bits & 0x7FFFFFFFFFFFFFFF) <= 0x7FF0000000000000 {
        let narrow = value as f32;
        if narrow == value { return put_float32(b, narrow, indirect); }
    }
    return scalar(b, Value { FLOAT, 8, bits }, indirect);
}
fn put_null(b: Builder&) -> bool { return scalar(b, Value {}, false); }
fn put_bool(b: Builder&, value: bool) -> bool { return scalar(b, Value { BOOL, 1, if value { 1 } else { 0 } }, false); }

// Both intern tables reference the output, never copy payloads.
fn intern(b: Builder&, data: const u8[:], key: bool, start: u64) -> u64, bool {
    var path = goose_wire_avl::Path {};
    var id = if key { b.keys } else { b.strings };
    while id != 0 {
        let node = b.pool[id - 1];
        let p = b.base + node.start as i64;
        let order, ok = goose_wire_avl::compare(data, b.out[p..p + node.size as i64], b.ws, node.start);
        if !ok { return 0, false; }
        if order == 0 { return node.start, true; }
        goose_wire_avl::descend(path, id, order > 0);
        id = if order > 0 { node.right } else { node.left };
    }
    let node = Entry { start, data.len as u64 };
    if !goose_wire_workspace::key_work(b.ws, path.parents.len as u64, start) ||
       !goose_wire_workspace::admit_extent(b.ws, b.pool.len as u64, 1, 0xFFFFFFFF, start, "FlexBuffers pool index exceeded") ||
       !goose_wire_workspace::reserve_component(b.ws, goose_wire_model::MemoryComponent.NormalizationMetadata, storage_size(node), start) { return 0, false; }
    b.pool.push(node);
    id = goose_wire_avl::attach(b.pool, path);
    if key { b.keys = id; } else { b.strings = id; }
    return start, true;
}
// Admit the slot before borrowing a grow-shrink tape's payload: admission
// failures can unwind the destination, but never while a payload is in use.
fn stage_data(b: Builder&, kind: u8, data: const u8[:]) -> Value, bool {
    let n = data.len as u64;
    if n > b.ws.limits.string_bytes { return Value {}, goose_wire_workspace::fail(b.ws, goose_wire_error::Category.LimitExceeded, 0, "FlexBuffers payload limit exceeded"); }
    let key = kind == KEY;
    if kind != BLOB {
        if !goose_wire_unicode::validate_text(data, b.ws) { return Value {}, false; }
        if key || b.ws.frames.len > b.saved.frames && b.ws.frames[b.ws.frames.len - 1].kind == VECTOR_STRING_DEPRECATED {
            var i: i64 = 0;
            while i < data.len {
                let end = i + min(data.len - i, 256);
                if !goose_wire_workspace::key_work(b.ws, (end - i) as u64, offset(b)) { return Value {}, false; }
                if position(data[i..end], 0) >= 0 {
                    // A tape can contain embedded NULs from a uniquely sized
                    // tag-15 string. Use a type table so other readers won't
                    // treat that NUL as the end. Explicit tag-15 builds fail.
                    if key || b.ws.frames[b.ws.frames.len - 1].token == 0 {
                        return Value {}, goose_wire_workspace::fail(b.ws, goose_wire_error::Category.InvalidText, 0, "embedded NUL in FlexBuffers key or deprecated string vector");
                    }
                    b.ws.frames[b.ws.frames.len - 1].kind = VECTOR;
                    break;
                }
                if !goose_wire_workspace::cancellation_probe(b.ws, (end - i) as u64, offset(b)) { return Value {}, false; }
                i = end;
            }
        }
    }
    let width: u8 = if key { 1 } else { min_width(n) };
    let start = if key { offset(b) } else { offset(b) + padding(offset(b), width) + width };
    if key && b.options.share_keys || kind == STRING && b.options.share_strings {
        let stored, ok = intern(b, data, key, start);
        if !ok { return Value {}, false; }
        if stored != start { return Value { kind, width, stored, n }, true; }
    }
    if !key && (!align(b, width) || !emit(b, n, width)) || !emit_bytes(b, data) || kind != BLOB && !emit(b, 0, 1) {
        return Value {}, false;
    }
    return Value { kind, width, start, n }, true;
}
fn push_data(b: Builder&, kind: u8, data: const u8[:]) -> bool {
    let v, ok = stage_data(b, kind, data);
    if !ok { return release(b, false); }
    return push(b, v);
}
fn put_string(b: Builder&, data: const u8[:]) -> bool { return accept(b, STRING) && push_data(b, STRING, data); }
fn put_key(b: Builder&, data: const u8[:]) -> bool { return accept(b, KEY) && push_data(b, KEY, data); }
fn put_blob(b: Builder&, data: const u8[:]) -> bool { return accept(b, BLOB) && push_data(b, BLOB, data); }

// Sort adjacent key/value descriptors in-place. The common pre-sorted case
// needs just one scan. Otherwise heapsort bounds work and uses no key index.
fn compare_pairs(b: Builder&, start: i64, a: i64, c: i64) -> i32, bool {
    let left = b.values[start + 2 * a];
    let right = b.values[start + 2 * c];
    let x = b.base + left.bits as i64;
    let y = b.base + right.bits as i64;
    let order, ok = compare_bytes(b.out[x..x + left.size as i64], b.out[y..y + right.size as i64], b.ws, right.bits);
    if !ok { return 0, false; }
    if order == 0 { return 0, goose_wire_workspace::normalization_collision(b.ws, right.bits, "duplicate FlexBuffers map key"); }
    return order, true;
}
fn swap_pairs(b: Builder&, start: i64, a: i64, c: i64) {
    let x = start + 2 * a;
    let y = start + 2 * c;
    let k = b.values[x];
    let v = b.values[x + 1];
    b.values[x] = b.values[y];
    b.values[x + 1] = b.values[y + 1];
    b.values[y] = k;
    b.values[y + 1] = v;
}
fn sift(b: Builder&, start: i64, root: i64, n: i64) -> bool {
    var i = root;
    while i < n / 2 {
        var child = i * 2 + 1;
        if child + 1 < n {
            let cmp, ok = compare_pairs(b, start, child, child + 1);
            if !ok { return false; }
            if cmp < 0 { child++; }
        }
        let order, valid = compare_pairs(b, start, i, child);
        if !valid { return false; }
        if order > 0 { break; }
        swap_pairs(b, start, i, child);
        i = child;
    }
    return true;
}
fn sort_pairs(b: Builder&, start: i64, n: i64) -> bool {
    var i: i64 = 1;
    while i < n {
        let cmp, ok = compare_pairs(b, start, i - 1, i);
        if !ok { return false; }
        if cmp > 0 { break; }
        i++;
    }
    if i >= n { return true; }
    i = n / 2;
    while i > 0 { i--; if !sift(b, start, i, n) { return false; } }
    i = n;
    while i > 1 {
        i--;
        swap_pairs(b, start, 0, i);
        if !sift(b, start, 0, i) { return false; }
    }
    return true;
}
fn open_container(b: Builder&, kind: u8, end: u32) -> bool {
    if !accept(b, kind) { return false; }
    if !goose_wire_workspace::push_frame(b.ws, goose_wire_workspace::Frame { kind: kind, token: end, position: b.values.len as u64 }, offset(b)) {
        return release(b, false);
    }
    return true;
}
fn start_map(b: Builder&) -> bool { return open_container(b, MAP, 0); }
fn start_vector(b: Builder&, kind: u8 = VECTOR) -> bool {
    if kind != AUTO && (!is_container(kind) || kind == MAP) { return reject(b, goose_wire_error::Category.TypeMismatch, "expected a vector type"); }
    return open_container(b, kind, 0);
}
fn vector_kind(b: Builder&, start: i64, n: i64) -> u8, bool {
    if n == 0 { return VECTOR, true; }
    let kind = b.values[start].kind;
    if kind != BOOL && (kind < INT || kind > KEY) { return VECTOR, true; }
    for i in 1..n {
        if !goose_wire_workspace::work(b.ws, 1, offset(b)) { return 0, false; }
        if b.values[start + i].kind != kind { return VECTOR, true; }
        if (i & 255) == 0 && !goose_wire_workspace::cancellation_probe(b.ws, 256, offset(b)) { return 0, false; }
    }
    if kind <= FLOAT && n >= 2 && n <= 4 { return VECTOR_INT2 + 3 * (n - 2) as u8 + kind - INT, true; }
    return VECTOR + kind, true;
}
fn make_vector(b: Builder&, kind: u8, start: i64, count: i64, step: i64, keys: Value, from_tape: bool = false) -> Value, bool {
    let n = count as u64;
    let base = offset(b);
    var width = min_width(n);
    if element_type(kind) == FLOAT { width = max(width, 4); }
    if kind == MAP { width = slot_width(keys, base, 0, width); }
    let before = prefix(kind);
    for i in count {
        if !goose_wire_workspace::work(b.ws, 1, base) { return Value {}, false; }
        width = slot_width(b.values[start + step * i], base, before + i as u64, width);
        if (i & 255) == 255 && !goose_wire_workspace::cancellation_probe(b.ws, 256, base) { return Value {}, false; }
    }
    if !align(b, width) { return Value {}, false; }
    var encoded = kind;
    if kind == VECTOR_STRING_DEPRECATED {
        // The reader bounds strings at the vector prefix. Alignment bytes
        // before that prefix can themselves terminate a second valid extent.
        let bound = offset(b);
        for i in count {
            if !goose_wire_workspace::work(b.ws, 1, bound) { return Value {}, false; }
            let item = b.values[start + i];
            if string_width(b.out[b.base..], item.bits, bound) != item.width {
                if !from_tape { return Value {}, bad_length(b.ws, bound, "ambiguous deprecated string vector; use an untyped vector"); }
                encoded = VECTOR;
                break;
            }
        }
    }
    if kind == MAP && (!emit_value(b, keys, width) || !emit(b, keys.width, width)) ||
       !is_fixed(kind) && !emit(b, n, width) { return Value {}, false; }
    let location = offset(b);
    for i in count {
        if !emit_value(b, b.values[start + step * i], width) { return Value {}, false; }
    }
    if encoded == VECTOR || encoded == MAP {
        for i in count {
            if !emit(b, packed_type(b.values[start + step * i], width), 1) { return Value {}, false; }
        }
    }
    return Value { encoded, width, location }, true;
}
fn end_container(b: Builder&) -> bool {
    if !active(b) { return false; }
    if b.ws.frames.len == b.saved.frames { return reject(b, goose_wire_error::Category.APIState, "no FlexBuffers container to close"); }
    let f = b.ws.frames[b.ws.frames.len - 1];
    b.ws.frames.pop();
    if !goose_wire_workspace::release_scratch(b.ws, 30, offset(b)) { return release(b, false); }
    let start = f.position as i64;
    let n = b.values.len - start;
    if f.kind == WRAPPER {
        if n != 1 { return reject(b, goose_wire_error::Category.InvalidLength, "transparent wrapper requires one child"); }
        return true;
    }
    var kind = f.kind;
    if kind == AUTO {
        let inferred, ok = vector_kind(b, start, n);
        if !ok { return release(b, false); }
        kind = inferred;
    }
    if is_fixed(kind) && n as u64 != fixed_size(kind) || kind == MAP && n % 2 != 0 {
        return reject(b, goose_wire_error::Category.InvalidLength, "wrong fixed vector length or unmatched map key");
    }
    var key_vector = Value {};
    if kind == MAP {
        if !sort_pairs(b, start, n / 2) { return release(b, false); }
        let keys, valid = make_vector(b, VECTOR_KEY, start, n / 2, 2, Value {});
        if !valid { return release(b, false); }
        key_vector = keys;
    }
    let step: i64 = if kind == MAP { 2 } else { 1 };
    let vector, ok = make_vector(b, kind, start + step - 1, n / step, step, key_vector, f.token != 0);
    if !ok { return release(b, false); }
    b.values.resize(start, Value {});
    if !goose_wire_workspace::release_scratch(b.ws, n as u64 * storage_size(vector), offset(b)) { return release(b, false); }
    return push(b, vector);
}
fn finish(b: Builder&) -> bool {
    if !active(b) { return false; }
    if b.ws.frames.len != b.saved.frames || b.values.len != 1 { return reject(b, goose_wire_error::Category.InvalidLength, "FlexBuffers requires one complete root"); }
    let root = b.values[0];
    let width = slot_width(root, offset(b), 0, 1);
    let ok = align(b, width) && emit_value(b, root, width) && emit(b, packed_type(root, width), 1) && emit(b, width, 1);
    return release(b, ok);
}

fn project(b: Builder&, ref: goose_wire_tape::ValueRef, t: goose_wire_model::Token, preserve: bool) -> bool {
    let kind = t.kind;
    if !goose_wire_model::scalar_payload_valid(t) { return reject(b, goose_wire_error::Category.Range, "invalid scalar payload"); }
    if goose_wire_model::associative(kind) && t.c > b.ws.limits.members ||
       (kind == goose_wire_model::SEQUENCE || kind == goose_wire_model::TUPLE ||
        kind == goose_wire_model::TUPLE_STRUCT || kind == goose_wire_model::VARIANT_TUPLE) && t.c > b.ws.limits.elements {
        return reject(b, goose_wire_error::Category.LimitExceeded, "FlexBuffers container count exceeded");
    }
    if kind == goose_wire_model::SOME || kind == goose_wire_model::NEWTYPE {
        let key = want_key(b);
        if !goose_wire_workspace::push_frame(b.ws, goose_wire_workspace::Frame { kind: WRAPPER, state: if key { 1 } else { 0 },
            token: t.next, position: b.values.len as u64 }, offset(b)) { return release(b, false); }
        return true;
    }
    if kind == goose_wire_model::TEXT || kind == goose_wire_model::BYTES {
        let tag = if kind == goose_wire_model::BYTES { BLOB } else if want_key(b) || preserve && t.flags == KEY { KEY } else { STRING };
        if !accept(b, tag) { return false; }
        let v, ok = stage_data(b, tag, ref.owner.bytes[(t.a as i64)..((t.a + t.b) as i64)]);
        if !ok { return release(b, false); }
        return push(b, v);
    }
    if kind == goose_wire_model::CHAR {
        var bytes: u8[..4] = [];
        if !goose_wire_unicode::append_scalar(bytes, t.a as u32) { return reject(b, goose_wire_error::Category.InvalidText, "invalid Char"); }
        if want_key(b) { return put_key(b, bytes); }
        return put_string(b, bytes);
    }
    if kind == goose_wire_model::BOOL { return put_bool(b, t.a == 1); }
    if kind == goose_wire_model::DECIMAL {
        // Same exact-integer projection as transcode::decimal_token. Do not
        // silently round a decimal fraction or an out-of-range integer.
        if !goose_wire_number::admit_bytes(0, t.b, b.ws, 0) { return release(b, false); }
        if t.b <= 40 {
            if !goose_wire_workspace::work(b.ws, t.b, 0) { return release(b, false); }
            let integer, exact = goose_wire_number::integer_token(ref.owner.bytes[(t.a as i64)..((t.a + t.b) as i64)], goose_wire_model::Format.FlexBuffers);
            if !goose_wire_workspace::cancellation_probe(b.ws, t.b, 0) { return release(b, false); }
            if exact && integer.kind == goose_wire_model::I64 {
                if integer.a == 0 { return put_float32(b, binary::f32_of_bits(0x80000000)); }
                return put_int(b, integer.a as! i64);
            }
            if exact && integer.kind == goose_wire_model::U64 { return put_uint(b, integer.a); }
        }
        return reject(b, goose_wire_error::Category.UnsupportedCapability, "decimal requires an explicit FlexBuffers numeric projection");
    }
    if kind >= goose_wire_model::I8 && kind <= goose_wire_model::I128 {
        if t.b != (if t.a >> 63 == 0 { 0 as u64 } else { 0xFFFFFFFFFFFFFFFF }) {
            return reject(b, goose_wire_error::Category.Range, "integer outside FlexBuffers int64 range");
        }
        return put_int(b, t.a as! i64, preserve && t.flags == INDIRECT_INT);
    }
    if kind >= goose_wire_model::U8 && kind <= goose_wire_model::U128 {
        if t.b != 0 { return reject(b, goose_wire_error::Category.Range, "integer outside FlexBuffers uint64 range"); }
        return put_uint(b, t.a, preserve && t.flags == INDIRECT_UINT);
    }
    if kind == goose_wire_model::F16 { return put_float32(b, goose_wire_number::widen_half(t.a as u16)); }
    if kind == goose_wire_model::F32 { return scalar(b, Value { FLOAT, 4, t.a }, preserve && t.flags == INDIRECT_FLOAT); }
    if kind == goose_wire_model::F64 {
        if preserve { return scalar(b, Value { FLOAT, 8, t.a }, t.flags == INDIRECT_FLOAT); }
        return put_float(b, binary::f64_of_bits(t.a));
    }
    if kind == goose_wire_model::NULL || kind == goose_wire_model::NONE || kind == goose_wire_model::UNIT || kind == goose_wire_model::UNIT_STRUCT { return put_null(b); }
    if kind >= goose_wire_model::VARIANT_UNIT && kind <= goose_wire_model::VARIANT_STRUCT {
        let info, ok = goose_wire_tape::annotation(ref, b.ws);
        if !ok { return reject(b, goose_wire_error::Category.APIState, "variant metadata is required"); }
        if kind != goose_wire_model::VARIANT_UNIT && !open_container(b, MAP, t.next) { return false; }
        let tag = if want_key(b) { KEY } else { STRING };
        if !accept(b, tag) { return false; }
        let v, staged = stage_data(b, tag, ref.owner.bytes[(info.variant_offset as i64)..((info.variant_offset + info.variant_length) as i64)]);
        if !staged { return release(b, false); }
        if !push(b, v) { return false; }
        if kind == goose_wire_model::VARIANT_UNIT || kind == goose_wire_model::VARIANT_NEWTYPE { return true; }
    }
    if goose_wire_model::associative(kind) { return open_container(b, MAP, t.next); }
    if kind == goose_wire_model::SEQUENCE || kind == goose_wire_model::TUPLE || kind == goose_wire_model::TUPLE_STRUCT || kind == goose_wire_model::VARIANT_TUPLE {
        var tag = if b.options.infer_vectors { AUTO } else { VECTOR };
        if preserve && is_container(t.flags) && t.flags != MAP { tag = t.flags; }
        return open_container(b, tag, t.next);
    }
    return reject(b, goose_wire_error::Category.UnsupportedCapability, "value requires an explicit FlexBuffers representation");
}
fn write_value(root: goose_wire_tape::ValueRef, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
               options: Options = Options {}) -> bool {
    var b = Builder { out, ws, options };
    if !begin(b) { return false; }
    let first, valid = goose_wire_tape::read(root, ws);
    if !valid { return release(b, false); }
    let preserve = options.preserve_types && root.owner.format == goose_wire_model::Format.FlexBuffers && root.owner.domain == goose_wire_model::Domain.Wire;
    var i = root.index;
    while i < first.next {
        ws.error.has_token = true;
        ws.error.token = i;
        if !goose_wire_workspace::work(ws, 1, offset(b)) { return release(b, false); }
        let t = root.owner.tokens[i];
        if !project(b, goose_wire_tape::ValueRef { root.owner, root.epoch, i }, t, preserve) { return false; }
        i++;
        while ws.frames.len > b.saved.frames && ws.frames[ws.frames.len - 1].token == i {
            if !end_container(b) { return false; }
        }
    }
    return finish(b);
}
