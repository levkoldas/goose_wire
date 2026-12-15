// Native Parquet file reader and writer. Layout and footer framing:
// https://github.com/apache/parquet-format/blob/master/README.md#file-format
// Names, metadata and contiguous PLAIN pages can borrow the immutable input.
// Use columnar::view(batch, input, buffer) for borrowed or owned bytes.
namespace goose_wire_parquet;
namespace c = goose_wire_columnar;
namespace w = goose_wire_workspace;
namespace t = goose_wire_thrift;
namespace m = goose_wire_model;
namespace e = goose_wire_error;
import std;
import columnar;
import workspace;
import model;
import error;
import thrift_protocol;
import parquet_metadata;
import parquet_schema;
import parquet_page;
import parquet_encode;
import parquet_decode;
import parquet_index;

fn emit_logical(p: t::Writer&, s: const Field&) -> bool {
    var tag = Sink { p };
    if !field(tag, s.logical as i16, t::STRUCT) { return false; }
    var body = Sink { p };
    if s.logical == 5 {
        if !integer(body, 1, s.scale) || !integer(body, 2, s.precision) { return false; }
    } else if s.logical == 7 || s.logical == 8 {
        if !field(body, 1, t::BOOL, s.utc) || !field(body, 2, t::STRUCT) ||
           !t::write_field(p, 0, s.unit as i16, t::STRUCT) || !t::write_stop(p) || !t::write_stop(p) { return false; }
    } else if s.logical == 10 {
        let bits = 8 << ((s.converted - 11) & 3);
        if !integer(body, 1, bits, t::BYTE) || !field(body, 2, t::BOOL, s.converted >= 15) { return false; }
    }
    return t::write_stop(p) && t::write_stop(p);
}
fn emit_schema(batch: c::Batch&, source: const u8[:], f: File&, p: t::Writer&) -> bool {
    for s, i in f.schema {
        var a = Sink { p };
        if (s.physical >= 0 && !integer(a, 1, s.physical)) || (s.physical == 7 && !integer(a, 2, s.width)) ||
           (i != 0 && !integer(a, 3, s.repetition)) || !string_field(a, 4, field_name(batch, source, f, i)) ||
           (s.physical < 0 && !integer(a, 5, s.children)) || (s.converted >= 0 && !integer(a, 6, s.converted)) ||
           (s.logical == 5 && (!integer(a, 7, s.scale) || !integer(a, 8, s.precision))) ||
           (s.id >= 0 && !integer(a, 9, s.id)) ||
           (s.logical != 0 && (!field(a, 10, t::STRUCT) || !emit_logical(p, s))) || !t::write_stop(p) { return false; }
    }
    return true;
}
fn emit_pairs(batch: c::Batch&, source: const u8[:], pairs: PairIndex&, a: Sink&, id: i16, column: i64) -> bool {
    if column + 1 >= pairs.lists.len { return true; }
    let list = pairs.lists[column + 1];
    if list.count == 0 { return true; }
    if !list_field(a, id, list.count) { return false; }
    var i = list.first;
    for j in list.count {
        let pair .= batch.metadata[i];
        i = pairs.next[i];
        var b = Sink { a.p };
        if !string_field(b, 1, c::view(batch, source, pair.key)) || !string_field(b, 2, c::view(batch, source, pair.value)) || !t::write_stop(a.p) { return false; }
    }
    return true;
}
fn emit_bounds(batch: c::Batch&, source: const u8[:], col: const c::Column&, chunk: const Chunk&, p: t::Writer&) -> bool {
    var a = Sink { p };
    if !integer(a, 3, chunk.statistics.nulls, t::I64) { return false; }
    if chunk.min_row >= 0 {
        if !field(a, 5, t::STRING) || !emit_bound(batch, source, col, chunk.max_row, true, p) ||
           !field(a, 6, t::STRING) || !emit_bound(batch, source, col, chunk.min_row, false, p) ||
           !field(a, 7, t::BOOL, true) || !field(a, 8, t::BOOL, true) { return false; }
    }
    return (chunk.statistics.nans < 0 || integer(a, 9, chunk.statistics.nans, t::I64)) && t::write_stop(p);
}
fn emit_chunk(batch: c::Batch&, source: const u8[:], f: File&, pairs: PairIndex&, chunk: const Chunk&, leaf: i64,
              path: u32[>..]&, p: t::Writer&) -> bool {
    var wrapper = Sink { p };
    if !integer(wrapper, 2, 0, t::I64) || !field(wrapper, 3, t::STRUCT) { return false; }
    var a = Sink { p };
    if !integer(a, 1, chunk.physical) || !list_field(a, 2, popcount(chunk.encodings), t::I32) { return false; }
    for i in 10 { if chunk.encodings & (1 as u64 << i) != 0 && !t::write_integer(p, t::I32, i) { return false; } }
    let s .= f.schema[leaf];
    if !list_field(a, 3, s.depth, t::STRING) { return false; }
    if path.len < s.depth {
        if !w::reserve_array(p.ws, (s.depth - path.len) as u64, 4, 0) { return false; }
        while path.len < s.depth { path.push(0); }
    }
    var node = leaf;
    for i in s.depth { path[s.depth - 1 - i] = node as u32; node = f.schema[node].parent; }
    for i in s.depth {
        let name = field_name(batch, source, f, path[i]);
        if !t::write_binary(p, name) { return false; }
    }
    if !integer(a, 4, chunk.codec) || !integer(a, 5, chunk.values, t::I64) ||
       !integer(a, 6, chunk.uncompressed, t::I64) || !integer(a, 7, chunk.compressed, t::I64) || !emit_pairs(batch, source, pairs, a, 8, s.column) ||
       !integer(a, 9, chunk.data_offset, t::I64) || (chunk.dictionary_offset >= 0 && !integer(a, 11, chunk.dictionary_offset, t::I64)) ||
       (chunk.statistics.nulls >= 0 && (!field(a, 12, t::STRUCT) || !emit_bounds(batch, source, batch.columns[value_id(batch, s)], chunk, p))) { return false; }
    if !t::write_stop(p) { return false; }
    if chunk.offset_index.length > 0 && (!integer(wrapper, 4, chunk.offset_index.offset, t::I64) || !integer(wrapper, 5, chunk.offset_index.length)) { return false; }
    if chunk.column_index.length > 0 && (!integer(wrapper, 6, chunk.column_index.offset, t::I64) || !integer(wrapper, 7, chunk.column_index.length)) { return false; }
    return t::write_stop(p);
}
fn emit_footer(batch: c::Batch&, source: const u8[:], f: File&, pairs: PairIndex&, p: t::Writer&) -> bool {
    let start = p.out.len;
    var a = Sink { p };
    if !integer(a, 1, 1) || !list_field(a, 2, f.schema.len) || !emit_schema(batch, source, f, p) ||
       !integer(a, 3, batch.rows, t::I64) || !list_field(a, 4, f.groups.len) { return false; }
    var path: u32[>..] = [];
    for group in f.groups {
        var b = Sink { p };
        if !list_field(b, 1, group.count) { return false; }
        for leaf, i in f.leaves {
            if !emit_chunk(batch, source, f, pairs, f.chunks[group.first + i], leaf, path, p) { return false; }
        }
        if !integer(b, 2, group.uncompressed, t::I64) || !integer(b, 3, group.rows, t::I64) ||
           !integer(b, 6, group.compressed, t::I64) || !t::write_stop(p) { return false; }
    }
    if !emit_pairs(batch, source, pairs, a, 5, -1) || !string_field(a, 6, "goose-wire") || !list_field(a, 7, f.leaves.len) { return false; }
    for i in f.leaves.len {
        if !t::write_field(p, 0, 1, t::STRUCT) || !t::write_stop(p) || !t::write_stop(p) { return false; }
    }
    if !t::write_stop(p) || p.out.len - start > 0xFFFFFFFF { return false; }
    return t::put_fixed(p, (p.out.len - start) as u64, 4, true) && t::emit(p, "PAR1");
}
fn encode_file(batch: c::Batch&, source: const u8[:], out: u8[>..<]&, ws: w::DecodeWorkspace&, options: Options) -> bool {
    var p = t::Writer { out, ws };
    if options.group_rows <= 0 || options.page_rows <= 0 || options.dictionary_limit < 0 ||
       (options.page_version != 1 && options.page_version != 2) { return invalid(p.ws, 0, "invalid Parquet writer options"); }
    let base = p.out.len;
    var f = File {};
    var pages: WrittenPage[>..<] = [];
    var pairs = PairIndex {};
    if !w::admit_input(p.ws, source.len as u64, 0) || !c::validate(batch, source, p.ws) ||
       !make_schema(batch, source, f, pairs, p.ws) || !t::emit(p, "PAR1") { return false; }
    var start = 0;
    while start < batch.rows {
        let count = min(options.group_rows, batch.rows - start);
        var group = RowGroup { rows: count, first: f.chunks.len, count: f.leaves.len, compressed: 0 };
        if !keep(f, storage_size(group), p.ws) { return false; }
        for leaf in f.leaves {
            var chunk = Chunk {};
            if !keep(f, storage_size(chunk), p.ws) { return false; }
            if options.page_index {
                chunk.first_page = pages.len;
                chunk.page_count = 1 + (count - 1) / options.page_rows;
                if !w::reserve_array(ws, chunk.page_count as u64, storage_size(WrittenPage {}), 0) { return false; }
            }
            let mark = w::mark(p.ws);
            if !encode_chunk(batch, source, out, ws, f.schema[leaf], chunk, pages, start, start + count, base, options) || !w::restore(ws, mark) { return false; }
            group.uncompressed += chunk.uncompressed; group.compressed += chunk.compressed;
            f.chunks.push(chunk);
        }
        f.groups.push(group);
        start += count;
    }
    if options.page_index && !emit_indexes(batch, source, f, pages, base, p, options.statistics) { return false; }
    return emit_footer(batch, source, f, pairs, p);
}
fn write_batch(batch: c::Batch&, source: const u8[:], out: u8[>..<]&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if !w::begin(ws, m::Format.Parquet, ws.limits, 0) { return false; }
    let mark = checkpoint(ws);
    let base = out.len;
    if !finish(ws, mark, encode_file(batch, source, out, ws, options)) { out.resize(base, 0); return false; }
    return true;
}
fn read_batch(input: const u8[:], batch: c::Batch&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if !w::begin(ws, m::Format.Parquet, ws.limits, 0) { return false; }
    if batch.rows != 0 || batch.columns.len != 0 || batch.bytes.len != 0 || batch.buffers.len != 0 || batch.metadata.len != 0 {
        return w::fail(ws, e::Category.APIState, 0, "read_batch requires an empty destination");
    }
    let mark = checkpoint(ws);
    var f = File {};
    if !finish(ws, mark, footer(input, f, ws) && selection(f, options, ws) && decode_groups(input, f, batch, ws, options)) { c::clear(batch); return false; }
    return true;
}
// Streaming visitor: the decoded batch is valid only during Visit. Read the
// footer once and reuse one batch's storage across row groups. Visit receives
// (state, group ordinal, batch, source) and returns true to continue.
fn scan<State, Visit>(input: const u8[:], state: State&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if !w::begin(ws, m::Format.Parquet, ws.limits, 0) { return false; }
    let saved = checkpoint(ws);
    var f = File {};
    if !footer(input, f, ws) || !selection(f, options, ws) { return finish(ws, saved, false); }
    var batch = c::Batch {};
    let end = if options.group_count < 0 { f.groups.len } else { options.first_group + options.group_count };
    for i in options.first_group..end {
        let mark = w::mark(ws);
        var group = options;
        group.first_group = i; group.group_count = 1;
        if !decode_groups(input, f, batch, ws, group) || !w::restore(ws, mark) { return finish(ws, saved, false); }
        let more = Visit(state, i, batch, input);
        c::clear(batch);
        if !w::release_result(ws, ws.accounting.result_bytes - saved.result, 0) { return finish(ws, saved, false); }
        if !more { break; }
    }
    return finish(ws, saved, true);
}
