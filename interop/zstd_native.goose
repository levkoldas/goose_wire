import std;
import os;
import goose_wire from "../goose_wire";
import goose_wire.model;
import goose_wire.workspace;
import goose_wire.zstd;

fn main() {
    assert(arg_count() == 4);
    var action: u8[>..] = []; arg(1, action);
    var source: u8[>..] = []; arg(2, source);
    var target: u8[>..] = []; arg(3, target);
    var input: u8[>..] = []; assert(read_file(source, input));
    var out: u8[>..<] = [];
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Parquet, goose_wire_model::Limits {}, 0));
    assert(action == "encode" || action == "decode" || action == "reject");
    let ok = if action == "encode" { goose_wire_zstd::compress(input, out, ws) }
        else { goose_wire_zstd::decompress(input, out, ws) };
    if action == "reject" {
        assert(!ok && ws.state == goose_wire_model::State.Failed && out.len == 0 && ws.accounting.scratch_bytes == 0);
        return;
    }
    if !ok { print(ws.error.offset, ws.error.detail); }
    assert(ok && ws.accounting.scratch_bytes == out.len as u64);
    assert(write_file(target, out));
}
