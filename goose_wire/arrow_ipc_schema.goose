// Field ordinals, defaults, and Type union discriminants come from
// https://github.com/apache/arrow/blob/main/format/Schema.fbs (format 1.5).
namespace goose_wire_arrow_ipc;
import std;
import binary;
import columnar;
import flatbuffers_view;
import workspace;
import error;
namespace C = goose_wire_columnar;
namespace W = goose_wire_workspace;
namespace E = goose_wire_error;
namespace F = goose_wire_flatbuffers;

fn text_span(t: F::Table, id: u32, origin: i64, ws: W::DecodeWorkspace&, text: bool = true) -> C::Buffer, bool {
    let at, found = F::target(t, id, ws);
    if !found || at == 0 { return C::Buffer {}, found; }
    let bytes, ok = F::string_at(t.data, at, ws, text);
    if !ok { return C::Buffer {}, false; }
    return C::Buffer { origin + at + 4, bytes.len, true }, true;
}
fn metadata_item(v: F::Vector, i: u32, origin: i64, column: i64, ws: W::DecodeWorkspace&) -> C::Metadata, bool {
    let empty = C::Metadata { column, C::Buffer {}, C::Buffer {} };
    let t, present = F::element_table(v, i, ws);
    if !present { return empty, false; }
    let key, key_ok = text_span(t, 0, origin, ws, false);
    if !key_ok { return empty, false; }
    let value, ok = text_span(t, 1, origin, ws, false);
    return C::Metadata { column, key, value }, ok;
}
fn read_metadata(t: F::Table, id: u32, origin: i64, column: i64, batch: C::Batch&, ws: W::DecodeWorkspace&, project: bool) -> bool {
    let v, found = F::vector(t, id, 4, 4, ws);
    if !found || !W::admit_extent(ws, batch.metadata.len as u64, v.count, ws.limits.members, t.at, "too many IPC metadata entries") { return false; }
    for i in v.count {
        let item, ok = metadata_item(v, i, origin, column, ws);
        if !ok { return false; }
        if project {
            if !W::reserve(ws, storage_size(item), v.start) { return false; }
        } else if !W::reserve_result(ws, storage_size(item), v.start) { return false; }
        batch.metadata.push(item);
    }
    return true;
}
fn int_kind(t: F::Table, ws: W::DecodeWorkspace&) -> C::Kind, bool {
    if t.at == 0 { return C::Kind.I32, true; }
    let bits, width_ok = F::scalar(t, 0, 4, 0, ws);
    if !width_ok { return C::Kind.Null, false; }
    let sign, ok = F::scalar(t, 1, 1, 0, ws);
    if !ok { return C::Kind.Null, false; }
    if sign > 1 { return C::Kind.Null, bad(ws, t.at, "invalid Int.is_signed"); }
    if bits == 8 { return if sign == 1 { C::Kind.I8 } else { C::Kind.U8 }, true; }
    if bits == 16 { return if sign == 1 { C::Kind.I16 } else { C::Kind.U16 }, true; }
    if bits == 32 { return if sign == 1 { C::Kind.I32 } else { C::Kind.U32 }, true; }
    if bits == 64 { return if sign == 1 { C::Kind.I64 } else { C::Kind.U64 }, true; }
    return C::Kind.Null, bad(ws, t.at, "invalid IPC integer bit width");
}
fn dict_encoding(t: F::Table, col: C::Column&, ws: W::DecodeWorkspace&) -> bool {
    let id, id_ok = F::scalar(t, 0, 8, 0, ws);
    if !id_ok { return false; }
    let typ, type_ok = F::child(t, 1, ws);
    if !type_ok { return false; }
    let index, index_ok = int_kind(typ, ws);
    if !index_ok { return false; }
    let ordered, order_ok = F::scalar(t, 2, 1, 0, ws);
    if !order_ok { return false; }
    let kind, ok = F::scalar(t, 3, 2, 0, ws);
    if !ok { return false; }
    if ordered > 1 || kind != 0 { return bad(ws, t.at, "invalid IPC dictionary encoding"); }
    col.kind = C::Kind.Dictionary;
    col.index_kind = index;
    col.dictionary_id = id as! i64;
    col.sorted = ordered == 1;
    return true;
}
fn read_type(tag: u64, t: F::Table, origin: i64, col: C::Column&, ws: W::DecodeWorkspace&) -> bool {
    if t.at == 0 { return bad(ws, origin, "IPC Field missing Type table"); }
    if tag == 2 {
        let kind, ok = int_kind(t, ws);
        col.kind = kind;
        return ok;
    }
    if tag == 7 {
        let precision, precision_ok = F::scalar(t, 0, 4, 0, ws);
        if !precision_ok { return false; }
        let scale, scale_ok = F::scalar(t, 1, 4, 0, ws);
        if !scale_ok { return false; }
        let bits, ok = F::scalar(t, 2, 4, 128, ws);
        if !ok { return false; }
        let maximum = match bits { 32 => 9, 64 => 18, 128 => 38, 256 => 76, _ => 0 };
        if precision == 0 || precision > maximum { return bad(ws, t.at, "invalid IPC decimal width or precision"); }
        col.kind = match bits { 32 => C::Kind.Decimal32, 64 => C::Kind.Decimal64, 128 => C::Kind.Decimal128, _ => C::Kind.Decimal256 };
        col.precision = precision as i32;
        col.scale = scale as! i32;
        return true;
    }
    if tag == 15 || tag == 16 {
        let width, ok = F::scalar(t, 0, 4, 0, ws);
        if !ok { return false; }
        if width > 0x7FFFFFFF { return bad(ws, t.at, "negative IPC fixed size"); }
        col.kind = if tag == 15 { C::Kind.FixedBinary } else { C::Kind.FixedList };
        col.width = width as i64;
        return true;
    }
    if tag == 17 {
        let sorted, ok = F::scalar(t, 0, 1, 0, ws);
        if !ok { return false; }
        if sorted > 1 { return bad(ws, t.at, "invalid Map.keysSorted"); }
        col.kind = C::Kind.Map;
        col.sorted = sorted == 1;
        return true;
    }
    if tag == 3 || tag == 8 || tag == 9 || tag == 10 || tag == 11 || tag == 14 || tag == 18 {
        let standard: u64 = if tag == 8 || tag == 9 || tag == 18 { 1 } else { 0 };
        let code, ok = F::scalar(t, 0, 2, standard, ws);
        if !ok { return false; }
        if code > 3 || ((tag == 8 || tag == 14) && code > 1) || ((tag == 3 || tag == 11) && code > 2) {
            return bad(ws, t.at, "invalid IPC precision, mode or time unit");
        }
        if tag == 3 { col.kind = match code { 0 => C::Kind.F16, 1 => C::Kind.F32, _ => C::Kind.F64 }; }
        else if tag == 8 { col.kind = if code == 0 { C::Kind.Date32 } else { C::Kind.Date64 }; }
        else if tag == 11 { col.kind = match code { 0 => C::Kind.IntervalMonths, 1 => C::Kind.IntervalDayTime, _ => C::Kind.IntervalMonthDayNano }; }
        else if tag == 14 { col.kind = if code == 0 { C::Kind.SparseUnion } else { C::Kind.DenseUnion }; }
        else {
            col.unit = match code { 0 => C::TimeUnit.Second, 1 => C::TimeUnit.Millisecond, 2 => C::TimeUnit.Microsecond, _ => C::TimeUnit.Nanosecond };
            if tag == 9 {
                let bits, valid = F::scalar(t, 1, 4, 32, ws);
                if !valid { return false; }
                if (code < 2 && bits != 32) || (code >= 2 && bits != 64) { return bad(ws, t.at, "invalid IPC time width"); }
                col.kind = if bits == 32 { C::Kind.Time32 } else { C::Kind.Time64 };
            } else if tag == 10 {
                let zone, valid = text_span(t, 1, origin, ws);
                if !valid { return false; }
                col.kind = C::Kind.Timestamp;
                col.timezone = zone;
            } else { col.kind = C::Kind.Duration; }
        }
        return true;
    }
    col.kind = match tag {
        4 => C::Kind.Binary, 5 => C::Kind.Utf8, 6 => C::Kind.Bool,
        12 => C::Kind.List, 13 => C::Kind.Struct, 19 => C::Kind.LargeBinary,
        20 => C::Kind.LargeUtf8, 21 => C::Kind.LargeList, 22 => C::Kind.RunEndEncoded,
        23 => C::Kind.BinaryView, 24 => C::Kind.Utf8View, 25 => C::Kind.ListView,
        26 => C::Kind.LargeListView, _ => C::Kind.Null,
    };
    return tag == 1 || col.kind != C::Kind.Null || unsupported(ws, t.at, "unknown IPC type discriminant");
}
struct FieldList { fields: F::Vector, ids: F::Vector, parent: i64, next: u32 = 0, depth: u64 = 0 }
fn push_fields(stack: FieldList[>..<]&, frame: FieldList, ws: W::DecodeWorkspace&) -> bool {
    if frame.fields.count == 0 { return true; }
    if !W::admit_depth(ws, frame.depth, 1, frame.fields.start) || !W::reserve(ws, storage_size(frame), frame.fields.start) { return false; }
    stack.push(frame);
    return true;
}
// With projection, the full layout is a temporary decoding plan. Only
// retained descriptors count against result_bytes, not skipped fields.
fn add_descriptor(batch: C::Batch&, col: C::Column, ws: W::DecodeWorkspace&, project: bool) -> bool {
    if !project { return C::add(batch, col, ws); }
    if !W::admit_extent(ws, batch.columns.len as u64, 1, ws.limits.members, 0, "IPC column count exceeded") ||
       !W::reserve(ws, storage_size(col), 0) { return false; }
    batch.columns.push(col);
    return true;
}
fn field_list(t: F::Table, origin: i64, parent: i64, type_id: i32, depth: u64,
              batch: C::Batch&, stack: FieldList[>..<]&, ws: W::DecodeWorkspace&, project: bool) -> bool {
    let name, named = text_span(t, 0, origin, ws);
    if !named { return false; }
    let nullable, nullable_ok = F::scalar(t, 1, 1, 0, ws);
    if !nullable_ok { return false; }
    if nullable > 1 { return bad(ws, t.at, "invalid IPC nullability flag"); }
    let tag, tagged = F::scalar(t, 2, 1, 0, ws);
    if !tagged { return false; }
    let typ, typed = F::child(t, 3, ws);
    if !typed { return false; }
    let dict, dict_ok = F::child(t, 4, ws);
    if !dict_ok { return false; }
    let children, found = F::vector(t, 5, 4, 4, ws);
    if !found || !read_metadata(t, 6, origin, batch.columns.len, batch, ws, project) { return false; }
    var col = C::Column { name: name, parent: parent, nullable: nullable == 1, type_id: type_id };
    var actual_depth = depth;
    if dict.at != 0 {
        if !W::admit_depth(ws, depth, 1, t.at) || !dict_encoding(dict, col, ws) || !add_descriptor(batch, col, ws, project) { return false; }
        actual_depth++;
        col = C::Column { parent: batch.columns.len - 1 };
    }
    if !read_type(tag, typ, origin, col, ws) || !add_descriptor(batch, col, ws, project) { return false; }
    let kind = col.kind;
    let count = children.count;
    var ids = F::Vector { t.data };
    if union_kind(kind) {
        let v, ok = F::vector(typ, 1, 4, 4, ws);
        if !ok { return false; }
        if count > 128 || (v.start != 0 && v.count != count) { return bad(ws, typ.at, "invalid IPC union id count"); }
        ids = v;
        var seen: bool[128] = [false; 128];
        for i in ids.count {
            let id = binary::u32le(ids.data, ids.start + i * 4);
            if id > 127 || seen[id] { return bad(ws, ids.start, "invalid or repeated IPC union id"); }
            seen[id] = true;
        }
    } else if kind != C::Kind.Struct {
        let expected = if kind == C::Kind.RunEndEncoded { 2 } else if list_offsets(kind) || list_view(kind) || kind == C::Kind.FixedList { 1 } else { 0 };
        if count != expected { return bad(ws, t.at, "wrong child count for IPC type"); }
    }
    return push_fields(stack, FieldList { children, ids, batch.columns.len - 1, 0, actual_depth }, ws);
}
// Keep schema nesting on a charged stack, not on the native call stack.
fn decode_schema(t: F::Table, origin: i64, batch: C::Batch&, ws: W::DecodeWorkspace&, project: bool) -> bool, bool {
    let endian, endian_ok = F::scalar(t, 0, 2, 0, ws);
    if !endian_ok { return false, false; }
    if endian > 1 { return false, bad(ws, t.at, "unknown IPC byte order"); }
    let fields, valid = F::vector(t, 1, 4, 4, ws);
    if !valid || !read_metadata(t, 2, origin, -1, batch, ws, project) { return false, false; }
    let features, found = F::vector(t, 3, 8, 8, ws);
    if !found { return false, false; }
    for i in features.count {
        if !W::work(ws, 1, features.start) { return false, false; }
        if binary::u64le(features.data, features.start + i * 8) > 2 { return false, unsupported(ws, features.start, "unsupported IPC schema feature"); }
    }
    var stack: FieldList[>..<] = [];
    if !push_fields(stack, FieldList { fields, F::Vector { t.data }, -1 }, ws) { return false, false; }
    while stack.len > 0 {
        let top = stack.len - 1;
        let frame = stack[top];
        if frame.next == frame.fields.count {
            stack.pop();
            if !W::release_scratch(ws, storage_size(frame), frame.fields.start) { return false, false; }
            continue;
        }
        stack[top].next++;
        let field, ok = F::element_table(frame.fields, frame.next, ws);
        if !ok { return false, false; }
        var id: i32 = -1;
        if frame.parent >= 0 && union_kind(batch.columns[frame.parent].kind) {
            id = if frame.ids.count == 0 { frame.next as i32 } else { binary::u32le(frame.ids.data, frame.ids.start + frame.next * 4) as i32 };
        }
        if !field_list(field, origin, frame.parent, id, frame.depth + 1, batch, stack, ws, project) { return false, false; }
    }
    return endian == 1, true;
}
