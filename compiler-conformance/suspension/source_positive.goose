import std;
import goose_wire from "../../goose_wire";
import .common;
import goose_wire.source;
import goose_wire.json_format;
import goose_wire.workspace;
import goose_wire.tape;
fn main() {
    // The byte owner is declared before, and outlives, the borrowed transport
    // and suspended reader. No temporary input is retained by the parser feed.
    var bytes: u8[>..] = [];
    bytes.append("256");
    var input = suspension_fixture::Input { bytes: bytes };
    var source = goose_wire_source::SourceLease<suspension_fixture::Input> { state: input };
    var reader = goose_wire_source::PullState {};
    var parser = goose_wire_json::Parser {};
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    suspension_fixture::suspend(reader, parser, source, doc, ws);
    assert(input.calls == 1 && input.bytes == "256");
    suspension_fixture::resume(reader, parser, source, doc, ws);
    assert(bytes == "256");
}
