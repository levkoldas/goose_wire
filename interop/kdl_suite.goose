// Test-only bridge to the official KDL 2 corpus; see kdl_suite.mjs.
import std;
import os;
import goose_wire from "../goose_wire";
import goose_wire.kdl;
import goose_wire.model;
import goose_wire.tape;
import goose_wire.workspace;
namespace k = goose_wire_kdl;
namespace w = goose_wire_workspace;
namespace t = goose_wire_tape;

fn main() {
    assert(arg_count() > 1 && arg_count() % 2 == 1);
    var i: i64 = 1;
    while i < arg_count() {
        var path: u8[>..] = []; arg(i, path);
        var dest: u8[>..] = []; arg(i + 1, dest);
        var input: u8[>..] = []; assert(read_file(path, input));
        var out: u8[>..<] = [];
        var ws = w::DecodeWorkspace {};
        var doc = t::DocumentOwner {};
        let accepted = k::parse_document(input, doc, ws);
        if accepted {
            assert(w::reset(ws) && k::write_value(t::root(doc), out, ws));
            assert(write_file(dest, out));
        } else { print(path, " @", ws.error.offset, ": ", ws.error.detail); }
        assert(ws.accounting.scratch_bytes == 0);
        assert(w::reset(ws));
        var parser = k::Parser {};
        assert(k::begin(parser, doc, ws));
        var status = k::Status.NeedInput;
        for j in input.len {
            status = k::feed(parser, input[j..j + 1], false, doc, ws).status;
            if status != k::Status.NeedInput { break; }
        }
        if status == k::Status.NeedInput { status = k::feed(parser, "", true, doc, ws).status; }
        assert((status == k::Status.ValueComplete) == accepted);
        assert(ws.accounting.scratch_bytes == 0);
        if accepted {
            var streamed: u8[>..<] = [];
            assert(w::reset(ws) && k::write_value(t::root(doc), streamed, ws));
            assert(streamed == out);
        }
        i += 2;
    }
}
