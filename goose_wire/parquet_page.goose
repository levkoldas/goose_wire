// https://github.com/apache/parquet-format/blob/master/Compression.md
// https://parquet.apache.org/docs/file-format/data-pages/checksumming/
// V2 levels precede the compressed data; the CRC covers both, in wire order.
namespace goose_wire_parquet;
namespace w = goose_wire_workspace;
namespace t = goose_wire_thrift;
namespace d = goose_wire_deflate;
import std;
import binary;
import parquet_metadata;
import workspace;
import thrift_protocol;
import snappy;
import lz4;
import zstd;
import deflate;

struct Page {
    kind: i64 = 0, count: i64 = 0, nulls: i64 = 0, rows: i64 = 0,
    encoding: i64 = 0, definition: i64 = -1, repetition: i64 = -1,
    def_encoding: i64 = 3, rep_encoding: i64 = 3,
    size: i64 = 0, stored: i64 = 0, compressed: bool = true,
    statistics: Statistics = Statistics {}
}
// Dictionary entries are PLAIN under either page tag. Some writers list
// only the data-page dictionary encoding in ColumnMetaData.encodings.
fn dictionary_header(page: const Page&, chunk: const Chunk&) -> bool {
    let encodings = (1 as u64 << 0) | (1 as u64 << 2) | (1 as u64 << 8);
    return page.kind == 2 && (page.encoding == 0 || page.encoding == 2) && chunk.encodings & encodings != 0;
}
fn page_header(input: const u8[:], r: t::Reader&, page: Page&, verify_crc: bool = true) -> bool {
    var a = Record {};
    var sub = -1;
    loop {
        let id, ok = next(input, r, a, "iiiiSSSS", 7);
        if !ok { return false; }
        if id == 0 { break; }
        if sub >= 0 { return t::bad(r, "multiple Parquet page kinds"); }
        sub = id - 5;
        var b = Record {};
        if sub == 1 {
            if !t::skip(input, r, t::Field { t::STRUCT }) { return false; }
        } else if sub == 2 {
            if !scalars(input, r, b, "iib", 3) { return false; }
            page.count = b.v[1]; page.encoding = b.v[2];
        } else {
            let v2 = sub == 3;
            loop {
                let field, valid = next(input, r, b, if v2 { "iiiiiibS" } else { "iiiiS" }, if v2 { 63 } else { 15 });
                if !valid { return false; }
                if field == 0 { break; }
                if !read_statistics(input, r, page.statistics) { return false; }
            }
            page.count = b.v[1];
            if v2 {
                page.nulls = b.v[2]; page.rows = b.v[3]; page.encoding = b.v[4];
                page.definition = b.v[5]; page.repetition = b.v[6]; page.compressed = optional(b, 7, 1) != 0;
                if page.nulls < 0 || page.nulls > page.count || page.rows < 0 || page.rows > page.count ||
                   (page.rows == 0 && page.count != 0) || page.definition < 0 || page.repetition < 0 {
                    return t::bad(r, "invalid Parquet V2 counts");
                }
            } else {
                page.encoding = b.v[2]; page.def_encoding = b.v[3]; page.rep_encoding = b.v[4];
            }
        }
    }
    page.kind = a.v[1]; page.size = a.v[2]; page.stored = a.v[3];
    let levels = if sub == 3 { page.definition + page.repetition } else { 0 };
    if sub < 0 || page.kind != sub || page.count < 0 || page.encoding < 0 ||
       page.size < levels || page.stored < levels || page.stored > input.len - r.at {
        return t::bad(r, "invalid Parquet page header or length");
    }
    if verify_crc && has(a, 4) {
        let crc, valid = d::checked_crc32(input[r.at..r.at + page.stored], r.ws, r.at as u64);
        if !valid || crc != (a.v[4] as! u32) { return t::bad(r, "Parquet page CRC mismatch"); }
    }
    return true;
}
fn codec_id(codec: Compression) -> i64 {
    match codec { Uncompressed => 0, Snappy => 1, Gzip => 2, Zstd => 6, Lz4Raw => 7, }
}
fn compress_page(codec: i64, data: const u8[:], out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    match codec {
        1 => goose_wire_snappy::compress(data, out, ws), 2 => d::gzip(data, out, ws),
        6 => goose_wire_zstd::compress(data, out, ws), 7 => goose_wire_lz4::compress(data, out, ws),
        _ => unsupported(ws, 0, "unsupported Parquet compressor"),
    }
}
fn decompress_page(codec: i64, data: const u8[:], out: u8[>..<]&, expected: i64, ws: w::DecodeWorkspace&) -> bool {
    if !w::admit_extent(ws, ws.accounting.scratch_bytes, expected as u64, ws.limits.scratch_bytes, 0, "Parquet inflated page limit") { return false; }
    if codec == 1 { if !goose_wire_snappy::decompress(data, out, ws, expected) { return false; } }
    else if codec == 2 {
        let n, ok = d::gunzip(data, out, ws, expected);
        if !ok || n != data.len as u64 { return invalid(ws, 0, "invalid Parquet GZIP stream"); }
    } else if codec == 6 { if !goose_wire_zstd::decompress(data, out, ws, expected) { return false; } }
    else if codec == 7 { if !goose_wire_lz4::decompress(data, out, ws, expected) { return false; } }
    else { return unsupported(ws, 0, "unsupported Parquet compression codec"); }
    return out.len == expected || invalid(ws, 0, "Parquet inflated page length mismatch");
}
// A writer belongs to a single Compact record. Delta field ids are local to
// that record; every nested struct has its own independent previous id.
struct Sink { p: t::Writer&, prev: i16 = 0 }
fn field(s: Sink&, id: i16, kind: u8, b: bool = false) -> bool {
    if !t::write_field(s.p, s.prev, id, kind, b) { return false; }
    s.prev = id;
    return true;
}
fn integer(s: Sink&, id: i16, value: i64, kind: u8 = t::I32) -> bool {
    return field(s, id, kind) && t::write_integer(s.p, kind, value);
}
fn string_field(s: Sink&, id: i16, text: const u8[:]) -> bool {
    return field(s, id, t::STRING) && t::write_binary(s.p, text);
}
fn list_field(s: Sink&, id: i16, count: i64, kind: u8 = t::STRUCT) -> bool {
    return count <= 0x7FFFFFFF && field(s, id, t::LIST) && t::write_collection(s.p, t::LIST, t::Collection { value: kind, count: count as u64 });
}
fn emit_page(p: t::Writer&, page: Page&, prefix: const u8[:], payload: const u8[:], checksum: bool) -> bool {
    page.stored = prefix.len + payload.len;
    var h = Sink { p };
    if !integer(h, 1, page.kind) || !integer(h, 2, page.size) || !integer(h, 3, page.stored) { return false; }
    if checksum {
        let crc, ok = d::checked_crc32(prefix, p.ws);
        if !ok || !w::work(p.ws, payload.len as u64, 0) { return false; }
        var sum = crc;
        var at = 0;
        while at < payload.len {
            let n = min(256, payload.len - at);
            sum = d::crc32(payload[at..at + n], sum);
            if !w::cancellation_probe(p.ws, n as u64, at as u64) { return false; }
            at += n;
        }
        if !integer(h, 4, sum as! i32) { return false; }
    }
    if !field(h, (5 + page.kind) as i16, t::STRUCT) { return false; }
    var body = Sink { p };
    if !integer(body, 1, page.count) { return false; }
    if page.kind == 3 {
        if !integer(body, 2, page.nulls) || !integer(body, 3, page.rows) || !integer(body, 4, page.encoding) ||
           !integer(body, 5, page.definition) || !integer(body, 6, page.repetition) || !field(body, 7, t::BOOL, page.compressed) { return false; }
    } else {
        if !integer(body, 2, page.encoding) || (page.kind == 0 && (!integer(body, 3, 3) || !integer(body, 4, 3))) { return false; }
    }
    return t::write_stop(p) && t::write_stop(p) && t::emit(p, prefix) && t::emit(p, payload);
}
fn write_page(out: u8[>..<]&, ws: w::DecodeWorkspace&, chunk: Chunk&, page: Page&, data: const u8[:], checksum: bool) -> bool {
    var p = t::Writer { out, ws };
    let prefix = if page.kind == 3 { page.definition + page.repetition } else { 0 };
    page.size = data.len;
    let start = p.out.len;
    var compressed: u8[>..<] = [];
    page.compressed = chunk.codec != 0 && (page.kind != 3 || data.len > prefix);
    if page.compressed && !compress_page(chunk.codec, data[prefix..], compressed, p.ws) { return false; }
    if page.kind == 3 && compressed.len >= data.len - prefix { page.compressed = false; }
    if page.compressed {
        if !emit_page(p, page, data[..prefix], compressed, checksum) { return false; }
    } else if !emit_page(p, page, data[..prefix], data[prefix..], checksum) { return false; }
    let n = p.out.len - start;
    chunk.compressed += n; chunk.uncompressed += n - page.stored + page.size;
    chunk.encodings |= 1 as u64 << page.encoding;
    return true;
}
