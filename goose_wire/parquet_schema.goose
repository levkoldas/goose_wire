namespace goose_wire_parquet;
namespace w = goose_wire_workspace;
namespace c = goose_wire_columnar;
import std;
import columnar;
import integer;
import workspace;
import parquet_metadata;

// Physical/logical compatibility, including the historical 2-level LIST
// rules: https://github.com/apache/parquet-format/blob/master/LogicalTypes.md
fn is_list(k: c::Kind) -> bool {
    return k == c::Kind.List || k == c::Kind.LargeList || k == c::Kind.FixedList || k == c::Kind.Map ||
           k == c::Kind.ListView || k == c::Kind.LargeListView;
}
fn is_bytes(k: c::Kind) -> bool {
    return k == c::Kind.Binary || k == c::Kind.Utf8 || k == c::Kind.LargeBinary || k == c::Kind.LargeUtf8 ||
           k == c::Kind.BinaryView || k == c::Kind.Utf8View;
}
fn is_decimal(k: c::Kind) -> bool {
    return k == c::Kind.Decimal32 || k == c::Kind.Decimal64 || k == c::Kind.Decimal128 || k == c::Kind.Decimal256;
}
// Compatible fixed-width PLAIN pages have Arrow's byte order and stride.
// https://arrow.apache.org/docs/format/Columnar.html#fixed-size-primitive-layout
fn direct_layout(col: const c::Column&, width: i64) -> bool {
    if width == 0 || col.kind == c::Kind.Decimal128 || col.kind == c::Kind.Decimal256 { return false; }
    if col.unit == c::TimeUnit.Second && (col.kind == c::Kind.Time32 || col.kind == c::Kind.Timestamp) { return false; }
    return width == (if col.kind == c::Kind.FixedBinary { col.width } else { c::fixed_width(col.kind) });
}
fn integer_kind(converted: i64) -> c::Kind {
    match converted {
        11 => c::Kind.U8, 12 => c::Kind.U16, 13 => c::Kind.U32, 14 => c::Kind.U64,
        15 => c::Kind.I8, 16 => c::Kind.I16, 17 => c::Kind.I32, 18 => c::Kind.I64, _ => c::Kind.Null,
    }
}
fn column_type(s: const Field&, col: c::Column&, batch: c::Batch&, ws: w::DecodeWorkspace&) -> bool {
    let p = s.physical;
    let ct = s.converted;
    if s.logical == 11 { col.kind = c::Kind.Null; return p >= 0 && col.nullable; }
    if s.logical == 15 { col.kind = c::Kind.F16; return p == 7 && s.width == 2; }
    if s.logical == 7 || s.logical == 8 || p == 3 {
        col.kind = if s.logical == 7 { if s.unit == 1 { c::Kind.Time32 } else { c::Kind.Time64 } } else { c::Kind.Timestamp };
        col.unit = if p == 3 || s.unit == 3 { c::TimeUnit.Nanosecond } else if s.unit == 2 { c::TimeUnit.Microsecond } else { c::TimeUnit.Millisecond };
        if col.kind == c::Kind.Timestamp && s.utc {
            let zone, ok = c::store(batch, "UTC", ws);
            if !ok { return false; }
            col.timezone = zone;
        }
        return p == 3 || p == (if col.kind == c::Kind.Time32 { 1 } else { 2 });
    }
    if ct == 5 {
        if s.precision > 76 || (p != 1 && p != 2 && p != 6 && p != 7) { return false; }
        col.precision = s.precision as i32; col.scale = s.scale as i32;
        col.kind = if s.precision <= 38 { c::Kind.Decimal128 } else { c::Kind.Decimal256 };
    } else if ct >= 11 && ct <= 18 {
        col.kind = integer_kind(ct);
        return p == (if ct == 14 || ct == 18 { 2 } else { 1 });
    } else if ct == 6 { col.kind = c::Kind.Date32; return p == 1; }
    else if ct == 0 || ct == 4 || ct == 19 { col.kind = c::Kind.Utf8; return p == 6; }
    else if ct == 3 || ct == 1 || (ct == 2 && s.repetition != 2) {
        col.kind = if ct == 3 { c::Kind.List } else { c::Kind.Map };
        return p == -1 && s.children == 1;
    } else {
        col.kind = match p {
            -1 => c::Kind.Struct, 0 => c::Kind.Bool, 1 => c::Kind.I32, 2 => c::Kind.I64,
            4 => c::Kind.F32, 5 => c::Kind.F64, 6 => c::Kind.Binary, 7 => c::Kind.FixedBinary, _ => c::Kind.Null,
        };
        if p == 7 { col.width = s.width; }
    }
    return true;
}
// Logical nodes can outnumber physical nodes for naked repeated fields, or
// be fewer (the repeated wrapper in the canonical LIST representation).
struct Layout {
    definition: i64 = 0, repetition: i64 = 0, floor: i64 = 0,
    assembled: bool = false
}
fn add_column(batch: c::Batch&, col: c::Column, layout: Layout[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    var l = Layout {};
    if col.parent >= 0 {
        l = layout[col.parent];
        if is_list(batch.columns[col.parent].kind) { l.definition++; l.repetition++; l.floor = l.definition; }
    }
    if col.nullable { l.definition++; }
    if !w::reserve(ws, storage_size(l), 0) || !c::add(batch, col, ws) { return false; }
    layout.push(l);
    return true;
}
// Arrow's field-id metadata convention is independent of the optional
// serialized ARROW:schema, which becomes invalid after projection.
// https://github.com/apache/arrow/blob/main/cpp/src/parquet/arrow/writer.h
let FIELD_ID = "PARQUET:field_id";
fn selection(f: File&, options: Options, ws: w::DecodeWorkspace&) -> bool {
    let first = options.first_group;
    if first < 0 || first > f.groups.len || options.group_count < -1 || options.group_count > f.groups.len - first {
        return invalid(ws, 0, "Parquet group selection out of range");
    }
    var previous = -1;
    for ordinal in options.projection {
        if !w::work(ws, 1, 0) { return false; }
        if ordinal <= previous || ordinal >= f.schema[0].children { return invalid(ws, 0, "projection must contain ascending unique field ordinals"); }
        previous = ordinal;
    }
    return true;
}
fn project(input: const u8[:], f: File&, batch: c::Batch&, layout: Layout[>..<]&, ws: w::DecodeWorkspace&, options: Options) -> bool {
    var ordinal = -1;
    var selected = false;
    var next_field = 0;
    for i in 1..f.schema.len {
        if !w::work(ws, 1, 0) { return false; }
        let s .= f.schema[i];
        s.column = -1;
        if s.parent == 0 {
            ordinal++;
            selected = options.projection.len == 0 || (next_field < options.projection.len && options.projection[next_field] == ordinal);
            if selected && options.projection.len != 0 { next_field++; }
        }
        if !selected { continue; }
        let ancestor .= f.schema[s.parent];
        var parent = ancestor.column;
        let wrapped = parent >= 0 && is_list(batch.columns[parent].kind) &&
            (ancestor.repetition != 2 || ancestor.converted == 3 || ancestor.converted == 1);
        if wrapped && s.repetition != 2 { return invalid(ws, s.name.offset, "LIST or MAP requires a repeated child"); }
        if s.repetition == 2 {
            if wrapped && batch.columns[parent].kind == c::Kind.List {
                let name = span(input, s.name);
                let base = span(input, ancestor.name);
                let tuple = name == "array" || (name.len == base.len + 6 && name[..base.len] == base && name[base.len..] == "_tuple");
                if s.children == 1 && f.schema[i + 1].repetition != 2 && !tuple { s.column = parent; continue; }
            } else if wrapped {
                if (s.children != 1 && s.children != 2) || f.schema[i + 1].repetition != 0 {
                    return invalid(ws, s.name.offset, "MAP requires non-null keys and at most one value field");
                }
                // A key-only MAP represents a set, i.e. a list of keys.
                if s.children == 1 { batch.columns[parent].kind = c::Kind.List; s.column = parent; continue; }
            } else {
                if parent >= 0 && batch.columns[parent].parent >= 0 && batch.columns[batch.columns[parent].parent].kind == c::Kind.Map {
                    return invalid(ws, s.name.offset, "MAP values must be required or optional");
                }
                let list = c::Column { name: s.name, kind: c::Kind.List, parent: parent, nullable: false };
                parent = batch.columns.len;
                if !add_column(batch, list, layout, ws) { return false; }
            }
        }
        var col = c::Column { name: s.name, parent: parent, nullable: s.repetition == 1 };
        if !column_type(s, col, batch, ws) { return invalid(ws, s.name.offset, "incompatible Parquet logical and physical types"); }
        s.column = batch.columns.len;
        if !add_column(batch, col, layout, ws) { return false; }
        let l .= layout[s.column];
        if l.definition != s.definition || l.repetition != s.repetition_depth { return invalid(ws, s.name.offset, "inconsistent Parquet nesting"); }
        if s.id >= 0 {
            var text: u8[..10] = [];
            format(text, s.id);
            let key, ok = c::store(batch, FIELD_ID, ws);
            if !ok { return false; }
            let value, stored = c::store(batch, text, ws);
            let pair = c::Metadata { s.column, key, value };
            if !stored || !w::reserve_result(ws, storage_size(pair), 0) { return false; }
            batch.metadata.push(pair);
        }
    }
    let subset = options.projection.len != 0 && options.projection.len != f.schema[0].children;
    for pair in f.metadata[f.metadata_start..f.metadata_start + f.metadata_count] {
        if !w::work(ws, 1, 0) { return false; }
        if subset && span(input, pair.key) == "ARROW:schema" { continue; }
        if !w::reserve_result(ws, storage_size(pair), 0) { return false; }
        batch.metadata.push(pair);
    }
    if f.metadata_count == f.metadata.len { return true; }
    let end = if options.group_count == -1 { f.groups.len } else { options.first_group + options.group_count };
    for group in options.first_group..end {
        for leaf, i in f.leaves {
            if !w::work(ws, 1, 0) { return false; }
            let id = f.schema[leaf].column;
            let chunk .= f.chunks[f.groups[group].first + i];
            if id == -1 || chunk.metadata_count == 0 { continue; }
            let initial .= f.chunks[f.groups[options.first_group].first + i];
            for j in chunk.metadata_count {
                if !w::work(ws, 1, 0) { return false; }
                var pair = f.metadata[chunk.metadata_start + j];
                if group != options.first_group && j < initial.metadata_count {
                    let old .= f.metadata[initial.metadata_start + j];
                    if !w::work(ws, (pair.key.length + pair.value.length) as u64, 0) { return false; }
                    if span(input, pair.key) == span(input, old.key) && span(input, pair.value) == span(input, old.value) { continue; }
                }
                pair.column = id;
                if !w::reserve_result(ws, storage_size(pair), 0) { return false; }
                batch.metadata.push(pair);
            }
        }
    }
    return true;
}
fn value_id(batch: c::Batch&, s: const Field&) -> i64 {
    if batch.columns[s.column].kind == c::Kind.Dictionary { return s.column + 1; }
    return s.column;
}
fn write_type(batch: c::Batch&, s: Field&) -> bool {
    let values .= batch.columns[value_id(batch, s)];
    if batch.columns[s.column].kind == c::Kind.Dictionary {
        if values.kind == c::Kind.Struct || is_list(values.kind) { return false; }
        if values.null_count != 0 { s.repetition = 1; }
    }
    return field_type(values, s);
}
fn field_type(col: const c::Column&, s: Field&) -> bool {
    let kind = col.kind;
    if kind == c::Kind.Struct { return true; }
    if is_list(kind) {
        s.converted = if kind == c::Kind.Map { 1 } else { 3 };
        s.logical = if kind == c::Kind.Map { 2 } else { 3 };
        return true;
    }
    if is_bytes(kind) {
        s.physical = 6;
        if kind == c::Kind.Utf8 || kind == c::Kind.LargeUtf8 || kind == c::Kind.Utf8View { s.converted = 0; s.logical = 1; }
        return true;
    }
    if is_decimal(kind) {
        s.width = c::fixed_width(kind);
        s.physical = if s.width == 4 { 1 } else if s.width == 8 { 2 } else { 7 };
        s.converted = 5; s.logical = 5; s.scale = col.scale; s.precision = col.precision;
        return col.scale >= 0 && col.scale <= col.precision;
    }
    if kind == c::Kind.Time32 || kind == c::Kind.Time64 || kind == c::Kind.Timestamp {
        s.physical = if kind == c::Kind.Time32 { 1 } else { 2 };
        s.logical = if kind == c::Kind.Timestamp { 8 } else { 7 };
        s.unit = match col.unit { Second => 1, Millisecond => 1, Microsecond => 2, Nanosecond => 3, };
        s.utc = col.timezone.length > 0;
        if s.unit != 3 { s.converted = (if s.logical == 7 { 6 } else { 8 }) + s.unit; }
        return true;
    }
    if kind == c::Kind.Date32 || kind == c::Kind.Date64 { s.physical = 1; s.converted = 6; s.logical = 6; return true; }
    if kind == c::Kind.Bool { s.physical = 0; return true; }
    if kind == c::Kind.Null { s.physical = 1; s.logical = 11; return col.nullable; }
    if kind == c::Kind.FixedBinary { s.physical = 7; s.width = col.width; return col.width > 0 && col.width <= 0x7FFFFFFF; }
    if kind == c::Kind.F16 { s.physical = 7; s.width = 2; s.logical = 15; return true; }
    if kind == c::Kind.F32 { s.physical = 4; return true; }
    if kind == c::Kind.F64 { s.physical = 5; return true; }
    for ct in 11..19 {
        if integer_kind(ct) == kind {
            s.physical = if ct == 14 || ct == 18 { 2 } else { 1 };
            s.converted = ct; s.logical = 10;
            return true;
        }
    }
    return false;
}
fn add_field(f: File&, s: Field&, ws: w::DecodeWorkspace&) -> bool {
    if s.parent >= 0 {
        let p .= f.schema[s.parent];
        p.children++;
        s.depth = p.depth + 1;
        s.definition = p.definition + (if s.repetition == 0 { 0 } else { 1 });
        s.repetition_depth = p.repetition_depth + (if s.repetition == 2 { 1 } else { 0 });
        if !w::admit_depth(ws, 0, s.depth as u64, 0) { return false; }
    }
    if !w::admit_extent(ws, f.schema.len as u64, 1, ws.limits.members, 0, "Parquet schema size") || !keep(f, storage_size(s), ws) { return false; }
    if s.physical >= 0 {
        if !keep(f, 8, ws) { return false; }
        f.leaves.push(f.schema.len);
    }
    f.schema.push(s);
    return true;
}
// Link metadata once in reverse input order. Emitting any chunk then visits
// just its own pairs, preserving repeated keys and their original order.
struct PairList { first: u32 = 0, count: i64 = 0 }
root struct PairIndex { lists: PairList[>..<] = [], next: u32[>..<] = [] }
fn index_pairs(batch: c::Batch&, source: const u8[:], f: File&, index: const i64[:], pairs: PairIndex&, ws: w::DecodeWorkspace&) -> bool {
    let n = batch.metadata.len;
    if n == 0 { return true; }
    if !w::admit_extent(ws, 0, n as u64, min(ws.limits.members, 0xFFFFFFFF), 0, "Parquet metadata limit") ||
       !w::reserve_array(ws, n as u64, 4, 0) { return false; }
    pairs.next.resize(n, 0);
    for j in n {
        if !w::work(ws, 1, 0) { return false; }
        let i = n - j - 1;
        let pair .= batch.metadata[i];
        if pair.column >= 0 {
            var node = index[pair.column];
            if f.schema[node].column == -1 { node--; }
            let s .= f.schema[node];
            if s.column != pair.column { return unsupported(ws, i, "metadata on Parquet dictionary values"); }
            if c::view(batch, source, pair.key) == FIELD_ID {
                let text = c::view(batch, source, pair.value);
                if text.len > 10 || s.id >= 0 { return invalid(ws, i, "invalid or duplicate Parquet field id"); }
                let id, ok = goose_wire_integer::parse_decimal(text);
                if !ok || id.hi != 0 || id.lo > 0x7FFFFFFF { return invalid(ws, i, "invalid Parquet field id"); }
                s.id = id.lo as i64;
                continue;
            }
            if s.physical < 0 || batch.rows == 0 { return unsupported(ws, i, "column metadata requires a Parquet leaf chunk"); }
        }
        let slot = pair.column + 1;
        if slot >= pairs.lists.len {
            if !w::reserve_array(ws, (slot + 1 - pairs.lists.len) as u64, storage_size(PairList {}), 0) { return false; }
            pairs.lists.resize(slot + 1, PairList {});
        }
        pairs.next[i] = pairs.lists[slot].first;
        pairs.lists[slot].first = i as u32;
        pairs.lists[slot].count++;
    }
    return true;
}
fn make_schema(batch: c::Batch&, source: const u8[:], f: File&, pairs: PairIndex&, ws: w::DecodeWorkspace&) -> bool {
    var root = Field {};
    if !add_field(f, root, ws) || !w::reserve_array(ws, batch.columns.len as u64, 8, 0) { return false; }
    var index: i64[>..<] = [];
    for col, i in batch.columns {
        let parent = if col.parent == -1 { 0 } else { index[col.parent] };
        if col.parent >= 0 && batch.columns[col.parent].kind == c::Kind.Dictionary { index.push(parent); continue; }
        var s = Field { name: col.name, parent: parent, repetition: if col.nullable { 1 } else { 0 }, column: i };
        if col.parent >= 0 && batch.columns[col.parent].kind == c::Kind.Map { s.repetition = 2; s.converted = 2; }
        if !write_type(batch, s) { return unsupported(ws, i, "column has no compatible Parquet physical type"); }
        // A dictionary may contain unused null entries. Only a referenced
        // null is invalid for a required map key.
        if f.schema[parent].converted == 2 && f.schema[parent].children == 0 { s.repetition = 0; }
        if !add_field(f, s, ws) { return false; }
        if is_list(col.kind) && col.kind != c::Kind.Map {
            var wrapper = Field { parent: f.schema.len - 1, repetition: 2 };
            if !add_field(f, wrapper, ws) { return false; }
        }
        index.push(f.schema.len - 1);
    }
    for s, i in f.schema {
        if i > 0 && s.physical == -1 && s.children == 0 { return invalid(ws, i, "empty Parquet group"); }
    }
    return index_pairs(batch, source, f, index, pairs, ws) && w::release_scratch(ws, index.len as u64 * 8, 0);
}
fn field_name(batch: c::Batch&, source: const u8[:], f: File&, id: i64) -> const u8[:] {
    let s .= f.schema[id];
    if id == 0 { return "schema"; }
    if s.column == -1 { return "list"; }
    let parent .= f.schema[s.parent];
    if parent.converted == 1 { return "key_value"; }
    if parent.converted == 2 { return if id == s.parent + 1 { "key" } else { "value" }; }
    if parent.repetition == 2 && parent.column < 0 { return "element"; }
    return c::view(batch, source, s.name);
}
