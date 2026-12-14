import std;
import goose_wire from "../../goose_wire";
import .common;
import goose_wire.source;
import goose_wire.json_format;
import goose_wire.workspace;
import goose_wire.tape;
fn main() {
    var bytes: u8[>..] = [];
    bytes.append("256");
    var input = suspension_fixture::Input { bytes: bytes };
    var source = goose_wire_source::SourceLease<suspension_fixture::Input> { state: input };
    var reader = goose_wire_source::PullState {};
    var parser = goose_wire_json::Parser {};
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    suspension_fixture::suspend(reader, parser, source, doc, ws);
    // This is a compiler-enforced read-only path, not an exclusive borrow of
    // bytes: mutation through another mutable alias is not claimed rejected.
    input.bytes[0] += 1;
    suspension_fixture::resume(reader, parser, source, doc, ws);
}
