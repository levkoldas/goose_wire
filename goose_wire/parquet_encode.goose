namespace goose_wire_parquet;
namespace c = goose_wire_columnar;
namespace t = goose_wire_thrift;
namespace w = goose_wire_workspace;
import std;
import binary;
import columnar;
import workspace;
import thrift_protocol;
import deflate;
import parquet_metadata;
import parquet_schema;
import parquet_encoding;
import parquet_page;

// Dremel shredding in column order. Each stack frame iterates one array
// range; repeated fields resume at their own repetition depth. Null/empty
// containers emit one level pair and never visit masked children.
// https://parquet.apache.org/docs/file-format/nestedencoding/
struct Range {
    column: i64 = 0, at: i64 = 0, end: i64 = 0, definition: i64 = 0,
    repetition: i64 = 0, depth: i64 = 0
}
root struct Stream {
    defs: u32[>..<] = [], reps: u32[>..<] = [], rows: i64[>..<] = [],
    count: i64 = 0
}
fn shred(batch: c::Batch&, source: const u8[:], s: const Field&, start: i64, end: i64, stream: Stream&, ws: w::DecodeWorkspace&) -> bool {
    var path: Range[>..<] = [];
    var column = s.column;
    while column >= 0 {
        let frame = Range { column: column };
        if !w::reserve(ws, storage_size(frame), 0) { return false; }
        path.push(frame); column = batch.columns[column].parent;
    }
    var level = path.len - 1;
    path[level].at = start; path[level].end = end;
    while level < path.len {
        let frame .= path[level];
        if frame.at == frame.end { level++; continue; }
        if !w::work(ws, 1, frame.at as u64) { return false; }
        let row = frame.at; frame.at++;
        let col .= batch.columns[frame.column];
        var valid = col.kind != c::Kind.Null && c::is_valid(c::view(batch, source, col.validity), row);
        var value_row = row;
        if col.kind == c::Kind.Dictionary && valid {
            let values .= batch.columns[frame.column + 1];
            value_row = c::integer_at(c::view(batch, source, col.data), row, c::fixed_width(col.index_kind)) as i64;
            valid = values.kind != c::Kind.Null && c::is_valid(c::view(batch, source, values.validity), value_row);
            if !valid && s.repetition == 0 { return invalid(ws, row, "null dictionary value for required Parquet key"); }
        }
        var def = frame.definition;
        let rep = frame.repetition;
        frame.repetition = frame.depth;
        if valid {
            if col.nullable || (col.kind == c::Kind.Dictionary && s.repetition == 1) { def++; }
            if level > 0 {
                let child .= path[level - 1];
                child.at = row; child.end = row + 1; child.depth = frame.depth;
                child.repetition = rep; child.definition = def;
                if is_list(col.kind) {
                    child.depth++; child.definition++;
                    if col.kind == c::Kind.FixedList { child.at = row * col.width; child.end = child.at + col.width; }
                    else {
                        let offsets = c::view(batch, source, col.offsets);
                        let large = col.kind == c::Kind.LargeList || col.kind == c::Kind.LargeListView;
                        child.at = c::offset_at(offsets, row, large);
                        if col.kind == c::Kind.ListView || col.kind == c::Kind.LargeListView {
                            child.end = child.at + c::offset_at(c::view(batch, source, col.data), row, large);
                        } else { child.end = c::offset_at(offsets, row + 1, large); }
                    }
                }
                if child.at < child.end { level--; continue; }
            }
        }
        let size = (if s.definition > 0 { 4 } else { 0 }) + (if s.repetition_depth > 0 { 4 } else { 0 }) + (if def == s.definition { 8 } else { 0 });
        if !w::admit_extent(ws, stream.count as u64, 1, min(ws.limits.elements, 0x7FFFFFFF), 0, "Parquet leaf value limit") ||
           !w::reserve(ws, size as u64, 0) { return false; }
        if s.definition > 0 { stream.defs.push(def as u32); }
        if s.repetition_depth > 0 { stream.reps.push(rep as u32); }
        if def == s.definition { stream.rows.push(value_row); }
        stream.count++;
    }
    return true;
}
// Return the PLAIN physical bytes without a BYTE_ARRAY length. Only values
// requiring conversion use the caller's inline buffer; all others are views.
fn physical(batch: c::Batch&, source: const u8[:], col: const c::Column&, row: i64, tmp: u8[:], ws: w::DecodeWorkspace&) -> const u8[:], bool {
    let k = col.kind;
    let data = c::view(batch, source, col.data);
    if k == c::Kind.Bool { tmp[0] = if c::bit(data, row) { 1 } else { 0 }; return tmp[..1], true; }
    if k == c::Kind.Utf8View || k == c::Kind.BinaryView {
        let at = row * 16;
        let n = binary::u32le(data, at) as i64;
        if !w::admit_extent(ws, 0, n as u64, ws.limits.string_bytes, at as u64, "Parquet byte array limit") { return "", false; }
        if n <= 12 { return data[at + 4..at + 4 + n], true; }
        let buffer = batch.buffers[col.buffer_start + binary::u32le(data, at + 8)];
        let offset = binary::u32le(data, at + 12) as i64;
        return c::view(batch, source, buffer)[offset..offset + n], true;
    }
    if is_bytes(k) {
        let offsets = c::view(batch, source, col.offsets);
        let large = k == c::Kind.LargeBinary || k == c::Kind.LargeUtf8;
        let start = c::offset_at(offsets, row, large);
        let end = c::offset_at(offsets, row + 1, large);
        return data[start..end], w::admit_extent(ws, 0, (end - start) as u64, min(ws.limits.string_bytes, 0x7FFFFFFF), 0, "Parquet byte array limit");
    }
    let width = if k == c::Kind.FixedBinary { col.width } else { c::fixed_width(k) };
    let bytes = data[row * width..row * width + width];
    if k == c::Kind.I8 || k == c::Kind.I16 || k == c::Kind.U8 || k == c::Kind.U16 {
        let sign = (k == c::Kind.I8 || k == c::Kind.I16) && bytes[width - 1] & 128 != 0;
        for i in 4 { tmp[i] = if i < width { bytes[i] } else if sign { 255 } else { 0 }; }
        return tmp[..4], true;
    }
    if k == c::Kind.Decimal128 || k == c::Kind.Decimal256 {
        for i in width { tmp[i] = bytes[width - i - 1]; }
        return tmp[..width], true;
    }
    if k == c::Kind.Date64 {
        let ms = binary::u64le(bytes, 0) as! i64;
        let days = ms / 86400000;
        if ms % 86400000 != 0 || !t::fits(t::I32, days) { return "", invalid(ws, row, "Date64 is not an exact Parquet date"); }
        set32(tmp, 0, days); return tmp[..4], true;
    }
    if col.unit == c::TimeUnit.Second && (k == c::Kind.Time32 || k == c::Kind.Timestamp) {
        let seconds = signed_word(c::integer_at(bytes, 0, width), width * 8);
        let bound = if width == 4 { 2147483 } else { 9223372036854775 };
        if seconds < -bound || seconds > bound { return "", invalid(ws, row, "Parquet millisecond conversion overflow"); }
        let scaled = (seconds * 1000) as! u64;
        for i in width { tmp[i] = (scaled >> (8 * i)) as! u8; }
        return tmp[..width], true;
    }
    return bytes, true;
}
fn float_kind(k: c::Kind) -> bool { k == c::Kind.F16 || k == c::Kind.F32 || k == c::Kind.F64 }
fn unsigned_kind(k: c::Kind) -> bool { k == c::Kind.U8 || k == c::Kind.U16 || k == c::Kind.U32 || k == c::Kind.U64 || k == c::Kind.Bool }
fn ordered(k: c::Kind, bytes: const u8[:]) -> u64 {
    let word = c::integer_at(bytes, 0, bytes.len);
    if unsigned_kind(k) { return word; }
    let sign = 1 as u64 << (8 * bytes.len - 1);
    if float_kind(k) && word & sign != 0 { return word ^ low_mask(8 * bytes.len); }
    return word ^ sign;
}
fn compare(k: c::Kind, a: const u8[:], b: const u8[:], ws: w::DecodeWorkspace&) -> i64, bool {
    if k == c::Kind.FixedBinary || is_bytes(k) || k == c::Kind.Decimal128 || k == c::Kind.Decimal256 {
        if is_decimal(k) && ((a[0] ^ b[0]) & 128) != 0 { return if a[0] >= 128 { -1 } else { 1 }, true; }
        let n = min(a.len, b.len);
        var i = 0;
        while i < n {
            let size = min(256, n - i);
            if !w::work(ws, size as u64, 0) { return 0, false; }
            for j in i..i + size { if a[j] != b[j] { return a[j] as i64 - b[j], true; } }
            i += size;
        }
        return a.len - b.len, true;
    }
    let left = ordered(k, a); let right = ordered(k, b);
    return if left < right { -1 } else if left > right { 1 } else { 0 }, true;
}
fn statistics(batch: c::Batch&, source: const u8[:], col: const c::Column&, rows: const i64[:], count: i64,
              chunk: Chunk&, ws: w::DecodeWorkspace&, contiguous_start: i64 = -1) -> bool {
    let present = if contiguous_start < 0 { rows.len } else { count };
    chunk.statistics.nulls = count - present;
    if float_kind(col.kind) { chunk.statistics.nans = 0; }
    for i in present {
        let row = if contiguous_start < 0 { rows[i] } else { contiguous_start + i };
        if !w::work(ws, 1, row as u64) { return false; }
        var tmp: u8[32] = [0; 32];
        let bytes, ok = physical(batch, source, col, row, tmp, ws);
        if !ok { return false; }
        if is_nan(col.kind, bytes) { chunk.statistics.nans++; continue; }
        if chunk.min_row < 0 { chunk.min_row = row; chunk.max_row = row; continue; }
        var other: u8[32] = [0; 32];
        let lower, lo_ok = physical(batch, source, col, chunk.min_row, other, ws);
        if !lo_ok { return false; }
        let lo, valid = compare(col.kind, bytes, lower, ws);
        if !valid { return false; }
        if lo < 0 { chunk.min_row = row; continue; }
        if lo == 0 { continue; }
        if chunk.min_row == chunk.max_row { chunk.max_row = row; continue; }
        let upper, hi_ok = physical(batch, source, col, chunk.max_row, other, ws);
        if !hi_ok { return false; }
        let hi, good = compare(col.kind, bytes, upper, ws);
        if !good { return false; }
        if hi > 0 { chunk.max_row = row; }
    }
    return true;
}
root struct Dictionary {
    entries: i64[>..<] = [], indices: u32[>..<] = []
}
// A bounded open-addressed table stores indices, not copies of values. The
// dictionary's order is deterministic (first occurrence); collisions require
// a full, work-charged comparison. Abandon before emitting a dictionary page
// when the hard byte cap would be exceeded.
fn build_dictionary(batch: c::Batch&, source: const u8[:], col: const c::Column&, rows: const i64[:], dict: Dictionary&,
                    width: i64, options: Options, ws: w::DecodeWorkspace&) -> bool, bool {
    if rows.len == 0 || options.dictionary_limit == 0 { return false, true; }
    var capacity = 8;
    // Never size the hash table for more entries than the byte cap can hold.
    let stride = if is_bytes(col.kind) { 4 } else { width };
    let entries = min(rows.len, options.dictionary_limit / stride);
    if entries == 0 { return false, true; }
    while capacity < entries * 2 { capacity *= 2; }
    var table: u32[>..<] = [];
    if !w::reserve_array(ws, (capacity + rows.len) as u64, 4, 0) { return false, false; }
    table.resize(capacity, 0);
    var size = 0;
    for row in rows {
        var tmp: u8[32] = [0; 32];
        let bytes, ok = physical(batch, source, col, row, tmp, ws);
        if !ok { return false, false; }
        let hash, valid = goose_wire_deflate::checked_crc32(bytes, ws);
        if !valid { return false, false; }
        var slot: i64 = hash;
        slot &= capacity - 1;
        loop {
            if !w::work(ws, 1, 0) { return false, false; }
            if table[slot] == 0 {
                size += bytes.len + (if is_bytes(col.kind) { 4 } else { 0 });
                if size > options.dictionary_limit { return false, true; }
                if !w::reserve(ws, 8, 0) { return false, false; }
                dict.entries.push(row); table[slot] = dict.entries.len as u32;
                break;
            }
            var other: u8[32] = [0; 32];
            let test, good = physical(batch, source, col, dict.entries[table[slot] - 1], other, ws);
            if !good { return false, false; }
            let cmp, compared = compare(col.kind, bytes, test, ws);
            if !compared { return false, false; }
            if cmp == 0 { break; }
            slot = (slot + 1) & (capacity - 1);
        }
        dict.indices.push(table[slot] - 1);
    }
    if !w::release_scratch(ws, capacity as u64 * 4, 0) { return false, false; }
    return options.encoding == Encoding.Dictionary || dict.entries.len * 2 <= rows.len, true;
}
fn encode_plain(batch: c::Batch&, source: const u8[:], col: const c::Column&, rows: const i64[:], out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    if col.kind == c::Kind.Bool {
        let data = c::view(batch, source, col.data);
        let n = c::bitmap_bytes(rows.len);
        if !scratch(out, n, ws) { return false; }
        let at = out.len; out.resize(at + n, 0);
        for row, i in rows {
            if c::bit(data, row) { out[at + (i >> 3)] |= 1 as u8 << (i & 7); }
            if i & 255 == 255 && !w::cancellation_probe(ws, 256, i as u64) { return false; }
        }
        return true;
    }
    for row in rows {
        var tmp: u8[32] = [0; 32];
        let bytes, ok = physical(batch, source, col, row, tmp, ws);
        if !ok || (is_bytes(col.kind) && !little(out, bytes.len as u64, 4, ws)) || !append(out, bytes, ws) { return false; }
    }
    return true;
}
fn encode_delta_bytes(batch: c::Batch&, source: const u8[:], col: const c::Column&, rows: const i64[:], prefix: bool, out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    var prefixes: i64[>..<] = [];
    var sizes: i64[>..<] = [];
    if !w::reserve_array(ws, rows.len as u64, if prefix { 16 } else { 8 }, 0) { return false; }
    for row, i in rows {
        if !w::work(ws, 1, 0) { return false; }
        var tmp: u8[32] = [0; 32];
        let bytes, ok = physical(batch, source, col, row, tmp, ws);
        if !ok { return false; }
        var n = 0;
        if prefix {
            if i > 0 {
                var previous: u8[32] = [0; 32];
                let prev, good = physical(batch, source, col, rows[i - 1], previous, ws);
                if !good { return false; }
                let common = min(prev.len, bytes.len);
                while n < common && prev[n] == bytes[n] {
                    n++;
                    if n & 255 == 0 && !w::cancellation_probe(ws, 256, n as u64) { return false; }
                }
                if !w::work(ws, n as u64, 0) { return false; }
            }
            prefixes.push(n);
        }
        sizes.push(bytes.len - n);
    }
    if (prefix && !write_delta(out, prefixes, 32, ws)) || !write_delta(out, sizes, 32, ws) { return false; }
    for row, i in rows {
        var tmp: u8[32] = [0; 32];
        let bytes, ok = physical(batch, source, col, row, tmp, ws);
        if !ok || !append(out, bytes[bytes.len - sizes[i]..], ws) { return false; }
    }
    return true;
}
fn encode_values(batch: c::Batch&, source: const u8[:], s: const Field&, rows: const i64[:], first: i64, dictionary: Dictionary&,
                 encoding: i64, out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    let col .= batch.columns[value_id(batch, s)];
    let width = physical_width(s);
    if encoding == 8 {
        let bits = max(1, bit_width((dictionary.entries.len - 1) as u64));
        return little(out, bits as u64, 1, ws) && write_hybrid(out, dictionary.indices[first..first + rows.len], bits, false, ws);
    }
    if encoding == 3 {
        let data = c::view(batch, source, col.data);
        var bits: u32[>..<] = [];
        if !w::reserve_array(ws, rows.len as u64, 4, 0) { return false; }
        for row, i in rows {
            bits.push(if c::bit(data, row) { 1 } else { 0 });
            if i & 255 == 255 && !w::cancellation_probe(ws, 256, i as u64) { return false; }
        }
        return write_hybrid(out, bits, 1, true, ws);
    }
    if encoding == 6 || encoding == 7 { return encode_delta_bytes(batch, source, col, rows, encoding == 7, out, ws); }
    if encoding == 5 || encoding == 9 {
        var values: i64[>..<] = [];
        let start = out.len;
        if encoding == 5 {
            if !w::reserve_array(ws, rows.len as u64, 8, 0) { return false; }
        } else {
            if !scratch(out, rows.len * width, ws) { return false; }
            out.resize(start + rows.len * width, 0);
        }
        for row, i in rows {
            if !w::work(ws, 1, 0) { return false; }
            var tmp: u8[32] = [0; 32];
            let bytes, ok = physical(batch, source, col, row, tmp, ws);
            if !ok { return false; }
            if encoding == 5 { values.push(signed_word(c::integer_at(bytes, 0, width), width * 8)); }
            else {
                for j in width {
                    out[start + j * rows.len + i] = bytes[j];
                    if j & 255 == 255 && !w::cancellation_probe(ws, 256, j as u64) { return false; }
                }
            }
        }
        return encoding == 9 || write_delta(out, values, width * 8, ws);
    }
    return encode_plain(batch, source, col, rows, out, ws);
}
fn page_encoding(physical_type: i64, mode: Encoding) -> i64 {
    if physical_type == 0 && (mode == Encoding.Rle || mode == Encoding.Auto) { return 3; }
    if mode == Encoding.Delta || mode == Encoding.Auto {
        if physical_type == 1 || physical_type == 2 { return 5; }
        if physical_type == 6 || physical_type == 7 { return 7; }
    }
    if mode == Encoding.DeltaLength && physical_type == 6 { return 6; }
    if (mode == Encoding.ByteStreamSplit || mode == Encoding.Auto) && physical_type != 0 && physical_type != 6 { return 9; }
    return 0;
}
struct WrittenPage {
    offset: i64 = 0, size: i64 = 0, first_row: i64 = 0,
    nulls: i64 = 0, nans: i64 = -1, all_null: bool = false,
    min_row: i64 = -1, max_row: i64 = -1
}
// Indexed pages have already visited every physical value. Fold their
// bounds into the chunk rather than re-reading and comparing the column.
fn merge_page_bounds(batch: c::Batch&, source: const u8[:], col: const c::Column&, chunk: Chunk&,
                     page: const WrittenPage&, ws: w::DecodeWorkspace&) -> bool {
    if page.nans >= 0 { chunk.statistics.nans = max(0, chunk.statistics.nans) + page.nans; }
    if page.min_row < 0 { return true; }
    if chunk.min_row < 0 {
        chunk.min_row = page.min_row; chunk.max_row = page.max_row;
        return true;
    }
    for upper in [false, true] {
        let row = if upper { page.max_row } else { page.min_row };
        let bound = if upper { chunk.max_row } else { chunk.min_row };
        var a: u8[32] = [0; 32];
        var b: u8[32] = [0; 32];
        let value, ok = physical(batch, source, col, row, a, ws);
        if !ok { return false; }
        let prior, valid = physical(batch, source, col, bound, b, ws);
        if !valid { return false; }
        let cmp, good = compare(col.kind, value, prior, ws);
        if !good { return false; }
        if upper && cmp > 0 { chunk.max_row = row; }
        if !upper && cmp < 0 { chunk.min_row = row; }
    }
    return true;
}
fn encode_chunk(batch: c::Batch&, source: const u8[:], out: u8[>..<]&, ws: w::DecodeWorkspace&, s: const Field&,
                chunk: Chunk&, pages: WrittenPage[>..<]&, start: i64, end: i64, base: i64, options: Options) -> bool {

    let col .= batch.columns[value_id(batch, s)];
    var stream = Stream {};
    let width = physical_width(s);
    let direct = s.definition == 0 && options.encoding == Encoding.Plain && batch.columns[s.column].kind != c::Kind.Dictionary && direct_layout(col, width);
    if direct { stream.count = end - start; }
    else if !shred(batch, source, s, start, end, stream, ws) { return false; }
    chunk.physical = s.physical; chunk.codec = codec_id(options.compression); chunk.values = stream.count;
    if options.statistics {
        if options.page_index {
            chunk.statistics.nulls = if direct { 0 } else { stream.count - stream.rows.len };
        } else if !statistics(batch, source, col, stream.rows, stream.count, chunk, ws, if direct { start } else { -1 }) { return false; }
    }
    if s.definition != 0 { chunk.encodings |= 8; }
    var encoding = page_encoding(s.physical, options.encoding);
    var dict = Dictionary {};
    if s.physical != 0 && (options.encoding == Encoding.Dictionary || options.encoding == Encoding.Auto) {
        let saved = w::mark(ws);
        let use_dict, ok = build_dictionary(batch, source, col, stream.rows, dict, width, options, ws);
        if !ok { return false; }
        if use_dict {
            encoding = 8;
            chunk.dictionary_offset = out.len - base;
            var page = Page { kind: 2, count: dict.entries.len };
            let mark = w::mark(ws);
            var data: u8[>..<] = [];
            if !encode_plain(batch, source, col, dict.entries, data, ws) || !write_page(out, ws, chunk, page, data, options.checksum) || !w::restore(ws, mark) { return false; }
        } else {
            dict.entries.resize(0, 0); dict.indices.resize(0, 0);
            if !w::restore(ws, saved) { return false; }
        }
    }
    chunk.data_offset = out.len - base;
    var pos = 0;
    var value = 0;
    var first_row = 0;
    while pos < stream.count {
        let saved = w::mark(ws);
        let v2 = options.page_version == 2;
        var page = Page { kind: if v2 { 3 } else { 0 }, encoding: encoding };
        let first = pos;
        let first_value = value;
        if direct {
            page.rows = min(stream.count - pos, options.page_rows);
            pos += page.rows;
        }
        while !direct && pos < stream.count {
            if !w::work(ws, 1, pos as u64) { return false; }
            if stream.reps.len == 0 || stream.reps[pos] == 0 {
                if page.rows == options.page_rows { break; }
                page.rows++;
            }
            if stream.defs.len == 0 || stream.defs[pos] == s.definition { value++; } else { page.nulls++; }
            pos++;
        }
        page.count = pos - first;
        var data: u8[>..<] = [];
        if stream.reps.len != 0 && !write_hybrid(data, stream.reps[first..pos], bit_width(s.repetition_depth as u64), !v2, ws) { return false; }
        page.repetition = data.len;
        if stream.defs.len != 0 && !write_hybrid(data, stream.defs[first..pos], bit_width(s.definition as u64), !v2, ws) { return false; }
        page.definition = data.len - page.repetition;
        let offset = out.len - base;
        if direct {
            let raw = c::view(batch, source, col.data);
            if !write_page(out, ws, chunk, page, raw[(start + first) * width..(start + pos) * width], options.checksum) { return false; }
        } else if !encode_values(batch, source, s, stream.rows[first_value..value], first_value, dict, encoding, data, ws) ||
                  !write_page(out, ws, chunk, page, data, options.checksum) { return false; }
        if !w::restore(ws, saved) { return false; }
        if options.page_index {
            var entry = WrittenPage { offset: offset, size: out.len - base - offset, first_row: first_row,
                                      nulls: page.nulls, all_null: page.nulls == page.count };
            if options.statistics {
                var local = Chunk {};
                if !statistics(batch, source, col, stream.rows[first_value..value], page.count, local, ws, if direct { start + first } else { -1 }) { return false; }
                entry.min_row = local.min_row; entry.max_row = local.max_row; entry.nans = local.statistics.nans;
                if !merge_page_bounds(batch, source, col, chunk, entry, ws) { return false; }
            }
            pages.push(entry); first_row += page.rows;
        }
    }
    return true;
}
