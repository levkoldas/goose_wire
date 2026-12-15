// Field numbers and physical types follow Apache Parquet's canonical IDL:
// https://github.com/apache/parquet-format/blob/master/src/main/thrift/parquet.thrift
// https://github.com/apache/parquet-format/blob/master/LogicalTypes.md
// Keep offsets into the immutable file, including for statistics. No metadata
// DOM, per-cell allocations or pointer fixups when the column table grows.
namespace goose_wire_parquet;
namespace c = goose_wire_columnar;
namespace w = goose_wire_workspace;
namespace t = goose_wire_thrift;
namespace e = goose_wire_error;
namespace m = goose_wire_model;
import std;
import binary;
import columnar;
import thrift_protocol;
import workspace;
import error;
import model;
import unicode;

enum Compression { Uncompressed, Snappy, Gzip, Zstd, Lz4Raw }
enum Encoding { Plain, Dictionary, Delta, DeltaLength, ByteStreamSplit, Rle, Auto }
let ALL_FIELDS: i64[0] = [];
struct Options {
    compression: Compression = Compression.Uncompressed,
    encoding: Encoding = Encoding.Plain,
    page_version: i64 = 2,
    page_rows: i64 = 8192,
    group_rows: i64 = 65536,
    dictionary_limit: i64 = 1048576,
    statistics: bool = true,
    checksum: bool = false,
    page_index: bool = false,
    // Zero-based top-level field ordinals, in file order. Empty selects all.
    projection: const i64[:] = ALL_FIELDS,
    first_group: i64 = 0,
    group_count: i64 = -1
}
struct Statistics {
    minimum: c::Buffer = c::Buffer {}, maximum: c::Buffer = c::Buffer {},
    has_minimum: bool = false, has_maximum: bool = false,
    exact_min: bool = true, exact_max: bool = true,
    nulls: i64 = -1, distinct: i64 = -1, nans: i64 = -1,
    legacy_min: bool = false, legacy_max: bool = false
}
struct Chunk {
    physical: i64 = -1, codec: i64 = 0, values: i64 = 0,
    compressed: i64 = 0, uncompressed: i64 = 0,
    data_offset: i64 = -1, dictionary_offset: i64 = -1,
    encodings: u64 = 0, statistics: Statistics = Statistics {},
    offset_index: c::Buffer = c::Buffer {}, column_index: c::Buffer = c::Buffer {},
    bloom_offset: i64 = -1, bloom_size: i64 = -1,
    path: i64 = 0, min_row: i64 = -1, max_row: i64 = -1,
    first_page: i64 = 0, page_count: i64 = 0,
    metadata_start: i64 = 0, metadata_count: i64 = 0
}
struct RowGroup { rows: i64 = 0, first: i64 = 0, count: i64 = 0, uncompressed: i64 = 0, compressed: i64 = -1 }
struct Field {
    name: c::Buffer = c::Buffer {}, parent: i64 = -1, children: i64 = 0,
    physical: i64 = -1, width: i64 = 0, repetition: i64 = 0, converted: i64 = -1,
    logical: i64 = 0, scale: i64 = 0, precision: i64 = 0, unit: i64 = 0, utc: bool = false,
    id: i64 = -1, depth: i64 = 0, definition: i64 = 0, repetition_depth: i64 = 0,
    // Arrow field ordinal (or -1 for the root and LIST's middle group).
    column: i64 = -1,
    // ColumnOrder union tag; 0 means no declared order.
    order: i64 = 0
}
root struct File {
    rows: i64 = 0, version: i64 = 0, created_by: c::Buffer = c::Buffer {},
    schema: Field[>..<] = [], leaves: i64[>..<] = [], groups: RowGroup[>..<] = [],
    chunks: Chunk[>..<] = [], metadata: c::Metadata[>..<] = [],
    footer_offset: i64 = 0, persistent: bool = false,
    metadata_start: i64 = 0, metadata_count: i64 = 0
}
fn clear_file(f: File&) {
    f.rows = 0; f.version = 0; f.created_by = c::Buffer {}; f.footer_offset = 0;
    f.persistent = false; f.metadata_start = 0; f.metadata_count = 0;
    f.schema.resize(0, Field {}); f.leaves.resize(0, 0); f.groups.resize(0, RowGroup {});
    f.chunks.resize(0, Chunk {}); f.metadata.resize(0, c::Metadata { -1, c::Buffer {}, c::Buffer {} });
}
fn invalid(ws: w::DecodeWorkspace&, at: i64, text: const u8[:]) -> bool {
    return w::fail(ws, e::Category.Syntax, max(0, at) as u64, text);
}
fn unsupported(ws: w::DecodeWorkspace&, at: i64, text: const u8[:]) -> bool {
    return w::fail(ws, e::Category.UnsupportedCapability, max(0, at) as u64, text);
}
fn keep(f: File&, size: u64, ws: w::DecodeWorkspace&) -> bool {
    if f.persistent { return w::reserve_result(ws, size, 0); }
    return w::reserve(ws, size, 0);
}
fn span(input: const u8[:], b: c::Buffer) -> const u8[:] { return input[b.offset..b.offset + b.length]; }
fn elements(ws: w::DecodeWorkspace&, n: i64, at: i64) -> bool {
    return n >= 0 && w::admit_extent(ws, 0, n as u64, ws.limits.elements, at as u64, "Parquet element limit");
}
// A stack-local, typed cursor for one Compact struct. Upper-case S/L
// delegate a struct/list to the caller, '-' skips an extension. Fields need
// not arrive in ID order. The low bit represents field 1.
struct Record {
    prev: i16 = 0, seen: u64 = 0,
    v: i64[21] = [0; 21], size: i64[21] = [0; 21]
}
fn has(a: const Record&, id: i64) -> bool { (a.seen & (1 as u64 << (id - 1))) != 0 }
fn buffer(a: const Record&, id: i64) -> c::Buffer { return c::Buffer { a.v[id], a.size[id], true }; }
fn optional(a: const Record&, id: i64, fallback: i64 = -1) -> i64 { if has(a, id) { a.v[id] } else { fallback } }
fn next(input: const u8[:], r: t::Reader&, a: Record&, kinds: const u8[:], required: u64) -> i64, bool {
    loop {
        let field, ok = t::read_field(input, r, a.prev);
        if !ok { return 0, false; }
        if field.kind == t::STOP {
            return 0, a.seen & required == required || t::bad(r, "missing required Parquet metadata field");
        }
        a.prev = field.id;
        let id = field.id as i64;
        // 'I' is an optional i32 whose field number was previously used
        // for a list extension. Skip the old wire type as an unknown field.
        if id <= 0 || id > kinds.len || kinds[id - 1] == '-' || (kinds[id - 1] == 'I' && field.kind == t::LIST) {
            if !t::skip(input, r, field) { return 0, false; }
            continue;
        }
        if has(a, id) { return 0, t::bad(r, "duplicate Parquet metadata field"); }
        a.seen |= 1 as u64 << (id - 1);
        let code = kinds[id - 1];
        let kind = match code {
            'i' => t::I32, 'I' => t::I32, 'l' => t::I64, 'b' => t::BOOL, 's' => t::STRING,
            'y' => t::BYTE, 'S' => t::STRUCT, 'L' => t::LIST, _ => t::STOP,
        };
        if field.kind != kind { return 0, t::bad(r, "Parquet metadata field type mismatch"); }
        if kind == t::STRUCT || kind == t::LIST { a.v[id] = r.at; return id, true; }
        if kind == t::STRING {
            let bytes, valid = t::read_binary(input, r);
            if !valid { return 0, false; }
            a.v[id] = r.at - bytes.len; a.size[id] = bytes.len;
        } else if kind == t::BOOL { a.v[id] = if field.boolean == 1 { 1 } else { 0 }; }
        else {
            let value, valid = t::read_integer(input, r, kind);
            if !valid { return 0, false; }
            a.v[id] = value;
        }
    }
}
fn scalars(input: const u8[:], r: t::Reader&, a: Record&, kinds: const u8[:], required: u64) -> bool {
    let id, ok = next(input, r, a, kinds, required);
    return ok && id == 0;
}
fn list_count(input: const u8[:], r: t::Reader&, kind: u8) -> i64, bool {
    let h, ok = t::read_collection(input, r, t::LIST);
    return h.count as i64, ok && (h.value == kind || t::bad(r, "Parquet list element type mismatch"));
}
fn union_tag(input: const u8[:], r: t::Reader&) -> i64, bool {
    let field, ok = t::read_field(input, r, 0);
    return field.id, ok && (field.kind == t::STRUCT && field.id > 0 || t::bad(r, "invalid Parquet union"));
}
fn union_end(input: const u8[:], r: t::Reader&, id: i64) -> bool {
    let field, ok = t::read_field(input, r, id as i16);
    return ok && (field.kind == t::STOP || t::bad(r, "multiple Parquet union alternatives"));
}
fn logical_type(input: const u8[:], r: t::Reader&, s: Field&) -> bool {
    let id, ok = union_tag(input, r);
    if !ok { return false; }
    s.logical = id;
    var a = Record {};
    if id == 5 {
        if !scalars(input, r, a, "ii", 3) { return false; }
        s.scale = a.v[1]; s.precision = a.v[2]; s.converted = 5;
    } else if id == 7 || id == 8 {
        let unit, valid = next(input, r, a, "bS", 3);
        if !valid || unit != 2 { return false; }
        let tag, good = union_tag(input, r);
        if !good || tag > 3 || !t::skip(input, r, t::Field { t::STRUCT }) || !union_end(input, r, tag) || !scalars(input, r, a, "bS", 3) { return false; }
        s.unit = tag; s.utc = a.v[1] != 0;
    } else if id == 10 {
        if !scalars(input, r, a, "yb", 3) { return false; }
        let width = a.v[1];
        if width != 8 && width != 16 && width != 32 && width != 64 { return t::bad(r, "invalid INTEGER bit width"); }
        s.converted = 11 + (60 - clz(width as u64)) + a.v[2] * 4;
    } else {
        if !t::skip(input, r, t::Field { t::STRUCT }) { return false; }
        s.converted = match id { 1 => 0, 2 => 1, 3 => 3, 4 => 4, 6 => 6, 12 => 19, 13 => 20, 20 => 3, _ => -1, };
    }
    return union_end(input, r, id);
}
fn read_field(input: const u8[:], r: t::Reader&, s: Field&, root: bool) -> bool {
    var a = Record {};
    loop {
        let id, ok = next(input, r, a, "iiisiiiiiS", if root { 24 } else { 12 });
        if !ok { return false; }
        if id == 0 { break; }
        if !logical_type(input, r, s) { return false; }
    }
    s.name = buffer(a, 4); s.id = optional(a, 9); s.children = a.v[5]; s.repetition = a.v[3];
    s.physical = optional(a, 1); s.width = a.v[2];
    if !goose_wire_unicode::validate_text(span(input, s.name), r.ws, s.name.offset as u64) { return false; }
    if s.children < 0 || s.repetition < 0 || s.repetition > 2 || s.physical > 7 ||
       (has(a, 1) && (s.physical < 0 || s.children != 0 || root)) || (!has(a, 1) && !root && s.children == 0) ||
       (s.physical == 7 && s.width < 1) || (root && s.repetition != 0) { return t::bad(r, "invalid Parquet schema node"); }
    if s.logical == 0 || s.logical == 7 || s.logical == 8 { s.converted = optional(a, 6); }
    if s.logical == 0 {
        s.precision = a.v[8]; s.scale = a.v[7];
        if s.converted >= 7 && s.converted <= 10 {
            s.logical = if s.converted < 9 { 7 } else { 8 }; s.unit = 1 + ((s.converted - 7) & 1); s.utc = true;
        }
    }
    if s.converted == 5 && (s.precision < 1 || s.scale < 0 || s.scale > s.precision ||
       (s.physical == 1 && s.precision > 9) || (s.physical == 2 && s.precision > 18) ||
       (s.physical == 7 && s.precision <= 76 && s.width < c::DECIMAL_LIMITS[s.precision].width)) {
        return t::bad(r, "invalid Parquet decimal scale, precision or width");
    }
    return true;
}
fn read_schema(input: const u8[:], r: t::Reader&, f: File&) -> bool {
    let n, ok = list_count(input, r, t::STRUCT);
    if !ok || n < 1 || !w::admit_extent(r.ws, 0, n as u64, r.ws.limits.members, r.at as u64, "Parquet schema size") { return false; }
    var remaining: i64[>..<] = [];
    if !w::reserve_array(r.ws, n as u64, 8, r.at as u64) { return false; }
    var parent = -1;
    for i in n {
        var field = Field { parent: parent };
        if !read_field(input, r, field, i == 0) { return false; }
        if i > 0 {
            if parent < 0 { return t::bad(r, "orphan Parquet field"); }
            let ancestor .= f.schema[parent];
            field.depth = ancestor.depth + 1;
            if !w::admit_depth(r.ws, 0, field.depth as u64, r.at as u64) { return false; }
            field.definition = ancestor.definition + (if field.repetition == 0 { 0 } else { 1 });
            field.repetition_depth = ancestor.repetition_depth + (if field.repetition == 2 { 1 } else { 0 });
            remaining[parent]--;
        }
        if !keep(f, storage_size(field), r.ws) { return false; }
        f.schema.push(field); remaining.push(field.children);
        if field.physical >= 0 {
            if !keep(f, 8, r.ws) { return false; }
            f.leaves.push(i);
        }
        parent = i;
        while parent >= 0 && remaining[parent] == 0 { parent = f.schema[parent].parent; }
    }
    return parent == -1 && w::release_scratch(r.ws, n as u64 * 8, r.at as u64);
}
fn physical_width(s: const Field&) -> i64 {
    match s.physical { 1 => 4, 2 => 8, 3 => 12, 4 => 4, 5 => 8, 7 => s.width, _ => 0, }
}
fn is_nan(k: c::Kind, bytes: const u8[:]) -> bool {
    if k == c::Kind.F16 { return binary::u16le(bytes, 0) & 0x7FFF > 0x7C00; }
    if k == c::Kind.F32 { return binary::u32le(bytes, 0) & 0x7FFFFFFF > 0x7F800000; }
    if k == c::Kind.F64 { return binary::u64le(bytes, 0) & 0x7FFFFFFFFFFFFFFF > 0x7FF0000000000000; }
    return false;
}
fn read_statistics(input: const u8[:], r: t::Reader&, s: Statistics&) -> bool {
    var a = Record {};
    if !scalars(input, r, a, "ssllssbbl", 0) { return false; }
    s.nulls = optional(a, 3); s.distinct = optional(a, 4); s.nans = optional(a, 9);
    s.has_minimum = has(a, 6) || has(a, 2); s.has_maximum = has(a, 5) || has(a, 1);
    s.legacy_min = !has(a, 6) && has(a, 2); s.legacy_max = !has(a, 5) && has(a, 1);
    s.minimum = buffer(a, if has(a, 6) { 6 } else { 2 }); s.maximum = buffer(a, if has(a, 5) { 5 } else { 1 });
    s.exact_min = optional(a, 8, 1) == 1; s.exact_max = optional(a, 7, 1) == 1;
    return (!has(a, 3) || s.nulls >= 0) && (!has(a, 4) || s.distinct >= 0) && (!has(a, 9) || s.nans >= 0);
}
// A bounds consumer must not have to guess either the byte width or the
// ordering. In particular, obsolete min/max always used signed comparison.
fn usable_order(s: const Field&) -> bool {
    if s.physical == 3 { return s.order == 3; }
    if s.order == 2 { return s.physical == 4 || s.physical == 5 || s.logical == 15; }
    return s.order == 1 && s.converted != 21 && s.logical < 16 && s.logical != 9 &&
           (s.logical != 14 || (s.physical == 7 && s.width == 16));
}
fn check_bound(input: const u8[:], s: const Field&, b: c::Buffer, legacy: bool, present: bool&) -> bool {
    if !present { return true; }
    if legacy {
        present = s.physical < 6 && s.physical != 3 && (s.converted < 11 || s.converted > 14);
    } else { present = usable_order(s); }
    if !present { return true; }
    if s.physical == 6 { return s.converted != 5 || b.length > 0; }
    let bytes = span(input, b);
    if s.physical == 0 { return bytes.len == 1 && bytes[0] <= 1; }
    if bytes.len != physical_width(s) { return false; }
    if legacy || s.order == 1 {
        if s.physical == 4 { present = !is_nan(c::Kind.F32, bytes); }
        else if s.physical == 5 { present = !is_nan(c::Kind.F64, bytes); }
        else if s.logical == 15 { present = bytes.len == 2 && !is_nan(c::Kind.F16, bytes); }
    }
    return true;
}
fn check_statistics(input: const u8[:], s: const Field&, stats: Statistics&, count: i64) -> bool {
    return stats.nulls <= count && (s.definition != 0 || stats.nulls <= 0) &&
           stats.nans <= count - max(0, stats.nulls) && stats.distinct <= count &&
           check_bound(input, s, stats.minimum, stats.legacy_min, stats.has_minimum) &&
           check_bound(input, s, stats.maximum, stats.legacy_max, stats.has_maximum);
}
fn read_orders(input: const u8[:], r: t::Reader&, f: File&) -> bool {
    let n, ok = list_count(input, r, t::STRUCT);
    if !ok || n != f.leaves.len { return t::bad(r, "Parquet column order count mismatch"); }
    for leaf in f.leaves {
        let tag, valid = union_tag(input, r);
        if !valid || !t::skip(input, r, t::Field { t::STRUCT }) || !union_end(input, r, tag) { return false; }
        f.schema[leaf].order = tag;
    }
    return true;
}
fn read_pairs(input: const u8[:], r: t::Reader&, f: File&, column: i64) -> bool {
    let n, ok = list_count(input, r, t::STRUCT);
    if !ok || !w::admit_extent(r.ws, f.metadata.len as u64, n as u64, r.ws.limits.members, r.at as u64, "Parquet metadata limit") { return false; }
    for i in n {
        var a = Record {};
        if !scalars(input, r, a, "ss", 1) { return false; }
        let entry = c::Metadata { column, buffer(a, 1), buffer(a, 2) };
        if !keep(f, storage_size(entry), r.ws) { return false; }
        f.metadata.push(entry);
    }
    return true;
}
fn read_column_metadata(input: const u8[:], r: t::Reader&, f: File&, chunk: Chunk&, ordinal: i64) -> bool {
    var a = Record {};
    loop {
        // Pre-2.10 Dremio files used bloom_filter_length's id for a list
        // of page descriptors (parquet-testing/data/dict-page-offset-zero).
        let id, ok = next(input, r, a, "iLLilllLl-lS-lI", 383);
        if !ok { return false; }
        if id == 0 { break; }
        if id == 2 {
            let n, valid = list_count(input, r, t::I32);
            if !valid { return false; }
            for i in n {
                let enc, good = t::read_integer(input, r, t::I32);
                if !good || enc < 0 { return false; }
                if enc < 64 { chunk.encodings |= 1 as u64 << enc; }
            }
        } else if id == 3 {
            chunk.path = r.at;
            if !t::skip(input, r, t::Field { t::LIST }) { return false; }
        } else if id == 8 {
            chunk.metadata_start = f.metadata.len;
            if !read_pairs(input, r, f, ordinal) { return false; }
            chunk.metadata_count = f.metadata.len - chunk.metadata_start;
        } else if !read_statistics(input, r, chunk.statistics) { return false; }
    }
    chunk.physical = a.v[1]; chunk.codec = a.v[4]; chunk.values = a.v[5]; chunk.uncompressed = a.v[6]; chunk.compressed = a.v[7];
    // Some parquet-mr writers put zero here and start the chunk at
    // data_page_offset, including when that first page is a dictionary.
    // https://github.com/apache/arrow/issues/42848
    chunk.data_offset = a.v[9]; chunk.dictionary_offset = if a.v[11] == 0 { -1 } else { a.v[11] };
    chunk.bloom_offset = optional(a, 14); chunk.bloom_size = optional(a, 15);
    return chunk.codec >= 0 && chunk.data_offset >= 0 && chunk.values >= 0 && chunk.uncompressed >= 0 && chunk.compressed >= 0 &&
        (a.v[11] == 0 || chunk.dictionary_offset >= 4) && (!has(a, 14) || chunk.bloom_offset >= 4) &&
        (!has(a, 15) || (has(a, 14) && chunk.bloom_size > 0));
}
fn read_chunk(input: const u8[:], r: t::Reader&, f: File&, ordinal: i64) -> bool {
    var a = Record {};
    var chunk = Chunk {};
    loop {
        let id, ok = next(input, r, a, "slSliliSs", 6);
        if !ok { return false; }
        if id == 0 { break; }
        if id == 8 { return unsupported(r.ws, r.at, "encrypted Parquet columns"); }
        if !read_column_metadata(input, r, f, chunk, ordinal) { return false; }
    }
    if a.size[1] > 0 || has(a, 9) { return unsupported(r.ws, r.at, "external or encrypted Parquet columns"); }
    if has(a, 4) != has(a, 5) || has(a, 6) != has(a, 7) ||
       (has(a, 4) && (a.v[4] < 4 || a.v[5] <= 0)) || (has(a, 6) && (!has(a, 4) || a.v[6] < 4 || a.v[7] <= 0)) {
        return t::bad(r, "invalid Parquet page index extent");
    }
    chunk.offset_index = c::Buffer { a.v[4], a.v[5], true }; chunk.column_index = c::Buffer { a.v[6], a.v[7], true };
    if !keep(f, storage_size(chunk), r.ws) { return false; }
    f.chunks.push(chunk);
    return true;
}
fn read_group(input: const u8[:], r: t::Reader&, f: File&) -> bool {
    var a = Record {};
    let first = f.chunks.len;
    loop {
        let id, ok = next(input, r, a, "Lll--l", 7);
        if !ok { return false; }
        if id == 0 { break; }
        let n, valid = list_count(input, r, t::STRUCT);
        if !valid || !w::admit_extent(r.ws, 0, n as u64, r.ws.limits.members, r.at as u64, "Parquet chunk count") { return false; }
        for i in n { if !read_chunk(input, r, f, i) { return false; } }
    }
    let group = RowGroup { a.v[3], first, f.chunks.len - first, a.v[2], optional(a, 6) };
    if group.rows < 0 || group.uncompressed < 0 || (has(a, 6) && group.compressed < 0) || !keep(f, storage_size(group), r.ws) { return false; }
    f.groups.push(group);
    return true;
}
fn path_matches(input: const u8[:], r: t::Reader&, f: File&, leaf: i64, path: i64) -> bool {
    r.at = path;
    let n, ok = list_count(input, r, t::STRING);
    if !ok || n != f.schema[leaf].depth { return false; }
    let mark = w::mark(r.ws);
    if !w::reserve_array(r.ws, n as u64, 4, r.at as u64) { return false; }
    var node = leaf;
    for i in n { r.ws.indices.push(node as u32); node = f.schema[node].parent; }
    for i in n {
        let name, valid = t::read_binary(input, r);
        if !valid || name != span(input, f.schema[r.ws.indices[r.ws.indices.len - 1 - i]].name) { return false; }
    }
    return w::restore(r.ws, mark);
}
fn chunk_start(chunk: const Chunk&) -> i64 { if chunk.dictionary_offset >= 0 { chunk.dictionary_offset } else { chunk.data_offset } }
fn validate_file(input: const u8[:], r: t::Reader&, f: File&) -> bool {
    if f.rows < 0 || (f.version != 1 && f.version != 2) { return t::bad(r, "invalid Parquet version or row count"); }
    let body = input[..f.footer_offset];
    var rows = 0;
    for &group in f.groups {
        if group.count != f.leaves.len || group.rows > f.rows - rows { return t::bad(r, "Parquet row group size mismatch"); }
        rows += group.rows;
        var uncompressed = 0;
        var compressed = 0;
        for leaf, i in f.leaves {
            let chunk .= f.chunks[group.first + i];
            let start = chunk_start(chunk);
            let s .= f.schema[leaf];
            if chunk.physical != s.physical || !path_matches(input, r, f, leaf, chunk.path) ||
               !check_statistics(input, s, chunk.statistics, chunk.values) ||
               chunk.values < group.rows || ((s.repetition_depth == 0 || group.rows == 0) && chunk.values != group.rows) ||
               chunk.uncompressed > 0x7FFFFFFFFFFFFFFF - uncompressed || chunk.compressed > 0x7FFFFFFFFFFFFFFF - compressed ||
               (chunk.codec == 0 && chunk.compressed != chunk.uncompressed) ||
               (chunk.compressed > 0 && start < 4) || chunk.data_offset > body.len ||
               (chunk.values != 0 && (chunk.data_offset < start || chunk.data_offset - start >= chunk.compressed ||
                                      chunk.data_offset == chunk.dictionary_offset)) ||
               !binary::range_ok(body, start, chunk.compressed) || !binary::range_ok(body, chunk.offset_index.offset, chunk.offset_index.length) ||
               !binary::range_ok(body, chunk.column_index.offset, chunk.column_index.length) ||
               (chunk.bloom_offset >= 0 && !binary::range_ok(body, chunk.bloom_offset, max(0, chunk.bloom_size))) {
                return t::bad(r, "invalid Parquet column path, extent or count");
            }
            uncompressed += chunk.uncompressed;
            compressed += chunk.compressed;
        }
        // Older parquet-cpp and parquet-rs used the on-disk byte count
        // for total_byte_size. Accept only an exact sum and expose the
        // actual uncompressed size. Explicit compressed totals must match.
        // https://github.com/apache/arrow/issues/42977
        // https://github.com/apache/arrow-rs/issues/3530
        if (group.uncompressed != uncompressed && group.uncompressed != compressed) ||
           (group.compressed >= 0 && group.compressed != compressed) {
            return t::bad(r, "Parquet row group byte totals disagree");
        }
        group.uncompressed = uncompressed;
    }
    return rows == f.rows || t::bad(r, "Parquet file row count mismatch");
}
fn footer(input: const u8[:], f: File&, ws: w::DecodeWorkspace&) -> bool {
    if !w::admit_input(ws, input.len as u64, 0) { return false; }
    if input.len < 12 || input[..4] != "PAR1" || input[input.len - 4..] != "PAR1" { return invalid(ws, 0, "invalid Parquet magic"); }
    let end = input.len - 8;
    let size = binary::u32le(input, end) as i64;
    if size > end - 4 { return invalid(ws, end, "invalid Parquet footer size"); }
    f.footer_offset = end - size;
    var r = t::Reader { ws: ws, prepaid: true, at: f.footer_offset };
    var a = Record {};
    loop {
        let id, ok = next(input[..end], r, a, "iLlLLsLSs", 15);
        if !ok { return false; }
        if id == 0 { break; }
        if id == 2 { if !read_schema(input[..end], r, f) { return false; } }
        else if id == 4 {
            let n, valid = list_count(input[..end], r, t::STRUCT);
            if !valid { return false; }
            for i in n { if !read_group(input[..end], r, f) { return false; } }
        } else if id == 5 {
            f.metadata_start = f.metadata.len;
            if !read_pairs(input[..end], r, f, -1) { return false; }
            f.metadata_count = f.metadata.len - f.metadata_start;
        } else if id == 7 {
            if f.schema.len == 0 {
                if !t::skip(input[..end], r, t::Field { t::LIST }) { return false; }
            } else if !read_orders(input[..end], r, f) { return false; }
        } else { return unsupported(ws, r.at, "encrypted Parquet footer"); }
    }
    f.version = a.v[1]; f.rows = a.v[3]; f.created_by = buffer(a, 6);
    if r.at != end || has(a, 9) { return false; }
    // Compact permits column_orders to precede schema in the footer.
    if has(a, 7) && a.v[7] < a.v[2] {
        r.at = a.v[7];
        if !read_orders(input[..end], r, f) { return false; }
    }
    return validate_file(input[..end], r, f);
}
struct Checkpoint { scratch: w::Mark, result: u64 }
fn checkpoint(ws: w::DecodeWorkspace&) -> Checkpoint { Checkpoint { w::mark(ws), ws.accounting.result_bytes } }
fn finish(ws: w::DecodeWorkspace&, saved: Checkpoint, success: bool) -> bool {
    if !w::restore(ws, saved.scratch) || !success {
        w::release_result(ws, ws.accounting.result_bytes - saved.result, 0);
        return invalid(ws, 0, "malformed Parquet data");
    }
    ws.state = m::State.Complete;
    return true;
}
fn read_metadata(input: const u8[:], f: File&, ws: w::DecodeWorkspace&) -> bool {
    if !w::begin(ws, m::Format.Parquet, ws.limits, 0) { return false; }
    if f.schema.len != 0 || f.groups.len != 0 || f.chunks.len != 0 || f.leaves.len != 0 || f.metadata.len != 0 {
        return w::fail(ws, e::Category.APIState, 0, "read_metadata requires an empty File");
    }
    f.persistent = true;
    let saved = checkpoint(ws);
    if !finish(ws, saved, footer(input, f, ws)) { clear_file(f); return false; }
    return true;
}
