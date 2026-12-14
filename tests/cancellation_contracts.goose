// validation.failure-cancel: complete native operations, ordinal injection,
// owner release and immediate reuse of the same DecodeWorkspace.
import std;
import goose_wire from "../goose_wire";
import goose_wire.model;
import goose_wire.error;
import goose_wire.workspace;
import goose_wire.tape;
import goose_wire.json_format;
import goose_wire.cbor;
import goose_wire.msgpack;
import goose_wire.postcard;
import goose_wire.descriptor;
import goose_wire.raw;
import goose_wire.value;
import goose_wire.encode;
import goose_wire.direct_json;
import goose_wire.direct_binary;
import goose_wire.stream;
import goose_wire.source;
import goose_wire.decode;

fn no_cleanup_probes(ws: goose_wire_workspace::DecodeWorkspace&, before: goose_wire_model::Accounting,
                     admissions: u64, probe_serial: u64) {
    assert(ws.accounting.cancellation_probes == before.cancellation_probes);
    assert(ws.accounting.cancellation_probe_work == before.cancellation_probe_work);
    assert(ws.accounting.max_probe_block == before.max_probe_block);
    assert(ws.accounting.work == before.work && ws.accounting.input_bytes == before.input_bytes);
    assert(ws.accounting.output_bytes == before.output_bytes && ws.accounting.tokens == before.tokens);
    assert(ws.test_failure_plan.admissions == admissions);
    assert(ws.test_cancellation_plan.probe_serial == probe_serial);
}
fn clean_document(owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) {
    assert(ws.accounting.result_bytes == owner.billed_bytes);
    assert(ws.accounting.retained_tokens == owner.billed_tokens);
    let before = ws.accounting;
    let admissions = ws.test_failure_plan.admissions;
    let serial = ws.test_cancellation_plan.probe_serial;
    assert(goose_wire_tape::reset(owner, ws));
    assert(ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
    assert(ws.accounting.scratch_bytes == 0);
    no_cleanup_probes(ws, before, admissions, serial);
}
fn parse_json(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var owner = goose_wire_tape::DocumentOwner {};
    var parser = goose_wire_json::Parser {};
    let input = "{\"z\":[\"A\\u0064a\",true],\"a\":7}";
    var ok = goose_wire_json::begin(parser, owner, ws);
    if ok {
        let first = goose_wire_json::feed(parser, input[..12], false, owner, ws);
        ok = first.status == goose_wire_json::Status.NeedInput;
        if ok { ok = goose_wire_json::feed(parser, input[12..], true, owner, ws).status == goose_wire_json::Status.ValueComplete; }
    }
    assert(owner.published == ok);
    if ok { assert(owner.tokens.len == 7 && owner.bytes == "zAdaa7"); }
    clean_document(owner, ws);
    return ok;
}
fn parse_cbor(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var owner = goose_wire_tape::DocumentOwner {};
    let ok = goose_wire_cbor::parse_document("\xA2\x61z\x82\x63Ada\xF5\x61a\x07", owner, ws, goose_wire_model::Limits {});
    assert(owner.published == ok);
    if ok { assert(owner.tokens.len == 7 && owner.bytes == "zAdaa"); }
    clean_document(owner, ws);
    return ok;
}
fn parse_msgpack(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var owner = goose_wire_tape::DocumentOwner {};
    let ok = goose_wire_msgpack::parse_document("\x82\xA1z\x92\xA3Ada\xC3\xA1a\x07", owner, ws, goose_wire_msgpack::Options {});
    assert(owner.published == ok);
    if ok { assert(owner.tokens.len == 7 && owner.bytes == "zAdaa"); }
    clean_document(owner, ws);
    return ok;
}
fn text_graph(graph: goose_wire_descriptor::DescriptorGraph&) {
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::TEXT });
    graph.edges.push(0);
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 1, kind: goose_wire_model::SEQUENCE, edge_count: 1 });
}
fn parse_postcard(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var owner = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_descriptor::DescriptorGraph {};
    text_graph(graph);
    let ok = goose_wire_postcard::decode_exact("\x02\x03Ada\x01z", graph, 1, owner, ws, goose_wire_model::Limits {});
    assert(owner.published == ok);
    if ok { assert(owner.tokens.len == 3 && owner.bytes == "Adaz"); }
    clean_document(owner, ws);
    return ok;
}
fn raw_validation(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let input = "{\"z\":[\"A\\u0064a\",true],\"a\":7}";
    var lease = goose_wire_raw::InputLease { input, 73 };
    let value, ok = goose_wire_raw::borrow(lease, 0, input.len as u64, ws);
    if ok { assert(goose_wire_raw::valid(value) && ws.accounting.input_bytes == input.len as u64); }
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
    return ok;
}
fn canonical_json(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var output: u8[>..<] = [];
    output.append("prefix:");
    let ok = goose_wire_raw::write_checked("{\"z\":[true],\"a\":7}", output, ws, 0,
        goose_wire_json::WriteOptions { style: goose_wire_json::Style.JCS, decimal_binary64: true });
    assert(output == (if ok { "prefix:{\"a\":7,\"z\":[true]}" } else { "prefix:" }));
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
    return ok;
}
fn canonical_cbor(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var source = goose_wire_tape::DocumentOwner {};
    var sourcews = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_cbor::parse_document("\xA2\x61z\x01\x61a\x02", source, sourcews, goose_wire_model::Limits {}));
    var output: u8[>..<] = [];
    output.append("prefix:");
    let ok = goose_wire_cbor::encode_append(goose_wire_tape::root(source), output, ws,
        goose_wire_cbor::Options { deterministic: true }, goose_wire_model::Limits {});
    assert(output == (if ok { "prefix:\xA2\x61a\x02\x61z\x01" } else { "prefix:" }));
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
    return ok;
}
fn append_msgpack(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var source = goose_wire_tape::DocumentOwner {};
    var sourcews = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_msgpack::parse_document("\x92\xA3Ada\xC3", source, sourcews, goose_wire_msgpack::Options {}));
    var output: u8[>..<] = [];
    output.append("prefix:");
    let ok = goose_wire_msgpack::write_document(goose_wire_tape::root(source), output, ws, goose_wire_msgpack::Options {});
    assert(output == (if ok { "prefix:\x92\xA3Ada\xC3" } else { "prefix:" }));
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
    return ok;
}
fn append_postcard(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var source = goose_wire_tape::DocumentOwner {};
    var sourcews = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(source, sourcews, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(source, sourcews, goose_wire_model::SEQUENCE, true, 2, 0));
    assert(goose_wire_encode::text(source, sourcews, "Ada") && goose_wire_encode::text(source, sourcews, "z"));
    assert(goose_wire_encode::end_compound(source, sourcews) && goose_wire_encode::finish(source, sourcews));
    var graph = goose_wire_descriptor::DescriptorGraph {};
    text_graph(graph);
    var output: u8[>..<] = [];
    output.append("prefix:");
    let ok = goose_wire_postcard::encode(goose_wire_tape::root(source), graph, 1, output, ws, goose_wire_model::Limits {});
    assert(output == (if ok { "prefix:\x02\x03Ada\x01z" } else { "prefix:" }));
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
    return ok;
}
fn materialize(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var source = goose_wire_tape::DocumentOwner {};
    var sourcews = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document("{\"a\":[\"Ada\",true]}", source, sourcews));
    var ok = false;
    match goose_wire_value::materialize(goose_wire_tape::root(source), ws) {
        Error failure => { assert(failure.error == ws.error); },
        Value result => {
            ok = true;
            assert(result.value.tokens == source.tokens && result.value.bytes == source.bytes);
        },
    }
    let before = ws.accounting;
    let admissions = ws.test_failure_plan.admissions;
    let serial = ws.test_cancellation_plan.probe_serial;
    assert(goose_wire_workspace::release_component(ws, goose_wire_model::MemoryComponent.DecodedText,
        ws.accounting.result_components.decoded_text, true, 0));
    assert(goose_wire_workspace::release_result(ws, ws.accounting.result_bytes, 0));
    assert(goose_wire_workspace::release_tokens(ws, ws.accounting.retained_tokens, 0));
    assert(ws.accounting.scratch_bytes == 0);
    no_cleanup_probes(ws, before, admissions, serial);
    return ok;
}
struct Sink { bytes: u8[..128] = [], calls: u64 = 0 }
fn short_sink(sink: Sink&, data: const u8[:]) -> goose_wire_stream::SinkPoll {
    sink.calls++;
    if sink.calls == 1 { return goose_wire_stream::SinkPoll { 0, goose_wire_stream::PollStatus.WouldBlock }; }
    let amount = min(data.len as u64, 2);
    sink.bytes.append(data[..(amount as i64)]);
    return goose_wire_stream::SinkPoll { amount, goose_wire_stream::PollStatus.WouldBlock };
}
fn discard(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&) {
    if !encoder.complete && encoder.workspace_id == ws.identity {
        assert(!goose_wire_encode::abort(encoder, ws));
    } else {
        let bytes = encoder.output.len as u64;
        encoder.output.resize(0, 0);
        encoder.keys.resize(0, goose_wire_direct_json::Key { 0, 0, 0 });
        assert(goose_wire_workspace::release_result(ws, bytes, 0));
        assert(goose_wire_workspace::restore(ws, goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 }));
    }
}
fn discard<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&) {
    if encoder.active { assert(!goose_wire_encode::abort(encoder, ws)); }
    else {
        let bytes = (encoder.output.len - encoder.output_start) as u64;
        encoder.output.resize(encoder.output_start, 0);
        encoder.spool.resize(0, 0);
        encoder.pieces.resize(0, goose_wire_direct_binary::Piece {});
        encoder.frames.resize(0, goose_wire_direct_binary::Frame {});
        encoder.keybytes.resize(0, 0);
        assert(goose_wire_workspace::release_result(ws, bytes, 0));
        assert(goose_wire_workspace::restore(ws, goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 }));
    }
}
fn output<E>(encoder: E&, ws: goose_wire_workspace::DecodeWorkspace&, expected: const u8[:]) -> bool {
    var sink = Sink {};
    var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    var progress = goose_wire_stream::DrainState {};
    var ok = goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}) &&
        goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::SEQUENCE, true, 2, 0) &&
        goose_wire_encode::text(encoder, ws, "Ada") && goose_wire_encode::boolean(encoder, ws, true) &&
        goose_wire_encode::end_compound(encoder, ws) && goose_wire_encode::finish(encoder, ws);
    if ok {
        var status = goose_wire_stream::checkpoint(progress, encoder, ws, lease, short_sink);
        while status == goose_wire_stream::DrainStatus.NeedOutput {
            assert(sink.bytes == expected[..sink.bytes.len] && progress.bytes_written == sink.bytes.len as u64);
            status = goose_wire_stream::checkpoint(progress, encoder, ws, lease, short_sink);
        }
        ok = status == goose_wire_stream::DrainStatus.Complete;
    }
    assert(sink.bytes == expected[..sink.bytes.len] && progress.bytes_written == sink.bytes.len as u64);
    if ok { assert(sink.bytes == expected); }
    let before = ws.accounting;
    let admissions = ws.test_failure_plan.admissions;
    let serial = ws.test_cancellation_plan.probe_serial;
    discard(encoder, ws);
    assert(goose_wire_stream::reset(progress, ws));
    assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    no_cleanup_probes(ws, before, admissions, serial);
    return ok;
}
fn output_json(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var encoder = goose_wire_direct_json::Encoder {};
    return output(encoder, ws, "[\"Ada\",true]");
}
fn output_cbor(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var encoder = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::CBOR> {};
    return output(encoder, ws, "\x82\x63Ada\xF5");
}
fn output_msgpack(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var encoder = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::MessagePack> {};
    return output(encoder, ws, "\x92\xA3Ada\xC3");
}
fn output_postcard(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var encoder = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::Postcard> {};
    return output(encoder, ws, "\x02\x03Ada\x01");
}
struct Transport { bytes: const u8[:], position: i64 = 0, calls: u64 = 0 }
fn read_source(input: Transport&, out: u8[:]) -> goose_wire_source::SourcePoll {
    input.calls++;
    if input.calls == 1 { return goose_wire_source::SourcePoll { 0, goose_wire_source::PollStatus.WouldBlock }; }
    if input.position == input.bytes.len { return goose_wire_source::SourcePoll { 0, goose_wire_source::PollStatus.End }; }
    let count = min(min(2, out.len), input.bytes.len - input.position);
    for i in count { out[i] = input.bytes[input.position + i]; }
    input.position += count;
    return goose_wire_source::SourcePoll { count as u64, goose_wire_source::PollStatus.Data };
}
struct Consumer { calls: u64 = 0, committed: bool = false }
fn consume(state: Consumer&, value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    state.calls++;
    let cursor, made = goose_wire_decode::make(value, ws);
    if !made { return false; }
    let text, accepted = goose_wire_decode::text(cursor, ws);
    if !accepted { return false; }
    assert(text == "Ada");
    if !goose_wire_decode::complete(cursor, ws) { return false; }
    state.committed = true;
    return true;
}
fn source_json(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var owner = goose_wire_tape::DocumentOwner {};
    var parser = goose_wire_json::Parser {};
    var reader = goose_wire_source::PullState {};
    var input = Transport { bytes: "\"A\\u0064a\"" };
    var source = goose_wire_source::SourceLease<Transport> { state: input };
    var consumer = Consumer {};
    var ok = goose_wire_json::begin(parser, owner, ws);
    if ok { ok = goose_wire_source::bind(reader, parser, source, owner, ws); }
    if ok {
        var status = goose_wire_source::Status.NeedInput;
        while status == goose_wire_source::Status.NeedInput {
            status = goose_wire_source::visit(reader, parser, source, owner, ws, consumer, read_source, consume);
            assert(source.fetched_bytes == input.position as u64);
            assert(source.consumed_bytes + (source.length - source.position) as u64 == source.fetched_bytes);
        }
        ok = status == goose_wire_source::Status.ValueComplete;
    }
    assert(consumer.calls <= 1 && consumer.committed == ok);
    assert(owner.published == ok);
    if ok {
        assert(input.position == input.bytes.len && source.consumed_bytes == input.bytes.len as u64);
        assert(reader.callback_done && owner.bytes == "Ada");
    }
    let before = ws.accounting;
    let admissions = ws.test_failure_plan.admissions;
    let serial = ws.test_cancellation_plan.probe_serial;
    if source.reader_identity == reader.identity { assert(goose_wire_source::reset(reader, source, ws)); }
    assert(goose_wire_source::discard(source, ws));
    assert(goose_wire_tape::reset(owner, ws));
    assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0 && ws.accounting.retained_tokens == 0);
    no_cleanup_probes(ws, before, admissions, serial);
    return ok;
}
fn reset_workspace(ws: goose_wire_workspace::DecodeWorkspace&) {
    let serial = ws.test_cancellation_plan.probe_serial;
    let generation = ws.generation;
    assert(goose_wire_workspace::reset(ws));
    assert(ws.generation == generation + 1 && ws.state == goose_wire_model::State.Ready);
    assert(ws.accounting == goose_wire_model::Accounting {});
    assert(ws.test_failure_plan == goose_wire_model::TestFailurePlan {});
    assert(ws.test_cancellation_plan == goose_wire_model::TestCancellationPlan { probe_serial: serial });
    assert(!ws.cancelled && ws.error.category == goose_wire_error::Category.None);
}
fn observe(ws: goose_wire_workspace::DecodeWorkspace&) {
    assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.Observe));
    assert(goose_wire_workspace::configure_test_cancellation_probe(ws, 0xFFFFFFFFFFFFFFFF));
}
fn enumerate<F>(name: const u8[:]) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    observe(ws);
    assert(F(ws));
    let observed = ws.accounting;
    let admissions = ws.test_failure_plan.admissions;
    assert(observed.cancellation_probes > 0 && observed.max_probe_block <= goose_wire_model::CANCELLATION_PROBE_WORK);
    assert(ws.test_cancellation_plan.observed_probes == observed.cancellation_probes);
    var probe_ordinals: u64 = 0;
    // Locate every cancellation probe among actual global admission ordinals.
    // Each probe must propagate the injected fatal admission failure unchanged.
    for ordinal in admissions as i64 {
        reset_workspace(ws);
        assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.FailAt, ordinal as u64 + 1));
        assert(goose_wire_workspace::configure_test_cancellation_probe(ws, 0xFFFFFFFFFFFFFFFF));
        assert(!F(ws));
        assert(ws.test_failure_plan.fired && ws.test_failure_plan.admissions == ordinal as u64 + 1);
        assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.state == goose_wire_model::State.Failed);
        assert(ws.error.offset == ws.test_failure_plan.last_offset && ws.error.detail == "injected library admission failure");
        if ws.test_failure_plan.last_point == goose_wire_model::TestFailurePoint.CancellationProbe {
            assert(ws.accounting.cancellation_probes == probe_ordinals);
            probe_ordinals++;
        }
        let owned = ws.error;
        let before = ws.accounting;
        let serial = ws.test_cancellation_plan.probe_serial;
        assert(!goose_wire_workspace::fail(ws, goose_wire_error::Category.IO, 999, "later error"));
        assert(ws.error == owned && ws.accounting == before && ws.test_cancellation_plan.probe_serial == serial);
        reset_workspace(ws);
        observe(ws);
        assert(F(ws) && ws.accounting.cancellation_probes == observed.cancellation_probes);
        assert(ws.test_failure_plan.admissions == admissions && owned.category == goose_wire_error::Category.LimitExceeded);
    }
    assert(probe_ordinals == observed.cancellation_probes);
    // Unlike completed-work thresholds, ordinal injection reaches every
    // zero-work probe too. There are no inferred or sampled probe positions.
    for ordinal in observed.cancellation_probes as i64 {
        reset_workspace(ws);
        assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.Observe));
        assert(goose_wire_workspace::configure_test_cancellation_probe(ws, ordinal as u64 + 1));
        let serial = ws.test_cancellation_plan.probe_serial;
        assert(!F(ws));
        assert(ws.error.category == goose_wire_error::Category.Cancelled && ws.state == goose_wire_model::State.Cancelled);
        assert(ws.cancelled && ws.test_cancellation_plan.fired);
        assert(ws.test_cancellation_plan.observed_probes == ordinal as u64 + 1);
        assert(ws.accounting.cancellation_probes == ordinal as u64 + 1);
        assert(ws.test_cancellation_plan.probe_serial == serial + ordinal as u64 + 1);
        assert(ws.test_failure_plan.last_point == goose_wire_model::TestFailurePoint.CancellationProbe);
        assert(ws.error.offset == ws.test_failure_plan.last_offset && ws.error.detail == "operation cancelled");
        assert(ws.accounting.max_probe_block <= goose_wire_model::CANCELLATION_PROBE_WORK);
        let owned = ws.error;
        reset_workspace(ws);
        observe(ws);
        assert(F(ws) && ws.accounting.cancellation_probes == observed.cancellation_probes);
        assert(ws.test_failure_plan.admissions == admissions);
        assert(owned.category == goose_wire_error::Category.Cancelled && owned.detail == "operation cancelled");
    }
    print(name, ": enumerated ", probe_ordinals, " actual cancellation probe ordinals and ", admissions, " failure admissions");
}
fn cleanup_contract() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(!goose_wire_workspace::configure_test_cancellation_probe(ws, 0));
    assert(ws.error.category == goose_wire_error::Category.APIState);
    reset_workspace(ws);
    observe(ws);
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, goose_wire_model::Limits {}, 0));
    let saved = goose_wire_workspace::mark(ws);
    assert(goose_wire_workspace::reserve(ws, 4, 0));
    assert(goose_wire_workspace::reserve_result(ws, 5, 0));
    assert(goose_wire_workspace::retain_tokens(ws, 1, 0));
    // Arm the next ordinal while no error masks accidental cleanup probes.
    ws.test_cancellation_plan.after_probe = ws.test_cancellation_plan.observed_probes + 1;
    let before = ws.accounting;
    let admissions = ws.test_failure_plan.admissions;
    let serial = ws.test_cancellation_plan.probe_serial;
    assert(goose_wire_workspace::release_scratch(ws, 4, 0));
    assert(goose_wire_workspace::release_result(ws, 5, 0));
    assert(goose_wire_workspace::release_tokens(ws, 1, 0));
    assert(goose_wire_workspace::restore(ws, saved));
    assert(ws.error.category == goose_wire_error::Category.None && !ws.test_cancellation_plan.fired && !ws.cancelled);
    no_cleanup_probes(ws, before, admissions, serial);
    ws.path.push(goose_wire_error::Segment { goose_wire_error::SegmentKind.Index, 42 });
    assert(!goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 19, "owned diagnostic"));
    let owned = ws.error;
    assert(owned.path.len == 1 && owned.path[0].id == 42 && owned.detail == "owned diagnostic");
    var pointer: u8[..128] = [];
    var copied = owned;
    assert(goose_wire_error::json_pointer(pointer, copied) && pointer == "/42");
    goose_wire_error::clear(copied);
    assert(copied.category == goose_wire_error::Category.None && owned.detail == "owned diagnostic");
    no_cleanup_probes(ws, before, admissions, serial);
    // Clear the workspace diagnostic before reset, leaving its next ordinal
    // armed: reset must neither fire it nor erase a lifetime probe.
    goose_wire_error::clear(ws.error);
    ws.state = goose_wire_model::State.Active;
    reset_workspace(ws);
    assert(owned.path[0].id == 42 && owned.offset == 19 && owned.detail == "owned diagnostic");
    assert(parse_json(ws));
}
fn ordinal_plan_contract() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::configure_test_cancellation_probe(ws, 3));
    assert(goose_wire_workspace::work(ws, 1, 11));
    assert(goose_wire_workspace::work(ws, 1, 12));
    assert(!goose_wire_workspace::work(ws, 1, 13));
    assert(ws.error.category == goose_wire_error::Category.Cancelled && ws.error.offset == 13);
    assert(ws.test_cancellation_plan.observed_probes == 3 && ws.test_cancellation_plan.observed_work == 0);
    assert(ws.accounting.work == 2 && ws.accounting.cancellation_probes == 3);
    reset_workspace(ws);
    assert(goose_wire_workspace::configure_test_cancellation(ws, 2));
    assert(goose_wire_workspace::cancellation_probe(ws, 1, 21));
    assert(!goose_wire_workspace::cancellation_probe(ws, 1, 22));
    assert(ws.error.category == goose_wire_error::Category.Cancelled && ws.error.offset == 22);
    assert(ws.test_cancellation_plan.observed_work == 2 && ws.test_cancellation_plan.after_probe == 0);
    reset_workspace(ws);
    assert(goose_wire_workspace::configure_test_cancellation_probe(ws, 1));
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, goose_wire_model::Limits {}, 0));
    assert(!goose_wire_workspace::configure_test_cancellation_probe(ws, 2));
    assert(ws.error.category == goose_wire_error::Category.APIState);
    reset_workspace(ws);
    ws.test_cancellation_plan.probe_serial = 0xFFFFFFFFFFFFFFFF;
    assert(goose_wire_workspace::configure_test_cancellation_probe(ws, 1));
    assert(!goose_wire_workspace::work(ws, 1, 31));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.error.offset == 31);
    assert(ws.test_cancellation_plan.probe_serial == 0xFFFFFFFFFFFFFFFF);
    assert(ws.accounting.cancellation_probes == 0 && ws.accounting.work == 0);
    reset_workspace(ws);
    // Disabled instrumentation neither counts nor overflows the test serial.
    assert(goose_wire_workspace::work(ws, 1, 32));
    assert(ws.test_cancellation_plan.probe_serial == 0xFFFFFFFFFFFFFFFF);
}
fn main() {
    cleanup_contract();
    ordinal_plan_contract();
    enumerate("json.chunked", parse_json);
    enumerate("cbor.document", parse_cbor);
    enumerate("messagepack.document", parse_msgpack);
    enumerate("postcard.document", parse_postcard);
    enumerate("raw.validation", raw_validation);
    enumerate("json.canonical.atomic_append", canonical_json);
    enumerate("cbor.canonical.atomic_append", canonical_cbor);
    enumerate("messagepack.atomic_append", append_msgpack);
    enumerate("postcard.atomic_append", append_postcard);
    enumerate("value.materialize", materialize);
    enumerate("json.output.resume", output_json);
    enumerate("cbor.output.resume", output_cbor);
    enumerate("messagepack.output.resume", output_msgpack);
    enumerate("postcard.output.resume", output_postcard);
    enumerate("json.source.visit", source_json);
}
