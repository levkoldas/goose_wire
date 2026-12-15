import std;
import os;
import goose_wire from "../goose_wire";
import goose_wire.workspace;
import goose_wire.tape;
import goose_wire.ion;
namespace ion = goose_wire_ion;
namespace t = goose_wire_tape;
namespace w = goose_wire_workspace;

fn main() {
    for i in 1..arg_count() {
        var path: u8[>..] = []; arg(i, path);
        var input: u8[>..] = []; assert(read_file(path, input));
        var ws = w::DecodeWorkspace {};
        ws.limits.numeric_bytes = 65536;
        var doc = t::DocumentOwner {};
        let parsed = ion::parse_stream(input, doc, ws);
        if !parsed { print(path, ":", ws.error.offset, " ", ws.error.detail); }
        assert(parsed);
        for mode in 2 {
            assert(w::reset(ws));
            var out: u8[>..<] = [];
            let options = ion::Options { encoding: if mode == 0 { ion::Encoding.Text } else { ion::Encoding.Binary } };
            assert(ion::write_value(t::root(doc), out, ws, options));
            var target: u8[>..] = []; target.append(path);
            if mode == 0 { target.append(".ion"); } else { target.append(".10n"); }
            assert(write_file(target, out));
        }
    }
}
