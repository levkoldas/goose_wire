// Runtime reflection consumes the standard binary CodeGeneratorRequest
// (capnp compile -o-). No source parser, foreign runtime or generated code is
// required. Offsets are those of Node, Field, Type and Value in the schema:
// https://github.com/capnproto/capnproto/blob/master/c++/src/capnp/schema.capnp
// https://capnproto.org/language#evolving-your-protocol
namespace goose_wire_capnproto;
import std;
import binary;
import model;
import error;
import workspace;
import capnproto_copy;
import cbor_keys;
namespace w = goose_wire_workspace;
namespace m = goose_wire_model;
namespace e = goose_wire_error;

// Type tags are schema.capnp's Type/Value discriminants, not tape kinds.
let T_VOID: u16 = 0;
let T_BOOL: u16 = 1;
let T_INT8: u16 = 2;
let T_INT16: u16 = 3;
let T_INT32: u16 = 4;
let T_INT64: u16 = 5;
let T_UINT8: u16 = 6;
let T_UINT16: u16 = 7;
let T_UINT32: u16 = 8;
let T_UINT64: u16 = 9;
let T_FLOAT32: u16 = 10;
let T_FLOAT64: u16 = 11;
let T_TEXT: u16 = 12;
let T_DATA: u16 = 13;
let T_LIST: u16 = 14;
let T_ENUM: u16 = 15;
let T_STRUCT: u16 = 16;
let T_INTERFACE: u16 = 17;
let T_ANY: u16 = 18;
let T_GROUP: u16 = 19;
let NOT_UNION: u16 = 65535;
struct Type { tag: u16, id: u64 = 0, child: u32 = 0 }
struct Field {
    spec: Type, offset: u32 = 0, defaults: u64 = 0, default_pointer: View = View {},
    discriminant: u16 = 65535, discriminant_offset: u32 = 0,
    name_at: i64 = 0, name_length: i64 = 0
}
struct Node {
    id: u64, layout: Layout = Layout {}, group: bool = false,
    discriminants: u16 = 0, discriminant_offset: u32 = 0,
    first: u32 = 0, count: u32 = 0
}
root struct Schema {
    source: Reader&, nodes: Node[>..<] = [], fields: Field[>..<] = [], types: Type[>..<] = [],
    order: u32[>..<] = [], loaded: bool = false
}
fn width(tag: u16) -> u32 {
    if tag == T_BOOL { return 1; }
    if tag == T_INT8 || tag == T_UINT8 { return 8; }
    if tag == T_INT16 || tag == T_UINT16 || tag == T_ENUM { return 16; }
    if tag == T_INT32 || tag == T_UINT32 || tag == T_FLOAT32 { return 32; }
    if tag == T_INT64 || tag == T_UINT64 || tag == T_FLOAT64 { return 64; }
    return 0;
}
fn scalar(tag: u16) -> bool { tag <= T_FLOAT64 || tag == T_ENUM }
fn element_code(tag: u16) -> u8 {
    if tag == T_VOID { return VOID; }
    if tag == T_BOOL { return BIT; }
    if tag == T_STRUCT { return COMPOSITE; }
    let size = width(tag);
    if size == 8 { return BYTE; }
    if size == 16 { return TWO; }
    if size == 32 { return FOUR; }
    if size == 64 { return EIGHT; }
    return POINTER;
}
fn accepts(spec: Type, value: View) -> bool {
    let tag = spec.tag;
    if value.kind == Kind.Null { return true; }
    if tag == T_ANY {
        return spec.id == 0 || (spec.id == 1 && value.kind == Kind.Struct) ||
            (spec.id == 2 && value.kind == Kind.List) || (spec.id == 3 && value.kind == Kind.Capability);
    }
    if tag == T_STRUCT || tag == T_GROUP { return value.kind == Kind.Struct; }
    if tag == T_INTERFACE { return value.kind == Kind.Capability; }
    if tag == T_TEXT || tag == T_DATA { return value.kind == Kind.List && value.code == BYTE; }
    return tag == T_LIST && value.kind == Kind.List;
}
fn accepts_list(tag: u16, list: View) -> bool {
    if list.kind == Kind.Null { return true; }
    if list.kind != Kind.List { return false; }
    let code = element_code(tag);
    if code == list.code { return true; }
    if code == BIT || list.code == BIT { return false; }
    if code == COMPOSITE { return true; }
    if code == POINTER { return list.pointers != 0; }
    return width(tag) <= list.data_bits;
}
fn schema_type(s: Schema&, input: View, ws: w::DecodeWorkspace&) -> Type, bool {
    var current = input;
    let first = s.types.len;
    loop {
        if current.kind != Kind.Struct { return Type { 0 }, mismatch(ws, "missing schema Type"); }
        let tag, ok = bits(s.source, current, 0, 16, ws);
        if !ok { return Type { 0 }, false; }
        if tag > T_ANY { return Type { 0 }, invalid(ws, current.at, "unknown schema Type"); }
        var item = Type { tag as u16 };
        if tag >= T_ENUM && tag <= T_INTERFACE {
            let id, got = bits(s.source, current, 1, 64, ws);
            if !got { return Type { 0 }, false; }
            item.id = id;
        } else if tag == T_ANY {
            let flavor, valid = bits(s.source, current, 4, 16, ws);
            if !valid { return Type { 0 }, false; }
            if flavor == 0 {
                let constraint, read = bits(s.source, current, 5, 16, ws);
                if !read { return Type { 0 }, false; }
                if constraint > 3 { return Type { 0 }, invalid(ws, current.at, "invalid AnyPointer constraint"); }
                item.id = constraint;
            } else if flavor > 2 { return Type { 0 }, invalid(ws, current.at, "invalid AnyPointer parameter kind"); }
        }
        if first == s.types.len && tag != T_LIST { return item, true; }
        if s.types.len >= 0xFFFFFFFE { return Type { 0 }, limited(ws, current.at, "schema type count overflow"); }
        if tag == T_LIST { item.child = s.types.len as u32 + 1; }
        if !w::reserve(ws, 24, current.at as u64) { return Type { 0 }, false; }
        s.types.push(item);
        if tag != T_LIST { return s.types[first], true; }
        let child, got = pointer(s.source, current, 0, ws);
        if !got { return Type { 0 }, false; }
        current = child;
    }
}
fn field_name(s: Schema&, field: Field) -> const u8[:] {
    s.source.input[field.name_at..field.name_at + field.name_length]
}
fn schema_field(s: Schema&, node: Node, value: View, ws: w::DecodeWorkspace&) -> Field, bool {
    var field = Field { Type { 0 } };
    let name, named = pointer(s.source, value, 0, ws);
    if !named { return field, false; }
    let text, utf8 = blob(s.source, name, true, ws);
    if !utf8 { return field, false; }
    if text.len == 0 { return field, invalid(ws, value.at, "schema field has no name"); }
    field.name_at = name.at; field.name_length = text.len;
    let disc, d = bits(s.source, value, 1, 16, ws, NOT_UNION);
    let kind, k = bits(s.source, value, 4, 16, ws);
    if !d || !k { return field, false; }
    if disc != NOT_UNION && disc >= node.discriminants { return field, invalid(ws, value.at, "field discriminant outside union"); }
    field.discriminant = disc as u16; field.discriminant_offset = node.discriminant_offset;
    if kind == 1 {
        let id, ok = bits(s.source, value, 2, 64, ws);
        field.spec = Type { T_GROUP, id };
        return field, ok;
    }
    if kind != 0 { return field, invalid(ws, value.at, "unknown schema Field kind"); }
    let offset, o = bits(s.source, value, 1, 32, ws);
    let spec, t = pointer(s.source, value, 2, ws);
    let default_value, v = pointer(s.source, value, 3, ws);
    if !o || !t || !v { return field, false; }
    let field_type, resolved = schema_type(s, spec, ws);
    if !resolved { return field, false; }
    field.spec = field_type; field.offset = offset as u32;
    let tag = field.spec.tag;
    let default_tag, valid = bits(s.source, default_value, 0, 16, ws);
    if !valid { return field, false; }
    if default_tag != tag { return field, invalid(ws, value.at, "field default has a different type"); }
    if scalar(tag) {
        let size = width(tag);
        if (offset + 1) * size > node.layout.data as u64 * 64 { return field, invalid(ws, value.at, "data field exceeds schema layout"); }
        let index: u32 = if size == 1 { 16 } else if size == 8 { 2 } else { 1 };
        let defaults, ok = bits(s.source, default_value, index, size, ws);
        field.defaults = defaults;
        return field, ok;
    }
    if offset >= node.layout.pointers { return field, invalid(ws, value.at, "pointer field exceeds schema layout"); }
    let target, ok = pointer(s.source, default_value, 0, ws);
    if !ok { return field, false; }
    if !accepts(field.spec, target) { return field, mismatch(ws, "wrong pointer type in schema default"); }
    field.default_pointer = target;
    return field, true;
}
fn schema_node(s: Schema&, value: View, ws: w::DecodeWorkspace&) -> bool {
    let kind, read = bits(s.source, value, 6, 16, ws);
    if !read { return false; }
    if kind != 1 { return true; } // non-struct nodes do not have field layouts
    let id, a = bits(s.source, value, 0, 64, ws);
    let data, b = bits(s.source, value, 7, 16, ws);
    let pointers, c = bits(s.source, value, 12, 16, ws);
    let group, g = bits(s.source, value, 224, 1, ws);
    let discriminants, d = bits(s.source, value, 15, 16, ws);
    let offset, o = bits(s.source, value, 8, 32, ws);
    let fields, f = pointer(s.source, value, 3, ws);
    if !a || !b || !c || !g || !d || !o || !f { return false; }
    if id == 0 || discriminants == 1 || (discriminants != 0 && offset >= data * 4) ||
       (fields.kind != Kind.Null && (fields.kind != Kind.List || fields.code != COMPOSITE)) {
        return invalid(ws, value.at, "invalid schema struct or union layout");
    }
    if fields.count > ws.limits.members || !m::within(s.fields.len as u64, fields.count, 0xFFFFFFFF) {
        return limited(ws, value.at, "too many schema fields");
    }
    let node = Node { id, Layout { data as u16, pointers as u16 }, group != 0, discriminants as u16,
        offset as u32, s.fields.len as u32, fields.count };
    if !w::reserve(ws, 32, value.at as u64) { return false; }
    s.nodes.push(node);
    var members: u32 = 0;
    for i in fields.count {
        let field, ok = schema_field(s, node, record(fields, i), ws);
        if !ok { return false; }
        if field.discriminant != NOT_UNION { members++; }
        if !w::reserve(ws, 124, value.at as u64) { return false; }
        s.order.push(s.fields.len as u32);
        s.fields.push(field);
    }
    if members != discriminants { return invalid(ws, value.at, "union member count mismatch"); }
    // Preserve ordinal order in fields; only sort compact lookup indices.
    // Goose's introsort uses a bounded local stack and a heapsort fallback.
    let order = s.order[node.first..];
    if members != 0 {
        sort(order) { a, b =>
            if !step(ws, value.at) { return false from schema_node; }
            s.fields[a].discriminant < s.fields[b].discriminant
        };
        for i in members {
            if !step(ws, value.at) { return false; }
            if s.fields[order[i]].discriminant != i { return invalid(ws, value.at, "duplicate union discriminant"); }
        }
    }
    sort(order) { a, b =>
        let cmp, ok = goose_wire_cbor_keys::bytes_compare(field_name(s, s.fields[a]), field_name(s, s.fields[b]), ws);
        if !ok { return false from schema_node; }
        if cmp == 0 && a != b { return invalid(ws, value.at, "duplicate schema field name") from schema_node; }
        cmp < 0
    };
    return true;
}
fn release_schema(s: Schema&, ws: w::DecodeWorkspace&) -> bool {
    let size = s.nodes.len as u64 * 32 + s.fields.len as u64 * 124 + s.types.len as u64 * 24;
    s.order.resize(0, 0);
    s.nodes.resize(0, Node { 0 }); s.fields.resize(0, Field { Type { 0 } }); s.types.resize(0, Type { 0 });
    s.loaded = false;
    return close(s.source, ws) && w::release_scratch(ws, size, 0);
}
fn index_nodes(s: Schema&, ws: w::DecodeWorkspace&) -> bool {
    sort(s.nodes[..]) { a, b =>
        if !step(ws, 0) { return false from index_nodes; }
        a.id < b.id
    };
    for i in 1..s.nodes.len {
        if !step(ws, 0) { return false; }
        if s.nodes[i - 1].id == s.nodes[i].id { return invalid(ws, 0, "duplicate schema node ID"); }
    }
    return true;
}
// The schema reader and the data reader share admission and cancellation,
// but have independent segment tables, pointer identities and traversal limits.
fn load_schema(s: Schema&, ws: w::DecodeWorkspace&) -> bool {
    if s.loaded || ws.format != m::Format.CapnProto || (ws.state != m::State.Active && ws.state != m::State.Complete) {
        return misuse(ws, "schema loading requires a live Cap'n Proto operation");
    }
    let state = ws.state;
    if !w::admit_input(ws, s.source.input.len as u64, 0) || !indexed(s.source, ws, Options {}) { return false; }
    ws.state = state;
    let request, ok = root(s.source, ws);
    if ok {
        let nodes, found = pointer(s.source, request, 0, ws);
        if found && nodes.kind == Kind.List && nodes.code == COMPOSITE {
            s.loaded = true;
            for i in nodes.count {
                if !schema_node(s, record(nodes, i), ws) { s.loaded = false; break; }
            }
            if s.loaded { s.loaded = index_nodes(s, ws); }
        } else if found { invalid(ws, request.at, "expected CodeGeneratorRequest.nodes"); }
    }
    if !s.loaded { release_schema(s, ws); return false; }
    return true;
}
fn find_node(s: Schema&, id: u64, ws: w::DecodeWorkspace&) -> Node, bool {
    if !s.loaded || !live(s.source, s.source.identity, ws) { return Node { 0 }, misuse(ws, "schema not loaded"); }
    var lo: i64 = 0; var hi = s.nodes.len;
    while lo < hi {
        if !step(ws, 0) { return Node { 0 }, false; }
        let mid = lo + (hi - lo) / 2;
        let node = s.nodes[mid];
        if node.id == id { return node, true; }
        if node.id < id { lo = mid + 1; } else { hi = mid; }
    }
    return Node { 0 }, w::fail(ws, e::Category.UnknownField, 0, "schema has no such struct ID");
}
fn root_schema(s: Schema&, id: u64, ws: w::DecodeWorkspace&) -> bool {
    let node, ok = find_node(s, id, ws);
    if !ok { return false; }
    return !node.group || mismatch(ws, "a group cannot be the message root");
}
fn find_field(s: Schema&, node: Node, name: const u8[:], ws: w::DecodeWorkspace&) -> u32, bool {
    if !s.loaded || !live(s.source, s.source.identity, ws) { return 0, misuse(ws, "schema not loaded"); }
    if !m::within(node.first, node.count, s.fields.len as u64) { return 0, misuse(ws, "invalid schema field range"); }
    var lo = node.first; var hi = node.first + node.count;
    while lo < hi {
        let mid = lo + (hi - lo) / 2;
        let index = s.order[mid];
        let order, ok = goose_wire_cbor_keys::bytes_compare(field_name(s, s.fields[index]), name, ws);
        if !ok { return 0, false; }
        if order == 0 { return index, true; }
        if order < 0 { lo = mid + 1; } else { hi = mid; }
    }
    return 0, w::fail(ws, e::Category.UnknownField, 0, "unknown Cap'n Proto field");
}
fn active(r: Reader&, value: View, field: Field, ws: w::DecodeWorkspace&) -> bool, bool {
    if field.discriminant == NOT_UNION { return true, live(r, value.owner, ws); }
    let selected, ok = bits(r, value, field.discriminant_offset, 16, ws);
    return selected == field.discriminant, ok;
}
fn read_field(r: Reader&, value: View, field: Field, ws: w::DecodeWorkspace&) -> u64, bool {
    let present, ok = active(r, value, field, ws);
    if !ok { return 0, false; }
    if !present || !scalar(field.spec.tag) { return 0, mismatch(ws, "expected active scalar field"); }
    return bits(r, value, field.offset, width(field.spec.tag), ws, field.defaults);
}
// A non-null default belongs to the schema reader. Use the returned owner
// identity to continue reading it, including nested lists and structs.
fn read_pointer(r: Reader&, value: View, field: Field, ws: w::DecodeWorkspace&, defaults: bool = true) -> View, bool {
    let present, ok = active(r, value, field, ws);
    if !ok { return View {}, false; }
    if !present || scalar(field.spec.tag) { return View {}, mismatch(ws, "expected active pointer field"); }
    if field.spec.tag == T_GROUP { return value, true; }
    let raw, valid = pointer(r, value, field.offset, ws);
    if !valid { return View {}, false; }
    var result = raw;
    if raw.kind == Kind.Null && defaults && field.default_pointer.kind != Kind.Null {
        // Default pointers were validated while loading the schema. Charge
        // every use too: recursive defaults must not reset pointer depth.
        result = field.default_pointer;
        var words: u64 = 1;
        if result.kind == Kind.Struct { words = (stride(result) / 8) as u64; }
        else if result.kind == Kind.List {
            if result.code == COMPOSITE { words = 1 + result.count * max(1, stride(result) / 8) as u64; }
            else if result.code == VOID { words = result.count; }
            else { words = list_words(result.code, result.count); }
        }
        if !depth_ok(value.depth, r.options, value.at, ws) || !charge(r, max(1, words), value.at, ws) { return View {}, false; }
        result.depth = value.depth + 1;
    }
    if !accepts(field.spec, result) { return View {}, mismatch(ws, "pointer does not match field schema"); }
    if field.spec.tag == T_LIST && result.count > ws.limits.elements { return View {}, limited(ws, result.at, "list element limit exceeded"); }
    return result, true;
}
fn select_field(b: Builder&, value: View, field: Field, ws: w::DecodeWorkspace&) -> bool {
    return field.discriminant == NOT_UNION || set_bits(b, value, field.discriminant_offset, 16, field.discriminant, ws);
}
fn set_field(b: Builder&, value: View, field: Field, data: u64, ws: w::DecodeWorkspace&) -> bool {
    if !scalar(field.spec.tag) { return mismatch(ws, "expected scalar field"); }
    return set_bits(b, value, field.offset, width(field.spec.tag), data, ws, field.defaults) && select_field(b, value, field, ws);
}
fn field_slot(b: Builder&, value: View, field: Field, ws: w::DecodeWorkspace&) -> Slot, bool {
    if scalar(field.spec.tag) || field.spec.tag == T_GROUP || !select_field(b, value, field, ws) {
        return Slot { 0, 0, 0, 0 }, mismatch(ws, "expected pointer field");
    }
    return pointer_slot(value, field.offset, ws);
}

