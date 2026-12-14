import std;
import os;
import goose_wire from "../goose_wire";
import goose_wire.json_format;
import goose_wire.error;
import goose_wire.workspace;
import goose_wire.tape;

fn main() {
    for i in 1..arg_count() {
        var path: u8[>..] = [];
        arg(i, path);
        var source: u8[>..] = [];
        if !read_file(path, source) { print(path, "\tIO\t0"); continue; }
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var document = goose_wire_tape::DocumentOwner {};
        if goose_wire_json::parse_document(source, document, ws) { print(path, "\tok\t", source.len); }
        else { print(path, "\t", goose_wire_error::name(ws.error.category), "\t", ws.error.offset); }
    }
}
