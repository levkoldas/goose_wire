import std;
import os;
import goose_wire from "../goose_wire";
import goose_wire.model;
import goose_wire.error;
import goose_wire.workspace;
import goose_wire.tape;
import goose_wire.flexbuffers;
namespace F = goose_wire_flexbuffers;
namespace W = goose_wire_workspace;

// Construct a tree independent of the Python input. In particular the map
// starts unsorted and the 64-bit numbers do not widen the vector slots.
fn own(out: u8[>..<]&, ws: W::DecodeWorkspace&) {
    var b = F::Builder { out, ws };
    assert(F::begin(b));
    assert(F::start_map(b));
    assert(F::put_key(b, "values"));
    assert(F::start_vector(b));
    assert(F::put_int(b, -9223372036854775808, true));
    assert(F::put_uint(b, 0xFFFFFFFFFFFFFFFF, true));
    assert(F::put_float(b, 3.141592653589793, true));
    assert(F::put_null(b));
    assert(F::put_bool(b, true));
    assert(F::put_blob(b, [255,0,1]));
    assert(F::put_string(b, [97,0,98]));
    assert(F::put_key(b, "name"));
    assert(F::end_container(b));
    assert(F::put_key(b, "name"));
    assert(F::put_string(b, "météo"));
    assert(F::put_key(b, "fixed"));
    assert(F::start_vector(b, F::VECTOR_UINT3));
    assert(F::put_uint(b, 0));
    assert(F::put_uint(b, 500));
    assert(F::put_uint(b, 65535));
    assert(F::end_container(b));
    assert(F::put_key(b, "bits"));
    assert(F::start_vector(b, F::VECTOR_BOOL));
    assert(F::put_bool(b, false));
    assert(F::put_bool(b, true));
    assert(F::end_container(b));
    assert(F::end_container(b));
    assert(F::finish(b));
}
fn main() {
    assert(arg_count() == 4);
    var input_path: u8[>..] = []; arg(1, input_path);
    var own_path: u8[>..] = []; arg(2, own_path);
    var echoed_path: u8[>..] = []; arg(3, echoed_path);
    var ws = W::DecodeWorkspace {};
    var data: u8[>..<] = [];
    own(data, ws);
    assert(write_file(own_path, data));
    var input: u8[>..] = [];
    assert(read_file(input_path, input));
    assert(W::reset(ws));
    let root, valid = F::checked_view(input, ws);
    assert(valid && root.node.kind == F::VECTOR);
    let map, has_map = F::at(root, 0, ws);
    let value, found = F::lookup(map, "seed", ws);
    assert(has_map && found && value.node.kind == F::INT && value.node.bits == 12345);
    assert(W::reset(ws));
    var doc = goose_wire_tape::DocumentOwner {};
    assert(F::parse_document(input, doc, ws));
    assert(W::reset(ws));
    var echo: u8[>..<] = [];
    assert(F::write_value(goose_wire_tape::root(doc), echo, ws));
    assert(write_file(echoed_path, echo));
}