// Exact native scalar access. The bit-level accessors above are also useful
// for forwarding unknown enum ordinals and NaN payloads without conversion.
fn native_type<T>(tag: u16) -> bool {
    const if same<T, bool> { return tag == T_BOOL; }
    else const if same<T, i8> { return tag == T_INT8; }
    else const if same<T, i16> { return tag == T_INT16; }
    else const if same<T, i32> { return tag == T_INT32; }
    else const if same<T, i64> { return tag == T_INT64; }
    else const if same<T, u8> { return tag == T_UINT8; }
    else const if same<T, u16> { return tag == T_UINT16 || tag == T_ENUM; }
    else const if same<T, u32> { return tag == T_UINT32; }
    else const if same<T, u64> { return tag == T_UINT64; }
    else const if same<T, f32> { return tag == T_FLOAT32; }
    else const if same<T, f64> { return tag == T_FLOAT64; }
    else { return false; }
}
fn get<T>(r: Reader&, value: View, field: Field, data: T&, ws: w::DecodeWorkspace&) -> bool {
    if !native_type<T>(field.spec.tag) { return mismatch(ws, "native scalar and field type differ"); }
    let raw, ok = read_field(r, value, field, ws);
    if !ok { return false; }
    const if same<T, bool> { data = raw != 0; }
    else const if same<T, f32> { data = binary::f32_of_bits(raw as u32); }
    else const if same<T, f64> { data = binary::f64_of_bits(raw); }
    else { data = raw as! T; }
    return true;
}
fn put<T>(b: Builder&, value: View, field: Field, data: T, ws: w::DecodeWorkspace&) -> bool {
    if !native_type<T>(field.spec.tag) { return mismatch(ws, "native scalar and field type differ"); }
    var raw: u64 = 0;
    const if same<T, bool> { if data { raw = 1; } }
    else const if same<T, f32> { raw = binary::bits_of_f32(data); }
    else const if same<T, f64> { raw = binary::bits_of_f64(data); }
    else { raw = (data as! u64) & mask(width(field.spec.tag)); }
    return set_field(b, value, field, raw, ws);
}
