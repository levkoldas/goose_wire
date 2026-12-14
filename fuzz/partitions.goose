namespace harness_partitions;
import std;
import goose_wire from "../goose_wire";
import goose_wire.model;
import goose_wire.error;
import goose_wire.workspace;
import goose_wire.tape;
import goose_wire.descriptor;
import goose_wire.json_format;
import goose_wire.cbor;
import goose_wire.msgpack;
import goose_wire.postcard;
import goose_wire.cbor_stream;
import goose_wire.msgpack_stream;
import goose_wire.postcard_stream;
import goose_wire.source;
import goose_wire.decode;
import .formats;

fn start(p: goose_wire_json::Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, graph: goose_wire_descriptor::DescriptorGraph&, exact: bool) -> bool { return goose_wire_json::begin(p, doc, ws, exact); }
fn start(p: goose_wire_cbor_stream::Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, graph: goose_wire_descriptor::DescriptorGraph&, exact: bool) -> bool { return goose_wire_cbor_stream::begin(p, doc, ws, exact); }
fn start(p: goose_wire_msgpack_stream::Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, graph: goose_wire_descriptor::DescriptorGraph&, exact: bool) -> bool { return goose_wire_msgpack_stream::begin(p, doc, ws, exact); }
fn start(p: goose_wire_source::PostcardInput&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, graph: goose_wire_descriptor::DescriptorGraph&, exact: bool) -> bool { return goose_wire_postcard_stream::begin(p.parser, graph, harness_formats::root_type(graph), doc, ws, exact); }
struct Schedule { position: i64 = 0, step: i64 = 0, paused: bool = false, calls: u64 = 0 }
fn width(cuts: const u8[:], step: i64) -> i64 { return 1 + (if cuts.len == 0 { 0 } else { cuts[step % cuts.len] as i64 }); }
struct Discard { calls: u64 = 0 }
fn ignore(state: Discard&, value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    state.calls++;
    let cursor, made = goose_wire_decode::make(value, ws);
    if !made || !goose_wire_decode::ignored_any(cursor, ws) { return false; }
    return goose_wire_decode::complete(cursor, ws);
}
fn exercise<P>(p: P&, q: P&, input: const u8[:], cuts: const u8[:], graph: goose_wire_descriptor::DescriptorGraph&,
               reference: goose_wire_tape::DocumentOwner&, accepted: bool, category: goose_wire_error::Category,
               offset: u64, exact: bool, expected_consumed: u64, split: i64) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(start(p, doc, ws, graph, exact));
    var at: i64 = 0;
    var step: i64 = 0;
    var consumed: u64 = 0;
    loop {
        let stop = if split >= 0 { if step == 0 { split } else { input.len } } else { min(input.len, at + width(cuts, step)) };
        let final = stop == input.len && !(split == input.len && step == 0);
        let before = ws.accounting.work;
        let result = goose_wire_source::feed(p, input[at..stop], final, doc, ws);
        assert(result.consumed <= (stop - at) as u64 && ws.accounting.work >= before);
        consumed += result.consumed;
        if result.status != goose_wire_source::Status.NeedInput {
            assert((result.status == goose_wire_source::Status.ValueComplete) == accepted);
            break;
        }
        assert(!final && result.consumed == (stop - at) as u64 && !doc.published);
        at = stop; step++;
        assert(step <= input.len + 2);
    }
    harness_formats::check_parse(accepted, doc, ws);
    if accepted { harness_formats::same(reference, doc); assert(consumed == expected_consumed); }
    else { assert(ws.error.category == category && ws.error.offset == offset); }
    if split >= 0 { return; }
    let root_end = goose_wire_source::root_end(p);
    var pull_ws = goose_wire_workspace::DecodeWorkspace {};
    var pull_doc = goose_wire_tape::DocumentOwner {};
    assert(start(q, pull_doc, pull_ws, graph, exact));
    var schedule = Schedule {};
    fn read(state: Schedule&, out: u8[:]) -> goose_wire_source::SourcePoll {
        state.calls++;
        assert(state.calls <= (input.len as u64 + 2) * 2 + 2);
        // Independently controlled genuine WouldBlock stops, never no-progress Data.
        if !state.paused && (cuts.len == 0 || cuts[state.step % cuts.len] & 1 != 0) {
            state.paused = true;
            return goose_wire_source::SourcePoll { 0, goose_wire_source::PollStatus.WouldBlock };
        }
        state.paused = false;
        if state.position == input.len { return goose_wire_source::SourcePoll { 0, goose_wire_source::PollStatus.End }; }
        let count = min(min(out.len, input.len - state.position), width(cuts, state.step));
        for i in count { out[i] = input[state.position + i]; }
        state.position += count; state.step++;
        return goose_wire_source::SourcePoll { count as u64, goose_wire_source::PollStatus.Data };
    }
    var source = goose_wire_source::SourceLease<Schedule> { state: schedule };
    if goose_wire_source::counted(q) { assert(goose_wire_source::set_message_count(source, if exact { 1 } else { 2 })); }
    var reader = goose_wire_source::PullState {};
    assert(goose_wire_source::bind(reader, q, source, pull_doc, pull_ws));
    var status = goose_wire_source::Status.NeedInput;
    var polls: u64 = 0;
    var discarded = Discard {};
    while status == goose_wire_source::Status.NeedInput {
        let before = pull_ws.accounting.work;
        // All arbitrary inputs enter this validating discard workflow. Invalid
        // syntax never reaches the callback; a valid root is ignored once.
        status = goose_wire_source::visit(reader, q, source, pull_doc, pull_ws, discarded, read, ignore);
        assert(pull_ws.accounting.work >= before);
        polls++;
        assert(polls <= (input.len as u64 + 2) * 2 + 2);
        if status == goose_wire_source::Status.NeedInput { assert(!pull_doc.published && reader.state == goose_wire_model::State.Suspended); }
    }
    assert((status == goose_wire_source::Status.ValueComplete) == accepted);
    harness_formats::check_parse(accepted, pull_doc, pull_ws);
    assert(discarded.calls == (if accepted { 1 as u64 } else { 0 as u64 }));
    assert(reader.consumed == consumed && source.consumed_bytes == consumed && source.fetched_bytes == schedule.position as u64);
    assert(source.consumed_bytes <= source.fetched_bytes && source.fetched_bytes <= input.len as u64);
    assert(pull_ws.accounting.input_bytes == consumed);
    if accepted {
        harness_formats::same(reference, pull_doc);
        assert(reader.committed_root_end == root_end && source.committed_root_end == root_end);
        // The first unconsumed byte and every retained/unfetched suffix byte must
        // be exactly the synchronous decode_next suffix, including read-ahead.
        let buffered = source.length - source.position;
        assert(buffered as u64 + (input.len - schedule.position) as u64 == input.len as u64 - consumed);
        for i in buffered { assert(source.buffer[source.position + i] == input[consumed as i64 + i]); }
        for i in (input.len - schedule.position) { assert(input[schedule.position + i] == input[consumed as i64 + buffered + i]); }
        if !exact { assert(consumed < input.len as u64); }
    } else { assert(pull_ws.error.category == category && pull_ws.error.offset == offset); }
    assert(goose_wire_source::reset(reader, source, pull_ws));
    assert(goose_wire_source::discard(source, pull_ws));
}
fn dispatch(kind: u8, input: const u8[:], cuts: const u8[:], graph: goose_wire_descriptor::DescriptorGraph&,
            reference: goose_wire_tape::DocumentOwner&, accepted: bool, category: goose_wire_error::Category,
            offset: u64, exact: bool, consumed: u64, split: i64) {
    if kind == 0 {
        var p = goose_wire_json::Parser {}; var q = goose_wire_json::Parser {};
        exercise(p, q, input, cuts, graph, reference, accepted, category, offset, exact, consumed, split);
    } else if kind == 1 {
        var p = goose_wire_cbor_stream::Parser {}; var q = goose_wire_cbor_stream::Parser {};
        exercise(p, q, input, cuts, graph, reference, accepted, category, offset, exact, consumed, split);
    } else if kind == 2 {
        var p = goose_wire_msgpack_stream::Parser {}; var q = goose_wire_msgpack_stream::Parser {};
        exercise(p, q, input, cuts, graph, reference, accepted, category, offset, exact, consumed, split);
    } else {
        var pn = goose_wire_postcard_stream::Parser {}; var qn = goose_wire_postcard_stream::Parser {};
        var p = goose_wire_source::PostcardInput { parser: pn, graph: graph };
        var q = goose_wire_source::PostcardInput { parser: qn, graph: graph };
        exercise(p, q, input, cuts, graph, reference, accepted, category, offset, exact, consumed, split);
    }
}
fn check(kind: u8, input: const u8[:], cuts: const u8[:], graph: goose_wire_descriptor::DescriptorGraph&,
         reference: goose_wire_tape::DocumentOwner&, accepted: bool, category: goose_wire_error::Category, offset: u64) {
    if kind != 0 && input.len <= 64 {
        for split in input.len + 1 { dispatch(kind, input, cuts, graph, reference, accepted, category, offset, true, input.len as u64, split); }
    }
    dispatch(kind, input, cuts, graph, reference, accepted, category, offset, true, input.len as u64, -1);
    if !accepted { return; }
    var joined: u8[>..<] = []; joined.append(input);
    if kind == 0 { joined.append(" []"); } else { joined.push(0); }
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var consumed: u64 = 0;
    var ok = false;
    if kind == 0 { let cursor, success = goose_wire_json::parse_next(joined, doc, ws); consumed = cursor; ok = success; }
    else if kind == 1 { let cursor, success = goose_wire_cbor::decode_next(joined, doc, ws, ws.limits); consumed = cursor; ok = success; }
    else if kind == 2 { ok = goose_wire_msgpack::parse_next(joined, consumed, doc, ws, goose_wire_msgpack::Options {}); }
    else { var cursor: i64 = 0; ok = goose_wire_postcard::decode_next(joined, cursor, graph, harness_formats::root_type(graph), doc, ws, ws.limits); consumed = cursor as u64; }
    assert(ok && consumed <= input.len as u64);
    dispatch(kind, joined, cuts, graph, doc, true, goose_wire_error::Category.None, 0, false, consumed, -1);
}
