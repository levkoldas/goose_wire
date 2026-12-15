namespace t = goose_wire_thrift;
namespace a = goose_wire_tape;
namespace w = goose_wire_workspace;
import std;
import os;
import goose_wire from "../goose_wire";
import goose_wire.thrift;
import goose_wire.tape;
import goose_wire.workspace;

// Optional second oracle: pass parquet.thrift and a file from
// https://github.com/apache/parquet-testing/tree/master/data instead of the
// RPC corpus. The unencrypted FileMetaData footer is a bare Compact struct.
fn metadata(s: t::Schema&, ws: w::DecodeWorkspace&) {
    var path: u8[>..] = []; arg(2, path);
    var file: u8[>..] = []; assert(read_file(path, file));
    assert(file.len >= 12 && file[..4] == "PAR1" && file[file.len - 4..] == "PAR1");
    let end = file.len - 8;
    var size: i64 = 0;
    for i in 4 { size |= file[end + i] as i64 << (i * 8); }
    assert(size <= end - 4 && size > 0);
    let input = file[end - size..end];
    let opts = t::Options { t::Protocol.Compact, t::Unknown.Reject };
    var doc = a::DocumentOwner {};
    assert(w::reset(ws) && t::parse_document(input, s, "FileMetaData", doc, ws, opts));
    var out: u8[>..<] = [];
    assert(w::reset(ws) && t::write_value(a::root(doc), s, "FileMetaData", out, ws, opts));
    assert(out == input);
}

// Transcode concatenated Apache Thrift envelopes. All model information is
// supplied through IDL, not through fixture-specific field extraction.
fn main() {
    assert(arg_count() == 8 || arg_count() == 3);
    var schema_path: u8[>..] = []; arg(1, schema_path);
    var source: u8[>..] = []; assert(read_file(schema_path, source));
    var s = t::Schema {};
    var ws = w::DecodeWorkspace {};
    assert(t::compile_idl(source, s, ws));
    if arg_count() == 3 { metadata(s, ws); return; }
    let protocols: t::Protocol[3] = [t::Protocol.Binary, t::Protocol.Compact, t::Protocol.JSON];
    for i in 3 {
        var input_path: u8[>..] = []; arg(2 + i * 2, input_path);
        var output_path: u8[>..] = []; arg(3 + i * 2, output_path);
        var input: u8[>..] = []; assert(read_file(input_path, input));
        var out: u8[>..<] = [];
        var doc = a::DocumentOwner {};
        var at: i64 = 0;
        while at < input.len {
            var msg = t::Message {};
            assert(w::reset(ws));
            let consumed, ok = t::parse_next(input[at..], s, "Api", doc, ws, true, msg, t::Options { protocols[i] });
            assert(ok && consumed > 0);
            at += consumed as i64;
            let name, valid = t::method_name(doc, msg, ws);
            assert(valid && w::reset(ws));
            assert(t::write_message(a::root(doc), s, "Api", name, msg.kind, msg.sequence, out, ws, t::Options { protocols[(i + 1) % 3] }));
        }
        assert(write_file(output_path, out));
    }
}
