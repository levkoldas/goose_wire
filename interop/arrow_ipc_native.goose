import std;
import os;
import goose_wire from "../goose_wire";
import goose_wire.workspace;
import goose_wire.columnar;
import goose_wire.arrow_ipc;
namespace A = goose_wire_arrow_ipc;
namespace W = goose_wire_workspace;
namespace C = goose_wire_columnar;

fn generated(path: const u8[:], options: A::Options) {
    var batch = C::Batch { rows: 4 };
    let source = "flagswords\x0B\x09\x00\x00\x00\x00\x01\x00\x00\x00\x03\x00\x00\x00\x03\x00\x00\x00\x04\x00\x00\x00aΩz";
    batch.columns.push(C::Column { kind: C::Kind.Bool, name: C::Buffer { 0, 5, true }, length: 4, null_count: 1,
        validity: C::Buffer { 10, 1, true }, data: C::Buffer { 11, 1, true } });
    batch.columns.push(C::Column { kind: C::Kind.Utf8, name: C::Buffer { 5, 5, true }, length: 4,
        offsets: C::Buffer { 12, 20, true }, data: C::Buffer { 32, 4, true } });
    var out: u8[>..<] = [];
    var ws = W::DecodeWorkspace {};
    var writer = A::Writer { batch, source, out, ws, options };
    assert(A::begin_writer(writer));
    assert(A::append_batch(writer, batch, source, [A::KeyValue { "index", "0" }]));
    assert(A::append_batch(writer, batch, source, [A::KeyValue { "index", "1" }]));
    assert(A::finish_writer(writer));
    assert(write_file(path, out));
}
fn transcode(path: const u8[:], output: const u8[:], options: A::Options) {
    var input: u8[>..] = [];
    assert(read_file(path, input));
    var reader = A::Reader {};
    var batch = C::Batch {};
    var ws = W::DecodeWorkspace {};
    var out: u8[>..<] = [];
    loop {
        let present, ok = A::read_next(input, reader, batch, ws);
        if !ok { print("reading ", path, " #", reader.index, " at ", ws.error.offset, ": ", ws.error.detail); assert(false); }
        if !present { break; }
        assert(W::reset(ws));
        if !A::write_batch(batch, input, out, ws, options) {
            print("writing ", path, " #", reader.index, " at ", ws.error.offset, ": ", ws.error.detail);
            assert(false);
        }
        assert(write_file(str(output, reader.index), out));
        out.resize(0, 0);
        C::clear(batch);
        assert(W::reset(ws));
    }
}
fn main() {
    let argv = args();
    assert((argv.len - 1) % 4 == 0);
    for i in (argv.len - 1) / 4 {
        let at = 1 + 4 * i;
        let container = if argv[at] == "file" { A::Container.File } else { A::Container.Stream };
        let codec = if argv[at + 1] == "lz4" { A::Compression.LZ4Frame } else if argv[at + 1] == "zstd" { A::Compression.Zstd } else { A::Compression.None };
        let options = A::Options { container: container, compression: codec };
        if argv[at + 2] == "generate" { generated(argv[at + 3], options); }
        else { transcode(argv[at + 2], argv[at + 3], options); }
    }
}
