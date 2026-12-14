// Design §§8,18,19,23: real transport failures, not allocation termination.
// Every fixture declares its physical length, exact root end, and each prefix's
// established native path (-1 none, 0/1 index, 2 field "a", 3 structural key 0
// without a native excerpt, 4/5 completed CBOR/MessagePack unsigned key 1).
// Fragment profiles: fixed chunks 1, 2, 4096 bytes, clamped at the failure
// boundary. Schedules: uninterrupted, one WouldBlock before every transport
// event, and bursts of two WouldBlocks before alternating transport events.
// All prefixes 0..length include failure after a complete root but before End.
// Feed profiles: normal poll, bounded poll_step at 1 and 2 accepted bytes;
// bounded yields additionally assert exact unread FIFO contents and one Read.
import std;
import goose_wire from "../goose_wire";
import goose_wire.model;
import goose_wire.error;
import goose_wire.workspace;
import goose_wire.tape;
import goose_wire.source;
import goose_wire.json_format;
import goose_wire.cbor_stream;
import goose_wire.msgpack;
import goose_wire.msgpack_stream;
import goose_wire.postcard_stream;
import goose_wire.descriptor;
import goose_wire.decode;

struct Fixture {
    bytes: const u8[:], length: u64, root_end: u64,
    format: goose_wire_model::Format,
    // 0 integer 256, 1 text, 2 [text,256], 3 [text,"z"], 4 {"a":text}, 5 {1:text}.
    shape: u8, text: const u8[:], paths: const i64[:], root_type: u32 = 0
}
struct Transport {
    bytes: u8[..64] = [], position: i64 = 0, chunk: i64 = 1,
    fail_after: i64 = -1, schedule: i64 = 0,
    events: u64 = 0, pauses: u64 = 0, calls: u64 = 0,
    data_calls: u64 = 0, blocks: u64 = 0, errors: u64 = 0, ends: u64 = 0
}
fn read_source(input: Transport&, out: u8[:]) -> goose_wire_source::SourcePoll {
    input.calls++;
    let pauses: u64 = if input.schedule == 1 { 1 }
        else if input.schedule == 2 && input.events % 2 == 0 { 2 } else { 0 };
    if input.pauses < pauses {
        input.pauses++;
        input.blocks++;
        return goose_wire_source::SourcePoll { 0, goose_wire_source::PollStatus.WouldBlock };
    }
    input.pauses = 0;
    input.events++;
    if input.fail_after >= 0 && input.position == input.fail_after {
        input.errors++;
        return goose_wire_source::SourcePoll { 0, goose_wire_source::PollStatus.Error };
    }
    if input.position == input.bytes.len {
        input.ends++;
        return goose_wire_source::SourcePoll { 0, goose_wire_source::PollStatus.End };
    }
    let stop = if input.fail_after >= 0 { input.fail_after } else { input.bytes.len };
    let count = min(min(input.chunk, out.len), stop - input.position);
    assert(count > 0);
    for i in count { out[i] = input.bytes[input.position + i]; }
    input.position += count;
    input.data_calls++;
    return goose_wire_source::SourcePoll { count as u64, goose_wire_source::PollStatus.Data };
}
fn begin(p: goose_wire_json::Parser&, fixture: Fixture, doc: goose_wire_tape::DocumentOwner&,
         ws: goose_wire_workspace::DecodeWorkspace&) -> bool { return goose_wire_json::begin(p, doc, ws); }
fn begin(p: goose_wire_cbor_stream::Parser&, fixture: Fixture, doc: goose_wire_tape::DocumentOwner&,
         ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if p.state != goose_wire_model::State.Ready && !goose_wire_cbor_stream::reset(p, ws) { return false; }
    return goose_wire_cbor_stream::begin(p, doc, ws);
}
fn begin(p: goose_wire_msgpack_stream::Parser&, fixture: Fixture, doc: goose_wire_tape::DocumentOwner&,
         ws: goose_wire_workspace::DecodeWorkspace&) -> bool { return goose_wire_msgpack_stream::begin(p, doc, ws); }
