// Tape mapping: named maps or model structs, numeric enum/union tags (the
// separate *_type field), exact scalar bits, sequences, UTF-8 strings. Table
// slots are indexed once per object so field order is independent of layout.
namespace goose_wire_flatbuffers;
namespace W = goose_wire_workspace;
namespace M = goose_wire_model;
namespace E = goose_wire_error;
namespace T = goose_wire_tape;
import std;
import binary;
import model;
import workspace;
import error;
import tape;

struct Pending { token: u32 = 0, offset: u32 = 0, seen: bool = false }
root struct Encoder {
    b: Builder&, s: Schema&, doc: T::DocumentOwner&, force: bool, names: i64,
    fields: Pending[>..<] = [], offsets: u32[>..<] = [], raw: u8[>..<] = []
}
fn scalar_bits(token: M::Token, kind: u8, ws: W::DecodeWorkspace&, at: u32) -> u64, bool {
    if token.kind == model_kind(kind) { return narrow(token.a, width(kind)), true; }
    let signed = token.kind >= M::I8 && token.kind <= M::I64;
    let unsigned = token.kind >= M::U8 && token.kind <= M::U64;
    if (!signed && !unsigned) || kind == BOOL || kind >= F32 {
        return 0, W::fail(ws, E::Category.TypeMismatch, at, "wrong FlatBuffers scalar type");
    }
    let n = width(kind);
    let bits = narrow(token.a, n);
    let negative = signed && (token.a as! i64) < 0;
    if signed_integer(kind) {
        if extend(bits, n) == token.a && (signed || (token.a as! i64) >= 0) { return bits, true; }
    } else if !negative && token.a == bits { return bits, true; }
    return 0, W::fail(ws, E::Category.Range, at, "integer outside FlatBuffers field width");
}
fn token_bytes(e: Encoder&, token: M::Token) -> const u8[:] {
    e.doc.bytes[(token.a as i64)..((token.a + token.b) as i64)]
}
fn sequence(token: M::Token) -> bool {
    token.kind == M::SEQUENCE || token.kind == M::TUPLE || token.kind == M::TUPLE_STRUCT
}
fn null_token(token: M::Token) -> bool { token.kind == M::NONE || token.kind == M::NULL }
fn index_fields(e: Encoder&, index: u32, at: u32) -> bool {
    let obj = e.s.objects[index];
    let native: i64 = if e.s.by_name.len == 0 && obj.count > LINEAR_FIELDS { e.b.ws.indices[e.names + index] } else { -1 };
    let token = e.doc.tokens[at];
    if token.kind != M::STRUCT && token.kind != M::MAP {
        return W::fail(e.b.ws, E::Category.TypeMismatch, at, "FlatBuffers object requires a map or struct");
    }
    if !W::admit_extent(e.b.ws, 0, token.c, e.b.ws.limits.members, at, "table member limit exceeded") { return false; }
    let base = e.fields.len;
    for id in obj.count {
        if !W::reserve(e.b.ws, storage_size(Pending {}), at) { return false; }
        e.fields.push(Pending {});
        if !W::cancellation_probe(e.b.ws, 1, at) { return false; }
    }
    var key = at + 1;
    while key < token.next {
        let name = e.doc.tokens[key];
        if name.kind != M::TEXT { return W::fail(e.b.ws, E::Category.TypeMismatch, key, "FlatBuffers field key must be text"); }
        let id, matched = field_id(e.s, obj, token_bytes(e, name), e.b.ws, key, native);
        if !matched { return false; }
        let field_def = e.s.fields[obj.first + id];
        if e.fields[base + id].seen { return W::fail(e.b.ws, E::Category.DuplicateField, key, "duplicate FlatBuffers member"); }
        e.fields[base + id].seen = true;
        var value = name.next;
        if e.doc.tokens[value].kind == M::SOME { value++; }
        if !null_token(e.doc.tokens[value]) { e.fields[base + id].token = value; }
        else if obj.size != 0 || (!field_def.optional && !field_def.ty.vector && width(field_def.ty.kind) != 0) {
            return W::fail(e.b.ws, E::Category.TypeMismatch, value, "null in non-optional scalar field");
        }
        key = e.doc.tokens[name.next].next;
    }
    for id in obj.count {
        if !tick(e.b.ws, at) { return false; }
        if e.fields[base + id].token == 0 && (obj.size != 0 || e.s.fields[obj.first + id].required) {
            return W::fail(e.b.ws, E::Category.MissingField, at, "missing required FlatBuffers member");
        }
    }
    return true;
}
fn drop_fields(e: Encoder&, base: i64) {
    let amount = (e.fields.len - base) as u64 * storage_size(Pending {});
    e.fields.resize(base, Pending {});
    assert(W::release_scratch(e.b.ws, amount, 0));
}
fn raw_space(e: Encoder&, amount: u64, at: u32) -> bool {
    if !W::admit_extent(e.b.ws, e.b.ws.accounting.output_bytes, amount, min(MAX_BUFFER, e.b.ws.limits.output_bytes), at, "inline bytes exceed output budget") ||
       !W::admit_native_bytes(e.b.ws, e.raw.len as u64, amount, at) || !W::work(e.b.ws, amount, at) { return false; }
    var left = amount;
    while left != 0 {
        let n = min(256, left);
        if !W::reserve_component(e.b.ws, M::MemoryComponent.ByteSpool, n, at) { return false; }
        e.raw.resize(e.raw.len + n as i64, 0);
        if !W::cancellation_probe(e.b.ws, n, at) { return false; }
        left -= n;
    }
    return true;
}
fn drop_raw(e: Encoder&, base: i64) {
    let n = (e.raw.len - base) as u64;
    e.raw.resize(base, 0);
    assert(W::release_component_scratch(e.b.ws, M::MemoryComponent.ByteSpool, n, 0));
}
recursive fn pack_inline(e: Encoder&, at: u32, t: Type, dest: i64, depth: u32) -> bool {
    let token = e.doc.tokens[at];
    if !tick(e.b.ws, at) { return false; }
    if t.fixed != 0 {
        if !sequence(token) || token.c != t.fixed { return W::fail(e.b.ws, E::Category.InvalidLength, at, "wrong fixed array length"); }
        if !depth_ok(e.b.ws, depth + 1, at) || !W::admit_extent(e.b.ws, 0, token.c, e.b.ws.limits.elements, at, "array limit exceeded") { return false; }
        let item = Type { t.kind, t.index };
        let stride, alignment = field_layout(e.s, item);
        var index = at + 1;
        for i in t.fixed {
            if !pack_inline(e, index, item, dest + i * stride, depth + 1) { return false; }
            index = e.doc.tokens[index].next;
        }
        return true;
    }
    if t.kind == OBJECT {
        let obj = e.s.objects[t.index];
        let base = e.fields.len;
        defer drop_fields(e, base);
        if !depth_ok(e.b.ws, depth + 1, at) || !index_fields(e, t.index, at) { return false; }
        for id in obj.count {
            let f = e.s.fields[obj.first + id];
            if !pack_inline(e, e.fields[base + id].token, f.ty, dest + f.offset, depth + 1) { return false; }
        }
        return true;
    }
    let bits, ok = scalar_bits(token, t.kind, e.b.ws, at);
    if !ok { return false; }
    for i in width(t.kind) { e.raw[dest + i] = (bits >> (8 * i)) as! u8; }
    return true;
}
fn pack_struct(e: Encoder&, at: u32, t: Type, depth: u32) -> bool {
    let base = e.raw.len;
    return raw_space(e, e.s.objects[t.index].size, at) && pack_inline(e, at, t, base, depth);
}
recursive fn encode_vector(e: Encoder&, at: u32, t: Type, tags: u32, depth: u32) -> u32, bool {
    if !depth_ok(e.b.ws, depth, at) { return 0, false; }
    let token = e.doc.tokens[at];
    if token.kind == M::BYTES && t.kind == U8 { return create_vector(e.b, token_bytes(e, token), 1, 1); }
    if !sequence(token) { return 0, W::fail(e.b.ws, E::Category.TypeMismatch, at, "FlatBuffers vector needs a sequence"); }
    if !W::admit_extent(e.b.ws, 0, token.c, min(MAX_BUFFER, e.b.ws.limits.elements), at, "vector element limit exceeded") { return 0, false; }
    let item = Type { t.kind, t.index };
    var child_index = at + 1;
    // Scalar children are single tape entries, so they can be emitted
    // directly in reverse with O(1) auxiliary storage, even for large vectors.
    if width(t.kind) != 0 {
        let stride = width(t.kind);
        if token.next - child_index != token.c { return 0, W::fail(e.b.ws, E::Category.TypeMismatch, at, "non-scalar child in scalar vector"); }
        if !W::admit_extent(e.b.ws, 0, token.c * stride, MAX_BUFFER, at, "oversized scalar vector") ||
           !align_back(e.b, max(4, stride), (token.c * stride) as u32) { return 0, false; }
        var pos = token.next;
        while pos > child_index {
            pos--;
            let bits, ok = scalar_bits(e.doc.tokens[pos], t.kind, e.b.ws, pos);
            if !ok || !prepend_bits(e.b, bits, stride) { return 0, false; }
        }
        if !prepend_bits(e.b, token.c, 4) { return 0, false; }
        return remember(e.b, 1, false);
    }
    if !is_offset(e.s, item) {
        let stride, alignment = field_layout(e.s, item);
        let start = e.raw.len;
        defer drop_raw(e, start);
        if !raw_space(e, token.c * stride, at) { return 0, false; }
        for i in token.c {
            if !pack_inline(e, child_index, item, start + (i * stride) as i64, depth) { return 0, false; }
            child_index = e.doc.tokens[child_index].next;
        }
        return create_vector(e.b, e.raw[start..], stride, alignment);
    }
    var tag_index: u32 = 0;
    if item.kind == UNION {
        if tags == 0 || !sequence(e.doc.tokens[tags]) || e.doc.tokens[tags].c != token.c {
            return 0, W::fail(e.b.ws, E::Category.InvalidLength, at, "union vector needs a corresponding tag vector");
        }
        tag_index = tags + 1;
    }
    let base = e.offsets.len;
    if !W::admit_extent(e.b.ws, e.b.ws.accounting.output_bytes, token.c * 4 + 4, min(MAX_BUFFER, e.b.ws.limits.output_bytes), at, "offset vector exceeds output budget") ||
       !W::reserve_array(e.b.ws, token.c, 4, at) { return 0, false; }
    defer {
        e.offsets.resize(base, 0);
        assert(W::release_scratch(e.b.ws, token.c * 4, at));
    }
    for i in token.c {
        let offset, valid = encode_target(e, child_index, item, tag_index, depth);
        if !valid { return 0, false; }
        e.offsets.push(offset);
        child_index = e.doc.tokens[child_index].next;
        if tag_index != 0 { tag_index = e.doc.tokens[tag_index].next; }
    }
    return create_offsets(e.b, e.offsets[base..], item.kind == UNION);
}
recursive fn encode_target(e: Encoder&, at: u32, t: Type, tag_index: u32, depth: u32) -> u32, bool {
    if !tick(e.b.ws, at) { return 0, false; }
    if t.vector {
        if t.kind == UNION && ((at == 0) != (tag_index == 0)) { return 0, malformed(e.b.ws, at, "unpaired union vectors"); }
        if at == 0 { return 0, true; }
        return encode_vector(e, at, t, tag_index, depth + 1);
    }
    var ty = t;
    if t.kind == UNION {
        var tag: u64 = 0;
        if tag_index != 0 {
            let bits, typed = scalar_bits(e.doc.tokens[tag_index], TAG, e.b.ws, tag_index);
            if !typed { return 0, false; }
            tag = bits;
        }
        let missing = at == 0 || null_token(e.doc.tokens[at]);
        if (tag == 0) != missing { return 0, malformed(e.b.ws, at, "unpaired union value and type"); }
        if missing { return 0, true; }
        let selected, known = union_type(e.s, t.index, tag, e.b.ws, at);
        if !known { return 0, false; }
        ty = selected;
    }
    if ty.kind == STRING {
        let token = e.doc.tokens[at];
        if token.kind != M::TEXT { return 0, W::fail(e.b.ws, E::Category.TypeMismatch, at, "string requires a text token"); }
        return create_string(e.b, token_bytes(e, token));
    }
    if e.s.objects[ty.index].size == 0 { return encode_table(e, at, ty.index, depth + 1); }
    let start = e.raw.len;
    defer drop_raw(e, start);
    if !pack_struct(e, at, ty, depth) { return 0, false; }
    return create_struct(e.b, e.raw[start..], e.s.objects[ty.index].alignment);
}
recursive fn encode_table(e: Encoder&, at: u32, index: u32, depth: u32) -> u32, bool {
    if !depth_ok(e.b.ws, depth, at) { return 0, false; }
    let obj = e.s.objects[index];
    let base = e.fields.len;
    defer drop_fields(e, base);
    if !index_fields(e, index, at) { return 0, false; }
    // Resolve all offsets before starting the inline table. Unions carry an
    // adjacent tag slot, or an adjacent tag vector of identical cardinality.
    for id in obj.count {
        if !tick(e.b.ws, at) { return 0, false; }
        let t = e.s.fields[obj.first + id].ty;
        let pos = e.fields[base + id].token;
        if !is_offset(e.s, t) || (pos == 0 && t.kind != UNION) { continue; }
        let tag: u32 = if t.kind == UNION { e.fields[base + id - 1].token } else { 0 };
        let offset, valid = encode_target(e, pos, t, tag, depth);
        if !valid { return 0, false; }
        e.fields[base + id].offset = offset;
    }
    if !start_table(e.b, obj.count) { return 0, false; }
    var id = obj.count;
    while id > 0 {
        id--;
        if !tick(e.b.ws, at) { return 0, false; }
        let f = e.s.fields[obj.first + id];
        let pending = e.fields[base + id];
        if pending.token == 0 { continue; }
        if is_offset(e.s, f.ty) {
            if !add_offset(e.b, id, pending.offset) { return 0, false; }
        } else if f.ty.kind == OBJECT {
            let start = e.raw.len;
            defer drop_raw(e, start);
            if !pack_struct(e, pending.token, f.ty, depth) || !add_struct(e.b, id, e.raw[start..], e.s.objects[f.ty.index].alignment) { return 0, false; }
        } else {
            let bits, typed = scalar_bits(e.doc.tokens[pending.token], f.ty.kind, e.b.ws, pending.token);
            // A real scalar occupies bytes, unlike a synthesized schema
            // default. Retain explicitly encoded defaults on wire round trips.
            let present = e.doc.format == M::Format.FlatBuffers && e.doc.domain == M::Domain.Wire &&
                e.doc.spans[pending.token].end != e.doc.spans[pending.token].start;
            if !typed || !add_scalar(e.b, id, width(f.ty.kind), bits, f.default_bits, e.force || present || f.optional || f.required) { return 0, false; }
        }
    }
    return end_table(e.b);
}
fn write_value(root: T::ValueRef, s: Schema&, out: u8[>..<]&, ws: W::DecodeWorkspace&, options: Options = Options {}) -> bool {
    var b = Builder { out, ws };
    if !begin_build(b) { return false; }
    let saved = W::mark(ws);
    defer assert(W::restore(ws, saved));
    defer discard(b);
    if !T::valid(root) { return W::fail(ws, E::Category.APIState, 0, "invalid or stale FlatBuffers value"); }
    if !prepare_schema(s, ws, true) { return false; }
    let profile, matched = schema_options(s, options, ws);
    if !matched { return false; }
    var encoder = Encoder { b, s, root.owner, options.force_defaults, saved.indices };
    let offset, valid = encode_table(encoder, root.index, s.root_id, 1);
    return valid && finish(b, offset, profile);
}
