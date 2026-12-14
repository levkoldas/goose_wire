import std;
import goose_wire from "../../goose_wire";
import .common;
import goose_wire.source;
import goose_wire.json_format;
import goose_wire.workspace;
import goose_wire.tape;
struct OtherInput { bytes: const u8[:] }
fn main() {
    let bytes: u8[] = "256";
    var input = suspension_fixture::Input { bytes: bytes };
    var source = goose_wire_source::SourceLease<suspension_fixture::Input> { state: input };
    var reader = goose_wire_source::PullState {};
    var parser = goose_wire_json::Parser {};
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    suspension_fixture::suspend(reader, parser, source, doc, ws);
    var other_input = OtherInput { bytes: bytes };
    var other_source = goose_wire_source::SourceLease<OtherInput> { state: other_input };
    // A different concrete transport owner cannot satisfy the typed resume
    // boundary. Same-type owner identity/epochs are separate runtime checks.
    suspension_fixture::resume(reader, parser, other_source, doc, ws);
}