fn begin(p: goose_wire_source::PostcardInput&, fixture: Fixture, doc: goose_wire_tape::DocumentOwner&,
         ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if p.parser.state != goose_wire_model::State.Ready && !goose_wire_postcard_stream::reset(p.parser, ws) { return false; }
    return goose_wire_postcard_stream::begin(p.parser, p.graph, fixture.root_type, doc, ws);
}
struct Consumer {
    fixture: Fixture, calls: u64 = 0, value: u64 = 999
}
fn convert(state: Consumer&, value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    state.calls++;
    assert(value.owner.published && ws.error.category == goose_wire_error::Category.None);
    let cursor, made = goose_wire_decode::make(value, ws);
    if !made { return false; }
    fn content(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, map: bool) -> goose_wire_decode::Cursor, bool {
        if map { return goose_wire_decode::next_value(cursor, ws); }
        return goose_wire_decode::next_element(cursor, ws);
    }
    if state.fixture.shape == 0 {
        let number, ok = goose_wire_decode::unsigned(cursor, ws, 64);
        if !ok { return false; }
        assert(number == 256);
    } else if state.fixture.shape == 1 {
        let text, ok = goose_wire_decode::text(cursor, ws);
        if !ok { return false; }
        assert(text == state.fixture.text);
    } else {
        let map = state.fixture.shape == 4 || state.fixture.shape == 5;
        if !goose_wire_decode::open(cursor, ws, map) { return false; }
        if map {
            let key, made_key = goose_wire_decode::next_key(cursor, ws);
            if !made_key { return false; }
            if state.fixture.shape == 5 {
                let number, ok = goose_wire_decode::unsigned(key, ws, 64);
                if !ok { return false; }
                assert(number == 1);
            } else {
                let text, ok = goose_wire_decode::text(key, ws);
                if !ok { return false; }
                assert(text == "a");
            }
            if !goose_wire_decode::finish_child(cursor, key, ws) { return false; }
        }
        let first, made_first = content(cursor, ws, map);
        if !made_first { return false; }
        let text, ok = goose_wire_decode::text(first, ws);
        if !ok { return false; }
        assert(text == state.fixture.text);
        if !goose_wire_decode::finish_child(cursor, first, ws) { return false; }
        if !map {
            let second, made_second = goose_wire_decode::next_element(cursor, ws);
            if !made_second { return false; }
            if state.fixture.shape == 2 {
                let number, accepted = goose_wire_decode::unsigned(second, ws, 64);
                if !accepted { return false; }
                assert(number == 256);
            } else {
                let tail, accepted = goose_wire_decode::text(second, ws);
                if !accepted { return false; }
                assert(tail == "z");
            }
            if !goose_wire_decode::finish_child(cursor, second, ws) { return false; }
        }
        if !goose_wire_decode::close(cursor, ws) { return false; }
    }
    if !goose_wire_decode::complete(cursor, ws) { return false; }
    state.value = 256;
    return true;
}
fn path(error: const goose_wire_error::Error&, expected: i64) {
    assert(error.path.len == (if expected < 0 { 0 } else { 1 }));
    if expected < 0 { return; }
    let segment = error.path[0];
    if expected <= 1 {
        assert(segment.kind == goose_wire_error::SegmentKind.Index && segment.id == expected as u64);
        assert(segment.excerpt.len == 0);
    } else if expected == 2 {
        assert(segment.kind == goose_wire_error::SegmentKind.Field && segment.excerpt == "a");
    } else if expected == 3 {
        assert(segment.kind == goose_wire_error::SegmentKind.Key && segment.id == 0 && segment.excerpt.len == 0);
    } else if expected == 4 {
        assert(segment.kind == goose_wire_error::SegmentKind.Key && segment.id == 0);
        // CBOR positive integers are U64 (kind 10); this actual key has a=1,
        // b=0. The excerpt describes metadata, never borrowed wire payload.
        assert(segment.excerpt == "kind=10 a=1 b=0");
    } else {
        assert(expected == 5 && segment.kind == goose_wire_error::SegmentKind.Key && segment.id == 0);
        assert(segment.excerpt == "kind=7 a=1 b=0");
    }
}
fn clean(ws: goose_wire_workspace::DecodeWorkspace&) {
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    assert(ws.accounting.retained_tokens == 0 && ws.tokens.len == 0 && ws.bytes.len == 0);
    assert(ws.frames.len == 0 && ws.slots.len == 0 && ws.indices.len == 0 && ws.path.len == 0 && ws.cursors.len == 0);
}
struct Attempt {
    error: goose_wire_error::Error, admissions: u64, conversion_start: u64,
    point: goose_wire_model::TestFailurePoint, offset: u64, calls: u64
}
fn attempt<P>(p: P&, fixture: Fixture, reader: goose_wire_source::PullState&,
              doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
              boundary: i64, chunk: i64, schedule: i64, fail_at: u64 = 0,
              step_bound: u64 = 0, scope_conversion: bool = false) -> Attempt {
    assert(ws.state == goose_wire_model::State.Ready && reader.state == goose_wire_model::State.Ready);
    assert(goose_wire_workspace::configure_test_failure(ws,
        if fail_at == 0 { goose_wire_model::TestFailureMode.Observe } else { goose_wire_model::TestFailureMode.FailAt }, fail_at));
    var input = Transport { chunk: chunk, schedule: schedule, fail_after: boundary };
    input.bytes.append(fixture.bytes);
    var source = goose_wire_source::SourceLease<Transport> { state: input };
    if goose_wire_source::counted(p) { assert(goose_wire_source::set_message_count(source, 1)); }
    var consumer = Consumer { fixture: fixture };
    assert(begin(p, fixture, doc, ws));
    assert(goose_wire_source::bind(reader, p, source, doc, ws));
    assert(doc.source_identity == source.identity && doc.source_epoch == source.epoch && doc.source_base == 0);
    var result = goose_wire_source::Status.NeedInput;
    var suspensions: u64 = 0;
    var conversion_start: u64 = 0;
    while result == goose_wire_source::Status.NeedInput {
        let prior_calls = input.calls;
        let prior_consumed = source.consumed_bytes;
        if step_bound == 0 && !scope_conversion {
            result = goose_wire_source::visit(reader, p, source, doc, ws, consumer, read_source, convert);
        } else {
            if step_bound == 0 {
                result = goose_wire_source::poll(reader, p, source, doc, ws, read_source);
            } else {
                result = goose_wire_source::poll_step(reader, p, source, doc, ws, step_bound, read_source);
                assert(input.calls <= prior_calls + 1);
                assert(source.consumed_bytes - prior_consumed <= step_bound);
            }
            if result == goose_wire_source::Status.ValueComplete {
                conversion_start = ws.test_failure_plan.admissions;
                result = goose_wire_source::visit(reader, p, source, doc, ws, consumer, read_source, convert);
            }
        }
        assert(source.fetched_bytes == input.position as u64);
        assert(source.consumed_bytes + (source.length - source.position) as u64 == source.fetched_bytes);
        assert(source.buffer[source.position..source.length] ==
            fixture.bytes[(source.consumed_bytes as i64)..(source.fetched_bytes as i64)]);
        assert(reader.consumed == source.consumed_bytes && ws.accounting.input_bytes == source.consumed_bytes);
        if result == goose_wire_source::Status.NeedInput {
            if step_bound == 0 || source.consumed_bytes == prior_consumed { suspensions++; }
            else { assert(input.blocks == suspensions); }
            assert(suspensions == input.blocks && consumer.calls == 0 && consumer.value == 999);
            assert(!doc.published && !reader.callback_done && !source.failed);
            assert(source.committed_root_end == 0 && reader.committed_root_end == 0);
            assert(doc.source_identity == source.identity && doc.source_epoch == source.epoch && doc.source_base == 0);
        }
    }
    assert(suspensions == input.blocks);
    let accepted = if boundary >= 0 { boundary as u64 } else { fixture.length };
    assert(source.fetched_bytes == accepted && source.consumed_bytes == accepted && reader.consumed == accepted);
    assert(source.position == source.length && source.billed_bytes == 4096);
    assert(input.calls == input.data_calls + input.blocks + input.errors + input.ends);
    assert(input.data_calls == (accepted + chunk as u64 - 1) / chunk as u64);
    assert(input.events == input.data_calls + 1);
    let expected_blocks = if schedule == 0 { 0 as u64 } else if schedule == 1 { input.events }
        else { 2 * ((input.events + 1) / 2) };
    assert(input.blocks == expected_blocks);
    if goose_wire_source::counted(p) { assert(source.remaining_messages == (if boundary >= 0 { 1 } else { 0 })); }
    let failed = boundary >= 0 || fail_at != 0;
    if boundary >= 0 {
        assert(result == goose_wire_source::Status.Error && ws.error.category == goose_wire_error::Category.IO);
        assert(ws.error.format == fixture.format && ws.error.offset == accepted);
        assert(ws.error.detail == "source error after consumed prefix");
        path(ws.error, fixture.paths[boundary]);
        assert(input.errors == 1 && input.ends == 0 && !source.ended && !reader.callback_done);
        assert(source.committed_root_end == 0 && reader.committed_root_end == 0);
    } else {
        assert(input.errors == 0 && input.ends == 1 && source.ended);
        assert(source.committed_root_end == fixture.root_end && reader.committed_root_end == fixture.root_end);
        assert(reader.callback_done);
        if fail_at != 0 {
            assert(scope_conversion && conversion_start != 0 && fail_at > conversion_start);
            assert(result == goose_wire_source::Status.Error && ws.error.category == goose_wire_error::Category.LimitExceeded);
            assert(ws.test_failure_plan.fired && ws.test_failure_plan.admissions == fail_at);
            assert(ws.error.detail == "injected library admission failure");
            if ws.test_failure_plan.last_point == goose_wire_model::TestFailurePoint.Conversion && consumer.calls == 0 {
                assert(ws.test_failure_plan.last_offset == fixture.length && ws.error.offset == fixture.length);
            }
        } else {
            assert(result == goose_wire_source::Status.ValueComplete && ws.error.category == goose_wire_error::Category.None);
            assert(doc.published && consumer.calls == 1 && consumer.value == 256 && ws.test_failure_plan.admissions > 0);
            assert(doc.source_identity == source.identity && doc.source_epoch == source.epoch && doc.source_base == 0);
        }
    }
    if failed {
        assert(consumer.calls <= 1 && consumer.value == 999 && source.failed);
        if boundary >= 0 { assert(consumer.calls == 0); }
        assert(!doc.published && doc.tokens.len == 0 && doc.bytes.len == 0 && doc.spans.len == 0);
        assert(doc.billed_bytes == 0 && doc.billed_tokens == 0);
        assert(doc.source_identity == 0 && doc.source_epoch == 0 && doc.source_base == 0);
        assert(ws.accounting.result_bytes == 4096 && ws.accounting.retained_tokens == 0);
    }
    assert(ws.accounting.scratch_bytes == 0 && ws.frames.len == 0 && ws.cursors.len == 0 && ws.path.len == 0);
    let first = ws.error;
    let accounting = ws.accounting;
    let plan = ws.test_failure_plan;
    let admissions = plan.admissions;
    let callback_calls = consumer.calls;
    let calls = input.calls;
    let epoch = doc.epoch;
    let fetched = source.fetched_bytes;
    let consumed = source.consumed_bytes;
    let root_end = source.committed_root_end;
    for repeat in 0..3 {
        assert(goose_wire_source::visit(reader, p, source, doc, ws, consumer, read_source, convert) == result);
        assert(goose_wire_source::poll(reader, p, source, doc, ws, read_source) == result);
        assert(goose_wire_source::poll_step(reader, p, source, doc, ws, 1, read_source) == result);
        assert(input.calls == calls && consumer.calls == callback_calls);
        assert(ws.accounting == accounting && ws.test_failure_plan.admissions == admissions && doc.epoch == epoch);
        assert(ws.error == first && source.fetched_bytes == fetched && source.consumed_bytes == consumed);
        assert(source.committed_root_end == root_end);
    }
    assert(goose_wire_source::reset(reader, source, ws));
    assert(reader.state == goose_wire_model::State.Ready && !reader.callback_done && source.reader_identity == 0);
    assert(goose_wire_source::discard(source, ws));
    assert(!source.active && source.billed_bytes == 0 && source.retained_bytes == 4096 && source.peak_retained_bytes == 4096);
    assert(goose_wire_tape::reset(doc, ws));
    clean(ws);
    assert(ws.accounting.work == accounting.work && ws.accounting.input_bytes == accounting.input_bytes);
    assert(ws.accounting.tokens == accounting.tokens && ws.accounting.output_bytes == accounting.output_bytes);
    assert(ws.test_failure_plan.admissions == admissions && ws.error == first);
    assert(input.bytes == fixture.bytes);
    input.bytes.resize(0, 0);
    input.bytes.append("overwritten transport");
    assert(ws.error == first);
    let generation = ws.generation;
    assert(goose_wire_workspace::reset(ws));
    clean(ws);
    assert(ws.generation == generation + 1 && ws.error.category == goose_wire_error::Category.None);
    assert(ws.accounting.input_bytes == 0 && ws.accounting.work == 0 && ws.test_failure_plan.admissions == 0);
    return Attempt { first, admissions, conversion_start, plan.last_point, plan.last_offset, callback_calls };
}
fn suffix_provenance() {
    // Physical fixture length 5, chunk 4096, uninterrupted; root ends 2 and 4.
    // The second root is consumed solely from the first read's retained FIFO.
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var p = goose_wire_json::Parser {};
    var reader = goose_wire_source::PullState {};
    var input = Transport { chunk: 4096 };
    input.bytes.append("[]{} ");
    var source = goose_wire_source::SourceLease<Transport> { state: input };
    for root in 0..2 {
        assert(goose_wire_json::begin(p, doc, ws, false));
        assert(goose_wire_source::bind(reader, p, source, doc, ws));
        assert(goose_wire_source::poll(reader, p, source, doc, ws, read_source) == goose_wire_source::Status.ValueComplete);
        assert(input.calls == 1 && source.fetched_bytes == 5 && source.consumed_bytes == (2 + root * 2) as u64);
        assert(source.committed_root_end == (2 + root * 2) as u64 && reader.consumed == 2);
        assert(doc.source_identity == source.identity && doc.source_identity != doc.identity);
        assert(doc.source_epoch == source.epoch && doc.source_base == (root * 2) as u64);
        assert(doc.source_length == 2 && doc.spans.len == 1 && doc.spans[0].start == 0 && doc.spans[0].end == 2);
        assert(goose_wire_source::reset(reader, source, ws));
        if root == 0 { assert(goose_wire_workspace::reset(ws)); }
    }
    let value = goose_wire_tape::root(doc);
    let identity = source.identity;
    let epoch = source.epoch;
    assert(source.buffer[source.position..source.length] == " ");
    assert(goose_wire_source::discard(source, ws));
    // Provenance is an owned historical summary, not a borrowing authority.
    assert(!source.active && source.epoch == epoch + 1 && goose_wire_tape::valid(value));
    assert(doc.source_identity == identity && doc.source_epoch == epoch && doc.source_base == 2);
    assert(goose_wire_tape::reset(doc, ws));
    assert(doc.source_identity == 0 && doc.source_epoch == 0 && doc.source_base == 0);
    assert(input.bytes == "[]{} ");
    clean(ws);
}
fn typed_suffix_failure() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var p = goose_wire_json::Parser {};
    var reader = goose_wire_source::PullState {};
    var input = Transport { chunk: 4096 };
    input.bytes.append("[] {} ");
    var source = goose_wire_source::SourceLease<Transport> { state: input };
    assert(goose_wire_json::begin(p, doc, ws, false) && goose_wire_source::bind(reader, p, source, doc, ws));
    assert(goose_wire_source::poll(reader, p, source, doc, ws, read_source) == goose_wire_source::Status.ValueComplete);
    assert(goose_wire_source::reset(reader, source, ws) && goose_wire_workspace::reset(ws));
    assert(goose_wire_json::begin(p, doc, ws, false) && goose_wire_source::bind(reader, p, source, doc, ws));
    let paths: i64[4] = [-1,-1,-1,-1];
    var consumer = Consumer { Fixture { " {}", 3, 3, goose_wire_model::Format.JSON, 0, "", paths } };
    assert(goose_wire_source::visit(reader, p, source, doc, ws, consumer, read_source, convert) == goose_wire_source::Status.Error);
    assert(input.calls == 1 && consumer.calls == 1 && reader.start == 2 && source.committed_root_end == 5);
    assert(ws.error.category == goose_wire_error::Category.TypeMismatch && ws.error.offset == 3);
    assert(ws.error.has_token && ws.error.token == 0 && !doc.published && doc.spans.len == 0);
    assert(goose_wire_source::reset(reader, source, ws) && goose_wire_source::discard(source, ws));
    clean(ws);
}
fn binding_guards<P>(p: P&, fixture: Fixture) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var reader = goose_wire_source::PullState {};
    for profile in [goose_wire_model::DynamicNameProfile.HostSecret, goose_wire_model::DynamicNameProfile.BoundedSort] {
        for mutation in 0..5 {
            for stepped in [false, true] {
                assert(goose_wire_workspace::configure_name_profile(ws, profile));
                var input = Transport { schedule: 1 };
                input.bytes.append(fixture.bytes);
                var source = goose_wire_source::SourceLease<Transport> { state: input };
                if goose_wire_source::counted(p) { assert(goose_wire_source::set_message_count(source, 1)); }
                assert(begin(p, fixture, doc, ws));
                assert(goose_wire_source::bind(reader, p, source, doc, ws));
                let binding = ws.name_binding;
                assert(reader.name_profile == profile && reader.name_binding == binding);
                assert(goose_wire_source::poll_step(reader, p, source, doc, ws, 1, read_source) == goose_wire_source::Status.NeedInput);
                assert(input.calls == 1 && input.blocks == 1 && source.fetched_bytes == 0);
                let accounting = ws.accounting;
                let epoch = doc.epoch;
                let tokens = doc.tokens.len;
                if mutation == 0 {
                    ws.name_profile = if profile == goose_wire_model::DynamicNameProfile.HostSecret {
                        goose_wire_model::DynamicNameProfile.BoundedSort
                    } else { goose_wire_model::DynamicNameProfile.HostSecret };
                } else if mutation == 1 { ws.name_binding = if binding == 0 { 1 } else { 0 }; }
                else if mutation == 2 { doc.source_identity = 0; }
                else if mutation == 3 { doc.source_epoch = 1; }
                else { doc.source_base = 1; }
                let rejected = if stepped { goose_wire_source::poll_step(reader, p, source, doc, ws, 1, read_source) }
                    else { goose_wire_source::poll(reader, p, source, doc, ws, read_source) };
                assert(rejected == goose_wire_source::Status.Error && ws.error.category == goose_wire_error::Category.APIState);
                assert(input.calls == 1 && source.fetched_bytes == 0 && source.consumed_bytes == 0);
                assert(reader.consumed == 0 && goose_wire_source::offset(p) == 0 && doc.epoch == epoch && doc.tokens.len == tokens);
                assert(ws.accounting.input_bytes == accounting.input_bytes && ws.accounting.work == accounting.work);
                assert(ws.accounting.scratch_bytes == accounting.scratch_bytes && ws.accounting.result_bytes == accounting.result_bytes);
                // Restore only the deliberately corrupted binding, then use
                // ordinary cancellation/reset to retire the rejected reader.
                ws.name_profile = profile;
                ws.name_binding = binding;
                doc.source_identity = source.identity;
                doc.source_epoch = source.epoch;
                doc.source_base = reader.start;
                assert(!goose_wire_source::cancel(reader, p, source, doc, ws));
                assert(goose_wire_source::reset(reader, source, ws));
                assert(reader.name_profile == goose_wire_model::DynamicNameProfile.HostSecret && reader.name_binding == 0);
                assert(goose_wire_source::discard(source, ws));
                assert(goose_wire_tape::reset(doc, ws));
                clean(ws);
                assert(ws.error.category == goose_wire_error::Category.APIState && input.bytes == fixture.bytes);
                assert(goose_wire_workspace::reset(ws));
            }
        }
    }
}
fn conversion_failures<P>(p: P&, fixture: Fixture, reader: goose_wire_source::PullState&,
                         doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
                         chunk: i64, schedule: i64, step_bound: u64) {
    let observed = attempt(p, fixture, reader, doc, ws, -1, chunk, schedule, 0, step_bound, true);
    assert(observed.error.category == goose_wire_error::Category.None && observed.calls == 1);
    assert(observed.conversion_start > 0 && observed.admissions > observed.conversion_start);
    var conversion_rejections: u64 = 0;
    // Enumerate every actual admission after native completion through the end
    // of real conversion. Locate Conversion by its fired point, never by an
    // assumed distance from callback entry, Work, or CancellationProbe.
    for ordinal in (observed.conversion_start + 1)..(observed.admissions + 1) {
        let failed = attempt(p, fixture, reader, doc, ws, -1, chunk, schedule, ordinal, step_bound, true);
        assert(failed.error.category == goose_wire_error::Category.LimitExceeded && failed.admissions == ordinal);
        assert(failed.conversion_start == observed.conversion_start && failed.calls <= 1);
        if failed.point == goose_wire_model::TestFailurePoint.Conversion && failed.calls == 0 {
            conversion_rejections++;
            assert(failed.offset == fixture.length && failed.error.offset == fixture.length);
        }
        let repeated = attempt(p, fixture, reader, doc, ws, -1, chunk, schedule, ordinal, step_bound, true);
        assert(repeated.error == failed.error && repeated.point == failed.point && repeated.offset == failed.offset);
        assert(repeated.admissions == failed.admissions && repeated.calls == failed.calls);
        let recovered = attempt(p, fixture, reader, doc, ws, -1, chunk, schedule, 0, step_bound, true);
        assert(recovered.error.category == goose_wire_error::Category.None && recovered.calls == 1);
        assert(recovered.admissions == observed.admissions && recovered.conversion_start == observed.conversion_start);
    }
    assert(conversion_rejections == 1);
}
fn msgpack_path_failure(input: const u8[:], length: u64, category: goose_wire_error::Category,
                        offset: u64, excerpt: const u8[:], field: bool = false) {
    assert(input.len as u64 == length);
    // Native profiles: one complete final feed and the blocking parser, with
    // the same caller-owned document/workspace reused after each failure.
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var parser = goose_wire_msgpack_stream::Parser {};
    for streaming in [false, true] {
        if streaming {
            assert(goose_wire_msgpack_stream::begin(parser, doc, ws));
            assert(goose_wire_msgpack_stream::feed(parser, input, true, doc, ws).status == goose_wire_msgpack_stream::Status.Error);
        } else { assert(!goose_wire_msgpack::parse_document(input, doc, ws, goose_wire_msgpack::Options {})); }
        assert(ws.error.category == category && ws.error.offset == offset && !doc.published);
        assert(ws.error.path.len == 1 && ws.error.path[0].id == 0);
        assert(ws.error.path[0].kind == (if field { goose_wire_error::SegmentKind.Field } else { goose_wire_error::SegmentKind.Key }));
        assert(ws.error.path[0].excerpt == excerpt && ws.error.path[0].excerpt.len <= 64);
        assert(ws.frames.len == 0 && ws.accounting.scratch_bytes == 0);
        assert(ws.accounting.result_bytes == doc.billed_bytes && ws.accounting.retained_tokens == doc.billed_tokens);
        let owned = ws.error;
        let accounting = ws.accounting;
        assert(goose_wire_tape::reset(doc, ws));
        clean(ws);
        assert(ws.error == owned && ws.accounting.work == accounting.work && ws.accounting.input_bytes == accounting.input_bytes);
        assert(goose_wire_workspace::reset(ws));
        if streaming {
            assert(goose_wire_msgpack_stream::begin(parser, doc, ws));
            assert(goose_wire_msgpack_stream::feed(parser, "\x01", true, doc, ws).status == goose_wire_msgpack_stream::Status.ValueComplete);
        } else { assert(goose_wire_msgpack::parse_document("\x01", doc, ws, goose_wire_msgpack::Options {})); }
        assert(doc.published && doc.tokens.len == 1 && doc.tokens[0].kind == goose_wire_model::U8 && doc.tokens[0].a == 1);
        assert(owned.path[0].excerpt == excerpt);
        assert(goose_wire_tape::reset(doc, ws));
        clean(ws);
        assert(goose_wire_workspace::reset(ws));
    }
}
fn matrix<P>(p: P&, fixture: Fixture) {
    assert(fixture.bytes.len as u64 == fixture.length && fixture.paths.len as u64 == fixture.length + 1);
    binding_guards(p, fixture);
    // The same worker/document/native parser/reader survives every failure and
    // its immediately following success. Only retired transport leases change.
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var reader = goose_wire_source::PullState {};
    for step_bound in [0 as u64, 1 as u64, 2 as u64] {
        for chunk in [1, 2, 4096] {
            for schedule in 0..3 {
                for boundary in 0..(fixture.bytes.len + 1) {
                    let owned = attempt(p, fixture, reader, doc, ws, boundary, chunk, schedule, 0, step_bound);
                    let success = attempt(p, fixture, reader, doc, ws, -1, chunk, schedule, 0, step_bound);
                    assert(success.error.category == goose_wire_error::Category.None && owned.error.category == goose_wire_error::Category.IO);
                    assert(owned.error.format == fixture.format && owned.error.offset == boundary as u64);
                    assert(owned.error.detail == "source error after consumed prefix");
                    path(owned.error, fixture.paths[boundary]);
                    if boundary == fixture.bytes.len {
                        conversion_failures(p, fixture, reader, doc, ws, chunk, schedule, step_bound);
                    }
                }
            }
        }
    }
}
fn main() {
    suffix_provenance();
    typed_suffix_failure();
    msgpack_path_failure("\x81\x01\xC1", 3, goose_wire_error::Category.Syntax, 2, "kind=7 a=1 b=0");
    msgpack_path_failure("\x81\xA1a\xC1", 4, goose_wire_error::Category.Syntax, 3, "a", true);
    msgpack_path_failure("\x81\xC4\x01X\xC1", 5, goose_wire_error::Category.Syntax, 4, "kind=16 a=0 b=1");
    msgpack_path_failure("\x81\x91\x01\xC1", 4, goose_wire_error::Category.Syntax, 3, "kind=22 a=0 b=0");
    msgpack_path_failure("\x81\xA2\xC3", 3, goose_wire_error::Category.UnexpectedEnd, 3, "");
    msgpack_path_failure("\x81\x01\xA2\xC3", 4, goose_wire_error::Category.UnexpectedEnd, 4, "kind=7 a=1 b=0");
    var json = goose_wire_json::Parser {};
    matrix(json, Fixture { "256 \n", 5, 3, goose_wire_model::Format.JSON, 0, "", [-1,-1,-1,-1,-1,-1] });
    matrix(json, Fixture { "\"é\"", 4, 4, goose_wire_model::Format.JSON, 1, "é", [-1,-1,-1,-1,-1] });
    matrix(json, Fixture { "\"a\\uD834\\uDD1E\"", 15, 15, goose_wire_model::Format.JSON, 1, "a𝄞", [-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1,-1] });
    matrix(json, Fixture { "[\"é\",256] \n", 12, 10, goose_wire_model::Format.JSON, 2, "é", [-1,0,0,0,0,1,1,1,1,1,-1,-1,-1] });
    matrix(json, Fixture { "{\"a\":\"é\"}", 10, 10, goose_wire_model::Format.JSON, 4, "é", [-1,-1,-1,-1,2,2,2,2,2,2,-1] });
    var cbor = goose_wire_cbor_stream::Parser {};
    matrix(cbor, Fixture { "\x19\x01\x00", 3, 3, goose_wire_model::Format.CBOR, 0, "", [-1,-1,-1,-1] });
    matrix(cbor, Fixture { "\x62é", 3, 3, goose_wire_model::Format.CBOR, 1, "é", [-1,-1,-1,-1] });
    matrix(cbor, Fixture { "\x82\x62é\x19\x01\x00", 7, 7, goose_wire_model::Format.CBOR, 2, "é", [-1,0,0,0,1,1,1,-1] });
    matrix(cbor, Fixture { "\xA1\x61a\x62é", 6, 6, goose_wire_model::Format.CBOR, 4, "é", [-1,3,3,2,2,2,-1] });
    matrix(cbor, Fixture { "\xA1\x01\x62é", 5, 5, goose_wire_model::Format.CBOR, 5, "é", [-1,3,4,4,4,-1] });
    var msgpack = goose_wire_msgpack_stream::Parser {};
    matrix(msgpack, Fixture { "\xCD\x01\x00", 3, 3, goose_wire_model::Format.MessagePack, 0, "", [-1,-1,-1,-1] });
    matrix(msgpack, Fixture { "\xA2é", 3, 3, goose_wire_model::Format.MessagePack, 1, "é", [-1,-1,-1,-1] });
    matrix(msgpack, Fixture { "\x92\xA2é\xCD\x01\x00", 7, 7, goose_wire_model::Format.MessagePack, 2, "é", [-1,-1,0,0,0,1,1,-1] });
    matrix(msgpack, Fixture { "\x81\xA1a\xA2é", 6, 6, goose_wire_model::Format.MessagePack, 4, "é", [-1,-1,3,2,2,2,-1] });
    matrix(msgpack, Fixture { "\x81\x01\xA2é", 5, 5, goose_wire_model::Format.MessagePack, 5, "é", [-1,-1,5,5,5,-1] });
    var graph = goose_wire_descriptor::DescriptorGraph {};
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::U16 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 1, kind: goose_wire_model::TEXT });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 2, kind: goose_wire_model::SEQUENCE, edge_count: 1 });
    graph.edges.push(1);
    var native = goose_wire_postcard_stream::Parser {};
    var postcard = goose_wire_source::PostcardInput { parser: native, graph: graph };
    matrix(postcard, Fixture { "\x80\x02", 2, 2, goose_wire_model::Format.Postcard, 0, "", [-1,-1,-1] });
    matrix(postcard, Fixture { "\x02é", 3, 3, goose_wire_model::Format.Postcard, 1, "é", [-1,-1,-1,-1], 1 });
    matrix(postcard, Fixture { "\x02\x02é\x01z", 6, 6, goose_wire_model::Format.Postcard, 3, "é", [-1,0,0,0,1,1,-1], 2 });
    print("source failure matrix passed");
}
