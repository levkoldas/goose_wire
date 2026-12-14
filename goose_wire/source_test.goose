import std;
import source;
import model;
import error;
import workspace;
import tape;
import descriptor;
import json_format;
import cbor_stream;
import msgpack_stream;
import postcard_stream;
import decode;

struct Transport {
    bytes: u8[..128] = [],
    position: i64 = 0,
    split: i64 = 0,
    block_every: i64 = 0,
    calls: i64 = 0,
    ends: i64 = 0,
    data_zero: bool = false,
    error_after: i64 = -1,
    blocked: bool = false,
    pause_after_data: bool = false
}
fn read_source(state: Transport&, out: u8[:]) -> goose_wire_source::SourcePoll {
    state.calls++;
    if state.data_zero { return goose_wire_source::SourcePoll { 0, goose_wire_source::PollStatus.Data }; }
    if state.block_every != 0 && state.calls % state.block_every == 1 {
        return goose_wire_source::SourcePoll { 0, goose_wire_source::PollStatus.WouldBlock };
    }
    if state.blocked { return goose_wire_source::SourcePoll { 0, goose_wire_source::PollStatus.WouldBlock }; }
    if state.error_after >= 0 && state.position >= state.error_after {
        return goose_wire_source::SourcePoll { 0, goose_wire_source::PollStatus.Error };
    }
    if state.position == state.bytes.len {
        state.ends++;
        return goose_wire_source::SourcePoll { 0, goose_wire_source::PollStatus.End };
    }
    let stop = if state.position < state.split { state.split } else { state.bytes.len };
    let count = min(out.len, stop - state.position);
    for i in count { out[i] = state.bytes[state.position + i]; }
    state.position += count;
    if state.pause_after_data { state.blocked = true; }
    return goose_wire_source::SourcePoll { count as u64, goose_wire_source::PollStatus.Data };
}
fn finish<P>(p: P&, state: Transport&, source: goose_wire_source::SourceLease<Transport>&,
             doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, length: u64) {
    var reader = goose_wire_source::PullState {};
    assert(goose_wire_source::bind(reader, p, source, doc, ws));
    var result = goose_wire_source::Status.NeedInput;
    while result == goose_wire_source::Status.NeedInput { result = goose_wire_source::poll(reader, p, source, doc, ws, read_source); }
    assert(result == goose_wire_source::Status.ValueComplete && doc.published);
    assert(source.fetched_bytes == length && source.consumed_bytes == length && reader.consumed == length);
    assert(source.committed_root_end == length && reader.committed_root_end == length);
    assert(ws.accounting.input_bytes == length && ws.accounting.scratch_bytes == 0 && ws.frames.len == 0);
    assert(state.ends == 1 && source.ended && source.billed_bytes == 4096);
    let calls = state.calls;
    let work = ws.accounting.work;
    let epoch = doc.epoch;
    assert(goose_wire_source::poll(reader, p, source, doc, ws, read_source) == goose_wire_source::Status.ValueComplete);
    assert(goose_wire_source::poll(reader, p, source, doc, ws, read_source) == goose_wire_source::Status.ValueComplete);
    assert(state.calls == calls && state.ends == 1 && ws.accounting.work == work && doc.epoch == epoch);
    assert(goose_wire_source::reset(reader, source, ws));
    assert(goose_wire_source::release(source, ws));
    assert(source.billed_bytes == 0 && source.retained_bytes == 4096 && source.peak_retained_bytes == 4096);
}
fn split_fixtures() {
    let json: const u8[:] = "[\"a\\uD834\\uDD1E\",1e2,true]";
    let cbor: u8[8] = [0x82, 0x63, 'a', 0xC3, 0xA9, 0x19, 1, 0];
    let msgpack: u8[8] = [0x92, 0xA3, 'a', 0xC3, 0xA9, 0xCD, 1, 0];
    let postcard: u8[6] = [5, 'a', 0xF0, 0x9D, 0x84, 0x9E];
    for scheduler in 0..3 {
        let blocks = if scheduler == 0 { 0 } else { scheduler + 1 };
        for split in 0..(json.len + 1) {
            var ws = goose_wire_workspace::DecodeWorkspace {};
            var doc = goose_wire_tape::DocumentOwner {};
            var p = goose_wire_json::Parser {};
            var state = Transport { split: split, block_every: blocks };
            state.bytes.append(json);
            var source = goose_wire_source::SourceLease<Transport> { state: state };
            assert(goose_wire_json::begin(p, doc, ws));
            finish(p, state, source, doc, ws, json.len as u64);
            assert(doc.tokens.len == 4 && doc.tokens[0].c == 3 && doc.tokens[1].kind == goose_wire_model::TEXT);
            assert(doc.tokens[3].kind == goose_wire_model::BOOL && doc.tokens[3].a == 1);
        }
        for split in 0..(cbor.len + 1) {
            var ws = goose_wire_workspace::DecodeWorkspace {};
            var doc = goose_wire_tape::DocumentOwner {};
            var p = goose_wire_cbor_stream::Parser {};
            var state = Transport { split: split, block_every: blocks };
            state.bytes.append(cbor);
            var source = goose_wire_source::SourceLease<Transport> { state: state };
            assert(goose_wire_cbor_stream::begin(p, doc, ws));
            finish(p, state, source, doc, ws, cbor.len as u64);
            assert(doc.tokens.len == 3 && doc.tokens[2].a == 256 && doc.bytes == "aé");
        }
        for split in 0..(msgpack.len + 1) {
            var ws = goose_wire_workspace::DecodeWorkspace {};
            var doc = goose_wire_tape::DocumentOwner {};
            var p = goose_wire_msgpack_stream::Parser {};
            var state = Transport { split: split, block_every: blocks };
            state.bytes.append(msgpack);
            var source = goose_wire_source::SourceLease<Transport> { state: state };
            assert(goose_wire_msgpack_stream::begin(p, doc, ws));
            finish(p, state, source, doc, ws, msgpack.len as u64);
            assert(doc.tokens.len == 3 && doc.tokens[2].a == 256 && doc.bytes == "aé");
        }
        for split in 0..(postcard.len + 1) {
            var graph = goose_wire_descriptor::DescriptorGraph {};
            graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::TEXT });
            var ws = goose_wire_workspace::DecodeWorkspace {};
            var doc = goose_wire_tape::DocumentOwner {};
            var native = goose_wire_postcard_stream::Parser {};
            var p = goose_wire_source::PostcardInput { parser: native, graph: graph };
            var state = Transport { split: split, block_every: blocks };
            state.bytes.append(postcard);
            var source = goose_wire_source::SourceLease<Transport> { state: state };
            assert(goose_wire_source::set_message_count(source, 1));
            assert(goose_wire_postcard_stream::begin(native, graph, 0, doc, ws));
            finish(p, state, source, doc, ws, postcard.len as u64);
            assert(doc.tokens.len == 1 && doc.tokens[0].kind == goose_wire_model::TEXT && doc.bytes == "a𝄞");
            assert(source.remaining_messages == 0);
        }
    }
}
fn suffix_fixtures() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var p = goose_wire_json::Parser {};
    var reader = goose_wire_source::PullState {};
    var state = Transport {};
    state.bytes.append("[]{} ");
    var source = goose_wire_source::SourceLease<Transport> { state: state };
    assert(goose_wire_json::begin(p, doc, ws, false));
    assert(goose_wire_source::bind(reader, p, source, doc, ws));
    assert(goose_wire_source::poll(reader, p, source, doc, ws, read_source) == goose_wire_source::Status.ValueComplete);
    assert(state.calls == 1 && source.fetched_bytes == 5 && source.consumed_bytes == 2 && source.committed_root_end == 2);
    assert(source.position == 2 && source.length == 5 && ws.accounting.input_bytes == 2);
    assert(goose_wire_source::reset(reader, source, ws));
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_json::begin(p, doc, ws, false));
    assert(goose_wire_source::bind(reader, p, source, doc, ws));
    assert(goose_wire_source::poll(reader, p, source, doc, ws, read_source) == goose_wire_source::Status.ValueComplete);
    assert(state.calls == 1 && source.fetched_bytes == 5 && source.consumed_bytes == 4 && source.committed_root_end == 4);
    assert(reader.consumed == 2 && reader.committed_root_end == 4 && ws.accounting.input_bytes == 2);
    assert(goose_wire_source::reset(reader, source, ws));
    assert(goose_wire_source::discard(source, ws));
    assert(!source.active && source.epoch == 1 && source.retained_bytes == 4096);
}
fn zero_byte_postcard() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::UNIT });
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var native = goose_wire_postcard_stream::Parser {};
    var p = goose_wire_source::PostcardInput { parser: native, graph: graph };
    var state = Transport {};
    var source = goose_wire_source::SourceLease<Transport> { state: state };
    var reader = goose_wire_source::PullState {};
    assert(goose_wire_source::set_message_count(source, 2));
    for i in 0..2 {
        assert(goose_wire_postcard_stream::begin(native, graph, 0, doc, ws, false));
        assert(goose_wire_source::bind(reader, p, source, doc, ws));
        assert(goose_wire_source::poll(reader, p, source, doc, ws, read_source) == goose_wire_source::Status.ValueComplete);
        assert(doc.tokens[0].kind == goose_wire_model::UNIT && state.calls == 0);
        assert(source.fetched_bytes == 0 && source.consumed_bytes == 0 && source.committed_root_end == 0);
        assert(source.remaining_messages == (1 - i) as u64);
        assert(goose_wire_source::reset(reader, source, ws));
        assert(goose_wire_postcard_stream::reset(native, ws));
        assert(goose_wire_workspace::reset(ws));
    }
    assert(goose_wire_postcard_stream::begin(native, graph, 0, doc, ws, false));
    assert(!goose_wire_source::bind(reader, p, source, doc, ws));
    assert(ws.error.category == goose_wire_error::Category.APIState && state.calls == 0);
    var exact_ws = goose_wire_workspace::DecodeWorkspace {};
    var exact_doc = goose_wire_tape::DocumentOwner {};
    var exact_native = goose_wire_postcard_stream::Parser {};
    var exact_input = goose_wire_source::PostcardInput { parser: exact_native, graph: graph };
    var exact_state = Transport {};
    var exact_source = goose_wire_source::SourceLease<Transport> { state: exact_state };
    assert(goose_wire_source::set_message_count(exact_source, 1));
    assert(goose_wire_postcard_stream::begin(exact_native, graph, 0, exact_doc, exact_ws));
    finish(exact_input, exact_state, exact_source, exact_doc, exact_ws, 0);
}
fn error_case(bytes: const u8[:], zero: bool, io: bool, cancel: bool, expected: goose_wire_error::Category) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var p = goose_wire_json::Parser {};
    var reader = goose_wire_source::PullState {};
    var state = Transport { data_zero: zero, error_after: if io { bytes.len } else { -1 } };
    state.bytes.append(bytes);
    if cancel { state.pause_after_data = true; }
    var source = goose_wire_source::SourceLease<Transport> { state: state };
    assert(goose_wire_json::begin(p, doc, ws));
    assert(goose_wire_source::bind(reader, p, source, doc, ws));
    var result = goose_wire_source::poll(reader, p, source, doc, ws, read_source);
    if cancel {
        assert(result == goose_wire_source::Status.NeedInput && state.calls == 2 && !doc.published && ws.frames.len == 1);
        assert(!goose_wire_source::cancel(reader, p, source, doc, ws));
    } else { assert(result == goose_wire_source::Status.Error); }
    assert(ws.error.category == expected && !doc.published && doc.tokens.len == 0);
    assert(ws.accounting.scratch_bytes == 0 && ws.frames.len == 0);
    let calls = state.calls;
    assert(goose_wire_source::poll(reader, p, source, doc, ws, read_source) == goose_wire_source::Status.Error);
    assert(state.calls == calls && ws.error.category == expected);
    if io { assert(source.consumed_bytes == bytes.len as u64 && ws.error.offset == bytes.len as u64); }
    assert(goose_wire_source::reset(reader, source, ws));
    assert(goose_wire_source::discard(source, ws));
    assert(source.billed_bytes == 0);
}
fn owner_misuse(kind: i64) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var p = goose_wire_json::Parser {};
    var reader = goose_wire_source::PullState {};
    var state = Transport { blocked: true };
    var source = goose_wire_source::SourceLease<Transport> { state: state };
    assert(goose_wire_json::begin(p, doc, ws));
    assert(goose_wire_source::bind(reader, p, source, doc, ws));
    assert(goose_wire_source::poll(reader, p, source, doc, ws, read_source) == goose_wire_source::Status.NeedInput);
    let calls = state.calls;
    if kind == 0 {
        var other = goose_wire_source::SourceLease<Transport> { state: state };
        assert(goose_wire_source::poll(reader, p, other, doc, ws, read_source) == goose_wire_source::Status.Error);
    } else if kind == 1 { ws.options_id++; }
    else if kind == 2 { ws.limits.work--; }
    else if kind == 3 { doc.epoch++; }
    else if kind == 4 { source.epoch++; }
    else if kind == 5 { ws.generation++; }
    else {
        var other = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_source::poll(reader, p, source, doc, other, read_source) == goose_wire_source::Status.Error);
        assert(other.error.category == goose_wire_error::Category.APIState && state.calls == calls);
        return;
    }
    assert(goose_wire_source::poll(reader, p, source, doc, ws, read_source) == goose_wire_source::Status.Error);
    assert(ws.error.category == goose_wire_error::Category.APIState && state.calls == calls);
}
struct Decoded { calls: u64 = 0, value: u64 = 0 }
fn decode_once(state: Decoded&, value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    state.calls++;
    let cursor, made = goose_wire_decode::make(value, ws);
    if !made { return false; }
    let number, ok = goose_wire_decode::unsigned(cursor, ws, 64);
    if !ok || !goose_wire_decode::complete(cursor, ws) { return false; }
    state.value = number;
    return true;
}
fn callback_fixture() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var p = goose_wire_json::Parser {};
    var reader = goose_wire_source::PullState {};
    var state = Transport { split: 1, block_every: 2 };
    state.bytes.append("123");
    var source = goose_wire_source::SourceLease<Transport> { state: state };
    var decoded = Decoded {};
    assert(goose_wire_json::begin(p, doc, ws));
    assert(goose_wire_source::bind(reader, p, source, doc, ws));
    var result = goose_wire_source::Status.NeedInput;
    while result == goose_wire_source::Status.NeedInput {
        result = goose_wire_source::visit(reader, p, source, doc, ws, decoded, read_source, decode_once);
        if result == goose_wire_source::Status.NeedInput { assert(decoded.calls == 0); }
    }
    assert(result == goose_wire_source::Status.ValueComplete && decoded.calls == 1 && decoded.value == 123);
    assert(goose_wire_source::visit(reader, p, source, doc, ws, decoded, read_source, decode_once) == goose_wire_source::Status.ValueComplete);
    assert(decoded.calls == 1 && ws.accounting.scratch_bytes == 0 && source.consumed_bytes == 3);
}
fn admission_fixture() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    ws.limits.result_bytes = 4095;
    var doc = goose_wire_tape::DocumentOwner {};
    var p = goose_wire_json::Parser {};
    var reader = goose_wire_source::PullState {};
    var state = Transport {};
    state.bytes.append("[]");
    var source = goose_wire_source::SourceLease<Transport> { state: state };
    assert(goose_wire_json::begin(p, doc, ws));
    assert(!goose_wire_source::bind(reader, p, source, doc, ws));
    assert(state.calls == 0 && source.fetched_bytes == 0 && ws.error.category == goose_wire_error::Category.LimitExceeded);
}
fn retained_failure() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    ws.limits.result_bytes = 4096;
    var doc = goose_wire_tape::DocumentOwner {};
    var p = goose_wire_json::Parser {};
    var reader = goose_wire_source::PullState {};
    var state = Transport {};
    state.bytes.append("[]");
    var source = goose_wire_source::SourceLease<Transport> { state: state };
    assert(goose_wire_json::begin(p, doc, ws));
    assert(goose_wire_source::bind(reader, p, source, doc, ws));
    assert(goose_wire_source::poll(reader, p, source, doc, ws, read_source) == goose_wire_source::Status.Error);
    assert(state.calls == 1 && source.fetched_bytes == 2 && source.consumed_bytes == 1);
    assert(source.position == 1 && source.length == 2 && source.buffer[1] == ']');
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.accounting.result_bytes == 4096);
    assert(ws.accounting.scratch_bytes == 0 && doc.tokens.len == 0);
    assert(goose_wire_source::reset(reader, source, ws));
    assert(goose_wire_source::discard(source, ws));
    assert(ws.accounting.result_bytes == 0 && source.retained_bytes == 4096);
}
fn poll_failure_injection() {
    var ordinal: u64 = 0;
    for attempt in 0..2 {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_workspace::configure_test_failure(ws,
            if attempt == 0 { goose_wire_model::TestFailureMode.Observe } else { goose_wire_model::TestFailureMode.FailAt },
            if attempt == 0 { 0 as u64 } else { ordinal }));
        var doc = goose_wire_tape::DocumentOwner {};
        var p = goose_wire_json::Parser {};
        var reader = goose_wire_source::PullState {};
        var state = Transport { blocked: true };
        var source = goose_wire_source::SourceLease<Transport> { state: state };
        assert(goose_wire_json::begin(p, doc, ws));
        assert(goose_wire_source::bind(reader, p, source, doc, ws));
        let result = goose_wire_source::poll(reader, p, source, doc, ws, read_source);
        assert(ws.test_failure_plan.last_point == goose_wire_model::TestFailurePoint.SourcePoll);
        if attempt == 0 {
            assert(result == goose_wire_source::Status.NeedInput && state.calls == 1);
            ordinal = ws.test_failure_plan.admissions;
            assert(!goose_wire_source::cancel(reader, p, source, doc, ws));
        } else {
            assert(result == goose_wire_source::Status.Error && state.calls == 0 && ws.test_failure_plan.fired);
            assert(source.fetched_bytes == 0 && source.consumed_bytes == 0);
        }
        assert(ws.accounting.scratch_bytes == 0 && !doc.published);
        assert(goose_wire_source::reset(reader, source, ws));
        assert(goose_wire_source::discard(source, ws));
    }
}
fn truncated<P>(p: P&, state: Transport&, source: goose_wire_source::SourceLease<Transport>&,
                doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, length: u64) {
    var reader = goose_wire_source::PullState {};
    assert(goose_wire_source::bind(reader, p, source, doc, ws));
    let result = goose_wire_source::poll(reader, p, source, doc, ws, read_source);
    let expected_ends = if state.pause_after_data { 0 } else { 1 };
    if state.pause_after_data {
        assert(result == goose_wire_source::Status.NeedInput);
        assert(!goose_wire_source::cancel(reader, p, source, doc, ws));
        assert(ws.error.category == goose_wire_error::Category.Cancelled);
    } else {
        assert(result == goose_wire_source::Status.Error && ws.error.category == goose_wire_error::Category.UnexpectedEnd);
    }
    assert(state.ends == expected_ends);
    assert(source.fetched_bytes == length && source.consumed_bytes == length && ws.accounting.input_bytes == length);
    assert(ws.accounting.scratch_bytes == 0 && ws.frames.len == 0 && !doc.published);
    let calls = state.calls;
    assert(goose_wire_source::poll(reader, p, source, doc, ws, read_source) == goose_wire_source::Status.Error);
    assert(state.calls == calls && state.ends == expected_ends);
}
fn binary_final_errors(cancel: bool) {
    var cbor_ws = goose_wire_workspace::DecodeWorkspace {};
    var cbor_doc = goose_wire_tape::DocumentOwner {};
    var cbor = goose_wire_cbor_stream::Parser {};
    var cbor_state = Transport { pause_after_data: cancel };
    cbor_state.bytes.push(0x19);
    var cbor_source = goose_wire_source::SourceLease<Transport> { state: cbor_state };
    assert(goose_wire_cbor_stream::begin(cbor, cbor_doc, cbor_ws));
    truncated(cbor, cbor_state, cbor_source, cbor_doc, cbor_ws, 1);
    assert(goose_wire_cbor_stream::reset(cbor, cbor_ws));
    var msgpack_ws = goose_wire_workspace::DecodeWorkspace {};
    var msgpack_doc = goose_wire_tape::DocumentOwner {};
    var msgpack = goose_wire_msgpack_stream::Parser {};
    var msgpack_state = Transport { pause_after_data: cancel };
    msgpack_state.bytes.push(0xCD);
    var msgpack_source = goose_wire_source::SourceLease<Transport> { state: msgpack_state };
    assert(goose_wire_msgpack_stream::begin(msgpack, msgpack_doc, msgpack_ws));
    truncated(msgpack, msgpack_state, msgpack_source, msgpack_doc, msgpack_ws, 1);
    var graph = goose_wire_descriptor::DescriptorGraph {};
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::U64 });
    var postcard_ws = goose_wire_workspace::DecodeWorkspace {};
    var postcard_doc = goose_wire_tape::DocumentOwner {};
    var native = goose_wire_postcard_stream::Parser {};
    var postcard = goose_wire_source::PostcardInput { parser: native, graph: graph };
    var postcard_state = Transport { pause_after_data: cancel };
    postcard_state.bytes.push(0x80);
    var postcard_source = goose_wire_source::SourceLease<Transport> { state: postcard_state };
    assert(goose_wire_source::set_message_count(postcard_source, 1));
    assert(goose_wire_postcard_stream::begin(native, graph, 0, postcard_doc, postcard_ws));
    truncated(postcard, postcard_state, postcard_source, postcard_doc, postcard_ws, 1);
    assert(goose_wire_postcard_stream::reset(native, postcard_ws));
}
fn main() {
    split_fixtures();
    suffix_fixtures();
    zero_byte_postcard();
    error_case("", true, false, false, goose_wire_error::Category.APIState);
    error_case("[1", false, true, false, goose_wire_error::Category.IO);
    error_case("1e", false, false, false, goose_wire_error::Category.UnexpectedEnd);
    error_case("[", false, false, false, goose_wire_error::Category.UnexpectedEnd);
    error_case("[]x", false, false, false, goose_wire_error::Category.Syntax);
    error_case("[", false, false, true, goose_wire_error::Category.Cancelled);
    for kind in 0..7 { owner_misuse(kind); }
    callback_fixture();
    admission_fixture();
    retained_failure();
    poll_failure_injection();
    binary_final_errors(false);
    binary_final_errors(true);
    print("pull source fixtures completed");
}
