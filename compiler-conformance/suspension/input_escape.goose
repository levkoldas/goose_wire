import std;
import goose_wire from "../../goose_wire";
import .common;
import goose_wire.source;
import goose_wire.json_format;
import goose_wire.workspace;
import goose_wire.tape;
fn escape() -> suspension_fixture::Input {
    var bytes: u8[>..] = [];
    bytes.append("256");
    var input = suspension_fixture::Input { bytes: bytes };
    var source = goose_wire_source::SourceLease<suspension_fixture::Input> { state: input };
    var reader = goose_wire_source::PullState {};
    var parser = goose_wire_json::Parser {};
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    suspension_fixture::suspend(reader, parser, source, doc, ws);
    // The transport view would retain the same ephemeral bytes after this
    // suspended operation's owning activation dies. Reject the lifetime escape.
    return suspension_fixture::Input { bytes: bytes };
}
fn main() {
    var input = escape();
    var source = goose_wire_source::SourceLease<suspension_fixture::Input> { state: input };
    var reader = goose_wire_source::PullState {};
    var parser = goose_wire_json::Parser {};
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    suspension_fixture::suspend(reader, parser, source, doc, ws);
    suspension_fixture::resume(reader, parser, source, doc, ws);
}
