import std;
import stream;
import encode;
import direct_json;
import direct_binary;
import model;
import error;
import workspace;

struct Sink { bytes: u8[..128] = [], calls: u64 = 0 }
fn accept_two(sink: Sink&, bytes: const u8[:]) -> goose_wire_stream::SinkPoll {
    sink.calls++;
    let count = min(bytes.len, 2);
    sink.bytes.append(bytes[..count]);
    return goose_wire_stream::SinkPoll { count as u64, goose_wire_stream::PollStatus.WouldBlock };
}
var hook_calls: u64 = 0;
fn text_hook(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    hook_calls++;
    return goose_wire_encode::text(encoder, ws, "abc");
}
fn json_checkpoints() {
    var sink = Sink {};
    var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    var encoder = goose_wire_direct_json::Encoder {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var progress = goose_wire_stream::DrainState {};
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::is_human_readable(encoder));
    assert(goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::SEQUENCE, true, 2, 0));
    assert(goose_wire_stream::checkpoint(progress, encoder, ws, lease, accept_two) == goose_wire_stream::DrainStatus.Complete);
    assert(progress.state == goose_wire_model::State.Active && ws.state == goose_wire_model::State.Active && sink.bytes == "[");
    assert(text_hook(encoder, ws));
    var status = goose_wire_stream::checkpoint(progress, encoder, ws, lease, accept_two);
    assert(status == goose_wire_stream::DrainStatus.NeedOutput && progress.state == goose_wire_model::State.Suspended);
    while status == goose_wire_stream::DrainStatus.NeedOutput { status = goose_wire_stream::checkpoint(progress, encoder, ws, lease, accept_two); }
    assert(status == goose_wire_stream::DrainStatus.Complete && ws.state == goose_wire_model::State.Active && hook_calls == 1);
    assert(goose_wire_encode::scalar(encoder, ws, goose_wire_model::U8, 7, 0));
    status = goose_wire_stream::checkpoint(progress, encoder, ws, lease, accept_two);
    while status == goose_wire_stream::DrainStatus.NeedOutput { status = goose_wire_stream::checkpoint(progress, encoder, ws, lease, accept_two); }
    assert(status == goose_wire_stream::DrainStatus.Complete);
    assert(goose_wire_encode::end_compound(encoder, ws) && goose_wire_encode::finish(encoder, ws));
    assert(goose_wire_stream::checkpoint(progress, encoder, ws, lease, accept_two) == goose_wire_stream::DrainStatus.Complete);
    assert(progress.state == goose_wire_model::State.Complete && ws.state == goose_wire_model::State.Complete);
    assert(sink.bytes == "[\"abc\",7]" && progress.bytes_written == 9 && hook_calls == 1);
    let calls = sink.calls;
    assert(goose_wire_stream::checkpoint(progress, encoder, ws, lease, accept_two) == goose_wire_stream::DrainStatus.Complete);
    assert(sink.calls == calls);
}
fn stale_copy() {
    var sink = Sink {};
    var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    var encoder = goose_wire_direct_json::Encoder {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var progress = goose_wire_stream::DrainState {};
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::text(encoder, ws, "abcdef"));
    assert(goose_wire_stream::checkpoint(progress, encoder, ws, lease, accept_two) == goose_wire_stream::DrainStatus.NeedOutput);
    var stale = progress;
    assert(goose_wire_stream::checkpoint(progress, encoder, ws, lease, accept_two) == goose_wire_stream::DrainStatus.NeedOutput);
    let calls = sink.calls;
    assert(goose_wire_stream::checkpoint(stale, encoder, ws, lease, accept_two) == goose_wire_stream::DrainStatus.Error);
    assert(ws.error.category == goose_wire_error::Category.APIState && sink.calls == calls && sink.bytes == "\"abc");
    assert(!goose_wire_stream::cancel(progress, ws));
    assert(!goose_wire_encode::abort(encoder, ws));
    assert(ws.accounting.result_bytes == 0 && encoder.output.len == 0);
    assert(goose_wire_stream::reset(progress, ws) && goose_wire_workspace::reset(ws));
}
fn wrong_sink() {
    var first = Sink {};
    var second = Sink {};
    var first_lease = goose_wire_stream::SinkLease<Sink> { state: first };
    var second_lease = goose_wire_stream::SinkLease<Sink> { state: second };
    var encoder = goose_wire_direct_json::Encoder {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var progress = goose_wire_stream::DrainState {};
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::text(encoder, ws, "abcdef"));
    assert(goose_wire_stream::checkpoint(progress, encoder, ws, first_lease, accept_two) == goose_wire_stream::DrainStatus.NeedOutput);
    assert(goose_wire_stream::checkpoint(progress, encoder, ws, second_lease, accept_two) == goose_wire_stream::DrainStatus.Error);
    assert(ws.error.category == goose_wire_error::Category.APIState && second.calls == 0 && first.bytes == "\"a");
}
fn binary_prefix<P>(profile: P, expected: const u8[:]) {
    var sink = Sink {};
    var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    var encoder = goose_wire_direct_binary::Encoder<P> { profile: profile };
    encoder.output.append("existing");
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var progress = goose_wire_stream::DrainState {};
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(!goose_wire_encode::is_human_readable(encoder));
    assert(goose_wire_encode::boolean(encoder, ws, true));
    assert(goose_wire_stream::checkpoint(progress, encoder, ws, lease, accept_two) == goose_wire_stream::DrainStatus.Complete);
    assert(progress.state == goose_wire_model::State.Active && sink.calls == 0);
    assert(goose_wire_encode::finish(encoder, ws));
    assert(goose_wire_stream::checkpoint(progress, encoder, ws, lease, accept_two) == goose_wire_stream::DrainStatus.Complete);
    assert(sink.bytes == expected && progress.bytes_written == expected.len as u64);
}
fn main() {
    json_checkpoints();
    stale_copy();
    wrong_sink();
    binary_prefix(goose_wire_direct_binary::CBOR {}, "\xF5");
    binary_prefix(goose_wire_direct_binary::MessagePack {}, "\xC3");
    binary_prefix(goose_wire_direct_binary::Postcard {}, "\x01");
    print("incremental codec checkpoints, stale-state rejection, sink identity and binary prefixes passed");
}
