import std;
import os;
import goose_wire from "../goose_wire";
import goose_wire.ron;
import goose_wire.tape;
import goose_wire.workspace;

// Input and both output files are private to the independent Rust harness.
fn main() {
    assert(arg_count() == 4);
    var input_path: u8[>..] = []; arg(1, input_path);
    var compact_path: u8[>..] = []; arg(2, compact_path);
    var pretty_path: u8[>..] = []; arg(3, pretty_path);
    var input: u8[>..] = []; assert(read_file(input_path, input));
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    if !goose_wire_ron::parse_document(input, doc, ws) {
        print(ws.error.offset, ": ", ws.error.detail);
        assert(false);
    }
    var out: u8[>..<] = [];
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_ron::write_value(goose_wire_tape::root(doc), out, ws));
    assert(write_file(compact_path, out));
    out.resize(0, 0);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_ron::write_value(goose_wire_tape::root(doc), out, ws,
        goose_wire_ron::Options { style: goose_wire_ron::Style.Pretty, raw_strings: true }));
    assert(write_file(pretty_path, out));
}
