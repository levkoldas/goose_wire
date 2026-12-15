import std;
import os;
import goose_wire from "../goose_wire";
import goose_wire.avro;
import goose_wire.workspace;
import goose_wire.tape;
namespace a = goose_wire_avro;
namespace w = goose_wire_workspace;
namespace t = goose_wire_tape;

fn require(ok: bool, ws: w::DecodeWorkspace&) {
    if !ok { print(ws.error.offset, ": ", ws.error.detail); }
    assert(ok && ws.accounting.scratch_bytes == 0);
}
fn main() {
    assert(arg_count() == 6);
    var action: u8[>..] = []; arg(1, action);
    var input_path: u8[>..] = []; arg(2, input_path);
    var output_path: u8[>..] = []; arg(3, output_path);
    var writer_path: u8[>..] = []; arg(4, writer_path);
    var reader_path: u8[>..] = []; arg(5, reader_path);
    var data: u8[>..] = []; assert(read_file(input_path, data));
    var out: u8[>..<] = [];
    var ws = w::DecodeWorkspace {}; var doc = t::DocumentOwner {};
    var writer = a::Schema {}; var reader = a::Schema {};
    if action == "ocf" {
        var header = a::Header {}; var p = a::Parser {};
        assert(a::begin(p, header, writer, doc, ws));
        var pos: i64 = 0;
        while pos < data.len {
            let end = pos + min(data.len - pos, 1 + pos % 109);
            let status = a::feed(p, data[pos..end], false, header, writer, doc, ws);
            if status.status == a::Status.Error { print(ws.error.offset, ": ", ws.error.detail); }
            assert(status.status == a::Status.NeedInput && status.consumed == (end - pos) as u64);
            pos = end;
        }
        require(a::feed(p, "", true, header, writer, doc, ws).status == a::Status.ValueComplete, ws);
        assert(w::reset(ws));
        require(a::write_container(t::root(doc), writer, header, out, ws, a::ContainerOptions { codec: header.codec, block_items: 5 }), ws);
    } else {
        var source: u8[>..] = []; assert(read_file(writer_path, source));
        require(a::compile_schema(source, writer, ws), ws);
        var projection: u8[>..] = []; assert(read_file(reader_path, projection));
        assert(w::reset(ws)); require(a::compile_schema(projection, reader, ws), ws);
        let json = a::Options { encoding: a::Encoding.JSON };
        let single = a::Options { encoding: a::Encoding.SingleObject };
        let format_in = if action == "from-json" { json } else if action == "single" { single } else { a::Options {} };
        let format_out = if action == "to-json" { json } else if action == "single" { single } else { a::Options {} };
        assert(w::reset(ws));
        require(a::parse_document(data, writer, reader, doc, ws, format_in), ws);
        assert(w::reset(ws));
        require(a::write_value(t::root(doc), reader, out, ws, format_out), ws);
    }
    assert(ws.accounting.output_bytes == out.len as u64 && write_file(output_path, out));
}
