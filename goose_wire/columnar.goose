// Physical layouts: https://arrow.apache.org/docs/format/Columnar.html
// A preorder forest of fixed-size descriptors, not one object per cell.
// Buffers address either the caller's immutable input or a single owned arena.
// An arena reallocation cannot invalidate a descriptor. Offset buffers are
// little-endian; validity and boolean bits are least-significant bit first.
namespace goose_wire_columnar;
import std;
import binary;
import model;
import workspace;
import unicode;
import error;

enum Kind {
    Null, Bool, I8, I16, I32, I64, U8, U16, U32, U64, F16, F32, F64,
    Binary, Utf8, LargeBinary, LargeUtf8, FixedBinary, Decimal32, Decimal64, Decimal128, Decimal256,
    Date32, Date64, Time32, Time64, Timestamp, Duration, IntervalMonths, IntervalDayTime, IntervalMonthDayNano,
    List, LargeList, FixedList, Struct, Map, SparseUnion, DenseUnion, Dictionary, RunEndEncoded,
    BinaryView, Utf8View, ListView, LargeListView
}
enum TimeUnit { Second, Millisecond, Microsecond, Nanosecond }
struct Buffer { offset: i64 = 0, length: i64 = 0, external: bool = false }
struct Column {
    kind: Kind = Kind.Null,
    name: Buffer = Buffer {},
    parent: i64 = -1,
    length: i64 = 0,
    null_count: i64 = 0,
    nullable: bool = true,
    validity: Buffer = Buffer {},
    offsets: Buffer = Buffer {},
    data: Buffer = Buffer {},
    // For list views, data contains sizes. For binary views, it contains
    // 16-byte descriptors referencing the following variadic buffers.
    buffer_start: i64 = 0,
    buffer_count: i64 = 0,
    width: i64 = 0,
    precision: i32 = 0,
    scale: i32 = 0,
    unit: TimeUnit = TimeUnit.Millisecond,
    timezone: Buffer = Buffer {},
    sorted: bool = false,
    type_id: i32 = -1,
    dictionary_id: i64 = 0,
    index_kind: Kind = Kind.I32
}
struct Metadata { column: i64, key: Buffer, value: Buffer }
root struct Batch {
    rows: i64 = 0,
    columns: Column[>..<] = [],
    bytes: u8[>..<] = [],
    buffers: Buffer[>..<] = [],
    metadata: Metadata[>..<] = []
}
fn clear(batch: Batch&) {
    batch.rows = 0;
    batch.columns.resize(0, Column {});
    batch.bytes.resize(0, 0);
    batch.buffers.resize(0, Buffer {});
    batch.metadata.resize(0, Metadata { -1, Buffer {}, Buffer {} });
}
fn in_bounds(batch: Batch&, source: const u8[:], span: Buffer) -> bool {
    if span.external { return binary::range_ok(source, span.offset, span.length); }
    return binary::range_ok(batch.bytes, span.offset, span.length);
}
// Use only after validate or after checking in_bounds while constructing.
fn view(batch: Batch&, source: const u8[:], span: Buffer) -> const u8[:] {
    let end = span.offset + span.length;
    if span.external { return source[span.offset..end]; }
    return batch.bytes[span.offset..end];
}
fn store(batch: Batch&, bytes: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> Buffer, bool {
    let result = Buffer { batch.bytes.len, bytes.len };
    let size = bytes.len as u64;
    if !goose_wire_workspace::admit_native_bytes(ws, batch.bytes.len as u64, size, 0) ||
       !goose_wire_workspace::work(ws, size, 0) || !goose_wire_workspace::reserve_result(ws, size, 0) { return Buffer {}, false; }
    var at = 0;
    while at < bytes.len {
        let n = min(256, bytes.len - at);
        batch.bytes.append(bytes[at..at + n]);
        if !goose_wire_workspace::cancellation_probe(ws, n as u64, at as u64) {
            batch.bytes.resize(result.offset, 0);
            goose_wire_workspace::release_result(ws, size, 0);
            return Buffer {}, false;
        }
        at += n;
    }
    return result, true;
}
fn add(batch: Batch&, column: Column, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::admit_extent(ws, batch.columns.len as u64, 1, ws.limits.members, 0, "column count exceeded") ||
       !goose_wire_workspace::reserve_result(ws, storage_size(column), 0) { return false; }
    batch.columns.push(column);
    return true;
}
fn fixed_width(kind: Kind) -> i64 {
    match kind {
        I8 => 1, U8 => 1, I16 => 2, U16 => 2, F16 => 2,
        I32 => 4, U32 => 4, F32 => 4, Decimal32 => 4, Date32 => 4, Time32 => 4, IntervalMonths => 4,
        I64 => 8, U64 => 8, F64 => 8, Decimal64 => 8, Date64 => 8, Time64 => 8,
        Timestamp => 8, Duration => 8, IntervalDayTime => 8,
        Decimal128 => 16, IntervalMonthDayNano => 16, Decimal256 => 32,
        _ => 0,
    }
}
fn bit(bytes: const u8[:], row: i64) -> bool { (bytes[row >> 3] & (1 as u8 << (row & 7))) != 0 }
fn is_valid(validity: const u8[:], row: i64) -> bool { validity.len == 0 || bit(validity, row) }
fn offset_at(offsets: const u8[:], row: i64, large: bool) -> i64 {
    if large { return binary::u64le(offsets, row * 8) as! i64; }
    return binary::u32le(offsets, row * 4) as! i32;
}
fn bitmap_bytes(rows: i64) -> i64 { (rows >> 3) + (if (rows & 7) == 0 { 0 } else { 1 }) }
fn invalid(ws: goose_wire_workspace::DecodeWorkspace&, index: i64, detail: const u8[:]) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, index as u64, detail);
}
fn count_valid(bits: const u8[:], start: i64, length: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> i64 {
    var count = 0;
    var row = start;
    let end = start + length;
    while row < end && (row & 7) != 0 { if bit(bits, row) { count++; } row++; }
    while end - row >= 64 {
        if !goose_wire_workspace::work(ws, 1, row as u64) { return -1; }
        count += popcount(binary::u64le(bits, row >> 3));
        row += 64;
    }
    while row < end { if bit(bits, row) { count++; } row++; }
    return count;
}
fn validate_bitmap(validity: const u8[:], column: const Column&, ws: goose_wire_workspace::DecodeWorkspace&, index: i64) -> bool {
    if column.null_count < 0 || column.null_count > column.length || (!column.nullable && column.null_count != 0) {
        return invalid(ws, index, "invalid column null count");
    }
    if column.kind == Kind.Null { return column.null_count == column.length || invalid(ws, index, "null column has valid rows"); }
    if validity.len == 0 { return column.null_count == 0 || invalid(ws, index, "missing validity bitmap"); }
    if validity.len < bitmap_bytes(column.length) { return invalid(ws, index, "truncated validity bitmap"); }
    let count = count_valid(validity, 0, column.length, ws);
    if count < 0 { return false; }
    return count == column.length - column.null_count || invalid(ws, index, "validity bitmap disagrees with null count");
}
fn validate_offsets(offsets: const u8[:], data: const u8[:], validity: const u8[:], column: const Column&,
                    limit: i64, ws: goose_wire_workspace::DecodeWorkspace&, index: i64) -> bool {
    let large = column.kind == Kind.LargeUtf8 || column.kind == Kind.LargeBinary || column.kind == Kind.LargeList || column.kind == Kind.LargeListView;
    let text = column.kind == Kind.Utf8 || column.kind == Kind.LargeUtf8;
    let list_view = column.kind == Kind.ListView || column.kind == Kind.LargeListView;
    let width = if large { 8 } else { 4 };
    if offsets.len / width < column.length || (!list_view && offsets.len / width == column.length) ||
       (list_view && data.len / width < column.length) { return invalid(ws, index, "truncated column offsets"); }
    var first = 0;
    if !list_view {
        first = offset_at(offsets, 0, large);
        if first < 0 || first > limit { return invalid(ws, index, "invalid first column offset"); }
    }
    for row in column.length {
        if !goose_wire_workspace::work(ws, 1, row as u64) { return false; }
        if list_view {
            let start = offset_at(offsets, row, large);
            let size = offset_at(data, row, large);
            if start < 0 || start > limit || size < 0 || size > limit - start { return invalid(ws, index, "list view escapes child array"); }
        } else {
            let end = offset_at(offsets, row + 1, large);
            if end < first || end > limit { return invalid(ws, index, "nonmonotone or out-of-bounds offset"); }
            if text && is_valid(validity, row) && !goose_wire_unicode::validate_text(data[first..end], ws, first as u64) { return false; }
            first = end;
        }
    }
    return true;
}

fn integer_at(data: const u8[:], row: i64, width: i64) -> u64 {
    if width == 1 { return data[row]; }
    if width == 2 { return binary::u16le(data, row * 2); }
    if width == 4 { return binary::u32le(data, row * 4); }
    return binary::u64le(data, row * 8);
}
fn validate_views(batch: Batch&, source: const u8[:], column: const Column&, data: const u8[:],
                  validity: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, index: i64) -> bool {
    if data.len / 16 < column.length { return invalid(ws, index, "truncated binary view"); }
    for row in column.length {
        if !goose_wire_workspace::work(ws, 1, row as u64) { return false; }
        if !is_valid(validity, row) { continue; }
        let at = row * 16;
        let length = binary::u32le(data, at) as i64;
        if length <= 12 {
            for i in (at + 4 + length)..(at + 16) {
                if data[i] != 0 { return invalid(ws, index, "nonzero inline binary view padding"); }
            }
            if column.kind == Kind.Utf8View && !goose_wire_unicode::validate_text(data[at + 4..at + 4 + length], ws) { return false; }
        } else {
            let id = binary::u32le(data, at + 8) as i64;
            let start = binary::u32le(data, at + 12) as i64;
            if id >= column.buffer_count || length > 0x7FFFFFFF || start > 0x7FFFFFFF { return invalid(ws, index, "invalid view descriptor"); }
            let buffer = view(batch, source, batch.buffers[column.buffer_start + id]);
            if !binary::range_ok(buffer, start, length) || binary::u32le(data, at + 4) != binary::u32le(buffer, start) {
                return invalid(ws, index, "invalid view range or prefix");
            }
            if column.kind == Kind.Utf8View && !goose_wire_unicode::validate_text(buffer[start..start + length], ws) { return false; }
        }
    }
    return true;
}
fn validate_union(batch: Batch&, column: const Column&, ids: const u8[:], offsets: const u8[:],
                  ends: const u32[:], ws: goose_wire_workspace::DecodeWorkspace&, index: i64) -> bool {
    let dense = column.kind == Kind.DenseUnion;
    if ids.len < column.length || (dense && offsets.len / 4 < column.length) ||
       (ws.format == goose_wire_model::Format.ArrowIPC && (column.validity.length != 0 || column.null_count != 0)) {
        return invalid(ws, index, "invalid union buffers");
    }
    // ORC uses an unsigned byte tag. Arrow's type IDs are signed int8.
    let maximum = if ws.format == goose_wire_model::Format.ORC { 255 } else { 127 };
    var lengths: i64[256] = [-1; 256];
    var previous: i32[256] = [0; 256];
    var child = index + 1;
    var ordinal = 0;
    while child < ends[index] {
        let field = batch.columns[child];
        let id = if field.type_id == -1 { ordinal } else { field.type_id as i64 };
        if id < 0 || id > maximum || lengths[id] >= 0 || (!dense && field.length != column.length) {
            return invalid(ws, child, "invalid union type ID or child length");
        }
        lengths[id] = field.length;
        child = ends[child];
        ordinal++;
    }
    for row in column.length {
        if !goose_wire_workspace::work(ws, 1, row as u64) { return false; }
        let id = ids[row];
        let offset = if dense { binary::u32le(offsets, row * 4) as! i32 } else { 0 };
        if lengths[id] < 0 || (dense && (offset < 0 || offset >= lengths[id])) {
            return invalid(ws, index, "union slot escapes child");
        }
        if dense {
            if offset < previous[id] { return invalid(ws, index, "decreasing dense union offset for child"); }
            previous[id] = offset;
        }
    }
    return true;
}
// Exact 10^p - 1 thresholds for Arrow's four decimal widths. The same
// table determines the minimum signed physical width for a given precision.
struct DecimalLimit { words: u32[8] = [0; 8], width: i64 = 0 }
fn decimal_limits() -> DecimalLimit[77] {
    var table: DecimalLimit[77] = [DecimalLimit {}; 77];
    for p in 1..77 {
        var carry: u64 = 9;
        for i in 8 {
            let x = (table[p - 1].words[i] as u64) * 10 + carry;
            let word = x as! u32;
            table[p].words[i] = word;
            if word != 0 { table[p].width = i * 4 + (72 - clz(word)) / 8; }
            carry = x >> 32;
        }
    }
    return table;
}
let DECIMAL_LIMITS: DecimalLimit[77] = decimal_limits();
// The decimal range is symmetric: -(10^p - 1) through 10^p - 1.
// For negative two's-complement values compare ~x (|x| - 1) strictly
// below the bound. Neither negation nor a per-row big integer is needed.
fn validate_decimals(col: const Column&, data: const u8[:], validity: const u8[:], width: i64,
                     ws: goose_wire_workspace::DecodeWorkspace&, index: i64) -> bool {
    if col.null_count == col.length { return true; }
    let words = width / 4;
    let bound .= DECIMAL_LIMITS[col.precision].words;
    for row in col.length {
        if !goose_wire_workspace::work(ws, 1, row as u64) { return false; }
        if !is_valid(validity, row) { continue; }
        let at = row * width;
        let mask: u32 = if data[at + width - 1] >= 128 { 0xFFFFFFFF } else { 0 };
        var i = words;
        while i > 0 {
            i--;
            let word = binary::u32le(data, at + i * 4) ^ mask;
            if word < bound[i] { break; }
            if word > bound[i] || (i == 0 && mask != 0) { return invalid(ws, index, "decimal coefficient exceeds precision"); }
        }
    }
    return true;
}
fn validate_times(col: const Column&, data: const u8[:], validity: const u8[:], width: i64,
                  ws: goose_wire_workspace::DecodeWorkspace&, index: i64) -> bool {
    let day: u64 = match col.unit {
        Second => 86400, Millisecond => 86400000, Microsecond => 86400000000, Nanosecond => 86400000000000
    };
    for row in col.length {
        if !goose_wire_workspace::work(ws, 1, row as u64) { return false; }
        if !is_valid(validity, row) { continue; }
        let value = integer_at(data, row, width);
        if col.kind == Kind.Date64 {
            if (value as! i64) % 86400000 != 0 { return invalid(ws, index, "Date64 is not a whole day"); }
        } else if value >= day { return invalid(ws, index, "time of day out of range"); }
    }
    return true;
}
fn validate_column(batch: Batch&, source: const u8[:], ends: const u32[:], index: i64,
                   ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let col = batch.columns[index];
    let kind = col.kind;
    if col.length < 0 || (col.parent == -1 && col.length != batch.rows) ||
       col.buffer_start < 0 || col.buffer_start > batch.buffers.len ||
       col.buffer_count < 0 || col.buffer_count > batch.buffers.len - col.buffer_start {
        return invalid(ws, index, "invalid column dimensions");
    }
    if !goose_wire_workspace::admit_extent(ws, 0, col.length as u64, ws.limits.elements, index as u64, "column length exceeds element budget") { return false; }
    for span in [col.name, col.timezone, col.validity, col.data, col.offsets] {
        if !in_bounds(batch, source, span) { return invalid(ws, index, "column buffer outside backing storage"); }
    }
    if !goose_wire_unicode::validate_text(view(batch, source, col.name), ws) ||
       !goose_wire_unicode::validate_text(view(batch, source, col.timezone), ws) { return false; }
    let validity = view(batch, source, col.validity);
    let data = view(batch, source, col.data);
    let offsets = view(batch, source, col.offsets);
    if !validate_bitmap(validity, col, ws, index) { return false; }
    let first = index + 1;
    let end = ends[index] as i64;
    if kind == Kind.Struct {
        var child = first;
        while child < end {
            if batch.columns[child].length != col.length { return invalid(ws, child, "struct field length differs from parent"); }
            child = ends[child];
        }
        return true;
    }
    if kind == Kind.DenseUnion || kind == Kind.SparseUnion { return validate_union(batch, col, data, offsets, ends, ws, index); }
    if kind == Kind.RunEndEncoded {
        if first >= end || ends[first] >= end || ends[ends[first]] != end ||
           col.null_count != 0 || validity.len != 0 { return invalid(ws, index, "run-end layout requires two children and no validity buffer"); }
        let runs = batch.columns[first];
        if (runs.kind != Kind.I16 && runs.kind != Kind.I32 && runs.kind != Kind.I64) || runs.null_count != 0 ||
           runs.length != batch.columns[ends[first]].length { return invalid(ws, first, "invalid run-end child"); }
        let width = fixed_width(runs.kind);
        let values = view(batch, source, runs.data);
        var previous: u64 = 0;
        for row in runs.length {
            if !goose_wire_workspace::work(ws, 1, row as u64) { return false; }
            let value = integer_at(values, row, width);
            if value <= previous || value >> (8 * width - 1) != 0 { return invalid(ws, first, "invalid run end"); }
            previous = value;
        }
        return previous == col.length as u64 || invalid(ws, first, "run ends do not cover column");
    }
    if kind == Kind.List || kind == Kind.LargeList || kind == Kind.ListView || kind == Kind.LargeListView ||
       kind == Kind.FixedList || kind == Kind.Map || kind == Kind.Dictionary {
        if first >= end || ends[first] != end { return invalid(ws, index, "expected one child array"); }
        let child = batch.columns[first];
        if kind == Kind.FixedList {
            return (col.width >= 0 && (if col.width == 0 { child.length == 0 }
                else { child.length / col.width == col.length && child.length % col.width == 0 })) || invalid(ws, first, "fixed list child has wrong size");
        }
        if kind == Kind.Map {
            let key = first + 1;
            if child.kind != Kind.Struct || child.nullable || key >= end || ends[key] >= end ||
               ends[ends[key]] != end || batch.columns[key].nullable { return invalid(ws, index, "map requires non-null entries and keys"); }
        }
        if kind == Kind.Dictionary {
            let k = col.index_kind;
            let signed = k == Kind.I8 || k == Kind.I16 || k == Kind.I32 || k == Kind.I64;
            if !signed && k != Kind.U8 && k != Kind.U16 && k != Kind.U32 && k != Kind.U64 { return invalid(ws, index, "invalid dictionary index type"); }
            let width = fixed_width(k);
            if data.len / width < col.length { return invalid(ws, index, "short dictionary index buffer"); }
            for row in col.length {
                if !goose_wire_workspace::work(ws, 1, row as u64) { return false; }
                if !is_valid(validity, row) { continue; }
                let id = integer_at(data, row, width);
                if id >= child.length as u64 || (signed && id >> (8 * width - 1) != 0) { return invalid(ws, index, "dictionary index outside values"); }
            }
            return true;
        }
        return validate_offsets(offsets, data, validity, col, child.length, ws, index);
    }
    if first != end { return invalid(ws, index, "primitive column has children"); }
    if kind == Kind.Null { return true; }
    if kind == Kind.Bool { return data.len >= bitmap_bytes(col.length) || invalid(ws, index, "truncated boolean data"); }
    if kind == Kind.BinaryView || kind == Kind.Utf8View { return validate_views(batch, source, col, data, validity, ws, index); }
    if kind == Kind.Binary || kind == Kind.Utf8 || kind == Kind.LargeBinary || kind == Kind.LargeUtf8 {
        return validate_offsets(offsets, data, validity, col, data.len, ws, index);
    }
    // A zero-byte fixed binary element still occupies a validity bit.
    if kind == Kind.FixedBinary && col.width == 0 { return true; }
    let width = if kind == Kind.FixedBinary { col.width } else { fixed_width(kind) };
    if width <= 0 || data.len / width < col.length { return invalid(ws, index, "invalid or truncated fixed-width data"); }
    if kind == Kind.Decimal32 || kind == Kind.Decimal64 || kind == Kind.Decimal128 || kind == Kind.Decimal256 {
        let maximum = if kind == Kind.Decimal32 { 9 } else if kind == Kind.Decimal64 { 18 } else if kind == Kind.Decimal128 { 38 } else { 76 };
        if col.precision < 1 || col.precision > maximum { return invalid(ws, index, "decimal precision outside storage width"); }
        return validate_decimals(col, data, validity, width, ws, index);
    }
    if (kind == Kind.Time32 && col.unit != TimeUnit.Second && col.unit != TimeUnit.Millisecond) ||
       (kind == Kind.Time64 && col.unit != TimeUnit.Microsecond && col.unit != TimeUnit.Nanosecond) {
        return invalid(ws, index, "time resolution incompatible with bit width");
    }
    if kind == Kind.Date64 || kind == Kind.Time32 || kind == Kind.Time64 {
        return validate_times(col, data, validity, width, ws, index);
    }
    return true;
}
// Close ancestors exactly once. A parent must be on the open path, not
// merely an earlier column. Reverse validation checks children before any
// parent reads through one of their buffers.
fn validate(batch: Batch&, source: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if batch.rows < 0 { return invalid(ws, 0, "negative batch length"); }
    let count = batch.columns.len;
    if !goose_wire_workspace::admit_extent(ws, 0, batch.rows as u64, ws.limits.elements, 0, "batch row count exceeded") ||
       !goose_wire_workspace::admit_extent(ws, 0, count as u64, min(ws.limits.members, 0xFFFFFFFF), 0, "column count exceeded") { return false; }
    for buffer, index in batch.buffers {
        if !goose_wire_workspace::work(ws, 1, index as u64) { return false; }
        if !in_bounds(batch, source, buffer) { return invalid(ws, index, "invalid variadic buffer"); }
    }
    for pair, index in batch.metadata {
        if !goose_wire_workspace::work(ws, 1, index as u64) { return false; }
        if pair.column < -1 || pair.column >= count || !in_bounds(batch, source, pair.key) || !in_bounds(batch, source, pair.value) {
            return invalid(ws, index, "invalid metadata buffer or column");
        }
    }
    let size = count as u64 * 4;
    if !goose_wire_workspace::reserve(ws, size, 0) { return false; }
    defer { goose_wire_workspace::release_scratch(ws, size, 0); }
    var ends: u32[>..] = [];
    var open = -1;
    var depth: u64 = 0;
    for field, index in batch.columns {
        if !goose_wire_workspace::work(ws, 1, index as u64) { return false; }
        while field.parent != open {
            if open < 0 { return invalid(ws, index, "column parent is not an open ancestor"); }
            ends[open] = index as u32;
            open = batch.columns[open].parent;
            depth--;
        }
        if !goose_wire_workspace::admit_depth(ws, depth, 1, index as u64) { return false; }
        depth++;
        ends.push(count as u32);
        open = index;
    }
    for i in count { if !validate_column(batch, source, ends, count - i - 1, ws) { return false; } }
    return true;
}

// Concatenation materializes only the destination. Rebase every reference
// into a child array or variadic buffer; padding is not part of the data.
fn join_bytes(dst: Batch&, a: const u8[:], b: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> Buffer, bool {
    let left, ok = store(dst, a, ws);
    if !ok { return Buffer {}, false; }
    let right, added = store(dst, b, ws);
    return Buffer { left.offset, left.length + right.length }, added;
}
fn allocate(dst: Batch&, count: i64, width: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> Buffer, bool {
    let start = dst.bytes.len;
    if count < 0 || width <= 0 || count > (0x7FFFFFFFFFFFFFFF - start) / width {
        return Buffer {}, invalid(ws, start, "batch buffer extent overflow");
    }
    let size = count * width;
    if !goose_wire_workspace::work(ws, size as u64, 0) || !goose_wire_workspace::reserve_result(ws, size as u64, 0) { return Buffer {}, false; }
    dst.bytes.resize(start + size, 0);
    return Buffer { start, size }, true;
}
fn bitmap_byte(bits: const u8[:], row: i64) -> u8 {
    if bits.len == 0 { return 255; }
    let at = row >> 3;
    let shift = row & 7;
    var value = bits[at] >> shift;
    if shift != 0 && at + 1 < bits.len { value |= bits[at + 1] << (8 - shift); }
    return value;
}
fn join_bits(dst: Batch&, a: const u8[:], left: i64, b: const u8[:], right: i64,
             ws: goose_wire_workspace::DecodeWorkspace&, a_start: i64 = 0, b_start: i64 = 0) -> Buffer, bool {
    let span, ok = allocate(dst, bitmap_bytes(left + right), 1, ws);
    if !ok { return Buffer {}, false; }
    // LSB-first bit transfer: carry the unconsumed bits of the previous
    // byte rather than checking eight individual rows. Missing validity
    // buffers stand for all-valid, and source padding is not data.
    // https://github.com/apache/arrow/blob/main/cpp/src/arrow/util/bitmap_ops.cc
    let split = left >> 3;
    let shift = left & 7;
    let tail = (left + right) & 7;
    let right_bytes = bitmap_bytes(right);
    var carry: u8 = 0;
    if shift != 0 {
        let last = bitmap_byte(a, a_start + split * 8);
        carry = last & ((1 as u8 << shift) - 1);
    }
    var i = 0;
    while i < span.length {
        let chunk = min(256, span.length - i);
        let end = i + chunk;
        while i < end {
            if i < split {
                dst.bytes[span.offset + i] = bitmap_byte(a, a_start + i * 8);
            } else {
                let j = i - split;
                let next: u8 = if j >= right_bytes { 0 } else { bitmap_byte(b, b_start + j * 8) };
                dst.bytes[span.offset + i] = carry | (next << shift);
                if shift != 0 { carry = next >> (8 - shift); }
            }
            i++;
        }
        if !goose_wire_workspace::cancellation_probe(ws, chunk as u64, i as u64) { return Buffer {}, false; }
    }
    if tail != 0 { dst.bytes[span.offset + span.length - 1] &= (1 as u8 << tail) - 1; }
    return span, true;
}
fn put_uint(dst: Batch&, at: i64, width: i64, value: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if width < 8 && value >> (width * 8) != 0 { return invalid(ws, at, "column index overflow"); }
    for i in width { dst.bytes[at + i] = ((value >> (8 * i)) & 255) as u8; }
    return true;
}
fn same_bytes(a: const u8[:], b: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if a.len != b.len { return false; }
    var at = 0;
    while at < a.len {
        let n = min(256, a.len - at);
        if !goose_wire_workspace::work(ws, n as u64, 0) || a[at..at + n] != b[at..at + n] || !goose_wire_workspace::cancellation_probe(ws, n as u64, 0) { return false; }
        at += n;
    }
    return true;
}
fn same_type(a: const Column&, b: const Column&) -> bool {
    a.kind == b.kind && a.width == b.width && a.precision == b.precision && a.scale == b.scale &&
    a.unit == b.unit && a.sorted == b.sorted && a.index_kind == b.index_kind && a.dictionary_id == b.dictionary_id
}
fn same_field(left: Batch&, ls: const u8[:], a: const Column&, right: Batch&, rs: const u8[:], b: const Column&,
              ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    a.parent == b.parent && a.nullable == b.nullable && a.type_id == b.type_id && same_type(a, b) &&
    same_bytes(view(left, ls, a.name), view(right, rs, b.name), ws) &&
    same_bytes(view(left, ls, a.timezone), view(right, rs, b.timezone), ws)
}
fn data_width(col: const Column&) -> i64 {
    match col.kind {
        Dictionary => fixed_width(col.index_kind), FixedBinary => col.width,
        DenseUnion => 1, SparseUnion => 1, ListView => 4, LargeListView => 8,
        BinaryView => 16, Utf8View => 16, _ => fixed_width(col.kind)
    }
}
fn offset_width(kind: Kind) -> i64 {
    match kind {
        LargeList => 8, LargeListView => 8, LargeBinary => 8, LargeUtf8 => 8,
        List => 4, ListView => 4, Binary => 4, Utf8 => 4, Map => 4, DenseUnion => 4, _ => 0
    }
}
// Only the logical prefix of each validated buffer belongs to this array.
// https://arrow.apache.org/docs/format/Columnar.html#buffer-alignment-and-padding
fn logical_column(batch: Batch&, source: const u8[:], field: Column) -> Column {
    var col = field;
    let kind = col.kind;
    if col.null_count == 0 || kind == Kind.Null { col.validity = Buffer {}; }
    else { col.validity.length = bitmap_bytes(col.length); }
    let width = offset_width(kind);
    let terminal = width != 0 && kind != Kind.DenseUnion && kind != Kind.ListView && kind != Kind.LargeListView;
    col.offsets.length = if terminal { (col.length + 1) * width } else { col.length * width };
    if kind == Kind.Bool { col.data.length = bitmap_bytes(col.length); }
    else if kind == Kind.Binary || kind == Kind.LargeBinary || kind == Kind.Utf8 || kind == Kind.LargeUtf8 {
        col.data.length = offset_at(view(batch, source, col.offsets), col.length, width == 8);
    } else { col.data.length = col.length * data_width(col); }
    return col;
}
fn same_bits(a: const u8[:], b: const u8[:], length: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let whole = length >> 3;
    let tail = length & 7;
    return same_bytes(a[..whole], b[..whole], ws) &&
           (tail == 0 || ((a[whole] ^ b[whole]) & ((1 as u8 << tail) - 1)) == 0);
}
// A slice inherits the backing buffers of the original view array. Preserve
// buffer indices, but keep only the prefix needed by live long descriptors.
// https://arrow.apache.org/docs/format/Columnar.html#variable-size-binary-view-layout
fn view_lengths(batch: Batch&, source: const u8[:], col: const Column&, start: i64,
                lengths: i64[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if col.buffer_count == 0 || col.length == col.null_count { return true; }
    let data = view(batch, source, col.data);
    let validity = view(batch, source, col.validity);
    for row in col.length {
        if !goose_wire_workspace::work(ws, 1, row as u64) { return false; }
        if !is_valid(validity, start + row) { continue; }
        let at = row * 16;
        let size = binary::u32le(data, at) as i64;
        if size <= 12 { continue; }
        let id = binary::u32le(data, at + 8) as i64;
        if id >= lengths.len {
            let extra = (id + 1 - lengths.len) as u64;
            if !goose_wire_workspace::work(ws, extra, 0) || !goose_wire_workspace::reserve_array(ws, extra, 8, 0) { return false; }
            lengths.resize(id + 1, 0);
        }
        lengths[id] = max(lengths[id], size + binary::u32le(data, at + 12));
    }
    return true;
}
fn copy_views(batch: Batch&, source: const u8[:], col: const Column&, start: i64, dst: Batch&,
              ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var lengths: i64[>..<] = [];
    defer assert(goose_wire_workspace::release_scratch(ws, lengths.len as u64 * 8, 0));
    if !view_lengths(batch, source, col, start, lengths, ws) { return false; }
    for length, i in lengths {
        if !goose_wire_workspace::work(ws, 1, 0) || !goose_wire_workspace::reserve_result(ws, storage_size(Buffer {}), 0) { return false; }
        let part = view(batch, source, batch.buffers[col.buffer_start + i]);
        let buffer, stored = store(dst, part[..length], ws);
        if !stored { return false; }
        dst.buffers.push(buffer);
    }
    return true;
}
// Compare physical values, including nested and variadic buffers. Callers
// check schema compatibility separately, including every reused descendant.
fn same_dictionary(batch: Batch&, source: const u8[:], index: i64, stop: i64,
                   other: Batch&, backing: const u8[:], reference: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    for i in 1..stop - index {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        let a = logical_column(batch, source, batch.columns[index + i]);
        let b = logical_column(other, backing, other.columns[reference + i]);
        if a.kind != b.kind || a.length != b.length || a.null_count != b.null_count { return false; }
        if a.null_count != 0 && a.kind != Kind.Null && !same_bits(view(batch, source, a.validity), view(other, backing, b.validity), a.length, ws) { return false; }
        let ad = view(batch, source, a.data);
        let bd = view(other, backing, b.data);
        let equal = if a.kind == Kind.Bool { same_bits(ad, bd, a.length, ws) } else { same_bytes(ad, bd, ws) };
        if !equal || !same_bytes(view(batch, source, a.offsets), view(other, backing, b.offsets), ws) { return false; }
        if a.kind != Kind.BinaryView && a.kind != Kind.Utf8View { continue; }
        // Equal validated descriptors and validity imply equal live extents.
        var lengths: i64[>..<] = [];
        defer assert(goose_wire_workspace::release_scratch(ws, lengths.len as u64 * 8, 0));
        if !view_lengths(batch, source, a, 0, lengths, ws) { return false; }
        for length, j in lengths {
            if !goose_wire_workspace::work(ws, 1, 0) || !same_bytes(view(batch, source, batch.buffers[a.buffer_start + j])[..length],
                view(other, backing, other.buffers[b.buffer_start + j])[..length], ws) { return false; }
        }
    }
    return true;
}
// A list may reference only an interior range of its child. Propagate that
// range down the preorder tree without constructing intermediate batches.
// Length -1 denotes a complete array. Run ends also need the logical range
// whose first and last physical runs are being clipped.
struct RowRange { start: i64 = 0, length: i64 = -1, run_start: i64 = 0, run_length: i64 = -1 }
struct JoinRange { parent: i64 = -1, a: RowRange = RowRange {}, b: RowRange = RowRange {} }
fn run_index(data: const u8[:], width: i64, length: i64, row: i64) -> i64 {
    var lo = 0;
    var hi = length;
    while lo < hi {
        let mid = lo + (hi - lo) / 2;
        if integer_at(data, mid, width) <= row as u64 { lo = mid + 1; }
        else { hi = mid; }
    }
    return lo;
}
fn child_rows(batch: Batch&, source: const u8[:], index: i64, rows: RowRange,
              ws: goose_wire_workspace::DecodeWorkspace&) -> RowRange, bool {
    let col = batch.columns[index];
    let k = col.kind;
    let full = RowRange {};
    let length = if rows.length < 0 { col.length } else { rows.length };
    let end = rows.start + length;
    if k == Kind.List || k == Kind.LargeList || k == Kind.Map {
        let offsets = view(batch, source, col.offsets);
        let first = offset_at(offsets, rows.start, k == Kind.LargeList);
        let last = offset_at(offsets, end, k == Kind.LargeList);
        return RowRange { first, last - first }, true;
    }
    if k == Kind.ListView || k == Kind.LargeListView {
        let offsets = view(batch, source, col.offsets);
        let sizes = view(batch, source, col.data);
        let large = k == Kind.LargeListView;
        var first = batch.columns[index + 1].length;
        var last = 0;
        for row in rows.start..end {
            if !goose_wire_workspace::work(ws, 1, row as u64) { return full, false; }
            let size = offset_at(sizes, row, large);
            if size == 0 { continue; }
            let at = offset_at(offsets, row, large);
            first = min(first, at);
            last = max(last, at + size);
        }
        if last == 0 { return RowRange { 0, 0 }, true; }
        return RowRange { first, last - first }, true;
    }
    if rows.length < 0 { return full, true; }
    if k == Kind.Struct || k == Kind.SparseUnion { return RowRange { rows.start, length }, true; }
    if k == Kind.FixedList { return RowRange { rows.start * col.width, length * col.width }, true; }
    if k == Kind.RunEndEncoded {
        let runs = batch.columns[index + 1];
        let data = view(batch, source, runs.data);
        let width = fixed_width(runs.kind);
        let first = run_index(data, width, runs.length, rows.start);
        let last = if length == 0 { first } else { run_index(data, width, runs.length, end - 1) + 1 };
        return RowRange { first, last - first, rows.start, length }, true;
    }
    // A dictionary or dense union still addresses its original child arrays.
    return full, true;
}
fn slice_column(batch: Batch&, source: const u8[:], index: i64, rows: RowRange,
                ws: goose_wire_workspace::DecodeWorkspace&) -> Column, bool {
    var col = batch.columns[index];
    if rows.length < 0 { return col, true; }
    if col.kind == Kind.Null { col.null_count = rows.length; }
    else if col.null_count != 0 {
        let valid = count_valid(view(batch, source, col.validity), rows.start, rows.length, ws);
        if valid < 0 { return col, false; }
        col.null_count = rows.length - valid;
    }
    col.length = rows.length;
    let skip = rows.start * data_width(col);
    let offset_skip = rows.start * offset_width(col.kind);
    col.data.offset += skip;
    col.data.length -= skip;
    col.offsets.offset += offset_skip;
    col.offsets.length -= offset_skip;
    return col, true;
}
// Equal dictionaries keep their original codes, even when a second copy
// of the values would overflow the index type. Materialize the value subtree
// once so no input buffer (including a view's side buffers) escapes.
fn join_columns(left: Batch&, ls: const u8[:], right: Batch&, rs: const u8[:], dst: Batch&,
                ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var shared_until = 0;
    var stack: JoinRange[>..<] = [];
    defer assert(goose_wire_workspace::release_scratch(ws, stack.len as u64 * storage_size(JoinRange {}), 0));
    for index in left.columns.len {
        if !goose_wire_workspace::work(ws, 1, index as u64) { return false; }
        let a = left.columns[index];
        let b = right.columns[index];
        if !same_field(left, ls, a, right, rs, b, ws) { return invalid(ws, index, "incompatible batch columns"); }
        let copy_only = index < shared_until;
        if !copy_only && a.kind == Kind.Dictionary {
            var stop = index + 1;
            while stop < left.columns.len && left.columns[stop].parent >= index {
                if !goose_wire_workspace::work(ws, 1, index as u64) { return false; }
                stop++;
            }
            if same_dictionary(left, ls, index, stop, right, rs, index, ws) { shared_until = stop; }
            else if ws.error.category != goose_wire_error::Category.None { return false; }
            else if a.sorted && left.columns[index + 1].length != 0 && right.columns[index + 1].length != 0 {
                return invalid(ws, index, "cannot preserve ordering across different dictionaries");
            }
        }
        while stack.len != 0 && stack[stack.len - 1].parent > a.parent {
            stack.pop();
            assert(goose_wire_workspace::release_scratch(ws, storage_size(JoinRange {}), 0));
        }
        var rows = JoinRange {};
        if stack.len != 0 && stack[stack.len - 1].parent == a.parent { rows = stack[stack.len - 1]; }
        var children = JoinRange { index };
        if !copy_only && index + 1 < left.columns.len && left.columns[index + 1].parent == index {
            let l, lok = child_rows(left, ls, index, rows.a, ws);
            if !lok { return false; }
            let r, rok = child_rows(right, rs, index, rows.b, ws);
            if !rok { return false; }
            children = JoinRange { index, l, r };
            if l.length >= 0 && (l.run_length >= 0 || l.length != left.columns[index + 1].length || r.length != right.columns[index + 1].length) {
                if !goose_wire_workspace::reserve(ws, storage_size(children), 0) { return false; }
                stack.push(children);
            }
        }
        if !join_column(left, ls, right, rs, dst, index, copy_only, index < shared_until, ws, rows, children) { return false; }
    }
    return true;
}
fn join_column(left: Batch&, ls: const u8[:], right: Batch&, rs: const u8[:], dst: Batch&, index: i64,
               copy_only: bool, shared: bool, ws: goose_wire_workspace::DecodeWorkspace&,
               rows: JoinRange = JoinRange {}, children: JoinRange = JoinRange {}) -> bool {
    let left_col, lok = slice_column(left, ls, index, rows.a, ws);
    if !lok { return false; }
    let b, rok = slice_column(right, rs, index, rows.b, ws);
    if !rok { return false; }
    let a = if copy_only { logical_column(left, ls, left_col) } else { left_col };
    let k = a.kind;
    if !copy_only && a.length > 0x7FFFFFFFFFFFFFFF - b.length { return invalid(ws, index, "combined column length overflows"); }
    var col = a;
    if !copy_only { col.length += b.length; col.null_count += b.null_count; }
    if !goose_wire_workspace::admit_extent(ws, 0, col.length as u64, ws.limits.elements, index as u64, "combined column exceeds budget") { return false; }
    let name, named = store(dst, view(left, ls, a.name), ws);
    if !named { return false; }
    col.name = name;
    let zone, zoned = store(dst, view(left, ls, a.timezone), ws);
    if !zoned { return false; }
    col.timezone = zone;
    if copy_only {
        let validity, valid = store(dst, view(left, ls, a.validity), ws);
        if !valid { return false; }
        let data, copied = store(dst, view(left, ls, a.data), ws);
        if !copied { return false; }
        let offsets, stored = store(dst, view(left, ls, a.offsets), ws);
        if !stored { return false; }
        col.validity = validity;
        col.data = data;
        col.offsets = offsets;
        col.buffer_start = dst.buffers.len;
        if (k == Kind.BinaryView || k == Kind.Utf8View) && !copy_views(left, ls, a, 0, dst, ws) { return false; }
        col.buffer_count = dst.buffers.len - col.buffer_start;
        return add(dst, col, ws);
    }
    col.validity = Buffer {};
    col.data = Buffer {};
    col.offsets = Buffer {};
    col.buffer_start = dst.buffers.len;
    col.buffer_count = 0;
    let av = view(left, ls, a.validity);
    let bv = view(right, rs, b.validity);
    if col.null_count > 0 && k != Kind.Null {
        let validity, valid = join_bits(dst, av, a.length, bv, b.length, ws, rows.a.start, rows.b.start);
        if !valid { return false; }
        col.validity = validity;
    }
    let ad = view(left, ls, a.data);
    let bd = view(right, rs, b.data);
    let ao = view(left, ls, a.offsets);
    let bo = view(right, rs, b.offsets);
    let bytes = k == Kind.Binary || k == Kind.LargeBinary || k == Kind.Utf8 || k == Kind.LargeUtf8;
    let lists = k == Kind.List || k == Kind.LargeList || k == Kind.Map;
    let views = k == Kind.ListView || k == Kind.LargeListView;
    let large = k == Kind.LargeBinary || k == Kind.LargeUtf8 || k == Kind.LargeList || k == Kind.LargeListView;
    let run_ends = a.parent >= 0 && index == a.parent + 1 && left.columns[a.parent].kind == Kind.RunEndEncoded;
    if k == Kind.Bool {
        let data, ok = join_bits(dst, ad, a.length, bd, b.length, ws, rows.a.start, rows.b.start);
        if !ok { return false; }
        col.data = data;
    } else if bytes || lists || views {
        let width = if large { 8 } else { 4 };
        let n = if views { col.length } else { col.length + 1 };
        let offsets, ok = allocate(dst, n, width, ws);
        if !ok { return false; }
        col.offsets = offsets;
        var base = 0;
        var a0 = 0;
        var b0 = 0;
        if bytes {
            a0 = offset_at(ao, 0, large);
            b0 = offset_at(bo, 0, large);
            let a1 = offset_at(ao, a.length, large);
            let b1 = offset_at(bo, b.length, large);
            let data, copied = join_bytes(dst, ad[a0..a1], bd[b0..b1], ws);
            if !copied { return false; }
            col.data = data;
            base = a1 - a0;
        } else {
            a0 = children.a.start;
            b0 = children.b.start;
            base = if children.a.length < 0 { left.columns[index + 1].length } else { children.a.length };
            let right_length = if children.b.length < 0 { right.columns[index + 1].length } else { children.b.length };
            if base > 0x7FFFFFFFFFFFFFFF - right_length {
                return invalid(ws, index, "combined list child length overflows");
            }
            if views {
                let sizes, copied = join_bytes(dst, ad[..a.length * width], bd[..b.length * width], ws);
                if !copied { return false; }
                col.data = sizes;
            }
        }
        for row in n {
            if !goose_wire_workspace::work(ws, 1, row as u64) { return false; }
            if views && offset_at(view(dst, "", col.data), row, large) == 0 { continue; }
            let value = if row < a.length { offset_at(ao, row, large) - a0 }
                else { base + (offset_at(bo, row - a.length, large) - b0) };
            if !put_uint(dst, offsets.offset + row * width, width, value as u64, ws) { return false; }
        }
    } else if k == Kind.BinaryView || k == Kind.Utf8View {
        let data, ok = join_bytes(dst, ad[..a.length * 16], bd[..b.length * 16], ws);
        if !ok { return false; }
        col.data = data;
        if !copy_views(left, ls, a, rows.a.start, dst, ws) { return false; }
        let shift = dst.buffers.len - col.buffer_start;
        if !copy_views(right, rs, b, rows.b.start, dst, ws) { return false; }
        col.buffer_count = dst.buffers.len - col.buffer_start;
        if shift != 0 && col.buffer_count != shift {
            for row in b.length {
                if !goose_wire_workspace::work(ws, 1, row as u64) { return false; }
                if is_valid(bv, rows.b.start + row) && binary::u32le(bd, row * 16) > 12 &&
                   !put_uint(dst, data.offset + (a.length + row) * 16 + 8, 4, shift as u64 + binary::u32le(bd, row * 16 + 8), ws) { return false; }
            }
        }
    } else if k == Kind.SparseUnion || k == Kind.DenseUnion {
        let data, ok = join_bytes(dst, ad[..a.length], bd[..b.length], ws);
        if !ok { return false; }
        col.data = data;
        if k == Kind.DenseUnion {
            let offsets, copied = join_bytes(dst, ao[..a.length * 4], bo[..b.length * 4], ws);
            if !copied { return false; }
            col.offsets = offsets;
            var shifts: u64[256] = [0; 256];
            var ordinal = 0;
            for field in left.columns[index + 1..] {
                if !goose_wire_workspace::work(ws, 1, index as u64) { return false; }
                if field.parent < index { break; }
                if field.parent == index {
                    shifts[if field.type_id < 0 { ordinal } else { field.type_id as i64 }] = field.length as u64;
                    ordinal++;
                }
            }
            for row in b.length {
                if !goose_wire_workspace::work(ws, 1, row as u64) ||
                   !put_uint(dst, offsets.offset + (a.length + row) * 4, 4, shifts[bd[row]] + binary::u32le(bo, row * 4), ws) { return false; }
            }
        }
    } else if run_ends && rows.a.run_length >= 0 {
        let width = fixed_width(k);
        let data, ok = allocate(dst, col.length, width, ws);
        if !ok { return false; }
        col.data = data;
        for row in col.length {
            if !goose_wire_workspace::work(ws, 1, row as u64) { return false; }
            let range = if row < a.length { rows.a } else { rows.b };
            let end = if row < a.length { integer_at(ad, row, width) } else { integer_at(bd, row - a.length, width) };
            let clipped = min(end as i64 - range.run_start, range.run_length);
            let base = if row < a.length { 0 } else { rows.a.run_length };
            if !put_uint(dst, data.offset + row * width, width, (base + clipped) as u64, ws) { return false; }
        }
    } else if k != Kind.Struct && k != Kind.Null && k != Kind.RunEndEncoded && k != Kind.FixedList {
        let width = data_width(a);
        let data, ok = join_bytes(dst, ad[..a.length * width], bd[..b.length * width], ws);
        if !ok { return false; }
        col.data = data;
        if run_ends || k == Kind.Dictionary && !shared {
            let base = if run_ends { left.columns[a.parent].length } else { left.columns[index + 1].length };
            for row in b.length {
                if !goose_wire_workspace::work(ws, 1, row as u64) { return false; }
                if is_valid(bv, rows.b.start + row) && !put_uint(dst, data.offset + (a.length + row) * width, width, base as u64 + integer_at(bd, row, width), ws) { return false; }
            }
        }
    }
    return add(dst, col, ws);
}
fn concat(left: Batch&, left_source: const u8[:], right: Batch&, right_source: const u8[:],
          result: Batch&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if result.rows != 0 || result.columns.len != 0 || result.bytes.len != 0 || result.metadata.len != 0 || result.buffers.len != 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "concatenation requires an empty destination");
    }
    if !validate(left, left_source, ws) || !validate(right, right_source, ws) { return false; }
    if left.columns.len != right.columns.len || left.metadata.len != right.metadata.len ||
       left.rows > 0x7FFFFFFFFFFFFFFF - right.rows { return invalid(ws, 0, "incompatible batch dimensions"); }
    let initial = ws.accounting.result_bytes;
    var committed = false;
    defer {
        if !committed {
            clear(result);
            goose_wire_workspace::release_result(ws, ws.accounting.result_bytes - initial, 0);
        }
    }
    result.rows = left.rows + right.rows;
    if !join_columns(left, left_source, right, right_source, result, ws) { return false; }
    for item, index in left.metadata {
        let other = right.metadata[index];
        let key = view(left, left_source, item.key);
        let value = view(left, left_source, item.value);
        if item.column != other.column || !same_bytes(key, view(right, right_source, other.key), ws) ||
           !same_bytes(value, view(right, right_source, other.value), ws) {
            return invalid(ws, index, "batch metadata differs");
        }
        let k, saved = store(result, key, ws);
        if !saved { return false; }
        let v, copied = store(result, value, ws);
        if !copied || !goose_wire_workspace::reserve_result(ws, storage_size(item), 0) { return false; }
        result.metadata.push(Metadata { item.column, k, v });
    }
    committed = validate(result, "", ws);
    return committed;
}
