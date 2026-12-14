import std;
import stream;
import workspace;
import model;
import error;

var hook_calls: i64 = 0;
struct Sink {
    bytes: u8[..64] = [],
    calls: i64 = 0,
    fail_after: i64 = -1,
    no_progress: bool = false
}
fn encode_payload(value: i64, writer: goose_wire_stream::CapturedWriter&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    hook_calls++;
    assert(value == 7);
    return goose_wire_stream::append(writer, ws, "abcdefgh");
}
fn poll_sink(sink: Sink&, data: const u8[:]) -> goose_wire_stream::SinkPoll {
    sink.calls++;
    if sink.no_progress { return goose_wire_stream::SinkPoll { 0, goose_wire_stream::PollStatus.Ready }; }
    if sink.calls == 1 { return goose_wire_stream::SinkPoll { 0, goose_wire_stream::PollStatus.WouldBlock }; }
    var count = min(data.len, 3);
    if sink.fail_after >= 0 { count = min(count, max(0, sink.fail_after - sink.bytes.len)); }
    for byte in data[..count] { sink.bytes.push(byte); }
    if sink.fail_after >= 0 && sink.bytes.len == sink.fail_after {
        return goose_wire_stream::SinkPoll { count as u64, goose_wire_stream::PollStatus.Error };
    }
    return goose_wire_stream::SinkPoll { count as u64, goose_wire_stream::PollStatus.WouldBlock };
}
fn main() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var writer = goose_wire_stream::CapturedWriter {};
    var sink = Sink {};
    var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    let value: i64 = 7;
    assert(goose_wire_stream::capture(writer, ws, 11, value, encode_payload));
    var result = goose_wire_stream::DrainStatus.NeedOutput;
    while result == goose_wire_stream::DrainStatus.NeedOutput {
        result = goose_wire_stream::drain(writer, ws, 0, 11, lease, poll_sink);
    }
    assert(result == goose_wire_stream::DrainStatus.Complete);
    assert(sink.bytes == "abcdefgh" && writer.progress.bytes_written == 8 && hook_calls == 1);
    assert(goose_wire_stream::drain(writer, ws, 0, 11, lease, poll_sink) == goose_wire_stream::DrainStatus.Complete);
    assert(hook_calls == 1);
    assert(goose_wire_stream::reset(writer, ws));
    assert(goose_wire_workspace::reset(ws));
    sink = Sink { fail_after: 4 };
    assert(goose_wire_stream::capture(writer, ws, 12, value, encode_payload));
    result = goose_wire_stream::DrainStatus.NeedOutput;
    while result == goose_wire_stream::DrainStatus.NeedOutput {
        result = goose_wire_stream::drain(writer, ws, 1, 12, lease, poll_sink);
    }
    assert(result == goose_wire_stream::DrainStatus.Error);
    assert(sink.bytes == "abcd" && writer.progress.bytes_written == 4 && hook_calls == 2);
    assert(ws.error.category == goose_wire_error::Category.IO);
    assert(goose_wire_stream::reset(writer, ws));
    assert(goose_wire_workspace::reset(ws));
    sink = Sink { no_progress: true };
    assert(goose_wire_stream::capture(writer, ws, 13, value, encode_payload));
    assert(goose_wire_stream::drain(writer, ws, 2, 13, lease, poll_sink) == goose_wire_stream::DrainStatus.Error);
    assert(ws.error.category == goose_wire_error::Category.APIState && writer.progress.bytes_written == 0);
    print("short writes, once-only hooks, prefix errors and no-progress checks passed");
}
