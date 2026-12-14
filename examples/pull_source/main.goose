// Run from the repository root: compiler/build/reproducible/goose examples/pull_source/main.goose
// Transport owns scheduling; the parser publishes no partial application value.
import std;
import goose_wire from "../../goose_wire";
import goose_wire.source;
import goose_wire.json_format;
import goose_wire.workspace;
import goose_wire.tape;
import goose_wire.decode;

struct Input { position: i64 = 0, calls: u64 = 0 }
struct Result { number: u64 = 0, callbacks: u64 = 0 }
fn poll_input(input: Input&, chunk: u8[:]) -> goose_wire_source::SourcePoll {
    input.calls++;
    if input.calls % 2 == 1 { return goose_wire_source::SourcePoll { 0, goose_wire_source::PollStatus.WouldBlock }; }
    let bytes: const u8[:] = "12345";
    if input.position == bytes.len { return goose_wire_source::SourcePoll { 0, goose_wire_source::PollStatus.End }; }
    let count = min(2, min(chunk.len, bytes.len - input.position));
    for i in count { chunk[i] = bytes[input.position + i]; }
    input.position += count;
    return goose_wire_source::SourcePoll { count as u64, goose_wire_source::PollStatus.Data };
}
fn decode_number(result: Result&, value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let cursor, made = goose_wire_decode::make(value, ws);
    if !made { return false; }
    let number, ok = goose_wire_decode::unsigned(cursor, ws, 64);
    if !ok || !goose_wire_decode::complete(cursor, ws) { return false; }
    result.number = number;
    result.callbacks++;
    return true;
}
fn main() {
    var input = Input {};
    var lease = goose_wire_source::SourceLease<Input> { state: input };
    var reader = goose_wire_source::PullState {};
    var parser = goose_wire_json::Parser {};
    var document = goose_wire_tape::DocumentOwner {};
    var workspace = goose_wire_workspace::DecodeWorkspace {};
    var result = Result {};
    assert(goose_wire_json::begin(parser, document, workspace));
    assert(goose_wire_source::bind(reader, parser, lease, document, workspace));
    var status = goose_wire_source::Status.NeedInput;
    while status == goose_wire_source::Status.NeedInput {
        status = goose_wire_source::visit(reader, parser, lease, document, workspace, result, poll_input, decode_number);
        if status == goose_wire_source::Status.NeedInput { assert(result.callbacks == 0); }
    }
    assert(status == goose_wire_source::Status.ValueComplete);
    assert(result.number == 12345 && result.callbacks == 1);
    assert(lease.fetched_bytes == 5 && lease.consumed_bytes == 5 && lease.committed_root_end == 5);
    assert(goose_wire_source::visit(reader, parser, lease, document, workspace, result, poll_input, decode_number) == status);
    assert(result.callbacks == 1);
    assert(goose_wire_source::reset(reader, lease, workspace));
    assert(goose_wire_source::release(lease, workspace));
    print("decoded 12345 once from a resumable pull source");
}
