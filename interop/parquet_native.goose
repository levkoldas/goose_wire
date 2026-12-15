import std;
import os;
import goose_wire from "../goose_wire";
import goose_wire.columnar;
import goose_wire.workspace;
import goose_wire.parquet;
namespace p = goose_wire_parquet;
namespace c = goose_wire_columnar;
namespace w = goose_wire_workspace;

fn generate(batch: c::Batch&) {
    batch.rows = 4;
    batch.bytes.append("idsok\xff\xff\xff\xff\0\0\0\0\x09\0\0\0\x01\x02\x03\x04\x0d\x09");
    batch.columns.push(c::Column { kind: c::Kind.I32, name: c::Buffer { 0, 3 }, length: 4, nullable: false, data: c::Buffer { 5, 16 } });
    batch.columns.push(c::Column { kind: c::Kind.Bool, name: c::Buffer { 3, 2 }, length: 4, null_count: 1,
        validity: c::Buffer { 21, 1 }, data: c::Buffer { 22, 1 } });
}
fn transcode(input_path: const u8[:], output_path: const u8[:], options: p::Options) {
    var ws = w::DecodeWorkspace {};
    var input: u8[>..] = [];
    var out: u8[>..<] = [];
    var batch = c::Batch {};
    if input_path == "generate" { generate(batch); }
    else {
        assert(read_file(input_path, input));
        if !p::read_batch(input, batch, ws) {
            print("read ", input_path, " at ", ws.error.offset, ": ", ws.error.detail); assert(false);
        }
        assert(w::reset(ws));
        var file = p::File {};
        assert(p::read_metadata(input, file, ws));
        assert(w::reset(ws));
        if file.groups.len > 0 && file.groups[0].rows > 0 && file.chunks[0].offset_index.length != 0 {
            var index = p::PageIndex {};
            assert(p::read_page_index(input, 0, 0, index, ws));
            assert(p::page_for_row(index, file.groups[0].rows - 1) == index.locations.len - 1);
            assert(w::reset(ws));
        }
    }
    if !p::write_batch(batch, input, out, ws, options) {
        print("write ", input_path, " at ", ws.error.offset, ": ", ws.error.detail); assert(false);
    }
    assert(write_file(output_path, out));
}
fn main() {
    let argv = args();
    assert((argv.len - 1) % 5 == 0);
    for i in (argv.len - 1) / 5 {
        let at = 1 + i * 5;
        var compression = p::Compression.Uncompressed;
        if argv[at] == "snappy" { compression = p::Compression.Snappy; }
        else if argv[at] == "zstd" { compression = p::Compression.Zstd; }
        else if argv[at] == "lz4" { compression = p::Compression.Lz4Raw; }
        else if argv[at] == "gzip" { compression = p::Compression.Gzip; }
        else { assert(argv[at] == "none"); }
        var encoding = p::Encoding.Plain;
        let mode = argv[at + 1];
        if mode == "dictionary" { encoding = p::Encoding.Dictionary; }
        else if mode == "delta" { encoding = p::Encoding.Delta; }
        else if mode == "length" { encoding = p::Encoding.DeltaLength; }
        else if mode == "split" { encoding = p::Encoding.ByteStreamSplit; }
        else if mode == "rle" { encoding = p::Encoding.Rle; }
        else if mode == "auto" { encoding = p::Encoding.Auto; }
        else { assert(mode == "plain"); }
        let options = p::Options { compression: compression, encoding: encoding, page_version: if argv[at + 2] == "1.0" { 1 } else { 2 },
            page_rows: 137, group_rows: 313, checksum: true, page_index: true };
        transcode(argv[at + 3], argv[at + 4], options);
    }
}
