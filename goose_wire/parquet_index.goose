// https://github.com/apache/parquet-format/blob/master/PageIndex.md
// Offset and column indexes are independent Compact records outside the
// column chunks. Parse them only when requested, without touching page data.
namespace goose_wire_parquet;
namespace w = goose_wire_workspace;
namespace t = goose_wire_thrift;
namespace c = goose_wire_columnar;
namespace m = goose_wire_model;
namespace e = goose_wire_error;
import std;
import binary;
import workspace;
import thrift_protocol;
import columnar;
import model;
import error;
import parquet_metadata;
import parquet_page;
import parquet_encode;

struct Location {
    bytes: c::Buffer = c::Buffer {}, first_row: i64 = 0,
    all_null: bool = false, statistics: Statistics = Statistics {}
}
root struct PageIndex {
    locations: Location[>..<] = [], rows: i64 = 0, boundary_order: i64 = -1
}
fn clear_index(index: PageIndex&) {
    index.locations.resize(0, Location {}); index.rows = 0; index.boundary_order = -1;
}
fn page_for_row(index: PageIndex&, row: i64) -> i64 {
    if row < 0 || row >= index.rows { return -1; }
    var lo = 0; var hi = index.locations.len;
    while lo < hi {
        let mid = lo + (hi - lo) / 2;
        if index.locations[mid].first_row <= row { lo = mid + 1; } else { hi = mid; }
    }
    return lo - 1;
}
fn parse_offsets(input: const u8[:], chunk: const Chunk&, index: PageIndex&, ws: w::DecodeWorkspace&) -> bool {
    let b = chunk.offset_index;
    if b.length == 0 { return unsupported(ws, 0, "Parquet offset index absent"); }
    let data = input[..b.offset + b.length];
    var r = t::Reader { ws: ws, at: b.offset, prepaid: true };
    var a = Record {};
    let id, ok = next(data, r, a, "L", 1);
    if !ok || id != 1 { return false; }
    let n, valid = list_count(data, r, t::STRUCT);
    if !valid || n > index.rows || (n == 0 && index.rows != 0) { return false; }
    var lower = chunk.data_offset;
    let end = chunk_start(chunk) + chunk.compressed;
    var previous = -1;
    for i in n {
        var h = Record {};
        if !scalars(data, r, h, "lil", 7) { return false; }
        let offset = h.v[1]; let size = h.v[2]; let first = h.v[3];
        if offset < lower || size <= 0 || size > end - offset || first <= previous || first >= index.rows ||
           (i == 0 && first != 0) {
            return t::bad(r, "invalid Parquet offset index entry");
        }
        if i == 0 && offset != chunk.data_offset {
            // Legacy parquet-mr uses data_page_offset for the dictionary,
            // but the index still starts at the first data page. Verify the
            // entire gap from its header alone, without reading the payload.
            var prefix = t::Reader { ws: ws, at: chunk.data_offset, prepaid: true };
            var page = Page {};
            if chunk.dictionary_offset >= 0 || !page_header(input[..offset], prefix, page, false) ||
               !dictionary_header(page, chunk) || prefix.at + page.stored != offset {
                return t::bad(r, "invalid Parquet offset index start");
            }
        }
        let location = Location { c::Buffer { offset, size, true }, first };
        if !w::reserve_result(ws, storage_size(location), r.at as u64) { return false; }
        index.locations.push(location);
        previous = first; lower = offset + size;
    }
    return scalars(data, r, a, "L", 1) && r.at == data.len;
}
fn parse_bounds(input: const u8[:], chunk: const Chunk&, s: const Field&, index: PageIndex&, ws: w::DecodeWorkspace&) -> bool {
    let b = chunk.column_index;
    if b.length == 0 { return true; }
    let data = input[..b.offset + b.length];
    var r = t::Reader { ws: ws, at: b.offset, prepaid: true };
    var a = Record {};
    loop {
        let id, ok = next(data, r, a, "LLLiL--L", 15);
        if !ok { return false; }
        if id == 0 { break; }
        let kind = if id == 1 { t::BOOL } else if id < 4 { t::STRING } else { t::I64 };
        let count, sized = list_count(data, r, kind);
        if !sized || count != index.locations.len { return t::bad(r, "inconsistent Parquet column index length"); }
        var total = 0;
        for &loc in index.locations {
            if id == 1 {
                let value, good = t::read_bool(data, r, t::Field { t::BOOL });
                if !good { return false; }
                loc.all_null = value;
            } else if id < 4 {
                let bytes, valid = t::read_binary(data, r);
                if !valid { return false; }
                let bound = c::Buffer { r.at - bytes.len, bytes.len, true };
                if id == 2 { loc.statistics.minimum = bound; } else { loc.statistics.maximum = bound; }
            } else {
                let n, valid = t::read_integer(data, r, t::I64);
                if !valid || n < 0 || n > chunk.values - total { return t::bad(r, "invalid Parquet page count total"); }
                total += n;
                if id == 5 { loc.statistics.nulls = n; } else { loc.statistics.nans = n; }
            }
        }
        if (id == 5 && s.repetition_depth == 0 && chunk.statistics.nulls >= 0 && total != chunk.statistics.nulls) ||
           (id == 8 && chunk.statistics.nans >= 0 && total != chunk.statistics.nans) {
            return t::bad(r, "Parquet index counts disagree with column statistics");
        }
    }
    if a.v[4] < 0 || a.v[4] > 2 || r.at != data.len { return false; }
    index.boundary_order = a.v[4];
    for &loc, i in index.locations {
        if !w::work(ws, 1, b.offset as u64) { return false; }
        if loc.all_null && (loc.statistics.minimum.length != 0 || loc.statistics.maximum.length != 0) { return false; }
        loc.statistics.has_minimum = !loc.all_null; loc.statistics.has_maximum = !loc.all_null;
        let end = if i + 1 == index.locations.len { index.rows } else { index.locations[i + 1].first_row };
        let rows = end - loc.first_row;
        let limit = if s.repetition_depth == 0 { rows } else { chunk.values - (index.rows - rows) };
        if !check_statistics(input, s, loc.statistics, limit) || (loc.all_null && loc.statistics.nans > 0) ||
           (s.repetition_depth == 0 && loc.statistics.nulls >= 0 && (loc.statistics.nulls == rows) != loc.all_null) {
            return t::bad(r, "invalid Parquet column index statistics");
        }
        if !loc.all_null && (!loc.statistics.has_minimum || !loc.statistics.has_maximum) { index.boundary_order = -1; }
        // The index contains bounds, not necessarily the actual extrema.
        loc.statistics.exact_min = false; loc.statistics.exact_max = false;
    }
    return true;
}
fn read_page_index(input: const u8[:], group: i64, leaf: i64, index: PageIndex&, ws: w::DecodeWorkspace&) -> bool {
    if !w::begin(ws, m::Format.Parquet, ws.limits, 0) { return false; }
    if index.locations.len != 0 || index.rows != 0 || index.boundary_order != -1 { return w::fail(ws, e::Category.APIState, 0, "read_page_index requires an empty destination"); }
    let mark = checkpoint(ws);
    var f = File {};
    if !footer(input, f, ws) || group < 0 || group >= f.groups.len || leaf < 0 || leaf >= f.leaves.len { return finish(ws, mark, false); }
    let chunk .= f.chunks[f.groups[group].first + leaf];
    index.rows = f.groups[group].rows;
    if !finish(ws, mark, parse_offsets(input, chunk, index, ws) && parse_bounds(input, chunk, f.schema[f.leaves[leaf]], index, ws)) {
        clear_index(index); return false;
    }
    return true;
}
fn emit_bound(batch: c::Batch&, source: const u8[:], col: const c::Column&, row: i64, maximum: bool, p: t::Writer&) -> bool {
    if row < 0 { return t::write_binary(p, ""); }
    var tmp: u8[32] = [0; 32];
    let bytes, ok = physical(batch, source, col, row, tmp, p.ws);
    if !ok { return false; }
    if float_kind(col.kind) {
        let bits = c::integer_at(bytes, 0, bytes.len);
        if (bits & ((1 as u64 << (bytes.len * 8 - 1)) - 1)) == 0 {
            // TYPE_ORDER requires -0 for a zero lower bound, +0 for upper.
            tmp[bytes.len - 1] = if maximum { 0 } else { 128 };
            return t::write_binary(p, tmp[..bytes.len]);
        }
    }
    return t::write_binary(p, bytes);
}
fn emit_column_index(batch: c::Batch&, source: const u8[:], col: const c::Column&, pages: const WrittenPage[:], p: t::Writer&) -> bool {
    var a = Sink { p };
    if !list_field(a, 1, pages.len, t::BOOL) { return false; }
    for page in pages { if !t::write_bool(p, page.all_null) { return false; } }
    if !list_field(a, 2, pages.len, t::STRING) { return false; }
    for page in pages { if !emit_bound(batch, source, col, page.min_row, false, p) { return false; } }
    if !list_field(a, 3, pages.len, t::STRING) { return false; }
    for page in pages { if !emit_bound(batch, source, col, page.max_row, true, p) { return false; } }
    if !integer(a, 4, 0) || !list_field(a, 5, pages.len, t::I64) { return false; }
    for page in pages { if !t::write_integer(p, t::I64, page.nulls) { return false; } }
    if float_kind(col.kind) {
        if !list_field(a, 8, pages.len, t::I64) { return false; }
        for page in pages { if !t::write_integer(p, t::I64, page.nans) { return false; } }
    }
    return t::write_stop(p);
}
fn emit_offset_index(pages: const WrittenPage[:], p: t::Writer&) -> bool {
    var a = Sink { p };
    if !list_field(a, 1, pages.len) { return false; }
    for page in pages {
        var h = Sink { p };
        if !integer(h, 1, page.offset, t::I64) || !integer(h, 2, page.size) || !integer(h, 3, page.first_row, t::I64) || !t::write_stop(p) { return false; }
    }
    return t::write_stop(p);
}
fn emit_indexes(batch: c::Batch&, source: const u8[:], f: File&, pages: const WrittenPage[:], base: i64, p: t::Writer&, stats: bool) -> bool {
    if stats {
        for &chunk, i in f.chunks {
            let run = pages[chunk.first_page..chunk.first_page + chunk.page_count];
            var valid = true;
            for page in run { if !page.all_null && page.min_row < 0 { valid = false; break; } }
            if !valid { continue; }
            let col .= batch.columns[value_id(batch, f.schema[f.leaves[i % f.leaves.len]])];
            let at = p.out.len;
            if !emit_column_index(batch, source, col, run, p) { return false; }
            chunk.column_index = c::Buffer { at - base, p.out.len - at, true };
        }
    }
    for &chunk in f.chunks {
        let at = p.out.len;
        if !emit_offset_index(pages[chunk.first_page..chunk.first_page + chunk.page_count], p) { return false; }
        chunk.offset_index = c::Buffer { at - base, p.out.len - at, true };
    }
    return true;
}
