import std;
import os;
import goose_wire from "../goose_wire";
import goose_wire.flatbuffers;
import goose_wire.workspace;
import goose_wire.tape;
namespace F = goose_wire_flatbuffers;
namespace W = goose_wire_workspace;
namespace T = goose_wire_tape;

fn main() {
    assert(arg_count() == 5);
    var schema_path: u8[>..] = []; arg(1, schema_path);
    var input_path: u8[>..] = []; arg(2, input_path);
    var output_path: u8[>..] = []; arg(3, output_path);
    var profile: u8[>..] = []; arg(4, profile);
    var bfbs: u8[>..] = []; assert(read_file(schema_path, bfbs));
    var input: u8[>..] = []; assert(read_file(input_path, input));
    var ws = W::DecodeWorkspace {};
    var schema = F::Schema {};
    if !F::load_schema(bfbs, schema, ws) { print(ws.error); assert(false); }
    assert(schema.identifier == "GFB1" && schema.objects[schema.root_id].count == 16);
    let options = F::Options { size_prefixed: profile == "prefixed" };
    assert(W::reset(ws));
    if !F::verify(input, schema, ws, options) { print(ws.error); assert(false); }
    var doc = T::DocumentOwner {};
    assert(W::reset(ws));
    if !F::parse_document(input, schema, doc, ws, options) { print(ws.error); assert(false); }
    var out: u8[>..<] = [];
    assert(W::reset(ws));
    if !F::write_value(T::root(doc), schema, out, ws, options) { print(ws.error); assert(false); }
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.output_bytes == out.len as u64);
    assert(ws.accounting.result_bytes == out.len as u64);
    assert(write_file(output_path, out));
}
