namespace goose_wire_parquet;
namespace c = goose_wire_columnar;
namespace t = goose_wire_thrift;
namespace w = goose_wire_workspace;
import std;
import binary;
import columnar;
import workspace;
import thrift_protocol;
import parquet_metadata;
import parquet_schema;
import parquet_encoding;
import parquet_page;

// Decode one leaf at a time. Only the two Dremel streams and variable-width
// offsets live across pages. Payloads are expanded directly into Arrow bytes.
root struct Levels {
    defs: u32[>..<] = [], reps: u32[>..<] = [], offsets: u32[>..<] = [],
    count: i64 = 0, slots: i64 = 0, start: i64 = 0, floor: i64 = 0,
    total: i64 = 0, nulls: i64 = 0, borrowed: c::Buffer = c::Buffer {}
}
fn def_at(levels: Levels&, i: i64) -> i64 { if levels.defs.len == 0 { 0 } else { levels.defs[i] } }
fn rep_at(levels: Levels&, i: i64) -> i64 { if levels.reps.len == 0 { 0 } else { levels.reps[i] } }
fn plain(data: const u8[:], pos: i64&, s: const Field&, ws: w::DecodeWorkspace&) -> const u8[:], bool {
    var size = physical_width(s);
    if s.physical == 6 {
        if data.len - pos < 4 { return "", false; }
        size = binary::u32le(data, pos); pos += 4;
        if size > 0x7FFFFFFF || !w::admit_extent(ws, 0, size as u64, ws.limits.string_bytes, pos as u64, "Parquet byte array limit") { return "", false; }
    }
    if size > data.len - pos { return "", invalid(ws, pos, "truncated Parquet PLAIN value"); }
    pos += size;
    return data[pos - size..pos], true;
}
fn plain_extent(s: const Field&, count: i64, size: i64) -> bool {
    if s.physical == 0 { return size == c::bitmap_bytes(count); }
    if s.physical == 6 { return if count == 0 { size == 0 } else { size >= count * 4 }; }
    return size == count * physical_width(s);
}
fn dictionary_index(data: const u8[:], count: i64, s: const Field&, offsets: u32[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    if s.physical != 6 { return true; }
    if !w::reserve_array(ws, count as u64, 4, 0) { return false; }
    var pos = 0;
    for i in count {
        offsets.push(pos as u32);
        let value, ok = plain(data, pos, s, ws);
        if !ok || !w::work(ws, 1, pos as u64) { return false; }
    }
    return pos == data.len;
}
fn append_decimal(batch: c::Batch&, bytes: const u8[:], big: bool, width: i64, ws: w::DecodeWorkspace&) -> bool {
    if bytes.len == 0 { return false; }
    let sign = bytes[if big { 0 } else { bytes.len - 1 }] & 128;
    let extension: u8 = if sign == 0 { 0 } else { 255 };
    if bytes.len > width {
        if !big || bytes[bytes.len - width] & 128 != sign { return false; }
        for i in bytes.len - width {
            if !w::work(ws, 1, i as u64) || bytes[i] != extension { return false; }
        }
    }
    let b, ok = c::allocate(batch, 1, width, ws);
    if !ok { return false; }
    for i in width {
        batch.bytes[b.offset + i] = if i >= bytes.len { extension } else if big { bytes[bytes.len - 1 - i] } else { bytes[i] };
    }
    return true;
}
fn append_int96(batch: c::Batch&, bytes: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    // INT96 stores nanoseconds since midnight, then the Julian day number.
    let days = binary::u32le(bytes, 8) as i64 - 2440588;
    let nanos = binary::u64le(bytes, 0);
    if nanos >= 86400000000000 || days < -106752 || days > 106751 ||
       (days == -106752 && nanos < 763145224192) || (days == 106751 && nanos > 85636854775807) {
        return invalid(ws, 0, "INT96 timestamp outside nanosecond range");
    }
    let b, ok = c::allocate(batch, 1, 8, ws);
    return ok && c::put_uint(batch, b.offset, 8, (days as! u64) * 86400000000000 + nanos, ws);
}
fn store_value(batch: c::Batch&, col: const c::Column&, s: const Field&, levels: Levels&,
               bytes: const u8[:], present: bool, bit: bool, ws: w::DecodeWorkspace&) -> bool {
    let k = col.kind;
    if k == c::Kind.Bool {
        if levels.slots & 7 == 0 {
            let b, ok = c::allocate(batch, 1, 1, ws);
            if !ok { return false; }
        }
        if bit { batch.bytes[batch.bytes.len - 1] |= 1 as u8 << (levels.slots & 7); }
    } else if is_bytes(k) {
        if bytes.len > 0x7FFFFFFF - (batch.bytes.len - levels.start) { return invalid(ws, 0, "Parquet binary column exceeds Arrow offsets"); }
        let b, ok = c::store(batch, bytes, ws);
        if !ok { return false; }
        levels.offsets.push((batch.bytes.len - levels.start) as u32);
    } else if k == c::Kind.Null {
        if present { return invalid(ws, 0, "non-null UNKNOWN value"); }
    } else {
        let width = if k == c::Kind.FixedBinary { col.width } else { c::fixed_width(k) };
        if !present {
            let b, ok = c::allocate(batch, 1, width, ws);
            if !ok { return false; }
        } else if is_decimal(k) {
            if !append_decimal(batch, bytes, s.physical == 6 || s.physical == 7, width, ws) { return false; }
        } else if s.physical == 3 {
            if !append_int96(batch, bytes, ws) { return false; }
        } else {
            if width < bytes.len {
                let signed = k == c::Kind.I8 || k == c::Kind.I16;
                let expected: u8 = if signed && bytes[width - 1] & 128 != 0 { 255 } else { 0 };
                for j in width..bytes.len { if bytes[j] != expected { return invalid(ws, 0, "Parquet integer exceeds logical width"); } }
            }
            if width > bytes.len { return false; }
            let b, ok = c::store(batch, bytes[..width], ws);
            if !ok { return false; }
        }
    }
    levels.slots++;
    return true;
}
fn decode_values(data: const u8[:], dictionary: const u8[:], dict_offsets: const u32[:], dict_count: i64,
                 page: const Page&, count: i64, s: const Field&, levels: Levels&, batch: c::Batch&, ws: w::DecodeWorkspace&, file_offset: i64) -> bool {
    let col = batch.columns[s.column];
    let width = physical_width(s);
    let enc = page.encoding;
    let dict = enc == 2 || enc == 8;
    let delta = enc == 5 || enc == 6 || enc == 7;
    let split = enc == 9;
    if (dict && dict_count < 0) || (enc == 3 && s.physical != 0) || (enc == 5 && s.physical != 1 && s.physical != 2) ||
       (enc == 6 && s.physical != 6) || (enc == 7 && s.physical != 6 && s.physical != 7) || (split && (width == 0 || s.physical == 3)) {
        return invalid(ws, 0, "Parquet encoding incompatible with physical type");
    }
    if enc != 0 && !dict && !delta && enc != 3 && !split { return unsupported(ws, 0, "unsupported Parquet page encoding"); }
    let plain_bits = col.kind == c::Kind.Bool && count == levels.total;
    if enc == 0 && count == page.count && (direct_layout(col, width) || plain_bits) {
        levels.slots += count;
        if file_offset >= 0 && count == levels.total && count > 0 {
            levels.borrowed = c::Buffer { file_offset, data.len, true };
            return true;
        }
        let b, ok = c::store(batch, data, ws);
        return ok;
    }
    var run = HybridRun {};
    var bits = 1;
    var values: i64[>..<] = [];
    var prefixes: i64[>..<] = [];
    var previous: u8[>..<] = [];
    var pos = 0;
    let encoded = count != 0 || data.len != 0;
    if count > 0 && data.len == 0 { return invalid(ws, 0, "missing Parquet page values"); }
    if encoded && (dict || enc == 3) {
        // Skip the width or byte-count prefix. The runs themselves advance
        // pos only for non-null values, with exact consumption checked below.
        if dict {
            bits = data[0]; pos = 1;
            if bits > 32 { return invalid(ws, 0, "invalid Parquet hybrid width"); }
        } else {
            if data.len < 4 || binary::u32le(data, 0) != data.len - 4 { return false; }
            pos = 4;
        }
    } else if encoded && split {
        if !w::reserve(ws, width as u64, 0) { return false; }
        previous.resize(width, 0); pos = data.len;
    } else if encoded && delta {
        var r = t::Reader { ws: ws, prepaid: true };
        if !w::reserve_array(ws, count as u64, if enc == 7 { 16 } else { 8 }, 0) { return false; }
        values.resize(count, 0);
        if enc == 7 {
            prefixes.resize(count, 0);
            if !read_delta(data, r, 32, prefixes) { return false; }
        }
        if !read_delta(data, r, if enc == 5 { width * 8 } else { 32 }, values) { return false; }
        pos = r.at;
    } else if s.physical == 0 {
        pos = data.len;
    }
    var j = 0;
    var retained = previous.len;
    for i in page.count {
        if !w::work(ws, 1, pos as u64) { return false; }
        let def = def_at(levels, levels.count + i);
        if def < levels.floor { continue; }
        if def < s.definition {
            if !store_value(batch, col, s, levels, "", false, false, ws) { return false; }
            continue;
        }
        if j >= count { return false; }
        if (dict || enc == 3) && j == run.end && !read_run(data, pos, bits, count, run, ws) { return false; }
        if dict {
            let index = run_value(data, bits, run, j) as i64;
            if index >= dict_count { return invalid(ws, 0, "Parquet dictionary index out of bounds"); }
            if s.physical == 0 {
                if !store_value(batch, col, s, levels, "", true, c::bit(dictionary, index), ws) { return false; }
                j++;
                continue;
            }
            var start = if s.physical == 6 { dict_offsets[index] as i64 } else { index * width };
            let bytes, ok = plain(dictionary, start, s, ws);
            if !ok || !store_value(batch, col, s, levels, bytes, true, false, ws) { return false; }
        } else if s.physical == 0 {
            let bit = if enc == 3 { run_value(data, bits, run, j) != 0 } else { c::bit(data, j) };
            if !store_value(batch, col, s, levels, "", true, bit, ws) { return false; }
        } else if split {
            if !w::work(ws, width as u64, 0) { return false; }
            for k in width {
                previous[k] = data[k * count + j];
                if k & 255 == 255 && !w::cancellation_probe(ws, 256, k as u64) { return false; }
            }
            if !store_value(batch, col, s, levels, previous, true, false, ws) { return false; }
        } else if enc == 5 {
            var bytes: u8[8] = [0; 8];
            for k in width { bytes[k] = ((values[j] as! u64) >> (8 * k)) as! u8; }
            if !store_value(batch, col, s, levels, bytes[..width], true, false, ws) { return false; }
        } else if enc == 6 || enc == 7 {
            let n = values[j];
            let prefix = if enc == 6 { 0 } else { prefixes[j] };
            if n < 0 || n > data.len - pos || prefix < 0 || prefix > previous.len { return false; }
            if s.physical == 7 {
                if prefix + n != width { return invalid(ws, pos, "invalid Parquet fixed byte array width"); }
            } else if !w::admit_extent(ws, prefix as u64, n as u64, ws.limits.string_bytes, pos as u64, "Parquet string length") { return false; }
            if enc == 6 {
                if !store_value(batch, col, s, levels, data[pos..pos + n], true, false, ws) { return false; }
            } else {
                if n + prefix > retained {
                    if !w::reserve(ws, (n + prefix - retained) as u64, pos as u64) { return false; }
                    retained = n + prefix;
                }
                previous.resize(prefix, 0);
                if !w::work(ws, n as u64, pos as u64) { return false; }
                var at = 0;
                while at < n {
                    let size = min(256, n - at);
                    previous.append(data[pos + at..pos + at + size]); at += size;
                    if !w::cancellation_probe(ws, size as u64, pos as u64) { return false; }
                }
                if !store_value(batch, col, s, levels, previous, true, false, ws) { return false; }
            }
            pos += n;
        } else {
            let bytes, ok = plain(data, pos, s, ws);
            if !ok || !store_value(batch, col, s, levels, bytes, true, false, ws) { return false; }
        }
        j++;
    }
    return j == count && pos == data.len || invalid(ws, pos, "Parquet page value count or extent mismatch");
}
fn decode_page(data: const u8[:], dictionary: const u8[:], dict_offsets: const u32[:], dict_count: i64,
               page: const Page&, codec: i64, s: const Field&, levels: Levels&, batch: c::Batch&, ws: w::DecodeWorkspace&, offset: i64) -> i64, bool {
    let v2 = page.kind == 3;
    let prefix = if v2 { page.repetition + page.definition } else { 0 };
    // V2 can leave the compressed value section absent for all-null pages.
    // An actual nonempty compressed stream expanding to zero is still decoded.
    let compressed = codec != 0 && page.compressed && data.len != prefix;
    var raw: u8[>..<] = [];
    if compressed && !v2 {
        if !decompress_page(codec, data, raw, page.size, ws) { return 0, false; }
    } else if !compressed && page.size != page.stored { return 0, invalid(ws, 0, "inconsistent uncompressed Parquet page size"); }
    let input: const u8[:] = if compressed && !v2 { raw[..] } else { data };
    let first = levels.count;
    let last = first + page.count;
    var at = 0;
    // Do not materialize the entire footer count before seeing a page.
    // The scan below costs one unit per value with definition levels.
    if s.definition != 0 && !w::work(ws, page.count as u64, 0) { return 0, false; }
    if s.repetition_depth != 0 {
        levels.reps.resize(last, 0);
        if !read_levels(input, at, s.repetition_depth, page.repetition, page.rep_encoding, levels.reps[first..last], ws) { return 0, false; }
    } else if page.repetition > 0 {
        if !read_hybrid(input[..page.repetition], 0, levels.reps[..0], ws, page.count) { return 0, false; }
        at += page.repetition;
    }
    if s.definition != 0 {
        levels.defs.resize(last, 0);
        if !read_levels(input, at, s.definition, page.definition, page.def_encoding, levels.defs[first..last], ws) { return 0, false; }
    } else if page.definition > 0 {
        if !read_hybrid(input[at..at + page.definition], 0, levels.defs[..0], ws, page.count) { return 0, false; }
        at += page.definition;
    }
    var rows = if s.definition == 0 { page.count } else { 0 };
    var count = rows;
    let scan_start = if s.definition == 0 { last } else { first };
    for i in scan_start..last {
        let def = def_at(levels, i);
        let rep = rep_at(levels, i);
        if def > s.definition || rep > s.repetition_depth || (v2 && i == first && rep != 0) { return 0, invalid(ws, at, "invalid Parquet levels"); }
        if rep == 0 { rows++; }
        if def == s.definition { count++; }
        if i & 255 == 255 && !w::cancellation_probe(ws, 256, at as u64) { return 0, false; }
    }
    if v2 && (page.rows != rows || page.nulls != page.count - count) { return 0, invalid(ws, at, "Parquet V2 row/null count mismatch"); }
    // Older Arrow writers omitted empty/null containers from the
    // statistics of repeated leaves (apache/arrow#51097). Such counts
    // can be low, but never exceed the number of absent physical values.
    if page.statistics.nulls > page.count - count ||
       (s.repetition_depth == 0 && page.statistics.nulls >= 0 && page.statistics.nulls != page.count - count) {
        return 0, invalid(ws, at, "Parquet page statistics disagree with levels");
    }
    if (page.encoding == 0 || page.encoding == 9) && !plain_extent(s, count, page.size - at) {
        return 0, invalid(ws, at, "invalid Parquet plain or split value extent");
    }
    // V2 levels are in the clear. Validate them and the resulting payload
    // extent before handing the compressed suffix to the codec.
    if compressed && v2 && !decompress_page(codec, data[at..], raw, page.size - at, ws) { return 0, false; }
    let payload: const u8[:] = if compressed { raw[at - prefix..] } else { data[at..] };
    let file_offset = if compressed { -1 } else { offset + at };
    if !decode_values(payload, dictionary, dict_offsets, dict_count, page, count, s, levels, batch, ws, file_offset) { return 0, false; }
    levels.count = last;
    levels.nulls += page.count - count;
    return rows, true;
}
fn decode_chunk(input: const u8[:], chunk: const Chunk&, rows: i64, s: const Field&, levels: Levels&, batch: c::Batch&, ws: w::DecodeWorkspace&) -> bool {
    let start = chunk_start(chunk);
    let end = start + chunk.compressed;
    var r = t::Reader { ws: ws, at: start, prepaid: true };
    var dict_bytes: u8[>..<] = [];
    var dict_offsets: u32[>..<] = [];
    var dict_count = -1;
    var dict_start = 0;
    var dict_end = 0;
    var left = chunk.values;
    var remaining = rows;
    var bytes_left = chunk.uncompressed;
    var saw_data = false;
    var boundary = true;
    levels.nulls = 0;
    while r.at < end {
        let before = r.at;
        var page = Page {};
        if !page_header(input[..end], r, page) { return false; }
        if !check_statistics(input, s, page.statistics, page.count) { return t::bad(r, "invalid Parquet page statistics"); }
        if page.size + (r.at - before) > bytes_left { return t::bad(r, "Parquet page exceeds uncompressed chunk size"); }
        bytes_left -= page.size + (r.at - before);
        let data = input[r.at..r.at + page.stored];
        r.at += page.stored;
        if page.kind == 1 { continue; }
        if page.kind == 2 {
            // Older files omit the optional dictionary offset, pointing the
            // data offset at the first page (the dictionary) instead.
            if dict_count >= 0 || before != start || !dictionary_header(page, chunk) { return t::bad(r, "invalid Parquet dictionary page"); }
            if !elements(ws, page.count, before) || !plain_extent(s, page.count, page.size) {
                return t::bad(r, "invalid Parquet dictionary size");
            }
            dict_count = page.count;
            if chunk.codec != 0 {
                if !decompress_page(chunk.codec, data, dict_bytes, page.size, ws) || !dictionary_index(dict_bytes, page.count, s, dict_offsets, ws) { return false; }
            } else {
                dict_start = r.at - page.stored; dict_end = r.at;
                if page.size != page.stored || !dictionary_index(data, page.count, s, dict_offsets, ws) { return false; }
            }
        } else {
            if page.encoding < 64 && chunk.encodings & (1 as u64 << page.encoding) == 0 {
                return t::bad(r, "Parquet page encoding missing from column metadata");
            }
            if page.count > left || (!saw_data && before != chunk.data_offset && (dict_count < 0 || chunk.dictionary_offset >= 0)) ||
               (page.kind == 3 && (page.rows > remaining || page.count - page.rows > left - remaining)) {
                return t::bad(r, "invalid Parquet data page placement");
            }
            saw_data = true;
            let saved = w::mark(ws);
            let dict: const u8[:] = if chunk.codec == 0 { input[dict_start..dict_end] } else { dict_bytes[..] };
            let n, ok = decode_page(data, dict, dict_offsets, dict_count, page, chunk.codec, s, levels, batch, ws, r.at - page.stored);
            if !ok || !w::restore(ws, saved) || n > remaining { return false; }
            if page.count > 0 {
                if boundary && rep_at(levels, levels.count - page.count) != 0 {
                    return t::bad(r, "Parquet page must start at a row boundary");
                }
                boundary = page.kind == 3 || chunk.offset_index.length > 0;
            }
            remaining -= n; left -= page.count;
        }
    }
    if chunk.statistics.nulls > levels.nulls ||
       (s.repetition_depth == 0 && chunk.statistics.nulls >= 0 && levels.nulls != chunk.statistics.nulls) {
        return t::bad(r, "Parquet column statistics disagree with levels");
    }
    return (left == 0 && remaining == 0 && bytes_left == 0 && (chunk.dictionary_offset < 0 || dict_count >= 0)) || t::bad(r, "Parquet chunk sizes or rows disagree");
}
// As in Arrow's level conversion algorithm, a list's repeated-ancestor
// definition threshold distinguishes missing slots from present nulls:
// https://github.com/apache/arrow/blob/main/cpp/src/parquet/level_conversion.cc
// The first leaf materializes shared ancestors. Every sibling verifies those
// same offsets and validity bits instead of overwriting them.
fn assemble(batch: c::Batch&, id: i64, layout: Layout&, levels: Levels&, ws: w::DecodeWorkspace&) -> bool {
    let col .= batch.columns[id];
    let list = is_list(col.kind);
    let check = layout.assembled;
    if levels.defs.len == 0 && !list {
        if check && col.length != levels.count { return false; }
        col.length = levels.count; layout.assembled = true;
        return true;
    }
    var slots = 0;
    var nulls = 0;
    if !w::work(ws, levels.count as u64, 0) { return false; }
    for i in levels.count {
        let def = def_at(levels, i);
        if def >= layout.floor && rep_at(levels, i) <= layout.repetition {
            slots++;
            if col.nullable && def < layout.definition { nulls++; }
        }
        if i & 255 == 255 && !w::cancellation_probe(ws, 256, i as u64) { return false; }
    }
    if check && (col.length != slots || col.null_count != nulls) { return invalid(ws, 0, "Parquet siblings disagree on parent length or validity"); }
    col.length = slots; col.null_count = nulls;
    if !check {
        if nulls > 0 && col.kind != c::Kind.Null {
            let bits, ok = c::allocate(batch, c::bitmap_bytes(slots), 1, ws);
            if !ok { return false; }
            col.validity = bits;
        }
        if list {
            let offsets, ok = c::allocate(batch, slots + 1, 4, ws);
            if !ok { return false; }
            col.offsets = offsets;
        }
    }
    layout.assembled = true;
    if !list && col.validity.length == 0 { return true; }
    var row = 0;
    var children = 0;
    for i in levels.count {
        if !w::work(ws, 1, i as u64) { return false; }
        let def = def_at(levels, i);
        let rep = rep_at(levels, i);
        if list && rep == layout.repetition + 1 && (def <= layout.definition || i == 0 || def_at(levels, i - 1) <= layout.definition) {
            return invalid(ws, 0, "invalid continuation of null/empty Parquet list");
        }
        if def < layout.floor { continue; }
        if rep <= layout.repetition {
            if list {
                let at = col.offsets.offset + row * 4;
                if check && binary::u32le(batch.bytes, at) != children { return invalid(ws, 0, "Parquet siblings disagree on list offsets"); }
                if !check { set32(batch.bytes, at, children); }
            }
            if col.validity.length != 0 {
                let at = col.validity.offset + (row >> 3);
                let mask = 1 as u8 << (row & 7);
                let present = def >= layout.definition;
                if check && (batch.bytes[at] & mask != 0) != present { return invalid(ws, 0, "Parquet siblings disagree on parent validity"); }
                if present && !check { batch.bytes[at] |= mask; }
            }
            row++;
        }
        if list && rep <= layout.repetition + 1 && def > layout.definition { children++; }
    }
    if list {
        let at = col.offsets.offset + row * 4;
        if check && binary::u32le(batch.bytes, at) != children { return false; }
        if !check { set32(batch.bytes, at, children); }
    }
    return true;
}
fn decode_leaf(input: const u8[:], f: File&, ordinal: i64, first: i64, end: i64, batch: c::Batch&, layout: Layout[:], ws: w::DecodeWorkspace&) -> bool {
    let s .= f.schema[f.leaves[ordinal]];
    let col .= batch.columns[s.column];
    var n = 0;
    for i in first..end {
        if !w::work(ws, 1, 0) { return false; }
        let count = f.chunks[f.groups[i].first + ordinal].values;
        if !w::admit_extent(ws, n as u64, count as u64, min(ws.limits.elements, 0x7FFFFFFF), 0, "Parquet leaf value limit") { return false; }
        n += count;
    }
    var levels = Levels { start: batch.bytes.len, floor: layout[s.column].floor, total: n };
    if s.definition > 0 {
        if !w::reserve_array(ws, n as u64, 4, 0) { return false; }
    }
    if s.repetition_depth > 0 {
        if !w::reserve_array(ws, n as u64, 4, 0) { return false; }
    }
    if is_bytes(col.kind) {
        if !w::reserve_array(ws, (n + 1) as u64, 4, 0) { return false; }
        levels.offsets.push(0);
    }
    for i in first..end {
        let group .= f.groups[i];
        let saved = w::mark(ws);
        if !decode_chunk(input, f.chunks[group.first + ordinal], group.rows, s, levels, batch, ws) || !w::restore(ws, saved) { return false; }
    }
    col.data = if levels.borrowed.external { levels.borrowed } else { c::Buffer { levels.start, batch.bytes.len - levels.start } };
    if levels.offsets.len != 0 {
        let offsets, ok = c::allocate(batch, levels.offsets.len, 4, ws);
        if !ok { return false; }
        col.offsets = offsets;
        for value, i in levels.offsets {
            set32(batch.bytes, offsets.offset + i * 4, value);
            if i & 63 == 63 && !w::cancellation_probe(ws, 256, i as u64) { return false; }
        }
    }
    var id = s.column;
    while id >= 0 {
        if !assemble(batch, id, layout[id], levels, ws) { return false; }
        id = batch.columns[id].parent;
    }
    return levels.slots == col.length;
}
fn decode_groups(input: const u8[:], f: File&, batch: c::Batch&, ws: w::DecodeWorkspace&, options: Options) -> bool {
    let first = options.first_group;
    let end = if options.group_count == -1 { f.groups.len } else { first + options.group_count };
    for i in first..end {
        if !w::work(ws, 1, 0) { return false; }
        batch.rows += f.groups[i].rows;
    }
    var layout: Layout[>..<] = [];
    if !elements(ws, batch.rows, 0) || !project(input, f, batch, layout, ws, options) { return false; }
    for leaf, ordinal in f.leaves {
        if f.schema[leaf].column == -1 { continue; }
        let mark = w::mark(ws);
        if !decode_leaf(input, f, ordinal, first, end, batch, layout, ws) || !w::restore(ws, mark) { return false; }
    }
    return c::validate(batch, input, ws);
}
