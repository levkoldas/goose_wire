// A single checked schema walk powers both verification (no tape allocation)
// and materialization. Shared objects cost work on every visit, not only once:
// this bounds apparent size even for exponentially expanding DAGs. See also
// https://github.com/google/flatbuffers/blob/master/rust/flatbuffers/src/verifier.rs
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

struct Walk {
    schema: Schema&, doc: T::DocumentOwner&, ws: W::DecodeWorkspace&, emit: bool, defaults: bool,
    data: const u8[:], checked_bool: bool = false
}
fn depth_ok(ws: W::DecodeWorkspace&, depth: u32, at: u32) -> bool {
    // Goose recursion consumes native stack; never let a user-raised limit
    // disable the independent stack guard.
    if !W::admit_extent(ws, 0, depth, min(ws.limits.depth, 128), at, "FlatBuffers object depth exceeded") || !tick(ws, at) { return false; }
    ws.accounting.max_depth = max(ws.accounting.max_depth, depth);
    return true;
}
fn model_kind(kind: u8) -> u8 {
    if kind == BOOL { return M::BOOL; }
    if kind == I8 { return M::I8; }
    if kind == I16 { return M::I16; }
    if kind == I32 { return M::I32; }
    if kind == I64 { return M::I64; }
    if kind == U16 { return M::U16; }
    if kind == U32 { return M::U32; }
    if kind == U64 { return M::U64; }
    if kind == F32 { return M::F32; }
    if kind == F64 { return M::F64; }
    return M::U8;
}
fn leaf(w: Walk, kind: u8, a: u64, b: u64, at: u32, end: u32) -> bool {
    if !w.emit { return true; }
    if !T::admit_token_count(w.doc.tokens.len as u64, 1, w.ws, at) { return false; }
    return T::append_span(w.doc, w.ws, M::Token { kind: kind, next: w.doc.tokens.len as u32 + 1, a: a, b: b }, at, end);
}
fn text_leaf(w: Walk, bytes: const u8[:], at: u32, end: u32) -> bool {
    if !w.emit { return true; }
    let start = w.doc.bytes.len as u64;
    return T::append_bytes(w.doc, w.ws, bytes, at, true) && leaf(w, M::TEXT, start, bytes.len as u64, at, end);
}
fn scalar_leaf(w: Walk, kind: u8, bits: u64, at: u32, end: u32) -> bool {
    if kind == BOOL && bits > 1 { return malformed(w.ws, at, "invalid FlatBuffers boolean"); }
    var a = bits;
    var b: u64 = 0;
    if signed_integer(kind) {
        a = extend(bits, width(kind));
        if a as! i64 < 0 { b = 0xFFFFFFFFFFFFFFFF; }
    }
    return leaf(w, model_kind(kind), a, b, at, end);
}
fn open_span(w: Walk, kind: u8, at: u32, end: u32) -> u32, bool {
    if !w.emit { return 0, true; }
    let index = w.doc.tokens.len as u32;
    return index, T::append_span(w.doc, w.ws, M::Token { kind }, at, end);
}
fn close_span(w: Walk, index: u32, count: u32) {
    if w.emit {
        w.doc.tokens[index].next = w.doc.tokens.len as u32;
        w.doc.tokens[index].c = count;
    }
}
fn value_location(table: Table, obj: Object, f: Field, id: u32, ws: W::DecodeWorkspace&, s: Schema&) -> u32, bool {
    if obj.size != 0 { return table.at + f.offset, true; }
    let bytes, alignment = field_layout(s, f.ty);
    let pos, ok = field(table, id, bytes, alignment, ws);
    if !ok { return 0, false; }
    if pos == 0 && f.required { return 0, W::fail(ws, E::Category.MissingField, table.at, "required FlatBuffers field absent"); }
    return pos, true;
}
recursive fn walk_object(w: Walk&, at: u32, index: u32, depth: u32) -> bool {
    let data = w.data;
    if !depth_ok(w.ws, depth, at) { return false; }
    let obj = w.schema.objects[index];
    var tab = Table { data, at, 0, obj.size };
    if obj.size == 0 {
        let parsed, ok = table_at(data, at, w.ws);
        if !ok { return false; }
        tab = parsed;
        // Verification allows later schema versions. Materialization must not
        // silently discard a present unknown field (including a zero scalar).
        if tab.slots > obj.count {
            for i in obj.count..tab.slots {
                let pos, valid = field(tab, i, 1, 1, w.ws);
                if !valid { return false; }
                if pos != 0 && w.emit { return W::fail(w.ws, E::Category.UnknownField, pos, "unknown field cannot be materialized"); }
            }
        }
    } else if !extent(data, at, obj.size, obj.alignment, w.ws) { return false; }
    let marker, begun = open_span(w, M::MAP, at, at + tab.size);
    if !begun { return false; }
    var count: u32 = 0;
    for id in obj.count {
        let f = w.schema.fields[obj.first + id];
        let t = f.ty;
        let pos, valid = value_location(tab, obj, f, id, w.ws, w.schema);
        if !valid { return false; }
        var tag: u32 = 0;
        if t.kind == UNION {
            if t.vector {
                let tags_at, found = target(tab, id - 1, w.ws);
                if !found { return false; }
                if (tags_at == 0) != (pos == 0) { return malformed(w.ws, at, "missing union vector partner"); }
                tag = tags_at;
            } else {
                let value, found = scalar(tab, id - 1, 1, 0, w.ws);
                if !found { return false; }
                if (value == 0) != (pos == 0) { return malformed(w.ws, at, "unpaired union discriminator"); }
                tag = value as u32;
            }
        }
        if pos == 0 && (!w.emit || !w.defaults || f.optional || t.vector || width(t.kind) == 0) { continue; }
        if !text_leaf(w, f.name, at, at) { return false; }
        count++;
        if pos == 0 {
            if !scalar_leaf(w, t.kind, f.default_bits, at, at) { return false; }
        } else if !walk_value(w, pos, t, tag, depth, at + tab.size) { return false; }
    }
    close_span(w, marker, count);
    return true;
}
recursive fn walk_vector(w: Walk&, at: u32, t: Type, tags_at: u32, depth: u32) -> bool {
    let data = w.data;
    if !depth_ok(w.ws, depth, at) { return false; }
    let item = Type { t.kind, t.index };
    let stride, alignment = field_layout(w.schema, item);
    var v = Vector { data, at, t.fixed, stride };
    if t.vector {
        let parsed, ok = vector_at(data, at, stride, alignment, w.ws);
        if !ok { return false; }
        v = parsed;
    } else if !W::admit_extent(w.ws, 0, v.count, w.ws.limits.elements, at, "array element limit exceeded") { return false; }
    if !w.emit && width(t.kind) != 0 && t.kind != BOOL { return true; }
    var tags_start: u32 = 0;
    if t.kind == UNION {
        let tags, ok = vector_at(data, tags_at, 1, 1, w.ws);
        if !ok { return false; }
        if tags.count != v.count { return W::fail(w.ws, E::Category.InvalidLength, at, "union vector counts differ"); }
        tags_start = tags.start;
    }
    let end = v.start + v.count * stride;
    let marker, begun = open_span(w, M::SEQUENCE, at, end);
    if !begun { return false; }
    // A vector's extent and stride cover every inline struct. Verify the
    // first element for depth (including nested arrays); only booleans can
    // make the remaining elements depend on the actual payload.
    let inline_structs = !w.emit && v.count > 1 && t.kind == OBJECT && w.schema.objects[t.index].size != 0;
    let previous = w.checked_bool;
    if inline_structs { w.checked_bool = false; }
    for i in v.count {
        let pos = v.start + i * stride;
        let tag: u32 = if t.kind == UNION { data[tags_start + i] } else { 0 };
        if !walk_value(w, pos, item, tag, depth, end) { return false; }
        if inline_structs && i == 0 && !w.checked_bool {
            w.checked_bool = previous;
            return true;
        }
    }
    close_span(w, marker, v.count);
    return true;
}
recursive fn walk_value(w: Walk&, pos: u32, t: Type, tag: u32, depth: u32, inline_end: u32) -> bool {
    let data = w.data;
    if !tick(w.ws, pos) { return false; }
    var at = pos;
    if !t.vector && t.kind == UNION && tag == 0 {
        if binary::u32le(data, pos) != 0 { return malformed(w.ws, pos, "NONE union with payload"); }
        return leaf(w, M::NULL, 0, 0, pos, pos + 4);
    }
    if is_offset(w.schema, t) {
        let value, ok = indirect(data, pos, w.ws, inline_end);
        if !ok { return false; }
        at = value;
    }
    if t.vector || t.fixed != 0 { return walk_vector(w, at, t, tag, depth + 1); }
    var ty = t;
    if t.kind == UNION {
        let selected, known = union_type(w.schema, t.index, tag, w.ws, at);
        if !known { return false; }
        ty = selected;
    }
    if ty.kind == OBJECT { return walk_object(w, at, ty.index, depth + 1); }
    if ty.kind == STRING {
        let text, valid = string_at(data, at, w.ws);
        return valid && text_leaf(w, text, at, at + 5 + text.len as u32);
    }
    let bytes = width(ty.kind);
    if !w.emit {
        if ty.kind != BOOL { return true; }
        w.checked_bool = true;
    }
    let bits, valid = read_bits(data, at, bytes, w.ws);
    return valid && scalar_leaf(w, ty.kind, bits, at, at + bytes);
}
fn schema_options(s: Schema&, options: Options, ws: W::DecodeWorkspace&) -> Options, bool {
    if s.identifier.len == 0 { return options, true; }
    if options.identifier.len != 0 && options.identifier != s.identifier {
        return options, W::fail(ws, E::Category.TypeMismatch, 0, "schema file identifier conflicts with options");
    }
    return Options { options.size_prefixed, s.identifier, options.force_defaults, options.emit_defaults }, true;
}
fn walk_frame(data: const u8[:], s: Schema&, doc: T::DocumentOwner&, ws: W::DecodeWorkspace&, options: Options, emit: bool) -> bool {
    if !W::begin(ws, M::Format.FlatBuffers, ws.limits, 0) ||
       (emit && !T::begin(doc, ws, M::Domain.Wire, 0)) || !W::admit_input(ws, data.len as u64, 0) { return false; }
    return walk_admitted(data, s, doc, ws, options, emit);
}
fn walk_admitted(data: const u8[:], s: Schema&, doc: T::DocumentOwner&, ws: W::DecodeWorkspace&, options: Options, emit: bool) -> bool {
    if !validate_schema(s, ws) { return false; }
    let profile, matched = schema_options(s, options, ws);
    if !matched { return false; }
    let table, valid = root_table(data, ws, profile);
    if !valid { return false; }
    defer { if emit && ws.state != M::State.Complete { assert(T::reset(doc, ws)); } }
    var w = Walk { s, doc, ws, emit, options.emit_defaults, data };
    if !walk_object(w, table.at, s.root_id, 1) { return false; }
    if emit {
        doc.source_length = data.len as u64;
        doc.validation_flags = T::VALID_SYNTAX | T::VALID_DUPLICATE_KEYS;
        if !T::finalize(doc, ws) { return false; }
    }
    ws.state = M::State.Complete;
    return true;
}
fn verify(data: const u8[:], s: Schema&, ws: W::DecodeWorkspace&, options: Options = Options {}) -> bool {
    var doc = T::DocumentOwner {};
    return walk_frame(data, s, doc, ws, options, false);
}
fn parse_document(data: const u8[:], s: Schema&, doc: T::DocumentOwner&, ws: W::DecodeWorkspace&, options: Options = Options {}) -> bool {
    return walk_frame(data, s, doc, ws, options, true);
}
