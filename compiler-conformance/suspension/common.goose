namespace suspension_fixture;
import std;
import goose_wire from "../../goose_wire";
import goose_wire.source;
import goose_wire.json_format;
import goose_wire.workspace;
import goose_wire.tape;

// The compiler tracks this const slice's source lifetime through Input and the
// real SourceLease<Input>. It rejects writes THROUGH this const view, not writes
// through every possible alias. Keeping the transport bytes unchanged while an
// operation is suspended remains the caller's protocol obligation.
struct Input { bytes: const u8[:], position: i64 = 0, calls: u64 = 0 }
fn read_source(input: Input&, out: u8[:]) -> goose_wire_source::SourcePoll {
    input.calls++;
    if input.calls == 1 { return goose_wire_source::SourcePoll { 0, goose_wire_source::PollStatus.WouldBlock }; }
    if input.position == input.bytes.len { return goose_wire_source::SourcePoll { 0, goose_wire_source::PollStatus.End }; }
    let count = min(1, min(out.len, input.bytes.len - input.position));
    for i in count { out[i] = input.bytes[input.position + i]; }
    input.position += count;
    return goose_wire_source::SourcePoll { count as u64, goose_wire_source::PollStatus.Data };
}
fn suspend(reader: goose_wire_source::PullState&, parser: goose_wire_json::Parser&,
           source: goose_wire_source::SourceLease<Input>&, doc: goose_wire_tape::DocumentOwner&,
           ws: goose_wire_workspace::DecodeWorkspace&) {
    assert(goose_wire_json::begin(parser, doc, ws));
    assert(goose_wire_source::bind(reader, parser, source, doc, ws));
    assert(goose_wire_source::poll(reader, parser, source, doc, ws, read_source) == goose_wire_source::Status.NeedInput);
    assert(!doc.published && source.fetched_bytes == 0 && source.consumed_bytes == 0);
}
fn resume(reader: goose_wire_source::PullState&, parser: goose_wire_json::Parser&,
          source: goose_wire_source::SourceLease<Input>&, doc: goose_wire_tape::DocumentOwner&,
          ws: goose_wire_workspace::DecodeWorkspace&) {
    var status = goose_wire_source::Status.NeedInput;
    while status == goose_wire_source::Status.NeedInput {
        status = goose_wire_source::poll(reader, parser, source, doc, ws, read_source);
    }
    assert(status == goose_wire_source::Status.ValueComplete && doc.published);
    assert(source.fetched_bytes == 3 && source.consumed_bytes == 3 && source.committed_root_end == 3);
    assert(doc.tokens.len == 1 && doc.bytes == "256");
    assert(goose_wire_source::reset(reader, source, ws));
    assert(goose_wire_source::release(source, ws));
    assert(goose_wire_tape::reset(doc, ws));
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
}
