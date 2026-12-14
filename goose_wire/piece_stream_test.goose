import std;
import model;
import error;
import workspace;
import tape;
import encode;
import json_format;
import cbor;
import stream;
import piece_stream;

struct Sink {
    bytes: u8[..4096] = [],
    calls: u64 = 0,
    quota: u64 = 1,
    block_first: bool = true,
    fail_after: u64 = 0xFFFFFFFFFFFFFFFF,
    finalizations: u64 = 0,
    published_length: u64 = 0
}
fn accept(sink: Sink&, bytes: const u8[:]) -> goose_wire_stream::SinkPoll {
    sink.calls++;
    if sink.block_first { sink.block_first = false; return goose_wire_stream::SinkPoll { 0, goose_wire_stream::PollStatus.WouldBlock }; }
    let count = min(min(sink.quota, bytes.len as u64), sink.fail_after - sink.bytes.len as u64);
    sink.bytes.append(bytes[..(count as i64)]);
    return goose_wire_stream::SinkPoll { count, if sink.bytes.len as u64 == sink.fail_after { goose_wire_stream::PollStatus.Error } else { goose_wire_stream::PollStatus.WouldBlock } };
}
fn publish(sink: Sink&) -> bool {
    sink.finalizations++;
    sink.published_length = sink.bytes.len as u64;
    return true;
}
fn reject_completion(sink: Sink&) -> bool { sink.finalizations++; return false; }
fn no_progress(sink: Sink&, bytes: const u8[:]) -> goose_wire_stream::SinkPoll {
    sink.calls++;
    return goose_wire_stream::SinkPoll { 0, goose_wire_stream::PollStatus.Ready };
}
fn excess(sink: Sink&, bytes: const u8[:]) -> goose_wire_stream::SinkPoll {
    sink.calls++;
    return goose_wire_stream::SinkPoll { bytes.len as u64 + 1, goose_wire_stream::PollStatus.Ready };
}
fn finish<O>(progress: goose_wire_piece_stream::State&, output: const O&, ws: goose_wire_workspace::DecodeWorkspace&,
             lease: goose_wire_stream::SinkLease<Sink>&) -> goose_wire_stream::DrainStatus {
    var status = goose_wire_piece_stream::poll(progress, output, ws, lease, accept);
    while status == goose_wire_stream::DrainStatus.NeedOutput { status = goose_wire_piece_stream::poll(progress, output, ws, lease, accept); }
    return status;
}
fn parse(text: const u8[:], doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) {
    assert(goose_wire_json::parse_document(text, doc, ws));
}
fn json_graph() {
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    parse("{\"z\":{\"b\":[-0,1.00],\"a\":\"payload\"},\"a\":\"first\"}", doc, parse_ws);
    var output = goose_wire_json::Output {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::prepare_output(doc, output, ws, goose_wire_json::WriteOptions { style: goose_wire_json::Style.JCS, decimal_binary64: true }));
    let expected = "{\"a\":\"first\",\"z\":{\"a\":\"payload\",\"b\":[0,1]}}";
    assert(output.published && output.pieces[output.root].size == expected.len as u64);
    assert(output.spool.len == expected.len && output.pieces.len > doc.tokens.len);
    assert(output.children.len + 1 == output.pieces.len && output.open.len == 0);
    assert(ws.accounting.scratch_components.byte_spool == output.spool.len as u64);
    assert(ws.accounting.scratch_components.normalization_metadata == output.pieces.len as u64 * storage_size(goose_wire_json::Piece {}) + output.children.len as u64 * 4);
    assert(ws.accounting.scratch_components.duplicate_indexes == 0);
    assert(goose_wire_json::debug_validate_output(output, output.root, output.end, ws));
    assert(goose_wire_tape::reset(doc, parse_ws));
    var state = goose_wire_piece_stream::State {};
    var sink = Sink {};
    var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    assert(goose_wire_piece_stream::begin(state, output, ws));
    assert(goose_wire_piece_stream::poll(state, output, ws, lease, accept) == goose_wire_stream::DrainStatus.NeedOutput);
    assert(state.bytes_written == 0 && sink.calls == 1);
    assert(finish(state, output, ws, lease) == goose_wire_stream::DrainStatus.Complete);
    assert(sink.bytes == expected && state.bytes_written == expected.len as u64);
    assert(ws.frames.len == 0 && ws.accounting.output_bytes == expected.len as u64);
    let calls = sink.calls;
    assert(goose_wire_piece_stream::poll(state, output, ws, lease, accept) == goose_wire_stream::DrainStatus.Complete && sink.calls == calls);
    assert(goose_wire_piece_stream::complete_sink(state, output, ws, lease, publish));
    assert(sink.finalizations == 1 && sink.published_length == expected.len as u64);
    assert(!goose_wire_piece_stream::complete_sink(state, output, ws, lease, publish) && sink.finalizations == 1);
    assert(goose_wire_json::reset_output(output, ws));
    assert(output.spool.len == 0 && output.pieces.len == 0 && output.epoch == 1);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.scratch_components.byte_spool == 0 && ws.accounting.scratch_components.normalization_metadata == 0);
}
fn cbor_graph() {
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_cbor::parse_document("\xBF\x20\xFA\x3F\x80\x00\x00\x18\x18\x9F\x01\xFF\xFF", doc, parse_ws, goose_wire_model::Limits {}));
    var output = goose_wire_cbor::Output {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_cbor::prepare_output(goose_wire_tape::root(doc), output, ws, goose_wire_cbor::Options { deterministic: true }, goose_wire_model::Limits {}));
    assert(goose_wire_cbor::debug_validate_output(output, output.root, output.end, ws));
    assert(ws.accounting.scratch_components.byte_spool == (output.spool.len + output.keybytes.len) as u64);
    assert(goose_wire_tape::reset(doc, parse_ws));
    var state = goose_wire_piece_stream::State {};
    var sink = Sink { quota: 2 };
    var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    assert(goose_wire_piece_stream::begin(state, output, ws));
    assert(finish(state, output, ws, lease) == goose_wire_stream::DrainStatus.Complete);
    assert(sink.bytes == "\xA2\x18\x18\x81\x01\x20\xF9\x3C\x00" && state.bytes_written == 9);
    assert(goose_wire_piece_stream::complete_sink(state, output, ws, lease, publish) && sink.finalizations == 1);
    assert(goose_wire_cbor::reset_output(output, ws));
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.scratch_components.byte_spool == 0 && ws.accounting.scratch_components.normalization_metadata == 0);
}
fn failed_prefixes() {
    let expected = "{\"a\":\"abcdef\",\"z\":[0,1]}";
    for prefix in 0..(expected.len + 1) {
        var parse_ws = goose_wire_workspace::DecodeWorkspace {};
        var doc = goose_wire_tape::DocumentOwner {};
        parse("{\"z\":[0,1],\"a\":\"abcdef\"}", doc, parse_ws);
        var output = goose_wire_json::Output {};
        var ws = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_json::prepare_output(doc, output, ws, goose_wire_json::WriteOptions { style: goose_wire_json::Style.JCS, decimal_binary64: true }));
        var state = goose_wire_piece_stream::State {};
        var sink = Sink { quota: 3, fail_after: prefix as u64 };
        var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
        assert(goose_wire_piece_stream::begin(state, output, ws));
        assert(finish(state, output, ws, lease) == goose_wire_stream::DrainStatus.Error);
        assert(ws.error.category == goose_wire_error::Category.IO && state.bytes_written == prefix as u64 && sink.bytes == expected[..prefix]);
        assert(ws.frames.len == 0);
        assert(!goose_wire_piece_stream::complete_sink(state, output, ws, lease, publish));
        assert(sink.finalizations == 0 && sink.published_length == 0);
        assert(goose_wire_json::reset_output(output, ws) && ws.accounting.scratch_bytes == 0);
    }
}
fn invalid_continuations() {
    for scenario in 0..8 {
        var parse_ws = goose_wire_workspace::DecodeWorkspace {};
        var doc = goose_wire_tape::DocumentOwner {};
        parse("\"abcdefgh\"", doc, parse_ws);
        var output = goose_wire_json::Output {};
        var ws = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_json::prepare_output(doc, output, ws));
        var state = goose_wire_piece_stream::State {};
        var sink = Sink { block_first: false };
        var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
        assert(goose_wire_piece_stream::begin(state, output, ws));
        if scenario == 0 {
            assert(!goose_wire_piece_stream::complete_sink(state, output, ws, lease, publish));
            assert(sink.calls == 0 && sink.finalizations == 0);
        } else if scenario == 1 {
            assert(goose_wire_piece_stream::poll(state, output, ws, lease, no_progress) == goose_wire_stream::DrainStatus.Error);
            assert(state.bytes_written == 0 && ws.error.category == goose_wire_error::Category.APIState);
        } else if scenario == 2 {
            assert(goose_wire_piece_stream::poll(state, output, ws, lease, excess) == goose_wire_stream::DrainStatus.Error);
            assert(state.bytes_written == 0 && sink.bytes.len == 0);
        } else {
            assert(goose_wire_piece_stream::poll(state, output, ws, lease, accept) == goose_wire_stream::DrainStatus.NeedOutput);
            assert(state.bytes_written == 1 && sink.bytes == "\"");
            let calls = sink.calls;
            if scenario == 3 {
                var stale = state;
                assert(goose_wire_piece_stream::poll(state, output, ws, lease, accept) == goose_wire_stream::DrainStatus.NeedOutput);
                let advanced_calls = sink.calls;
                assert(goose_wire_piece_stream::poll(stale, output, ws, lease, accept) == goose_wire_stream::DrainStatus.Error && sink.calls == advanced_calls);
                assert(!goose_wire_piece_stream::cancel(state, ws));
            } else if scenario == 4 {
                var other = Sink {};
                var other_lease = goose_wire_stream::SinkLease<Sink> { state: other };
                assert(goose_wire_piece_stream::poll(state, output, ws, other_lease, accept) == goose_wire_stream::DrainStatus.Error);
                assert(other.calls == 0 && sink.calls == calls);
            } else if scenario == 5 {
                ws.options_id++;
                assert(goose_wire_piece_stream::poll(state, output, ws, lease, accept) == goose_wire_stream::DrainStatus.Error && sink.calls == calls);
            } else if scenario == 6 {
                assert(!goose_wire_piece_stream::cancel(state, ws));
                assert(ws.error.category == goose_wire_error::Category.Cancelled && sink.calls == calls);
            } else {
                output.epoch++;
                assert(goose_wire_piece_stream::poll(state, output, ws, lease, accept) == goose_wire_stream::DrainStatus.Error && sink.calls == calls);
            }
            assert(!goose_wire_piece_stream::complete_sink(state, output, ws, lease, publish));
            assert(sink.finalizations == 0);
        }
        assert(ws.frames.len == 0);
        assert(goose_wire_json::reset_output(output, ws));
        assert(ws.accounting.scratch_bytes == 0);
    }
}
var hook_calls: u64 = 0;
fn value_hook(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    hook_calls++;
    return goose_wire_encode::text(doc, ws, "hook-value");
}
fn once_only_hooks() {
    var doc = goose_wire_tape::DocumentOwner {};
    var capture_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(doc, capture_ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(doc, capture_ws, goose_wire_model::MAP, true, 2, 0));
    assert(goose_wire_encode::text(doc, capture_ws, "z") && value_hook(doc, capture_ws));
    assert(goose_wire_encode::text(doc, capture_ws, "a") && value_hook(doc, capture_ws));
    assert(goose_wire_encode::end_compound(doc, capture_ws) && goose_wire_encode::finish(doc, capture_ws));
    assert(hook_calls == 2);
    var output = goose_wire_json::Output {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::prepare_output(doc, output, ws));
    var state = goose_wire_piece_stream::State {};
    var sink = Sink { quota: 1 };
    var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    assert(goose_wire_piece_stream::begin(state, output, ws));
    assert(finish(state, output, ws, lease) == goose_wire_stream::DrainStatus.Complete);
    assert(hook_calls == 2 && sink.bytes == "{\"a\":\"hook-value\",\"z\":\"hook-value\"}");
    assert(!goose_wire_piece_stream::complete_sink(state, output, ws, lease, reject_completion));
    assert(sink.finalizations == 1 && sink.published_length == 0 && ws.error.category == goose_wire_error::Category.Conversion);
    assert(!goose_wire_piece_stream::complete_sink(state, output, ws, lease, publish) && sink.finalizations == 1);
}
fn graph_limits() {
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    parse("{\"z\":{\"b\":\"payload\",\"a\":true},\"a\":[null,false]}", doc, parse_ws);
    var measured = goose_wire_json::Output {};
    var measure_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::prepare_output(doc, measured, measure_ws));
    let peak = measure_ws.accounting.peak_scratch_bytes;
    let pieces = measured.pieces.len as u64;
    assert(peak > measured.spool.len as u64 && pieces > 1);
    for scenario in 0..4 {
        var output = goose_wire_json::Output {};
        var ws = goose_wire_workspace::DecodeWorkspace {};
        if scenario == 0 { ws.limits.scratch_bytes = peak; }
        else if scenario == 1 { ws.limits.scratch_bytes = peak - 1; }
        else if scenario == 2 { ws.limits.pieces = pieces; }
        else { ws.limits.pieces = pieces - 1; }
        let ok = goose_wire_json::prepare_output(doc, output, ws);
        assert(ok == (scenario == 0 || scenario == 2));
        if ok { assert(output.published && output.spool == measured.spool); }
        else {
            assert(!output.published && ws.error.category == goose_wire_error::Category.LimitExceeded);
            var state = goose_wire_piece_stream::State {};
            var sink = Sink {};
            var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
            assert(!goose_wire_piece_stream::begin(state, output, ws) && sink.calls == 0);
            assert(goose_wire_json::reset_output(output, ws));
            assert(ws.accounting.scratch_bytes == 0);
        }
    }
}
fn nested_key_materialization() {
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_cbor::parse_document("\xA1\xA1\xA1\x00\x01\x02\x03", doc, parse_ws, goose_wire_model::Limits {}));
    var measured = goose_wire_cbor::Output {};
    var measure_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_cbor::prepare_output(goose_wire_tape::root(doc), measured, measure_ws,
        goose_wire_cbor::Options { deterministic: true }, goose_wire_model::Limits {}));
    // Comparison keys have lengths 1, 3 and 5 at the three nested map scopes.
    // These repeated comparison encodings are not hidden as one value copy.
    assert(measured.spool.len == 7 && measured.keybytes.len == 9);
    assert(measure_ws.accounting.scratch_components.byte_spool == 16);
    let exact_work = measure_ws.accounting.key_work;
    assert(exact_work > 9);
    for accepted in [true, false] {
        var output = goose_wire_cbor::Output {};
        var ws = goose_wire_workspace::DecodeWorkspace {};
        let limits = goose_wire_model::Limits { key_work: if accepted { exact_work } else { exact_work - 1 } };
        let ok = goose_wire_cbor::prepare_output(goose_wire_tape::root(doc), output, ws,
            goose_wire_cbor::Options { deterministic: true }, limits);
        assert(ok == accepted && ws.accounting.key_work <= limits.key_work);
        if accepted {
            assert(output.keybytes == measured.keybytes && ws.accounting.key_work == exact_work);
        } else {
            assert(!output.published && ws.error.category == goose_wire_error::Category.LimitExceeded);
            var state = goose_wire_piece_stream::State {};
            assert(!goose_wire_piece_stream::begin(state, output, ws));
            assert(goose_wire_cbor::reset_output(output, ws) && ws.accounting.scratch_bytes == 0);
        }
    }
}
fn malformed_jcs_graphs() {
    for scenario in 0..5 {
        var parse_ws = goose_wire_workspace::DecodeWorkspace {};
        var doc = goose_wire_tape::DocumentOwner {};
        parse("[\"a\",\"b\"]", doc, parse_ws);
        var output = goose_wire_json::Output {};
        var ws = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_json::prepare_output(doc, output, ws));
        let root = output.root;
        let start = output.pieces[root].start as i64;
        assert(output.pieces[root].count > 1);
        let retained = ws.accounting.scratch_bytes;
        let components = ws.accounting.scratch_components;
        if scenario == 0 { output.children[start] = root; }
        else if scenario == 1 { output.children[start + 1] = output.children[start]; }
        else if scenario == 2 { output.pieces[root].offset = 0xFFFFFFFFFFFFFFFF; output.pieces[root].length = 1; }
        else if scenario == 3 { output.pieces[root].start = 0xFFFFFFFFFFFFFFFF; }
        else { output.pieces[root].size++; }
        assert(!goose_wire_json::debug_validate_output(output, root, output.end, ws));
        assert(ws.error.category == goose_wire_error::Category.InternalInvariant);
        assert(ws.accounting.scratch_bytes == retained && ws.accounting.scratch_components == components);
        assert(goose_wire_json::reset_output(output, ws) && ws.accounting.scratch_bytes == 0);
    }
}
struct PolicySink { workspace: goose_wire_workspace::DecodeWorkspace&, calls: u64 = 0 }
fn change_policy(sink: PolicySink&, bytes: const u8[:]) -> goose_wire_stream::SinkPoll {
    sink.calls++;
    sink.workspace.name_profile = goose_wire_model::DynamicNameProfile.BoundedSort;
    return goose_wire_stream::SinkPoll { 1, goose_wire_stream::PollStatus.Ready };
}
fn name_policy_callback_guard() {
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    parse("\"abcdef\"", doc, parse_ws);
    var output = goose_wire_json::Output {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::prepare_output(doc, output, ws));
    assert(ws.name_profile == goose_wire_model::DynamicNameProfile.HostSecret);
    var state = goose_wire_piece_stream::State {};
    var sink = PolicySink { ws };
    var lease = goose_wire_stream::SinkLease<PolicySink> { state: sink };
    assert(goose_wire_piece_stream::begin(state, output, ws));
    assert(goose_wire_piece_stream::poll(state, output, ws, lease, change_policy) == goose_wire_stream::DrainStatus.Error);
    assert(ws.error.category == goose_wire_error::Category.APIState && sink.calls == 1 && state.bytes_written == 1);
    assert(ws.frames.len == 0 && goose_wire_json::reset_output(output, ws));
}

fn main() {
    json_graph();
    cbor_graph();
    failed_prefixes();
    invalid_continuations();
    once_only_hooks();
    graph_limits();
    nested_key_materialization();
    malformed_jcs_graphs();
    name_policy_callback_guard();
    print("canonical graph scopes, exact short writes, stale leases, prefix failures and completion gates passed");
}
