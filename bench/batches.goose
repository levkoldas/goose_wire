// Measure public batch operations on the same physical input. Setup, checks,
// conversion to stable input storage and teardown are outside both intervals.
import std;
import os;
import binary;
import goose_wire from "../goose_wire";
import goose_wire.columnar;
import goose_wire.arrow_ipc;
import goose_wire.parquet;
import goose_wire.orc;
import goose_wire.workspace;
namespace c = goose_wire_columnar;
namespace w = goose_wire_workspace;
namespace a = goose_wire_arrow_ipc;
namespace p = goose_wire_parquet;
namespace o = goose_wire_orc;

fn fixture(batch: c::Batch&, data: u8[>..]&) {
    batch.rows = 4096;
    batch.bytes.append("idlabel");
    for i in batch.rows { binary::write_i64le(data, i * 17 - 30000); }
    let offsets = data.len;
    for i in 0..(batch.rows + 1) { binary::write_u32le(data, (i * 5) as u32); }
    let text = data.len;
    for i in batch.rows { data.append(if (i & 3) == 0 { "café" } else { "green" }); }
    batch.columns.push(c::Column { kind: c::Kind.I64, name: c::Buffer { 0, 2 }, length: batch.rows,
        nullable: false, data: c::Buffer { 0, offsets, true } });
    batch.columns.push(c::Column { kind: c::Kind.Utf8, name: c::Buffer { 2, 5 }, length: batch.rows,
        nullable: false, offsets: c::Buffer { offsets, text - offsets, true }, data: c::Buffer { text, data.len - text, true } });
}
fn measure<O, Write, Read>(name: const u8[:], batch: c::Batch&, data: const u8[:], options: O) {
    var writer = w::DecodeWorkspace {};
    var reader = w::DecodeWorkspace {};
    var out: u8[>..<] = [];
    var input: u8[>..] = [];
    var result = c::Batch {};
    for sample in 6 {
        let start = clock_ns();
        let encoded = Write(batch, data, out, writer, options);
        let written = clock_ns();
        if !encoded { abort(writer.error.detail); }
        assert(writer.accounting.output_bytes == out.len && writer.accounting.scratch_bytes == 0);
        if sample == 0 { input.append(out); } else { assert(input == out); }
        let before = clock_ns();
        let decoded = Read(input, result, reader, options);
        let after = clock_ns();
        if !decoded { abort(reader.error.detail); }
        assert(reader.accounting.scratch_bytes == 0 && result.rows == batch.rows && result.columns.len == 2);
        for col, i in result.columns {
            let expected = batch.columns[i];
            assert(col.kind == expected.kind && col.null_count == 0 && col.length == expected.length);
            assert(c::view(result, input, col.name) == c::view(batch, data, expected.name));
            assert(c::view(result, input, col.data) == c::view(batch, data, expected.data));
            assert(c::view(result, input, col.offsets) == c::view(batch, data, expected.offsets));
        }
        if sample != 0 {
            print(name, ",", sample, ",", batch.rows, ",", out.len, ",", written - start, ",", after - before,
                ",", writer.accounting.peak_scratch_bytes, ",", reader.accounting.peak_scratch_bytes, ",", reader.accounting.peak_result_bytes);
        }
        c::clear(result);
        out.resize(0, 0);
        assert(w::reset(writer) && w::reset(reader));
    }
}
fn main() {
    var batch = c::Batch {};
    var data: u8[>..] = [];
    fixture(batch, data);
    print("format,sample,rows,wire_bytes,write_ns,read_ns,write_peak_scratch,read_peak_scratch,read_peak_result");
    measure("arrow-ipc", batch, data, a::Options {}, a::write_batch, a::read_batch);
    measure("parquet", batch, data, p::Options {}, p::write_batch, p::read_batch);
    measure("orc", batch, data, o::Options {}, o::write_batch, o::read_batch);
}
