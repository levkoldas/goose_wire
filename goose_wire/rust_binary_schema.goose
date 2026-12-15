namespace goose_wire_rust_binary_schema;
import std;
import model;
import descriptor;
import error;
import workspace;
import tape;
import postcard;
import unicode;
import rust_binary_order;

// Extra type capabilities. Rust fixed arrays have no prefix: set exact
// min_length == max_length on Bytes / Sequence (as on generated Goose arrays).
// A Vec with an application-level exact-size constraint uses LENGTH_PREFIX.
let LENGTH_PREFIX: u64 = 0x100000000;
let SET: u64 = 0x200000000;
// Result<T,E> uses model variants Ok=0, Err=1. Borsh alone reverses their
// tags on the wire (Rust Ord still sorts Ok before Err).
let RESULT: u64 = 0x400000000;
struct Config {
    format: goose_wire_model::Format,
    big_endian: bool = false,
    variable: bool = false,
    minimal: bool = false,
    size_limit: u64 = 0xFFFFFFFFFFFFFFFF
}
fn fixed(item: const goose_wire_descriptor::TypeDescriptor&) -> bool {
    (item.kind == goose_wire_model::SEQUENCE || item.kind == goose_wire_model::BYTES) &&
    item.min_length == item.max_length && item.capabilities & (SET | LENGTH_PREFIX) == 0
}
fn ordered(item: const goose_wire_descriptor::TypeDescriptor&) -> bool {
    item.kind == goose_wire_model::MAP || item.capabilities & SET != 0
}
fn named(kind: u8) -> bool {
    kind == goose_wire_model::STRUCT || kind == goose_wire_model::UNIT_STRUCT || kind == goose_wire_model::NEWTYPE || kind == goose_wire_model::TUPLE_STRUCT
}
fn width(item: const goose_wire_descriptor::TypeDescriptor&, borsh: bool) -> u32 {
    let k = item.kind;
    if goose_wire_postcard::integer_kind(k) { return goose_wire_postcard::width(k) / 8; }
    if k == goose_wire_model::BOOL || k == goose_wire_model::SOME { return 1; }
    if k == goose_wire_model::ENUM { return if borsh { 1 } else { 4 }; }
    if k == goose_wire_model::F32 { return 4; }
    if k == goose_wire_model::F64 { return 8; }
    if k == goose_wire_model::TEXT || k == goose_wire_model::MAP || (k == goose_wire_model::SEQUENCE || k == goose_wire_model::BYTES) && !fixed(item) {
        return if borsh { 4 } else { 8 };
    }
    return 0;
}
fn variable(config: Config, width: u32, kind: u8) -> bool {
    config.variable && width > 1 && kind != goose_wire_model::F32 && kind != goose_wire_model::F64
}
fn bounds(item: const goose_wire_descriptor::TypeDescriptor&, n: u64, ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    if n < item.min_length || n > item.max_length {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, at, "value length outside descriptor bounds");
    }
    if ws.format == goose_wire_model::Format.Borsh && n > 0xFFFFFFFF && !fixed(item) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, at, "Borsh length exceeds u32");
    }
    if (item.kind == goose_wire_model::TEXT || item.kind == goose_wire_model::BYTES || item.kind == goose_wire_model::CHAR) && n > ws.limits.string_bytes {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, at, "string byte limit exceeded");
    }
    return true;
}
// https://github.com/near/borsh-rs/blob/master/borsh/src/error.rs
// Check the encoded size, not only the first field or an in-memory struct
// size. A dynamic count must not cause a loop over zero-byte elements/keys.
// Fixed arrays need only one representative element, never extent iterations.
fn has_bytes(graph: goose_wire_descriptor::DescriptorGraph&, root: u32, ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    let saved = goose_wire_workspace::mark(ws);
    var id = root;
    loop {
        if !goose_wire_workspace::work(ws, 1, at) { return false; }
        let item = graph.types[id];
        if width(item, true) != 0 || item.kind == goose_wire_model::BYTES && item.min_length != 0 {
            return goose_wire_workspace::restore(ws, saved);
        }
        var n: u64 = 0;
        if item.kind == goose_wire_model::STRUCT { n = item.field_count; }
        else if item.kind == goose_wire_model::TUPLE || item.kind == goose_wire_model::TUPLE_STRUCT || item.kind == goose_wire_model::NEWTYPE ||
                item.kind == goose_wire_model::SEQUENCE && item.min_length > 0 { n = item.edge_count; }
        if n != 0 && !goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame { mark: id, count: n }, at) { return false; }
        while ws.frames.len > saved.frames && ws.frames[ws.frames.len - 1].count == 0 {
            ws.frames.pop();
            if !goose_wire_workspace::release_scratch(ws, 30, at) || !goose_wire_workspace::work(ws, 1, at) { return false; }
        }
        if ws.frames.len == saved.frames { return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, at, "Borsh disallows zero-byte collection elements and keys"); }
        let top = ws.frames.len - 1;
        let parent = graph.types[ws.frames[top].mark as u32];
        let i = ws.frames[top].position as u32;
        ws.frames[top].position++;
        ws.frames[top].count--;
        id = if parent.kind == goose_wire_model::STRUCT { graph.fields[parent.field_start + i].type_id } else { graph.edges[parent.edge_start + i] };
    }
}
fn validate(graph: goose_wire_descriptor::DescriptorGraph&, root: u32, ws: goose_wire_workspace::DecodeWorkspace&, plan: bool&) -> bool {
    if root >= graph.types.len { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "unknown root descriptor"); }
    if !goose_wire_descriptor::validate(graph, ws) { return false; }
    let borsh = ws.format == goose_wire_model::Format.Borsh;
    for item in graph.types {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        if item.min_length > item.max_length || item.capabilities & SET != 0 && item.kind != goose_wire_model::SEQUENCE ||
           item.capabilities & RESULT != 0 && (item.kind != goose_wire_model::ENUM || item.variant_count != 2) ||
           item.field_count > 0xFFFFFFFF - item.field_start || item.variant_count > 0xFFFFFFFF - item.variant_start || item.edge_count > 0xFFFFFFFF - item.edge_start {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "invalid Rust binary descriptor");
        }
        if borsh && ordered(item) { plan = true; }
        if item.kind == goose_wire_model::ENUM {
            if borsh && item.variant_count > 256 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "Borsh has at most 256 variants"); }
            var bits: u64[4] = [0, 0, 0, 0];
            for i in item.variant_count {
                if !goose_wire_workspace::work(ws, 1, 0) { return false; }
                let tag = graph.variants[item.variant_start + i].declaration_index;
                if borsh && tag > 255 || item.capabilities & RESULT != 0 && tag > 1 {
                    return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "enum discriminant outside wire range");
                }
                if tag <= 255 {
                    let mask = (1 as u64) << (tag % 64);
                    if bits[tag / 64] & mask != 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, 0, "duplicate enum discriminant"); }
                    bits[tag / 64] |= mask;
                }
            }
        }
    }
    return true;
}
fn tag(item: const goose_wire_descriptor::TypeDescriptor&, value: u64, borsh: bool) -> u64 {
    return if borsh && item.capabilities & RESULT != 0 && value < 2 { value ^ 1 } else { value };
}
// Resolve the same schema node in both directions. The frame mark names the
// payload descriptor (not the enum) for inline variant tuples and structs.
fn resolve(graph: goose_wire_descriptor::DescriptorGraph&, item: const goose_wire_descriptor::TypeDescriptor&, token: goose_wire_model::Token&,
           ws: goose_wire_workspace::DecodeWorkspace&, at: u64, writing: bool) -> u32, bool {
    let k = item.kind;
    let borsh = ws.format == goose_wire_model::Format.Borsh;
    let direction = if writing { goose_wire_descriptor::SERIALIZE } else { goose_wire_descriptor::DESERIALIZE };
    if (item.capabilities & direction) == 0 || k == goose_wire_model::NONE || k > goose_wire_model::STRUCT && k != goose_wire_model::ENUM ||
       k == goose_wire_model::CHAR && borsh || item.capabilities & goose_wire_descriptor::CAPTURE != 0 {
        return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, at, "no native Rust wire representation for descriptor");
    }
    var frame_type = item.id;
    var count: u64 = 0;
    if k == goose_wire_model::ENUM {
        var selected: i64 = -1;
        // Dense Rust ordinals are the common case. The small-tag duplicate
        // bitset was checked during admission; sparse schemas stay bounded.
        if token.a <= 255 && token.a < item.variant_count && graph.variants[item.variant_start + token.a as u32].declaration_index == token.a {
            selected = item.variant_start + token.a as u32;
        } else {
            for i in item.variant_count {
                if !goose_wire_workspace::work(ws, 1, at) { return 0, false; }
                let index = item.variant_start + i;
                if graph.variants[index].declaration_index != token.a { continue; }
                if selected >= 0 { return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, at, "ambiguous enum discriminant"); }
                selected = index;
                if token.a <= 255 { break; }
            }
        }
        if selected < 0 { return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownVariant, at, "unknown enum discriminant"); }
        let v = graph.variants[selected];
        let skip = if writing { goose_wire_descriptor::SKIP_SERIALIZING } else { goose_wire_descriptor::SKIP_DESERIALIZING };
        let callable = if writing { v.encode_callable } else { v.decode_callable };
        if v.policies & skip != 0 || callable != 0 && v.policies & goose_wire_descriptor::EXPLICIT_WIRE == 0 {
            return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, at, "variant unavailable or missing explicit positional wire type");
        }
        if !goose_wire_rust_binary_order::variant(v.kind) || v.policies & direction == 0 ||
           writing && (token.kind != v.kind || token.b != item.id) {
            return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, at, "variant identity or direction differs from descriptor");
        }
        token.kind = v.kind; token.b = item.id;
        frame_type = v.payload_type;
        if v.kind == goose_wire_model::VARIANT_NEWTYPE { count = 1; }
        else if v.kind != goose_wire_model::VARIANT_UNIT {
            let payload = graph.types[frame_type];
            if payload.capabilities & direction == 0 {
                return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, at, "enum payload unavailable in this direction");
            }
            if v.kind == goose_wire_model::VARIANT_TUPLE && payload.kind != goose_wire_model::TUPLE ||
               v.kind == goose_wire_model::VARIANT_STRUCT && payload.kind != goose_wire_model::STRUCT {
                return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, at, "enum payload shape mismatch");
            }
            let n, ok = goose_wire_postcard::layout_count(payload, ws);
            if !ok || !bounds(payload, n, ws, at) { return 0, false; }
            count = n;
        }
    } else {
        if token.kind != k && !(k == goose_wire_model::SOME && token.kind == goose_wire_model::NONE) || named(k) && token.a != item.id {
            return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, at, "model kind or identity differs from descriptor");
        }
        if goose_wire_model::compound(k) {
            let n, ok = goose_wire_postcard::layout_count(item, ws);
            if !ok { return 0, false; }
            count = if k == goose_wire_model::SEQUENCE || k == goose_wire_model::MAP { token.c } else { n };
            if token.kind != goose_wire_model::NONE && !bounds(item, count, ws, at) { return 0, false; }
            if borsh && (k == goose_wire_model::MAP || k == goose_wire_model::SEQUENCE && !fixed(item)) &&
               !has_bytes(graph, graph.edges[item.edge_start], ws, at) { return 0, false; }
        } else if k == goose_wire_model::TEXT || k == goose_wire_model::BYTES {
            if !bounds(item, token.b, ws, at) { return 0, false; }
        } else if !goose_wire_model::scalar_payload_valid(token) ||
                  item.capabilities & goose_wire_descriptor::NONZERO != 0 && token.a == 0 && token.b == 0 ||
                  borsh && (k == goose_wire_model::F32 && token.a & 0x7FFFFFFF > 0x7F800000 ||
                            k == goose_wire_model::F64 && token.a & 0x7FFFFFFFFFFFFFFF > 0x7FF0000000000000) {
            return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, at, "invalid scalar payload, zero NonZero, or Borsh NaN");
        }
    }
    if goose_wire_model::compound(token.kind) {
        let members = goose_wire_model::associative(token.kind);
        // As in tape::admit_replay, unary wrappers consume depth, not elements.
        let unary = token.kind == goose_wire_model::SOME || token.kind == goose_wire_model::NEWTYPE || token.kind == goose_wire_model::VARIANT_NEWTYPE;
        if !unary && (count > (if members { ws.limits.members } else { ws.limits.elements }) || count > (if members { 0x7FFFFFFF } else { 0xFFFFFFFE })) {
            return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, at, "collection exceeds workspace or tape limit");
        }
        if writing && token.c != count { return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, at, "model count differs from schema"); }
        token.c = count;
    }
    return frame_type, true;
}
fn push(ws: goose_wire_workspace::DecodeWorkspace&, index: u32, token: goose_wire_model::Token, type_id: u32, at: u64) -> bool {
    return goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame { kind: token.kind, token: index, mark: type_id,
        count: if token.kind == goose_wire_model::MAP { token.c * 2 } else { token.c } }, at);
}
fn child(graph: goose_wire_descriptor::DescriptorGraph&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
         writing: bool, index: u32&, at: u64) -> u32, bool {
    let top = ws.frames.len - 1;
    let frame = ws.frames[top];
    if frame.kind != goose_wire_model::STRUCT && frame.kind != goose_wire_model::VARIANT_STRUCT {
        return goose_wire_postcard::child_type(ws.frames[top], graph, doc, ws, writing, index, at);
    }
    let item = graph.types[frame.mark as u32];
    let field = graph.fields[item.field_start + frame.position as u32];
    let direction = if writing { goose_wire_descriptor::SERIALIZE } else { goose_wire_descriptor::DESERIALIZE };
    let skip = if writing { goose_wire_descriptor::SKIP_SERIALIZING } else { goose_wire_descriptor::SKIP_DESERIALIZING };
    let callable = if writing { field.encode_callable } else { field.decode_callable };
    ws.frames[top].position++;
    ws.frames[top].count--;
    if field.policies & direction == 0 || field.policies & (skip | goose_wire_descriptor::FLATTEN | goose_wire_descriptor::CONDITIONAL) != 0 ||
       callable != 0 && field.policies & goose_wire_descriptor::EXPLICIT_WIRE == 0 {
        return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, at, "field needs an explicit positional wire type");
    }
    let name = goose_wire_descriptor::name(graph, field.name_offset, field.name_length);
    if field.name_length > ws.limits.string_bytes { return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, at, "field name too large"); }
    if writing {
        if index >= doc.tokens.len { return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.MissingField, at, "missing struct field"); }
        let key = doc.tokens[index];
        if key.kind != goose_wire_model::TEXT || key.next != index + 1 || key.b != field.name_length || !goose_wire_model::within(key.a, key.b, doc.bytes.len as u64) {
            return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, at, "invalid field key");
        }
        var i: i64 = 0;
        while i < name.len {
            let n = min(name.len - i, 256);
            let start = key.a as i64 + i;
            if !goose_wire_workspace::work(ws, n as u64, at) { return 0, false; }
            if doc.bytes[start..(start + n)] != name[i..(i + n)] { return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, at, "struct fields must follow descriptor order"); }
            if !goose_wire_workspace::cancellation_probe(ws, n as u64, at) { return 0, false; }
            i += n;
        }
        index++;
    } else {
        if !goose_wire_tape::admit_token_count(doc.tokens.len as u64, 1, ws, at) { return 0, false; }
        let key = goose_wire_model::Token { kind: goose_wire_model::TEXT, next: (doc.tokens.len + 1) as u32, a: doc.bytes.len as u64, b: field.name_length };
        if !goose_wire_tape::append_bytes(doc, ws, name, at) || !goose_wire_tape::append_span(doc, ws, key, at, at) { return 0, false; }
    }
    return field.type_id, true;
}
