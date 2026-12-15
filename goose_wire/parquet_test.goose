namespace p = goose_wire_parquet;
namespace c = goose_wire_columnar;
namespace w = goose_wire_workspace;
namespace m = goose_wire_model;
namespace e = goose_wire_error;
import std;
import binary;
import parquet;
import columnar;
import workspace;
import model;
import error;

fn put(b: c::Batch&, bytes: const u8[:]) -> c::Buffer {
    let result = c::Buffer { b.bytes.len, bytes.len };
    b.bytes.append(bytes);
    return result;
}
fn fixture(b: c::Batch&) {
    b.rows = 5;
    b.columns.push(c::Column { kind: c::Kind.I32, name: put(b, "id"), length: 5, nullable: false,
        data: put(b, "\x80\xff\xff\xff\x00\x00\x00\x00\x81\x00\x00\x00\x01\x00\x00\x00\xff\xff\xff\x7f") });
    b.columns.push(c::Column { kind: c::Kind.Utf8, name: put(b, "text"), length: 5, null_count: 1,
        validity: put(b, "\x1b"), offsets: put(b, "\0\0\0\0\x03\0\0\0\x07\0\0\0\x07\0\0\0\x07\0\0\0\x0a\0\0\0"), data: put(b, "catcatscat") });
    b.columns.push(c::Column { kind: c::Kind.List, name: put(b, "values"), length: 5, null_count: 1,
        validity: put(b, "\x1d"), offsets: put(b, "\0\0\0\0\x02\0\0\0\x02\0\0\0\x02\0\0\0\x03\0\0\0\x05\0\0\0") });
    b.columns.push(c::Column { kind: c::Kind.Bool, name: put(b, "element"), parent: 2, length: 5, null_count: 1,
        validity: put(b, "\x1d"), data: put(b, "\x15") });
    b.metadata.push(c::Metadata { -1, put(b, "dataset"), put(b, "cats") });
}
fn require(ok: bool, ws: w::DecodeWorkspace&) {
    if !ok { print("Parquet error at ", ws.error.offset, ": ", ws.error.detail); }
    assert(ok && ws.state == m::State.Complete && ws.accounting.scratch_bytes == 0);
}
fn compare(expected: c::Batch&, result: c::Batch&, input: const u8[:]) {
    assert(result.rows == 5 && result.columns.len == 4 && result.metadata.len == 1);
    assert(c::view(result, input, result.metadata[0].value) == "cats");
    for actual, i in result.columns {
        let original .= expected.columns[i];
        assert(actual.kind == original.kind && actual.parent == original.parent && actual.null_count == original.null_count);
        assert(c::view(result, input, actual.name) == c::view(expected, "", original.name));
        assert(c::view(result, input, actual.data) == c::view(expected, "", original.data));
        assert(c::view(result, input, actual.offsets) == c::view(expected, "", original.offsets));
        assert(c::view(result, input, actual.validity) == c::view(expected, "", original.validity));
    }
}
fn visit(sum: i64&, index: i64, batch: c::Batch&, source: const u8[:]) -> bool {
    assert(batch.rows == (if index < 2 { 2 } else { 1 }));
    let first = binary::u32le(c::view(batch, source, batch.columns[0].data), 0) as! i32;
    assert(first == (if index == 0 { -128 } else if index == 1 { 129 } else { 2147483647 }));
    sum += batch.rows;
    return true;
}
fn roundtrip(batch: c::Batch&, mode: p::Encoding, codec: p::Compression, version: i64) {
    var ws = w::DecodeWorkspace {};
    var out: u8[>..<] = [];
    out.append("x");
    let options = p::Options { compression: codec, encoding: mode, page_version: version, page_rows: 2, group_rows: 3, checksum: true };
    require(p::write_batch(batch, "", out, ws, options), ws);
    assert(out[0] == 'x' && ws.accounting.output_bytes == (out.len - 1) as u64);
    assert(w::reset(ws));
    var result = c::Batch {};
    require(p::read_batch(out[1..], result, ws), ws);
    compare(batch, result, out[1..]);
}
fn projection(batch: c::Batch&) {
    var ws = w::DecodeWorkspace {};
    var out: u8[>..<] = [];
    require(p::write_batch(batch, "", out, ws, p::Options { page_rows: 1, group_rows: 2, checksum: true, page_index: true }), ws);
    var file = p::File {};
    assert(w::reset(ws));
    require(p::read_metadata(out, file, ws), ws);
    assert(file.rows == 5 && file.groups.len == 3 && file.leaves.len == 3);
    let stats = file.chunks[0].statistics;
    assert(stats.nulls == 0 && stats.has_minimum && stats.has_maximum);
    assert(binary::u32le(p::span(out, stats.minimum), 0) as! i32 == -128);
    assert(binary::u32le(p::span(out, stats.maximum), 0) == 0);
    var index = p::PageIndex {};
    assert(w::reset(ws));
    require(p::read_page_index(out, 0, 0, index, ws), ws);
    assert(p::page_for_row(index, 0) == 0 && p::page_for_row(index, 1) == 1 && p::page_for_row(index, 2) == -1);
    assert(index.locations[0].bytes.offset == file.chunks[0].data_offset);
    assert(binary::u32le(p::span(out, index.locations[1].statistics.minimum), 0) == 0);
    p::clear_index(index);
    assert(w::reset(ws));
    require(p::read_page_index(out, 0, 2, index, ws), ws);
    assert(index.locations[0].statistics.nulls == 1 && index.locations[1].all_null);
    var rows = 0;
    assert(w::reset(ws));
    require(p::scan(out, rows, ws, visit), ws);
    assert(rows == 5 && ws.accounting.result_bytes == 0);
    let chunk = file.chunks[0];
    out[chunk.data_offset + chunk.compressed - 1] ^= 1;
    var selected = c::Batch {};
    assert(w::reset(ws));
    let projection: i64[1] = [2];
    require(p::read_batch(out, selected, ws, p::Options { projection: projection, first_group: 0, group_count: 1 }), ws);
    assert(selected.rows == 2 && selected.columns.len == 2 && selected.columns[1].parent == 0);
    assert(selected.columns[0].null_count == 1 && selected.columns[1].length == 2);
    assert(w::reset(ws));
    var failed = c::Batch {};
    assert(!p::read_batch(out, failed, ws) && ws.error.category == e::Category.Syntax);
    assert(failed.rows == 0 && failed.columns.len == 0 && failed.bytes.len == 0 && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
}
fn limits(batch: c::Batch&) {
    var ws = w::DecodeWorkspace {};
    var out: u8[>..<] = [];
    out.append("prefix");
    ws.limits.output_bytes = 20;
    assert(!p::write_batch(batch, "", out, ws) && out == "prefix" && ws.error.category == e::Category.LimitExceeded);
    assert(w::reset(ws)); ws.limits = m::Limits {};
    require(p::write_batch(batch, "", out, ws), ws);
    var result = c::Batch {};
    assert(w::reset(ws)); ws.limits.result_bytes = 1;
    assert(!p::read_batch(out[6..], result, ws) && ws.error.category == e::Category.LimitExceeded);
    assert(result.columns.len == 0 && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    assert(w::reset(ws)); ws.limits = m::Limits {};
    assert(w::configure_test_cancellation_probe(ws, 30));
    assert(!p::read_batch(out[6..], result, ws) && ws.state == m::State.Cancelled && result.columns.len == 0);
    assert(w::reset(ws));
    assert(!p::read_batch("PAR1\xff\xff\xff\xffPAR1", result, ws) && ws.state == m::State.Failed);
}
fn dictionary_views() {
    var batch = c::Batch { rows: 4 };
    batch.columns.push(c::Column { kind: c::Kind.Dictionary, name: put(batch, "labels"), length: 4, null_count: 1,
        validity: put(batch, "\x0b"), data: put(batch, "\x01\0\xff\x02"), index_kind: c::Kind.U8 });
    batch.columns.push(c::Column { kind: c::Kind.Utf8View, parent: 0, length: 3, null_count: 1,
        validity: put(batch, "\x03"), data: put(batch, "\x01\0\0\0A\0\0\0\0\0\0\0\0\0\0\0\x01\0\0\0B\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0") });
    batch.columns.push(c::Column { kind: c::Kind.ListView, name: put(batch, "lists"), length: 4,
        offsets: put(batch, "\x02\0\0\0\0\0\0\0\0\0\0\0\x01\0\0\0"), data: put(batch, "\x01\0\0\0\x02\0\0\0\0\0\0\0\x01\0\0\0") });
    batch.columns.push(c::Column { kind: c::Kind.I8, parent: 2, length: 3, data: put(batch, "ABC") });
    var ws = w::DecodeWorkspace {};
    var out: u8[>..<] = [];
    require(p::write_batch(batch, "", out, ws, p::Options { encoding: p::Encoding.Dictionary, page_index: true }), ws);
    assert(w::reset(ws));
    var result = c::Batch {};
    require(p::read_batch(out, result, ws), ws);
    assert(result.columns[0].kind == c::Kind.Utf8 && c::view(result, out, result.columns[0].data) == "BA");
    assert(result.columns[0].null_count == 2 && c::view(result, out, result.columns[0].validity) == "\x03");
    assert(result.columns[1].kind == c::Kind.List && c::view(result, out, result.columns[2].data) == "CABB");
}
fn borrowed_plain(batch: c::Batch&) {
    var ws = w::DecodeWorkspace {};
    var out: u8[>..<] = [];
    require(p::write_batch(batch, "", out, ws), ws);
    assert(w::reset(ws));
    var projected = c::Batch {};
    let fields: i64[1] = [0];
    ws.limits.result_bytes = storage_size(c::Column {}) + storage_size(c::Metadata { -1, c::Buffer {}, c::Buffer {} });
    require(p::read_batch(out, projected, ws, p::Options { projection: fields }), ws);
    assert(projected.columns[0].data.external && c::view(projected, out, projected.columns[0].data) == c::view(batch, "", batch.columns[0].data));
}
fn metadata_projection() {
    var batch = c::Batch {};
    fixture(batch);
    batch.metadata.push(c::Metadata { 3, put(batch, "tag"), put(batch, "first") });
    batch.metadata.push(c::Metadata { 2, put(batch, "PARQUET:field_id"), put(batch, "2147483647") });
    batch.metadata.push(c::Metadata { 0, put(batch, "other"), put(batch, "skip") });
    batch.metadata.push(c::Metadata { 3, put(batch, "tag"), put(batch, "second") });
    var ws = w::DecodeWorkspace {};
    var out: u8[>..<] = [];
    require(p::write_batch(batch, "", out, ws, p::Options { group_rows: 2 }), ws);
    var file = p::File {};
    assert(w::reset(ws));
    require(p::read_metadata(out, file, ws), ws);
    assert(file.schema[3].id == 2147483647 && file.chunks[2].metadata_count == 2);
    assert(w::reset(ws));
    var result = c::Batch {};
    let select: i64[1] = [2];
    require(p::read_batch(out, result, ws, p::Options { projection: select }), ws);
    assert(result.metadata.len == 4 && result.metadata[0].column == 0);
    assert(c::view(result, out, result.metadata[0].key) == "PARQUET:field_id" && c::view(result, out, result.metadata[0].value) == "2147483647");
    assert(result.metadata[1].column == -1 && c::view(result, out, result.metadata[1].value) == "cats");
    assert(result.metadata[2].column == 1 && c::view(result, out, result.metadata[2].value) == "first");
    assert(result.metadata[3].column == 1 && c::view(result, out, result.metadata[3].value) == "second");
    assert(w::reset(ws));
    var seen = 0;
    let repeated: i64[2] = [1, 1];
    assert(!p::scan(out, seen, ws, p::Options { projection: repeated, group_count: 0 }, visit));
    assert(seen == 0 && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
}
fn precision_and_width() {
    var batch = c::Batch { rows: 2 };
    batch.columns.push(c::Column { kind: c::Kind.Decimal32, length: 2, nullable: false,
                                  data: put(batch, "\x63\0\0\0\x9d\xff\xff\xff"), precision: 2 });
    var ws = w::DecodeWorkspace {};
    var out: u8[>..<] = [];
    let options = p::Options { statistics: false };
    require(p::write_batch(batch, "", out, ws, options), ws);
    var file = p::File {};
    assert(w::reset(ws));
    require(p::read_metadata(out, file, ws), ws);
    var result = c::Batch {};
    assert(w::reset(ws));
    require(p::read_batch(out, result, ws), ws);
    let data = c::view(result, out, result.columns[0].data);
    assert(data.len == 32 && data[0] == 99 && data[16] == 157 && data[31] == 255);
    c::clear(result);
    // The last coefficient is now -100; sign extension alone is insufficient.
    out[file.chunks[0].data_offset + file.chunks[0].compressed - 4] = 156;
    assert(w::reset(ws));
    assert(!p::read_batch(out, result, ws) && result.columns.len == 0 && ws.accounting.result_bytes == 0);
    out.resize(0, 0); out.append("prefix");
    batch.bytes[0] = 100;
    assert(w::reset(ws));
    assert(!p::write_batch(batch, "", out, ws, options) && out == "prefix" && ws.accounting.scratch_bytes == 0);
    batch.columns[0] = c::Column { kind: c::Kind.FixedBinary, length: 2, width: 0 };
    assert(w::reset(ws));
    assert(!p::write_batch(batch, "", out, ws) && out == "prefix" && ws.error.category == e::Category.UnsupportedCapability);
}
fn index_integrity() {
    var batch = c::Batch { rows: 2 };
    batch.columns.push(c::Column { kind: c::Kind.I32, length: 2, nullable: false, data: put(batch, "\x05\0\0\0\x08\0\0\0") });
    var ws = w::DecodeWorkspace {};
    var out: u8[>..<] = [];
    require(p::write_batch(batch, "", out, ws, p::Options { page_rows: 1, page_index: true }), ws);
    // Change TYPE_ORDER to an unknown union tag without changing any bytes
    // in the data, page index, or row group metadata.
    out[out.len - 12] = 0x4c;
    var file = p::File {};
    assert(w::reset(ws));
    require(p::read_metadata(out, file, ws), ws);
    assert(!file.chunks[0].statistics.has_minimum && !file.chunks[0].statistics.has_maximum);
    var index = p::PageIndex {};
    assert(w::reset(ws));
    require(p::read_page_index(out, 0, 0, index, ws), ws);
    assert(p::page_for_row(index, 1) == 1 && !index.locations[0].statistics.has_minimum && index.boundary_order == -1);
    p::clear_index(index);
    // The last null count is two on a page of just one non-repeated row.
    let bounds = file.chunks[0].column_index;
    out[bounds.offset + bounds.length - 2] = 4;
    assert(w::reset(ws));
    assert(!p::read_page_index(out, 0, 0, index, ws));
    assert(index.locations.len == 0 && index.rows == 0 && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
}
fn indexed_float_bounds() {
    // A null-only page followed by [NaN, 1], [-2, 4], [2, NaN].
    var batch = c::Batch { rows: 8 };
    batch.columns.push(c::Column { kind: c::Kind.F32, length: 8, null_count: 2, validity: put(batch, "\xfc"),
        data: put(batch, "\0\0\0\0\0\0\0\0\0\0\xc0\x7f\0\0\x80\x3f\0\0\0\xc0\0\0\x80\x40\0\0\0\x40\0\0\xc0\x7f") });
    var ws = w::DecodeWorkspace {};
    var out: u8[>..<] = [];
    require(p::write_batch(batch, "", out, ws, p::Options { page_rows: 2, page_index: true }), ws);
    var file = p::File {};
    assert(w::reset(ws));
    require(p::read_metadata(out, file, ws), ws);
    let stats = file.chunks[0].statistics;
    assert(stats.nulls == 2 && stats.nans == 2 && stats.has_minimum && stats.has_maximum);
    assert(p::span(out, stats.minimum) == "\0\0\0\xc0" && p::span(out, stats.maximum) == "\0\0\x80\x40");
    var index = p::PageIndex {};
    assert(w::reset(ws));
    require(p::read_page_index(out, 0, 0, index, ws), ws);
    assert(index.locations[0].all_null && index.locations[0].statistics.nans == 0);
    assert(index.locations[1].statistics.nans == 1 && index.locations[3].statistics.nans == 1);
    assert(p::span(out, index.locations[3].statistics.maximum) == "\0\0\0\x40");
    p::clear_index(index);
    // Omitting the final NaN is plausible locally but contradicts the footer.
    let bounds = file.chunks[0].column_index;
    out[bounds.offset + bounds.length - 2] = 0;
    assert(w::reset(ws));
    assert(!p::read_page_index(out, 0, 0, index, ws) && index.locations.len == 0 && ws.accounting.result_bytes == 0);
}
fn boolean_dictionary() {
    // V1 dictionary page [false, true], then one 1-bit packed run [1,0,1].
    var input: u8[>..<] = [];
    input.append("PAR1\x15\x04\x15\x02\x15\x02\x4c\x15\x04\x15\0\0\0\x02");
    input.append("\x15\0\x15\x06\x15\x06\x2c\x15\x06\x15\x10\x15\x06\x15\x06\0\0\x01\x03\x05");
    let footer = input.len;
    input.append("\x15\x02\x19\x2c\x48\x01s\x15\x02\0\x15\0\x25\0\x18\x01b\0\x16\x06\x19\x1c");
    input.append("\x19\x1c\x26\0\x1c\x15\0\x19\x25\0\x10\x19\x18\x01b\x15\0\x16\x06\x16\x44\x16\x44\x26\x24\x26\x08\0\0");
    let totals = input.len;
    input.append("\x16\x44\x16\x06\0\0\0\0\0\0PAR1");
    p::set32(input, input.len - 8, input.len - 8 - footer);
    var ws = w::DecodeWorkspace {};
    var result = c::Batch {};
    require(p::read_batch(input, result, ws), ws);
    assert(result.rows == 3 && result.columns[0].kind == c::Kind.Bool && c::view(result, input, result.columns[0].data) == "\x05");
    // A two-bit RLE run points just past the final dictionary entry.
    c::clear(result);
    input[footer - 3] = 2; input[footer - 2] = 6; input[footer - 1] = 2;
    assert(w::reset(ws));
    assert(!p::read_batch(input, result, ws) && ws.error.category == e::Category.Syntax && result.columns.len == 0);
    // RowGroup.total_byte_size must include both pages and their headers.
    input[totals + 1] -= 2;
    var file = p::File {};
    assert(w::reset(ws));
    assert(!p::read_metadata(input, file, ws) && ws.error.category == e::Category.Syntax);
    assert(file.schema.len == 0 && file.groups.len == 0 && ws.accounting.result_bytes == 0);
}
fn legacy_split_list() {
    // V1 repeated INT32 [[7, 8], [], [9]]. The second Snappy page
    // continues the first row. Its repetition/definition levels are
    // [1,0,0] and [1,0,1], so only the last two entries start new rows.
    var input: u8[>..<] = [];
    input.append("PAR1\x15\0\x15\x20\x15\x24\x2c\x15\x02\x15\0\x15\x06\x15\x06\0\0");
    input.append("\x10\x3c\x02\0\0\0\x02\0\x02\0\0\0\x02\x01\x07\0\0\0");
    input.append("\x15\0\x15\x28\x15\x2c\x2c\x15\x06\x15\0\x15\x06\x15\x06\0\0");
    input.append("\x14\x4c\x02\0\0\0\x03\x01\x02\0\0\0\x03\x05\x08\0\0\0\x09\0\0\0");
    let footer = input.len;
    input.append("\x15\x02\x19\x2c\x48\x01s\x15\x02\0\x15\x02\x25\x04\x18\x01i\0\x16\x06\x19\x1c");
    input.append("\x19\x1c\x26\0\x1c\x15\x02\x19\x25\0\x06\x19\x18\x01i\x15\x02\x16\x08\x16\x8c\x01\x16\x94\x01");
    // Zero dictionary offset, null_count=1 and an old list extension
    // at field 15, followed by the group's compressed byte total.
    input.append("\x26\x08\x26\0\x1c\x36");
    let nulls = input.len;
    input.append("\x02\0\x39\x1c\0\0\0");
    let totals = input.len;
    input.append("\x16\x94\x01\x16\x06\0\0\0\0\0\0PAR1");
    p::set32(input, input.len - 8, input.len - 8 - footer);
    var ws = w::DecodeWorkspace {};
    var file = p::File {};
    require(p::read_metadata(input, file, ws), ws);
    assert(file.groups[0].uncompressed == 70 && file.chunks[0].compressed == 74);
    assert(file.chunks[0].dictionary_offset == -1 && file.chunks[0].bloom_size == -1);
    var result = c::Batch {};
    assert(w::reset(ws));
    require(p::read_batch(input, result, ws), ws);
    assert(result.rows == 3 && result.columns[0].kind == c::Kind.List && !result.columns[0].nullable);
    assert(c::view(result, input, result.columns[0].offsets) == "\0\0\0\0\x02\0\0\0\x02\0\0\0\x03\0\0\0");
    assert(c::view(result, input, result.columns[1].data) == "\x07\0\0\0\x08\0\0\0\x09\0\0\0");
    c::clear(result);
    input[nulls] = 4;
    assert(w::reset(ws));
    assert(!p::read_batch(input, result, ws) && ws.error.category == e::Category.Syntax && result.columns.len == 0);
    input[nulls] = 2;
    input[totals + 1] -= 2;
    p::clear_file(file);
    assert(w::reset(ws));
    assert(!p::read_metadata(input, file, ws) && file.groups.len == 0 && ws.accounting.result_bytes == 0);
}
fn visit_dictionary(seen: i64&, group: i64, batch: c::Batch&, input: const u8[:]) -> bool {
    assert(group == seen && batch.columns.len == 1);
    let data = c::view(batch, input, batch.columns[0].data);
    if group == 0 { assert(batch.rows == 0 && data.len == 0); }
    else { assert(batch.rows == 3 && data == "\x09\0\0\0\x07\0\0\0\x09\0\0\0"); }
    seen++;
    return true;
}
fn legacy_dictionary_index() {
    // Empty group, then a PLAIN dictionary [7,9] and PLAIN_DICTIONARY
    // data page with three IDs [1,0,1] in a 256-value packed block.
    var input: u8[>..<] = [];
    input.append("PAR1\x15\x04\x15\x10\x15\x10\x4c\x15\x04\x15\0\0\0\x07\0\0\0\x09\0\0\0");
    let start = input.len;
    input.append("\x15\0\x15\x44\x15\x44\x2c\x15\x06\x15\x04\x15\x06\x15\x06\0\0\x01\x41\x05");
    input.resize(input.len + 31, 0);
    let index_at = input.len;
    input.append("\x19\x1c\x16\x32\x15\x66\x16\0\0\0");
    let footer = input.len;
    input.append("\x15\x02\x19\x2c\x48\x01s\x15\x02\0\x15\x02\x25\0\x18\x01i\0\x16\x06\x19\x2c");
    input.append("\x19\x1c\x26\0\x1c\x15\x02\x19\x15\0\x19\x18\x01i\x15\0\x16\0\x16\0\x16\0\x26\0\0\0\x16\0\x16\0\0");
    // Only the dictionary data encoding is listed; data_page_offset points
    // to the dictionary, while the offset index points to the IDs.
    input.append("\x19\x1c\x26\0\x1c\x15\x02\x19\x15\x04\x19\x18\x01i\x15\0\x16\x06\x16\x90\x01\x16\x90\x01");
    input.append("\x26\x08\0\x16\x98\x01\x15\x14\0\x16\x90\x01\x16\x06\0\0\0\0\0\0PAR1");
    p::set32(input, input.len - 8, input.len - 8 - footer);
    var ws = w::DecodeWorkspace {};
    var seen = 0;
    require(p::scan(input, seen, ws, visit_dictionary), ws);
    assert(seen == 2 && ws.accounting.result_bytes == 0);
    var index = p::PageIndex {};
    assert(w::reset(ws));
    require(p::read_page_index(input, 1, 0, index, ws), ws);
    assert(p::page_for_row(index, 2) == 0 && index.locations[0].bytes.offset == start);
    p::clear_index(index);
    // The index must not start inside the dictionary payload.
    input[index_at + 3] -= 2;
    assert(w::reset(ws));
    assert(!p::read_page_index(input, 1, 0, index, ws) && index.locations.len == 0);
}
fn fixed_delta() {
    var batch = c::Batch { rows: 2 };
    batch.bytes.resize(128, 1);
    batch.bytes[127] = 2;
    batch.columns.push(c::Column { kind: c::Kind.FixedBinary, length: 2, width: 64, data: c::Buffer { 0, 128 } });
    var ws = w::DecodeWorkspace {};
    ws.limits.string_bytes = 32;
    var out: u8[>..<] = [];
    require(p::write_batch(batch, "", out, ws, p::Options { encoding: p::Encoding.Delta, statistics: false }), ws);
    var result = c::Batch {};
    assert(w::reset(ws));
    require(p::read_batch(out, result, ws), ws);
    assert(result.columns[0].width == 64 && c::view(result, out, result.columns[0].data) == batch.bytes);
}
fn bounded_dictionary() {
    var batch = c::Batch { rows: 1024 };
    batch.bytes.resize(4096, 0);
    batch.columns.push(c::Column { kind: c::Kind.I32, length: 1024, nullable: false, data: c::Buffer { 0, 4096 } });
    var ws = w::DecodeWorkspace {};
    ws.limits.scratch_bytes = 16384;
    var out: u8[>..<] = [];
    require(p::write_batch(batch, "", out, ws, p::Options { encoding: p::Encoding.Dictionary, dictionary_limit: 4 }), ws);
    var result = c::Batch {};
    assert(w::reset(ws));
    // An RLE run of IDs must not need a 4 KiB temporary index array.
    ws.limits.scratch_bytes = 2048;
    require(p::read_batch(out, result, ws), ws);
    assert(result.rows == 1024 && c::view(result, out, result.columns[0].data) == batch.bytes);
}
fn page_integrity() {
    var batch = c::Batch {};
    fixture(batch);
    batch.metadata.push(c::Metadata { -1, put(batch, "ARROW:schema"), put(batch, "opaque") });
    var ws = w::DecodeWorkspace {};
    var out: u8[>..<] = [];
    require(p::write_batch(batch, "", out, ws, p::Options { page_version: 1, page_rows: 2 }), ws);
    var file = p::File {};
    assert(w::reset(ws));
    require(p::read_metadata(out, file, ws), ws);
    var result = c::Batch {};
    let all: i64[3] = [0, 1, 2];
    assert(w::reset(ws));
    require(p::read_batch(out, result, ws, p::Options { projection: all }), ws);
    assert(result.metadata.len == 2 && c::view(result, out, result.metadata[1].key) == "ARROW:schema");
    c::clear(result);
    // V1 encoding: PLAIN -> BYTE_STREAM_SPLIT. Same byte count, different
    // values; only the footer reveals that this header has been corrupted.
    let encoding = file.chunks[0].data_offset + 10;
    out[encoding] = 18;
    let nested: i64[1] = [2];
    assert(w::reset(ws));
    require(p::read_batch(out, result, ws, p::Options { projection: nested }), ws);
    assert(result.metadata.len == 1 && result.columns[1].length == 5);
    c::clear(result);
    assert(w::reset(ws));
    assert(!p::read_batch(out, result, ws) && ws.error.category == e::Category.Syntax && result.columns.len == 0);
    out[encoding] = 0;
    // Change the column null count from one to two. All individual page
    // levels and the physical values remain intact.
    out[file.chunks[1].statistics.maximum.offset - 3] = 4;
    assert(w::reset(ws));
    assert(!p::read_batch(out, result, ws) && ws.error.category == e::Category.Syntax);
    assert(result.rows == 0 && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
}
fn map_value_repetition() {
    var batch = c::Batch { rows: 1 };
    batch.columns.push(c::Column { kind: c::Kind.Map, length: 1, offsets: put(batch, "\0\0\0\0\x01\0\0\0") });
    batch.columns.push(c::Column { kind: c::Kind.Struct, length: 1, parent: 0, nullable: false });
    batch.columns.push(c::Column { kind: c::Kind.I8, length: 1, parent: 1, nullable: false, data: put(batch, "k") });
    batch.columns.push(c::Column { kind: c::Kind.I8, length: 1, parent: 1, data: put(batch, "v") });
    var ws = w::DecodeWorkspace {};
    var out: u8[>..<] = [];
    require(p::write_batch(batch, "", out, ws), ws);
    var file = p::File {};
    assert(w::reset(ws));
    require(p::read_metadata(out, file, ws), ws);
    // Replace OPTIONAL by REPEATED immediately before the value field name.
    out[file.schema[file.leaves[1]].name.offset - 3] = 4;
    var result = c::Batch {};
    assert(w::reset(ws));
    assert(!p::read_batch(out, result, ws, p::Options { group_count: 0 }) && ws.error.category == e::Category.Syntax);
    assert(result.columns.len == 0 && ws.accounting.result_bytes == 0);
}
fn compressed_page_bounds() {
    var batch = c::Batch { rows: 1 };
    batch.bytes.resize(4096, 'x');
    batch.columns.push(c::Column { kind: c::Kind.Binary, length: 1,
        offsets: put(batch, "\0\0\0\0\0\x10\0\0"), data: c::Buffer { 0, 4096 } });
    for codec in [p::Compression.Snappy, p::Compression.Gzip, p::Compression.Zstd, p::Compression.Lz4Raw] {
        var ws = w::DecodeWorkspace {};
        var out: u8[>..<] = [];
        let options = p::Options { compression: codec, page_version: if codec == p::Compression.Gzip { 1 } else { 2 },
            encoding: if codec == p::Compression.Lz4Raw { p::Encoding.Dictionary } else { p::Encoding.Plain } };
        require(p::write_batch(batch, "", out, ws, options), ws);
        // Shrink the first page's two-byte zigzag uncompressed_page_size by
        // 4032 bytes, leaving just 68 bytes for the BYTE_ARRAY after levels.
        out[8] = 1;
        var result = c::Batch {};
        assert(w::reset(ws));
        assert(!p::read_batch(out, result, ws) && ws.error.category == e::Category.Syntax);
        assert(ws.accounting.peak_components.byte_spool <= 74 && ws.accounting.scratch_bytes == 0);
        assert(result.columns.len == 0 && ws.accounting.result_bytes == 0);
    }
}
fn main() {
    var batch = c::Batch {};
    fixture(batch);
    roundtrip(batch, p::Encoding.Plain, p::Compression.Uncompressed, 1);
    roundtrip(batch, p::Encoding.Dictionary, p::Compression.Snappy, 2);
    roundtrip(batch, p::Encoding.Delta, p::Compression.Gzip, 1);
    roundtrip(batch, p::Encoding.DeltaLength, p::Compression.Lz4Raw, 2);
    roundtrip(batch, p::Encoding.ByteStreamSplit, p::Compression.Zstd, 1);
    roundtrip(batch, p::Encoding.Rle, p::Compression.Uncompressed, 2);
    projection(batch);
    limits(batch);
    dictionary_views();
    borrowed_plain(batch);
    metadata_projection();
    precision_and_width();
    index_integrity();
    indexed_float_bounds();
    boolean_dictionary();
    legacy_split_list();
    legacy_dictionary_index();
    fixed_delta();
    bounded_dictionary();
    page_integrity();
    map_value_repetition();
    compressed_page_bounds();
}
