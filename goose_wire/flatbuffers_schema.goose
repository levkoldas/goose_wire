// Runtime reflection without a parser generator or foreign runtime. A Schema
// may be declared directly or imported from flatc -b --schema. Names borrow
// the stable .bfbs image. Numeric codes match reflection.BaseType:
// https://github.com/google/flatbuffers/blob/master/reflection/reflection.fbs
namespace goose_wire_flatbuffers;
namespace W = goose_wire_workspace;
namespace M = goose_wire_model;
namespace E = goose_wire_error;
import std;
import binary;
import model;
import workspace;
import error;
import unicode;
import cbor_keys;

let TAG: u8 = 1;
let BOOL: u8 = 2;
let I8: u8 = 3;
let U8: u8 = 4;
let I16: u8 = 5;
let U16: u8 = 6;
let I32: u8 = 7;
let U32: u8 = 8;
let I64: u8 = 9;
let U64: u8 = 10;
let F32: u8 = 11;
let F64: u8 = 12;
let STRING: u8 = 13;
let VECTOR: u8 = 14;
let OBJECT: u8 = 15;
let UNION: u8 = 16;
let ARRAY: u8 = 17;
struct Type {
    kind: u8 = 0, index: u32 = 0xFFFFFFFF,
    vector: bool = false, fixed: u32 = 0
}
// Fields occupy a contiguous run in numeric id order. Struct offsets are
// byte offsets; a table slot is derived from the index in the run.
struct Field {
    name: const u8[:] = "", ty: Type = Type {}, offset: u32 = 0,
    default_bits: u64 = 0, required: bool = false, optional: bool = false
}
struct Object { first: u32, count: u32, size: u32 = 0, alignment: u32 = 1 }
struct Case { group: u32, tag: u8, ty: Type }
root struct Schema {
    objects: Object[>..<] = [], fields: Field[>..<] = [], cases: Case[>..<] = [],
    // reflection.Object.fields is sorted by name. Keep that permutation for
    // binary lookup in addition to the physical id order. Optional for hand schemas.
    by_name: u32[>..<] = [],
    root_id: u32 = 0, identifier: u8[..4] = []
}
fn width(kind: u8) -> u32 {
    if kind >= TAG && kind <= U8 { return 1; }
    if kind == I16 || kind == U16 { return 2; }
    if kind == I32 || kind == U32 || kind == F32 { return 4; }
    if kind == I64 || kind == U64 || kind == F64 { return 8; }
    return 0;
}
fn signed_integer(kind: u8) -> bool { kind == I8 || kind == I16 || kind == I32 || kind == I64 }
fn narrow(bits: u64, bytes: u32) -> u64 {
    if bytes == 8 { return bits; }
    return bits & ((1 as u64 << (bytes * 8)) - 1);
}
fn extend(bits: u64, bytes: u32) -> u64 {
    if bytes == 1 { return (bits as! i8) as! u64; }
    if bytes == 2 { return (bits as! i16) as! u64; }
    if bytes == 4 { return (bits as! i32) as! u64; }
    return bits;
}
fn field_layout(s: Schema&, t: Type) -> u32, u32 {
    if t.vector { return 4, 4; }
    if t.kind == OBJECT && s.objects[t.index].size != 0 { return s.objects[t.index].size, s.objects[t.index].alignment; }
    let n = width(t.kind);
    if n == 0 { return 4, 4; }
    return n, n;
}
fn is_offset(s: Schema&, t: Type) -> bool {
    t.vector || t.kind == STRING || t.kind == UNION || (t.kind == OBJECT && s.objects[t.index].size == 0)
}
fn union_type(s: Schema&, group: u32, tag: u64, ws: W::DecodeWorkspace&, at: u32) -> Type, bool {
    // BFBS cases arrive sorted by enum index, then by numeric value.
    // Hand-written schemas may use any order, so a miss still needs a scan.
    var lo: i64 = 0;
    var hi = s.cases.len;
    while lo < hi {
        if !tick(ws, at) { return Type {}, false; }
        let mid = lo + (hi - lo) / 2;
        let item = s.cases[mid];
        if item.group == group && item.tag == tag { return item.ty, true; }
        if item.group < group || item.group == group && item.tag < tag { lo = mid + 1; }
        else { hi = mid; }
    }
    for item in s.cases {
        if !tick(ws, at) { return Type {}, false; }
        if item.group == group && item.tag == tag { return item.ty, true; }
    }
    return Type {}, W::fail(ws, E::Category.UnknownVariant, at, "unknown FlatBuffers union tag");
}
// Small native schemas need no index. For wider objects sort compact field
// IDs once, without mutating the caller's schema or changing its wire order.
let LINEAR_FIELDS: u32 = 8;
fn native_order(s: Schema&, obj: Object, ws: W::DecodeWorkspace&) -> bool {
    let base = ws.indices.len;
    if !W::reserve_component(ws, M::MemoryComponent.DuplicateIndexes, obj.count as u64 * 4, 0) { return false; }
    for id in obj.count {
        if !tick(ws, id) { return false; }
        ws.indices.push(id);
    }
    sort(ws.indices[base..]) { a, b =>
        let cmp, ok = goose_wire_cbor_keys::bytes_compare(s.fields[obj.first + a].name, s.fields[obj.first + b].name, ws);
        if !ok { return false from native_order; }
        cmp < 0
    };
    for i in base + 1..ws.indices.len {
        let id = ws.indices[i];
        let prior = ws.indices[i - 1];
        let cmp, ok = goose_wire_cbor_keys::bytes_compare(s.fields[obj.first + prior].name, s.fields[obj.first + id].name, ws);
        if !ok { return false; }
        if cmp == 0 { return W::fail(ws, E::Category.DuplicateField, id, "duplicate schema field name"); }
    }
    return true;
}
fn field_id(s: Schema&, obj: Object, name: const u8[:], ws: W::DecodeWorkspace&, at: u32, native: i64 = -1) -> u32, bool {
    if s.by_name.len == 0 && native < 0 {
        for id in obj.count {
            if !tick(ws, at) { return 0, false; }
            let candidate = s.fields[obj.first + id].name;
            if candidate.len != name.len { continue; }
            let order, ok = goose_wire_cbor_keys::bytes_compare(name, candidate, ws);
            if !ok { return 0, false; }
            if order == 0 { return id, true; }
        }
    } else {
        var lo: u32 = 0;
        var hi = obj.count;
        while lo < hi {
            if !tick(ws, at) { return 0, false; }
            let mid = lo + (hi - lo) / 2;
            let id = if native < 0 { s.by_name[obj.first + mid] } else { ws.indices[native + mid] };
            let order, ok = goose_wire_cbor_keys::bytes_compare(name, s.fields[obj.first + id].name, ws);
            if !ok { return 0, false; }
            if order == 0 { return id, true; }
            if order < 0 { hi = mid; } else { lo = mid + 1; }
        }
    }
    return 0, W::fail(ws, E::Category.UnknownField, at, "unknown FlatBuffers member");
}
fn validate_schema(s: Schema&, ws: W::DecodeWorkspace&) -> bool {
    let saved = W::mark(ws);
    defer assert(W::restore(ws, saved));
    return prepare_schema(s, ws, false);
}
fn prepare_schema(s: Schema&, ws: W::DecodeWorkspace&, writing: bool) -> bool {
    if s.root_id >= s.objects.len || s.objects[s.root_id].size != 0 || (s.identifier.len != 0 && s.identifier.len != 4) {
        return malformed(ws, 0, "schema requires a root table and optional four-byte identifier");
    }
    if s.by_name.len != 0 && s.by_name.len != s.fields.len { return malformed(ws, 0, "invalid field permutation extent"); }
    var ordered = true;
    for item, i in s.cases {
        if !tick(ws, 0) { return false; }
        if item.tag == 0 || item.ty.vector || item.ty.fixed != 0 ||
           (item.ty.kind != STRING && (item.ty.kind != OBJECT || item.ty.index >= s.objects.len)) {
            return malformed(ws, 0, "invalid FlatBuffers union case");
        }
        if i == 0 { continue; }
        let last = s.cases[i - 1];
        if ordered && (last.group < item.group || last.group == item.group && last.tag < item.tag) { continue; }
        ordered = false;
        for prev in s.cases[..i] {
            if !tick(ws, 0) { return false; }
            if prev.group == item.group && prev.tag == item.tag { return malformed(ws, 0, "duplicate union tag"); }
        }
    }
    let base = ws.indices.len;
    var wide = false;
    for obj in s.objects {
        if !tick(ws, 0) || !W::admit_extent(ws, 0, obj.count, ws.limits.members, 0, "schema member limit exceeded") { return false; }
        if obj.count > LINEAR_FIELDS { wide = true; }
        if !M::within(obj.first, obj.count, min(0xFFFFFFFF, s.fields.len as u64)) ||
           (obj.size != 0 && (!layout(obj.size, obj.alignment) || obj.size > MAX_BUFFER)) || (obj.size == 0 && obj.count > MAX_FIELDS) {
            return malformed(ws, 0, "invalid object layout");
        }
    }
    // Validate all dimensions before using any referenced alignment as a divisor.
    // Writers retain the permutations until the last object is encoded.
    // Each object has its own range, even when two layouts share fields.
    if writing && wide && s.by_name.len == 0 {
        if !W::reserve_array(ws, s.objects.len as u64, 4, 0) { return false; }
        for obj in s.objects {
            if !tick(ws, 0) { return false; }
            ws.indices.push(0);
        }
    }
    for obj, object_id in s.objects {
        if !tick(ws, 0) { return false; }
        var last: u64 = 0;
        for id in obj.count {
            let f = s.fields[obj.first + id];
            let t = f.ty;
            if f.name.len == 0 || t.kind < TAG || t.kind > UNION || t.kind == VECTOR ||
               (t.kind == OBJECT && t.index >= s.objects.len) || (t.fixed > 0 && obj.size == 0) ||
               (f.required && f.optional) { return malformed(ws, id, "invalid schema field"); }
            if !W::admit_extent(ws, 0, f.name.len as u64, ws.limits.string_bytes, 0, "schema field name too long") ||
               !goose_wire_unicode::validate_text(f.name, ws) { return false; }
            if s.by_name.len != 0 {
                let index = s.by_name[obj.first + id];
                if index >= obj.count { return malformed(ws, id, "invalid reflected field permutation"); }
                if id > 0 {
                    let previous = s.by_name[obj.first + id - 1];
                    let order, ok = goose_wire_cbor_keys::bytes_compare(s.fields[obj.first + previous].name, s.fields[obj.first + index].name, ws);
                    if !ok { return false; }
                    if order >= 0 { return malformed(ws, id, "reflection fields not strictly sorted by name"); }
                }
            } else if obj.count <= LINEAR_FIELDS {
                for prior in s.fields[obj.first..obj.first + id] {
                    let order, ok = goose_wire_cbor_keys::bytes_compare(f.name, prior.name, ws);
                    if !ok { return false; }
                    if order == 0 { return W::fail(ws, E::Category.DuplicateField, id, "duplicate schema field name"); }
                }
            }
            let stride, alignment = field_layout(s, t);
            if obj.size != 0 {
                if !W::admit_extent(ws, 0, t.fixed, min(65535, ws.limits.elements), id, "fixed array length exceeds limit") { return false; }
                let end = f.offset + stride as u64 * max(t.fixed, 1);
                if is_offset(s, t) || f.offset < last || end > obj.size || f.offset % alignment != 0 || alignment > obj.alignment || t.kind == TAG {
                    return malformed(ws, id, "misaligned or overlapping struct fields");
                }
                last = end;
            }
            if t.kind == UNION || t.kind == TAG {
                if (t.kind == UNION && id == 0) || (t.kind == TAG && id + 1 == obj.count) { return malformed(ws, id, "missing union partner"); }
                let other = if t.kind == UNION { id - 1 } else { id + 1 };
                let pair = s.fields[obj.first + other].ty;
                if pair.kind != (if t.kind == UNION { TAG } else { UNION }) || pair.index != t.index || pair.vector != t.vector {
                    return malformed(ws, id, "inconsistent union schema");
                }
            }
            if (!t.vector && width(t.kind) != 0 && !fits_bits(f.default_bits, stride)) ||
               (t.kind == BOOL && f.default_bits > 1) || (t.kind == TAG && f.default_bits != 0) {
                return malformed(ws, id, "invalid scalar default");
            }
        }
        if s.by_name.len == 0 && obj.count > LINEAR_FIELDS {
            let saved = W::mark(ws);
            if writing {
                if !W::admit_extent(ws, 0, ws.indices.len as u64, 0xFFFFFFFF, 0, "schema name index overflow") { return false; }
                ws.indices[base + object_id] = ws.indices.len as u32;
            }
            if !native_order(s, obj, ws) || (!writing && !W::restore(ws, saved)) { return false; }
        }
    }
    // Every inline edge is non-increasing in size. A cycle can therefore
    // only follow equal-size, single-field struct wrappers at offset zero.
    for obj in s.objects {
        if !tick(ws, 0) { return false; }
        var current = obj;
        var hops: i64 = 0;
        while current.size != 0 && current.count == 1 {
            let t = s.fields[current.first].ty;
            if t.kind != OBJECT || s.objects[t.index].size != current.size { break; }
            if !tick(ws, 0) { return false; }
            hops++;
            if hops >= s.objects.len { return malformed(ws, 0, "recursive inline FlatBuffers struct"); }
            current = s.objects[t.index];
        }
    }
    return true;
}
fn reflected_type(table: Table, ws: W::DecodeWorkspace&) -> Type, bool {
    let base, a = scalar(table, 0, 1, 0, ws);
    let element_kind, b = scalar(table, 1, 1, 0, ws);
    let index, c = scalar(table, 2, 4, 0xFFFFFFFF, ws);
    let fixed, d = scalar(table, 3, 2, 0, ws);
    if !a || !b || !c || !d { return Type {}, false; }
    if base > ARRAY { return Type {}, W::fail(ws, E::Category.UnsupportedCapability, table.at, "unsupported FlatBuffers reflection base type"); }
    if (base == ARRAY) != (fixed != 0) || ((base == ARRAY || base == VECTOR) != (element_kind != 0)) {
        return Type {}, malformed(ws, table.at, "invalid reflection element type");
    }
    let kind = if element_kind == 0 { base } else { element_kind };
    return Type { kind as u8, index as u32, base == VECTOR, fixed as u32 }, true;
}
fn reflected_field(table: Table, ws: W::DecodeWorkspace&) -> Field, u32, bool {
    let name, named = string_field(table, 0, ws);
    let ty, found = child(table, 1, ws);
    if !named || !found { return Field {}, 0, false; }
    if ty.at == 0 { return Field {}, 0, malformed(ws, table.at, "missing reflection field type"); }
    let t, valid = reflected_type(ty, ws);
    let id, a = scalar(table, 2, 2, 0, ws);
    let pos, b = scalar(table, 3, 2, 0, ws);
    let integer, c = scalar(table, 4, 8, 0, ws);
    let real, d = scalar(table, 5, 8, 0, ws);
    let required, e = scalar(table, 7, 1, 0, ws);
    let optional, g = scalar(table, 11, 1, 0, ws);
    let wide, h = scalar(table, 13, 1, 0, ws);
    if !valid || !a || !b || !c || !d || !e || !g || !h { return Field {}, 0, false; }
    if wide != 0 { return Field {}, 0, W::fail(ws, E::Category.UnsupportedCapability, table.at, "64-bit FlatBuffers offsets require a different profile"); }
    if required > 1 || optional > 1 { return Field {}, 0, malformed(ws, table.at, "invalid reflection flags"); }
    var bits = narrow(integer, width(t.kind));
    if t.kind >= TAG && t.kind <= U64 {
        let original = if signed_integer(t.kind) { extend(bits, width(t.kind)) } else { bits };
        if original != integer { return Field {}, 0, W::fail(ws, E::Category.Range, table.at, "reflection integer default exceeds field width"); }
    }
    if t.kind == F32 { bits = binary::bits_of_f32(binary::f64_of_bits(real) as f32); }
    if t.kind == F64 { bits = real; }
    return Field { name, t, pos as u32, bits, required == 1, optional == 1 }, id as u32, true;
}
fn read_objects(s: Schema&, objects: Vector, root_at: u32, ws: W::DecodeWorkspace&) -> bool {
    s.root_id = 0xFFFFFFFF;
    for index in objects.count {
        let table, ok = element_table(objects, index, ws);
        if !ok { return false; }
        if table.at == root_at { s.root_id = index; }
        let fields, found = vector(table, 1, 4, 4, ws);
        let inline_flag, a = scalar(table, 2, 1, 0, ws);
        let alignment, b = scalar(table, 3, 4, 1, ws);
        let size, c = scalar(table, 4, 4, 0, ws);
        if !found || !a || !b || !c { return false; }
        if fields.start == 0 || inline_flag > 1 || (inline_flag == 1) != (size != 0) || fields.count > MAX_FIELDS {
            return malformed(ws, table.at, "malformed reflection object");
        }
        if !W::admit_extent(ws, 0, fields.count, ws.limits.members, table.at, "too many reflected fields") ||
           !W::admit_extent(ws, s.fields.len as u64, fields.count, 0xFFFFFFFF, table.at, "reflection field index overflow") { return false; }
        let obj = Object { s.fields.len as u32, fields.count, size as u32, alignment as u32 };
        if !W::reserve_result(ws, storage_size(obj) + fields.count * (storage_size(Field {}) + 4), table.at) { return false; }
        s.objects.push(obj);
        for i in fields.count {
            if !tick(ws, table.at) { return false; }
            s.fields.push(Field {});
        }
        for i in fields.count {
            let item, present = element_table(fields, i, ws);
            if !present { return false; }
            let f, id, decoded = reflected_field(item, ws);
            if !decoded { return false; }
            if id >= fields.count || s.fields[obj.first + id].name.len != 0 || (size == 0 && f.offset != 4 + id * 2) {
                return malformed(ws, item.at, "invalid reflection field id or offset");
            }
            s.fields[obj.first + id] = f;
            s.by_name.push(id);
        }
    }
    return true;
}
fn read_unions(s: Schema&, enums: Vector, ws: W::DecodeWorkspace&) -> bool {
    for group in enums.count {
        let item, ok = element_table(enums, group, ws);
        if !ok { return false; }
        let is_union, valid = scalar(item, 2, 1, 0, ws);
        if !valid { return false; }
        if is_union == 0 { continue; }
        let values, found = vector(item, 1, 4, 4, ws);
        if !found { return false; }
        if is_union != 1 || values.count == 0 || values.count > 256 { return malformed(ws, item.at, "invalid reflected union"); }
        var previous: u64 = 0;
        for i in values.count {
            let entry, present = element_table(values, i, ws);
            if !present { return false; }
            let tag, known = scalar(entry, 1, 8, 0, ws);
            let ty, typed = child(entry, 3, ws);
            if !known || !typed { return false; }
            if tag > 255 || (i == 0 && tag != 0) || (i != 0 && (tag <= previous || ty.at == 0)) {
                return malformed(ws, entry.at, "invalid reflected union tag or order");
            }
            previous = tag;
            if tag == 0 { continue; }
            let t, good = reflected_type(ty, ws);
            let entry_type = Case { group, tag as u8, t };
            if !good || !W::reserve_result(ws, storage_size(entry_type), entry.at) { return false; }
            s.cases.push(entry_type);
        }
    }
    return true;
}
fn load_schema(data: const u8[:], s: Schema&, ws: W::DecodeWorkspace&) -> bool {
    if !W::begin(ws, M::Format.FlatBuffers, ws.limits, 0) { return false; }
    if s.fields.len != 0 || s.objects.len != 0 || s.cases.len != 0 || s.identifier.len != 0 || s.by_name.len != 0 {
        return W::fail(ws, E::Category.APIState, 0, "reflection destination must be empty");
    }
    let initial = ws.accounting.result_bytes;
    let previous_root = s.root_id;
    defer {
        if ws.state != M::State.Complete {
            s.fields.resize(0, Field {});
            s.objects.resize(0, Object { 0, 0 });
            s.cases.resize(0, Case { 0, 0, Type {} });
            s.identifier.resize(0, 0);
            s.by_name.resize(0, 0);
            s.root_id = previous_root;
            assert(W::release_result(ws, ws.accounting.result_bytes - initial, 0));
        }
    }
    if !W::admit_input(ws, data.len as u64, 0) { return false; }
    let schema, ok = root_table(data, ws, Options { identifier: "BFBS" });
    if !ok { return false; }
    let objects, a = vector(schema, 0, 4, 4, ws);
    let enums, b = vector(schema, 1, 4, 4, ws);
    let identifier, c = string_field(schema, 2, ws);
    let root_at, d = target(schema, 4, ws);
    if !a || !b || !c || !d { return false; }
    if root_at == 0 || objects.start == 0 || enums.start == 0 || (identifier.len != 0 && identifier.len != 4) {
        return malformed(ws, schema.at, "reflection schema missing root, objects, enums or identifier invalid");
    }
    s.identifier.append(identifier);
    if !read_objects(s, objects, root_at, ws) || !read_unions(s, enums, ws) || !validate_schema(s, ws) { return false; }
    ws.state = M::State.Complete;
    return true;
}
