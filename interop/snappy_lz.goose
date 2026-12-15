import std;
import binary;
import os;
import goose_wire from "../goose_wire";
import goose_wire.model;
import goose_wire.workspace;
import goose_wire.snappy;
import goose_wire.lz4;

// Each test record contains plaintext and one block/frame per codec. Decode
// the reference's bytes, then return our own encodings for the inverse check.
fn record(reader: binary::Reader&) -> const u8[:] {
    let n, ok = binary::read_u32le(reader); assert(ok);
    let data, valid = binary::read_bytes(reader, n); assert(valid);
    return data;
}
fn exchange<D, E>(reader: binary::Reader&, plain: const u8[:], results: u8[>..]&, ws: goose_wire_workspace::DecodeWorkspace&) {
    let encoded = record(reader);
    var data: u8[>..<] = [];
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, ws.limits, 0));
    assert(D(encoded, data, ws) && data == plain);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, ws.limits, 0));
    data.resize(0, 0);
    assert(E(plain, data, ws));
    binary::write_u32le(results, data.len as u32);
    results.append(data);
}
fn main() {
    assert(arg_count() == 3);
    var source: u8[>..] = []; arg(1, source);
    var target: u8[>..] = []; arg(2, target);
    var input: u8[>..] = []; assert(read_file(source, input));
    var results: u8[>..] = [];
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var reader = binary::reader(input);
    while reader.pos < input.len {
        let plain = record(reader);
        exchange(reader, plain, results, ws, goose_wire_snappy::decompress, goose_wire_snappy::compress);
        exchange(reader, plain, results, ws, goose_wire_snappy::decompress_frame, goose_wire_snappy::compress_frame);
        exchange(reader, plain, results, ws, goose_wire_lz4::decompress, goose_wire_lz4::compress);
        exchange(reader, plain, results, ws, goose_wire_lz4::decompress_frame, goose_wire_lz4::compress_frame);
    }
    assert(write_file(target, results));
}
