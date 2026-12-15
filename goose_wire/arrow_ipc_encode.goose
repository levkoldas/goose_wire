// Construct the canonical Arrow FlatBuffers tables from the leaves up. Field
// handles are indexed by physical preorder ordinal. A Dictionary field wraps
// its value type in-place in Schema.fbs, not as an extra Field child.
// https://github.com/apache/arrow/blob/main/format/Schema.fbs
namespace goose_wire_arrow_ipc;
import std;
import columnar;
import flatbuffers_view;
import workspace;
import error;
namespace C = goose_wire_columnar;
namespace W = goose_wire_workspace;
namespace E = goose_wire_error;
namespace F = goose_wire_flatbuffers;

fn flag(value: bool) -> u64 { if value { 1 } else { 0 } }
fn optional_offset(b: F::Builder&, id: u32, offset: u32) -> bool {
    return offset == 0 || F::add_offset(b, id, offset);
}
fn build_kv(b: F::Builder&, key: const u8[:], value: const u8[:]) -> u32, bool {
    let k, named = F::create_string(b, key, false);
    if !named { return 0, false; }
    let v, ok = F::create_string(b, value, false);
    if !ok || !F::start_table(b, 2) || !F::add_offset(b, 0, k) || !F::add_offset(b, 1, v) { return 0, false; }
    return F::end_table(b);
}
fn build_metadata(b: F::Builder&, pairs: const KeyValue[:]) -> u32, bool {
    if pairs.len == 0 { return 0, true; }
    if !W::admit_extent(b.ws, 0, pairs.len as u64, b.ws.limits.members, 0, "IPC metadata entries exceed limit") ||
       !W::reserve_array(b.ws, pairs.len as u64, 4, 0) { return 0, false; }
    defer assert(W::release_scratch(b.ws, pairs.len as u64 * 4, 0));
    var items: u32[>..] = [];
    for pair in pairs {
        let kv, ok = build_kv(b, pair.key, pair.value);
        if !ok { return 0, false; }
        items.push(kv);
    }
    return F::create_offsets(b, items);
}
// Group metadata by column with a stable counting scatter; repeated keys,
// opaque values and extension annotations are preserved byte-for-byte.
fn index_metadata(b: F::Builder&, batch: C::Batch&, source: const u8[:], metadata: u32[>..<]&) -> bool {
    if batch.metadata.len == 0 { return true; }
    let count = batch.columns.len + 1;
    if !W::admit_extent(b.ws, 0, batch.metadata.len as u64, b.ws.limits.members, 0, "IPC metadata entries exceed limit") ||
       !W::reserve_array(b.ws, count as u64, 12, 0) || !W::reserve_array(b.ws, batch.metadata.len as u64, 4, 0) { return false; }
    var ends: i64[>..] = [];
    var kvs: u32[>..] = [];
    for i in count {
        if !W::work(b.ws, 1, 0) { return false; }
        ends.push(0);
    }
    for pair in batch.metadata {
        if !W::work(b.ws, 1, 0) { return false; }
        ends[pair.column + 1]++;
        kvs.push(0);
    }
    var next = 0;
    for i in count {
        if !W::work(b.ws, 1, 0) { return false; }
        let size = ends[i];
        ends[i] = next;
        next += size;
    }
    for pair in batch.metadata {
        let kv, ok = build_kv(b, C::view(batch, source, pair.key), C::view(batch, source, pair.value));
        if !ok { return false; }
        kvs[ends[pair.column + 1]] = kv;
        ends[pair.column + 1]++;
    }
    var first = 0;
    for end in ends {
        if !W::work(b.ws, 1, 0) { return false; }
        if end == first { metadata.push(0); }
        else {
            let refs, ok = F::create_offsets(b, kvs[first..end]);
            if !ok { return false; }
            metadata.push(refs);
        }
        first = end;
    }
    return true;
}
fn build_int(b: F::Builder&, kind: C::Kind) -> u32, bool {
    let signed = kind == C::Kind.I8 || kind == C::Kind.I16 || kind == C::Kind.I32 || kind == C::Kind.I64;
    if !F::start_table(b, 2) || !F::add_scalar(b, 0, 4, C::fixed_width(kind) as u64 * 8) ||
       !F::add_scalar(b, 1, 1, flag(signed)) { return 0, false; }
    return F::end_table(b);
}
fn build_encoding(b: F::Builder&, col: C::Column) -> u32, bool {
    if col.kind != C::Kind.Dictionary { return 0, true; }
    let index, ok = build_int(b, col.index_kind);
    if !ok || !F::start_table(b, 4) || !F::add_scalar(b, 0, 8, col.dictionary_id as! u64) ||
       !F::add_offset(b, 1, index) || !F::add_scalar(b, 2, 1, flag(col.sorted)) { return 0, false; }
    return F::end_table(b);
}
fn type_tag(kind: C::Kind) -> u8 {
    match kind {
        Null => 1, I8 => 2, I16 => 2, I32 => 2, I64 => 2, U8 => 2, U16 => 2, U32 => 2, U64 => 2,
        F16 => 3, F32 => 3, F64 => 3, Binary => 4, Utf8 => 5, Bool => 6,
        Decimal32 => 7, Decimal64 => 7, Decimal128 => 7, Decimal256 => 7,
        Date32 => 8, Date64 => 8, Time32 => 9, Time64 => 9, Timestamp => 10,
        IntervalMonths => 11, IntervalDayTime => 11, IntervalMonthDayNano => 11,
        List => 12, Struct => 13, SparseUnion => 14, DenseUnion => 14,
        FixedBinary => 15, FixedList => 16, Map => 17, Duration => 18, LargeBinary => 19,
        LargeUtf8 => 20, LargeList => 21, RunEndEncoded => 22, BinaryView => 23, Utf8View => 24,
        ListView => 25, LargeListView => 26, Dictionary => 0,
    }
}
fn build_type(b: F::Builder&, col: C::Column, tag: u8, zone: const u8[:], ids: const u8[:]) -> u32, bool {
    let kind = col.kind;
    if tag == 0 { return 0, bad(b.ws, 0, "IPC dictionary values cannot themselves be dictionary indices"); }
    if tag == 2 { return build_int(b, kind); }
    if tag == 7 {
        if !F::start_table(b, 3) || !F::add_scalar(b, 0, 4, col.precision as u64) ||
           !F::add_scalar(b, 1, 4, col.scale as! u32) || !F::add_scalar(b, 2, 4, C::fixed_width(kind) as u64 * 8) { return 0, false; }
    } else if tag == 14 {
        let codes, ok = F::create_vector(b, ids, 4, 4);
        if !ok || !F::start_table(b, 2) || !F::add_scalar(b, 0, 2, flag(kind == C::Kind.DenseUnion)) || !F::add_offset(b, 1, codes) { return 0, false; }
    } else if tag == 15 || tag == 16 {
        if col.width > 0x7FFFFFFF { return 0, bad(b.ws, 0, "IPC field size outside int32"); }
        if !F::start_table(b, 1) || !F::add_scalar(b, 0, 4, col.width as u64) { return 0, false; }
    } else if tag == 17 {
        if !F::start_table(b, 1) || !F::add_scalar(b, 0, 1, flag(col.sorted)) { return 0, false; }
    } else if tag == 3 || tag == 8 || tag == 11 {
        let code: u64 = match kind {
            F16 => 0, F32 => 1, F64 => 2, Date32 => 0, Date64 => 1,
            IntervalMonths => 0, IntervalDayTime => 1, _ => 2,
        };
        if !F::start_table(b, 1) || !F::add_scalar(b, 0, 2, code) { return 0, false; }
    } else if tag == 9 || tag == 10 || tag == 18 {
        let unit: u64 = match col.unit { Second => 0, Millisecond => 1, Microsecond => 2, Nanosecond => 3 };
        var timezone: u32 = 0;
        if tag == 10 && zone.len != 0 {
            let name, ok = F::create_string(b, zone);
            if !ok { return 0, false; }
            timezone = name;
        }
        if !F::start_table(b, 2) || !F::add_scalar(b, 0, 2, unit) || !optional_offset(b, 1, timezone) { return 0, false; }
        if tag == 9 && !F::add_scalar(b, 1, 4, C::fixed_width(kind) as u64 * 8) { return 0, false; }
    } else if !F::start_table(b, 0) { return 0, false; }
    return F::end_table(b);
}
fn build_schema(b: F::Builder&, batch: C::Batch&, source: const u8[:], links: const Link[:], options: Options) -> u32, bool {
    let saved = W::mark(b.ws);
    let before = b.scratch;
    // Builder allocations must survive until F::finish. Release only the
    // transient links and handles owned here, never the builder's index.
    defer assert(W::release_scratch(b.ws, b.ws.accounting.scratch_bytes - saved.scratch_bytes - (b.scratch - before), 0));
    var metadata: u32[>..<] = [];
    if !index_metadata(b, batch, source, metadata) || !W::reserve_array(b.ws, links.len as u64, 8, 0) { return 0, false; }
    var handles: u32[>..] = [];
    var children: u32[>..<] = [];
    for i in links.len {
        if !W::work(b.ws, 1, 0) { return 0, false; }
        handles.push(0);
    }
    var i = links.len;
    var has_dictionary = false;
    while i > 0 {
        i--;
        let field = batch.columns[i];
        if field.parent >= 0 && batch.columns[field.parent].kind == C::Kind.Dictionary {
            if metadata.len != 0 && metadata[i + 1] != 0 { return 0, bad(b.ws, i, "attach IPC metadata to the dictionary field, not its value type"); }
            continue;
        }
        let dict = field.kind == C::Kind.Dictionary;
        if dict { has_dictionary = true; }
        let value_index = if dict { i + 1 } else { i };
        let col = batch.columns[value_index];
        let tag = type_tag(col.kind);
        var child = value_index + 1;
        children.resize(0, 0);
        var ids: u8[..512] = [];
        while child < links[value_index].stop {
            if !W::work(b.ws, 1, 0) { return 0, false; }
            if tag == 14 {
                let code = batch.columns[child].type_id;
                ids.push(if code == -1 { children.len as u8 } else { code as u8 });
                ids.append("\x00\x00\x00");
            }
            children.push(handles[child]);
            child = links[child].stop;
        }
        let refs, built = F::create_offsets(b, children);
        if !built { return 0, false; }
        let name, named = F::create_string(b, C::view(batch, source, field.name));
        if !named { return 0, false; }
        let typ, typed = build_type(b, col, tag, C::view(batch, source, col.timezone), ids);
        if !typed { return 0, false; }
        let encoding, encoded = build_encoding(b, field);
        let kv: u32 = if metadata.len == 0 { 0 } else { metadata[i + 1] };
        if !encoded || !F::start_table(b, 7) || !F::add_offset(b, 0, name) || !F::add_scalar(b, 1, 1, flag(field.nullable)) ||
           !F::add_union(b, 3, tag, typ) || !optional_offset(b, 4, encoding) || !F::add_offset(b, 5, refs) ||
           !optional_offset(b, 6, kv) { return 0, false; }
        let handle, ok = F::end_table(b);
        if !ok { return 0, false; }
        handles[i] = handle;
    }
    children.resize(0, 0);
    while i < links.len {
        if !W::work(b.ws, 1, 0) { return 0, false; }
        children.push(handles[i]);
        i = links[i].stop;
    }
    let fields, built = F::create_offsets(b, children);
    if !built { return 0, false; }
    var features: u8[..16] = [];
    if has_dictionary && options.container != Container.File { features.append("\x01\x00\x00\x00\x00\x00\x00\x00"); }
    if options.compression != Compression.None { features.append("\x02\x00\x00\x00\x00\x00\x00\x00"); }
    var flags: u32 = 0;
    if features.len != 0 {
        let list, ok = F::create_vector(b, features, 8, 8);
        if !ok { return 0, false; }
        flags = list;
    }
    if !F::start_table(b, 4) || !F::add_offset(b, 1, fields) ||
       (metadata.len != 0 && !optional_offset(b, 2, metadata[0])) || !optional_offset(b, 3, flags) { return 0, false; }
    return F::end_table(b);
}
fn finish_message(b: F::Builder&, tag: u8, header: u32, size: i64, metadata: const KeyValue[:] = NO_METADATA) -> bool {
    let custom, ok = build_metadata(b, metadata);
    if !ok || !F::start_table(b, 5) || !F::add_scalar(b, 0, 2, V5) || !F::add_union(b, 2, tag, header) ||
       !F::add_scalar(b, 3, 8, size as u64) || !optional_offset(b, 4, custom) { return false; }
    let root, valid = F::end_table(b);
    return valid && F::finish(b, root);
}
