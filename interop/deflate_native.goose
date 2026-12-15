// Batch driver for deflate_run.py. Each record is independent; prefixes in
// the destination catch accidental use of prior output as codec history.
import std;
import os;
import binary;
import goose_wire from "../goose_wire";
import goose_wire.model;
import goose_wire.workspace;
import goose_wire.error;
import goose_wire.deflate;
namespace d = goose_wire_deflate;
namespace w = goose_wire_workspace;
namespace m = goose_wire_model;

fn pack(kind: u8, data: const u8[:], out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    if kind == 0 { return d::deflate(data, out, ws); }
    if kind == 1 { return d::zlib(data, out, ws); }
    return d::gzip(data, out, ws);
}
fn unpack(kind: u8, data: const u8[:], out: u8[>..<]&, ws: w::DecodeWorkspace&) -> u64, bool {
    if kind == 0 { return d::inflate(data, out, ws); }
    if kind == 1 { return d::unzlib(data, out, ws); }
    return d::gunzip(data, out, ws);
}
fn main() {
    assert(arg_count() == 3);
    var source: u8[>..] = []; arg(1, source);
    var target: u8[>..] = []; arg(2, target);
    var input: u8[>..] = []; assert(read_file(source, input));
    var result: u8[>..] = [];
    var ws = w::DecodeWorkspace {};
    var out: u8[>..<] = []; out.append("keep");
    var pos = 0;
    while pos < input.len {
        assert(input.len - pos >= 6);
        let kind = input[pos]; let op = input[pos + 1];
        let n = binary::u32le(input, pos + 2) as i64; pos += 6;
        assert(kind <= 2 && op <= 2 && input.len - pos >= n);
        let data = input[pos..pos + n]; pos += n;
        assert(w::reset(ws) && w::begin(ws, m::Format.Parquet, ws.limits, 0));
        out.resize(4, 0);
        var used = n as u64;
        if op == 0 { assert(pack(kind, data, out, ws)); }
        else {
            let count, ok = unpack(kind, data, out, ws);
            assert(ok == (op == 1));
            if !ok {
                assert(out.len == 4 && count == 0 && ws.error.offset <= n as u64);
                assert(ws.error.category == goose_wire_error::Category.Syntax ||
                       ws.error.category == goose_wire_error::Category.UnexpectedEnd ||
                       ws.error.category == goose_wire_error::Category.UnsupportedCapability);
            }
            used = count;
        }
        assert(out[..4] == "keep" && ws.accounting.scratch_bytes == (out.len - 4) as u64);
        assert(ws.accounting.input_bytes == 0 && ws.accounting.output_bytes == 0);
        binary::write_u32le(result, used as u32);
        binary::write_u32le(result, (out.len - 4) as u32);
        result.append(out[4..]);
    }
    assert(write_file(target, result));
}
