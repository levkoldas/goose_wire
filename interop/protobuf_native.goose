import std;
import os;
import goose_wire from "../goose_wire";
import goose_wire.protobuf;
import goose_wire.workspace;
import goose_wire.tape;
namespace P = goose_wire_protobuf;
namespace W = goose_wire_workspace;
namespace T = goose_wire_tape;

fn require(ok: bool, ws: W::DecodeWorkspace&) {
    if !ok { print(ws.error.category, ws.error.offset, ws.error.detail); }
    assert(ok && ws.accounting.scratch_bytes == 0);
}
fn main() {
    assert(arg_count() == 6);
    var schema_path: u8[>..] = []; arg(1, schema_path);
    var name: u8[>..] = []; arg(2, name);
    var input_path: u8[>..] = []; arg(3, input_path);
    var emitted_path: u8[>..] = []; arg(4, emitted_path);
    var output_path: u8[>..] = []; arg(5, output_path);
    var source: u8[>..] = []; assert(read_file(schema_path, source));
    var input: u8[>..] = []; assert(read_file(input_path, input));
    var schema = P::Schema {};
    var doc = T::DocumentOwner {};
    var ws = W::DecodeWorkspace {};
    require(P::import_proto(source, schema, ws), ws);
    var emitted: u8[>..<] = [];
    assert(W::reset(ws));
    require(P::export_proto(schema, emitted, ws), ws);
    assert(write_file(emitted_path, emitted));
    assert(W::reset(ws));
    require(P::decode_exact(input, schema, name, doc, ws), ws);
    assert(W::reset(ws));
    var out: u8[>..<] = [];
    require(P::encode(T::root(doc), schema, name, out, ws), ws);
    assert(ws.accounting.output_bytes == out.len as u64 && ws.accounting.result_bytes == out.len as u64);
    assert(write_file(output_path, out));
}
