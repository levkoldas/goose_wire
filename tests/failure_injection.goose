// Design §23 and Appendix C: controlled library failures, not fatal runtime OOM.
// Public test contract: configure_test_failure only while Ready; FailAt is a
// one-based global admission ordinal. Observe discovers the deterministic count.
// Disabled does not count or allocate. Marks do not snapshot the plan/counter;
// workspace.reset clears both. No cleanup/release/reset/diagnostic probes exist.
// User hooks allocating outside package budgets and fatal runtime exhaustion
// are not claimed controlled by these library admission probes.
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
import goose_wire.borrowed;
import goose_wire.decode;
import goose_wire.encode;
import goose_wire.direct_json;
import goose_wire.direct_binary;
import goose_wire.stream;

fn clean_document(owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) {
    // An unpublished caller-owned builder is live storage, not a scratch leak.
    assert(ws.accounting.result_bytes == owner.billed_bytes);
    assert(ws.accounting.retained_tokens == owner.billed_tokens);
    assert(owner.tokens.len as u64 == owner.billed_tokens);
    assert(ws.accounting.scratch_bytes == 0);
    let accounting = ws.accounting;
    let admissions = ws.test_failure_plan.admissions;
    assert(goose_wire_tape::reset(owner, ws));
    assert(ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
    assert(ws.accounting.work == accounting.work && ws.accounting.input_bytes == accounting.input_bytes);
    assert(ws.accounting.output_bytes == accounting.output_bytes && ws.accounting.tokens == accounting.tokens);
    assert(ws.test_failure_plan.admissions == admissions);
}
fn parse_json(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var owner = goose_wire_tape::DocumentOwner {};
    let input = "{\"z\":[\"A\\u0064a\",true],\"a\":7}";
    var parser = goose_wire_json::Parser {};
    var ok = goose_wire_json::begin(parser, owner, ws);
    if ok {
        let first = goose_wire_json::feed(parser, input[..12], false, owner, ws);
        assert(first.consumed == ws.accounting.input_bytes);
        ok = first.status == goose_wire_json::Status.NeedInput;
        if ok {
            let prior = ws.accounting.input_bytes;
            let last = goose_wire_json::feed(parser, input[12..], true, owner, ws);
            assert(prior + last.consumed == ws.accounting.input_bytes);
            ok = last.status == goose_wire_json::Status.ValueComplete;
        }
    }
    if ok { assert(owner.published && ws.accounting.input_bytes == input.len as u64); }
    else { assert(!owner.published); }
    clean_document(owner, ws);
    return ok;
}
fn parse_cbor(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var owner = goose_wire_tape::DocumentOwner {};
    let input = "\xA2\x61z\x82\x63Ada\xF5\x61a\x07";
    let ok = goose_wire_cbor::parse_document(input, owner, ws, goose_wire_model::Limits {});
    if ok { assert(owner.published && ws.accounting.input_bytes == input.len as u64); }
    else { assert(!owner.published); }
    clean_document(owner, ws);
    return ok;
}
fn parse_msgpack(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var owner = goose_wire_tape::DocumentOwner {};
    let input = "\x82\xA1z\x92\xA3Ada\xC3\xA1a\x07";
    let ok = goose_wire_msgpack::parse_document(input, owner, ws, goose_wire_msgpack::Options {});
    if ok { assert(owner.published && ws.accounting.input_bytes == input.len as u64); }
    else { assert(!owner.published); }
    clean_document(owner, ws);
    return ok;
}
fn parse_postcard(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var owner = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_descriptor::DescriptorGraph {};
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::TEXT });
    graph.edges.push(0);
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 1, kind: goose_wire_model::SEQUENCE, edge_count: 1 });
    let input = "\x02\x03Ada\x01z";
    let ok = goose_wire_postcard::decode_exact(input, graph, 1, owner, ws, goose_wire_model::Limits {});
    if ok { assert(owner.published && ws.accounting.input_bytes == input.len as u64); }
    else { assert(!owner.published); }
    clean_document(owner, ws);
    return ok;
}
fn validate_raw(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let input = "{\"z\":[\"A\\u0064a\",true],\"a\":7}";
    var lease = goose_wire_raw::InputLease { input, 73 };
    let value, ok = goose_wire_raw::borrow(lease, 0, input.len as u64, ws);
    if ok { assert(goose_wire_raw::valid(value) && ws.accounting.input_bytes == input.len as u64); }
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
    return ok;
}
fn canonical_raw(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var output: u8[>..<] = [];
    output.append("prefix:");
    let ok = goose_wire_raw::write_checked("{\"z\":[true],\"a\":7}", output, ws, 0,
        goose_wire_json::WriteOptions { style: goose_wire_json::Style.JCS, decimal_binary64: true });
    if ok { assert(output == "prefix:{\"a\":7,\"z\":[true]}"); }
    else { assert(output == "prefix:"); }
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
    return ok;
}
fn materialize(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var source = goose_wire_tape::DocumentOwner {};
    var sourcews = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document("{\"a\":[\"Ada\",true]}", source, sourcews));
    var ok = false;
    match goose_wire_value::materialize(goose_wire_tape::root(source), ws) {
        Error failure => { assert(failure.error.category == goose_wire_error::Category.LimitExceeded); },
        Value result => {
            ok = true;
            assert(result.value.tokens.len == source.tokens.len && result.value.bytes == source.bytes);
            assert(ws.accounting.result_bytes == source.tokens.len as u64 * 32 + source.bytes.len as u64);
            assert(ws.accounting.retained_tokens == source.tokens.len as u64);
        },
    }
    // The frozen result's lexical lifetime has ended; release its logical bill.
    assert(goose_wire_workspace::release_result(ws, ws.accounting.result_bytes, 0));
    assert(goose_wire_workspace::release_tokens(ws, ws.accounting.retained_tokens, 0));
    assert(ws.accounting.scratch_bytes == 0);
    return ok;
}
fn borrow_text(ws: goose_wire_workspace::DecodeWorkspace&, input: const u8[:], copied: bool) -> bool {
    var source = goose_wire_tape::DocumentOwner {};
    var sourcews = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(input, source, sourcews));
    var lease = goose_wire_raw::InputLease { input, 74 };
    var retained = goose_wire_borrowed::RetainedTextOwner {};
    let saved = goose_wire_workspace::mark(ws);
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(source), ws);
    var ok = made;
    if ok {
        let value, accepted = goose_wire_borrowed::decode_text(cursor, lease, retained, ws);
        ok = accepted;
        if ok {
            let text, readable = goose_wire_borrowed::text(value, ws);
            ok = readable && goose_wire_decode::complete(cursor, ws);
            if ok {
                assert(text == "Ada");
                match value.span {
                    Input span => { assert(!copied); },
                    Retained span => { assert(copied); },
                }
            }
        }
    }
    // Unpublished high-water storage is reusable, not part of the live result.
    assert(ws.accounting.result_bytes == retained.used && ws.accounting.result_components.decoded_text == retained.used);
    let retained_bytes = retained.used;
    assert(retained_bytes <= retained.bytes.len as u64 && (retained_bytes == 0 || (copied && retained_bytes == 3)));
    assert(goose_wire_workspace::release_result(ws, retained_bytes, 0));
    assert(goose_wire_workspace::release_component(ws, goose_wire_model::MemoryComponent.DecodedText, retained_bytes, true, 0));
    assert(goose_wire_workspace::restore(ws, saved));
    assert(ws.accounting.scratch_bytes == 0 && ws.cursors.len == 0);
    return ok;
}
fn borrow_input(ws: goose_wire_workspace::DecodeWorkspace&) -> bool { return borrow_text(ws, "\"Ada\"", false); }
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
fn projected_cbor(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var source = goose_wire_tape::DocumentOwner {};
    var sourcews = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(source, sourcews, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(source, sourcews, goose_wire_model::MAP, true, 2, 0));
    assert(goose_wire_encode::text(source, sourcews, "z") && goose_wire_encode::scalar(source, sourcews, goose_wire_model::U8, 1, 0));
    assert(goose_wire_encode::text(source, sourcews, "a") && goose_wire_encode::scalar(source, sourcews, goose_wire_model::U8, 2, 0));
    assert(goose_wire_encode::end_compound(source, sourcews) && goose_wire_encode::finish(source, sourcews));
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
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::TEXT });
    graph.edges.push(0);
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 1, kind: goose_wire_model::SEQUENCE, edge_count: 1 });
    var output: u8[>..<] = [];
    output.append("prefix:");
    let ok = goose_wire_postcard::encode(goose_wire_tape::root(source), graph, 1, output, ws, goose_wire_model::Limits {});
    assert(output == (if ok { "prefix:\x02\x03Ada\x01z" } else { "prefix:" }));
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
    return ok;
}

fn borrow_retained(ws: goose_wire_workspace::DecodeWorkspace&) -> bool { return borrow_text(ws, "\"A\\u0064a\"", true); }

struct Sink { bytes: u8[..128] = [], calls: u64 = 0, fail_after: u64 = 0xFFFFFFFFFFFFFFFF }
fn short_sink(sink: Sink&, data: const u8[:]) -> goose_wire_stream::SinkPoll {
    sink.calls++;
    if sink.calls == 1 { return goose_wire_stream::SinkPoll { 0, goose_wire_stream::PollStatus.WouldBlock }; }
    let amount = min(min(data.len as u64, 2), sink.fail_after - sink.bytes.len as u64);
    sink.bytes.append(data[..(amount as i64)]);
    return goose_wire_stream::SinkPoll { amount, if sink.bytes.len as u64 == sink.fail_after {
        goose_wire_stream::PollStatus.Error
    } else { goose_wire_stream::PollStatus.WouldBlock } };
}
var emit_calls: u64 = 0;
fn emit<E>(encoder: E&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    emit_calls++;
    return goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}) &&
        goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::SEQUENCE, true, 2, 0) &&
        goose_wire_encode::text(encoder, ws, "Ada") && goose_wire_encode::boolean(encoder, ws, true) &&
        goose_wire_encode::end_compound(encoder, ws) && goose_wire_encode::finish(encoder, ws);
}
// Completed writers reject abort: their output and binary piece metadata remain
// caller-owned/live. Explicitly discard those owners before releasing the bill.
fn discard(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&) {
    assert(ws.accounting.result_bytes == encoder.output.len as u64);
    assert(ws.accounting.scratch_bytes == ws.frames.len as u64 * 30 + encoder.keys.len as u64 * storage_size(goose_wire_direct_json::Key {}));
    if !encoder.complete && encoder.workspace_id == ws.identity {
        assert(!goose_wire_encode::abort(encoder, ws));
    } else {
        let bytes = encoder.output.len as u64;
        encoder.output.resize(0, 0);
        encoder.keys.clear();
        assert(goose_wire_workspace::release_result(ws, bytes, 0));
        assert(goose_wire_workspace::restore(ws, goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 }));
    }
}
fn discard<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&) {
    assert(ws.accounting.result_bytes == (encoder.output.len - encoder.output_start) as u64);
    if ws.accounting.scratch_bytes != encoder.spool.len as u64 + encoder.pieces.len as u64 * 46 +
        encoder.frames.len as u64 * 43 + ws.frames.len as u64 * 30 {
        print("binary scratch mismatch: actual=", ws.accounting.scratch_bytes, " spool=", encoder.spool.len,
            " pieces=", encoder.pieces.len, " frames=", encoder.frames.len, " workspace frames=", ws.frames.len,
            " keybytes=", encoder.keybytes.len, " failure=", ws.test_failure_plan);
    }
    assert(ws.accounting.scratch_bytes == encoder.spool.len as u64 + encoder.pieces.len as u64 * 46 +
        encoder.frames.len as u64 * 43 + ws.frames.len as u64 * 30);
    if encoder.active {
        assert(!goose_wire_encode::abort(encoder, ws));
    } else {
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
    let before = emit_calls;
    var ok = emit(encoder, ws);
    if ok {
        var status = goose_wire_stream::checkpoint(progress, encoder, ws, lease, short_sink);
        while status == goose_wire_stream::DrainStatus.NeedOutput {
            assert(progress.bytes_written == sink.bytes.len as u64);
            assert(sink.bytes == expected[..sink.bytes.len]);
            status = goose_wire_stream::checkpoint(progress, encoder, ws, lease, short_sink);
        }
        ok = status == goose_wire_stream::DrainStatus.Complete;
        assert(progress.bytes_written == sink.bytes.len as u64);
        assert(sink.bytes == expected[..sink.bytes.len]);
        if ok { assert(sink.bytes == expected); }
    }
    assert(emit_calls == before + 1);
    let accounting = ws.accounting;
    let admissions = ws.test_failure_plan.admissions;
    discard(encoder, ws);
    assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    assert(ws.accounting.work == accounting.work && ws.accounting.output_bytes == accounting.output_bytes);
    assert(ws.test_failure_plan.admissions == admissions);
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
fn enumerate<F>(name: const u8[:]) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.Observe));
    assert(F(ws));
    let count = ws.test_failure_plan.admissions;
    assert(count > 0 && count < 1000000 && !ws.test_failure_plan.fired);
    for ordinal in count as i64 {
        assert(goose_wire_workspace::reset(ws));
        assert(ws.test_failure_plan.mode == goose_wire_model::TestFailureMode.Disabled && ws.test_failure_plan.admissions == 0);
        assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.FailAt, ordinal as u64 + 1));
        assert(!F(ws));
        assert(ws.test_failure_plan.fired && ws.test_failure_plan.admissions == ordinal as u64 + 1);
        assert(ws.state == goose_wire_model::State.Failed && ws.error.category == goose_wire_error::Category.LimitExceeded);
        assert(ws.test_failure_plan.last_point != goose_wire_model::TestFailurePoint.None);
        assert(ws.error.offset == ws.test_failure_plan.last_offset && ws.error.detail == "injected library admission failure");
        let first = ws.error;
        let accounting = ws.accounting;
        assert(!goose_wire_workspace::fail(ws, goose_wire_error::Category.IO, 999, "later diagnostic"));
        assert(ws.error.category == first.category && ws.error.offset == first.offset && ws.error.detail == first.detail);
        assert(ws.error.path == first.path && ws.accounting == accounting);
        assert(goose_wire_workspace::reset(ws));
        // Reuse the same worker immediately after every failure, not just last.
        assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.Observe));
        assert(F(ws) && ws.test_failure_plan.admissions == count);
    }
    assert(goose_wire_workspace::reset(ws));
    assert(F(ws));
    assert(ws.test_failure_plan.admissions == 0 && !ws.test_failure_plan.fired);
    print(name, ": enumerated ", count, " controlled admissions");
}
fn central_boundaries(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let saved = goose_wire_workspace::mark(ws);
    let ok = goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, goose_wire_model::Limits {}, 0) &&
        goose_wire_workspace::begin_candidate(ws, 3) && goose_wire_workspace::admit_input(ws, 2, 4) &&
        goose_wire_workspace::push_token(ws, goose_wire_model::Token { kind: goose_wire_model::BOOL }, 5) &&
        goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame {}, 6) &&
        goose_wire_workspace::reserve_result(ws, 7, 7);
    let accounting = ws.accounting;
    let admissions = ws.test_failure_plan.admissions;
    assert(goose_wire_workspace::release_result(ws, ws.accounting.result_bytes, 0));
    assert(goose_wire_workspace::restore(ws, saved));
    assert(ws.test_failure_plan.admissions == admissions);
    assert(ws.accounting.work == accounting.work && ws.accounting.input_bytes == accounting.input_bytes);
    assert(ws.accounting.tokens == accounting.tokens && ws.accounting.candidates == accounting.candidates);
    assert(ws.accounting.retained_tokens == 0 && ws.accounting.scratch_bytes == 0);
    return ok;
}
fn plan_contract() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::work(ws, 1, 0) && ws.test_failure_plan.admissions == 0);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.Observe));
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, goose_wire_model::Limits {}, 0));
    let saved = goose_wire_workspace::mark(ws);
    assert(goose_wire_workspace::begin_candidate(ws, 3));
    assert(goose_wire_workspace::admit_input(ws, 2, 4));
    assert(goose_wire_workspace::push_token(ws, goose_wire_model::Token { kind: goose_wire_model::BOOL }, 5));
    assert(goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame {}, 6));
    let accounting = ws.accounting;
    let admissions = ws.test_failure_plan.admissions;
    assert(goose_wire_workspace::restore(ws, saved));
    assert(ws.test_failure_plan.admissions == admissions);
    assert(ws.accounting.work == accounting.work && ws.accounting.input_bytes == accounting.input_bytes);
    assert(ws.accounting.tokens == accounting.tokens && ws.accounting.candidates == accounting.candidates);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.retained_tokens == 0);
    assert(!goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.Disabled));
    assert(ws.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.FailAt, 0));
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.FailAt, 1));
    assert(!goose_wire_workspace::begin_candidate(ws, 31));
    assert(ws.test_failure_plan.last_point == goose_wire_model::TestFailurePoint.Candidate && ws.error.offset == 31);
    assert(ws.accounting.candidates == 0 && ws.accounting.work == 0);
}
fn sink_errors<E>(encoder: E&, expected: const u8[:]) {
    for prefix in expected.len + 1 {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        assert(emit(encoder, ws));
        var sink = Sink { fail_after: prefix as u64 };
        var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
        var progress = goose_wire_stream::DrainState {};
        var status = goose_wire_stream::checkpoint(progress, encoder, ws, lease, short_sink);
        while status == goose_wire_stream::DrainStatus.NeedOutput {
            status = goose_wire_stream::checkpoint(progress, encoder, ws, lease, short_sink);
        }
        assert(status == goose_wire_stream::DrainStatus.Error && ws.error.category == goose_wire_error::Category.IO);
        assert(progress.bytes_written == prefix as u64 && sink.bytes == expected[..prefix]);
        let calls = sink.calls;
        assert(goose_wire_stream::checkpoint(progress, encoder, ws, lease, short_sink) == goose_wire_stream::DrainStatus.Error);
        assert(sink.calls == calls && progress.bytes_written == prefix as u64);
        discard(encoder, ws);
        assert(goose_wire_stream::reset(progress, ws) && goose_wire_workspace::reset(ws));
        assert(output(encoder, ws, expected));
    }
}
fn cancel_then_reuse<E>(encoder: E&, expected: const u8[:]) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var sink = Sink {};
    var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    var progress = goose_wire_stream::DrainState {};
    assert(emit(encoder, ws));
    assert(goose_wire_stream::checkpoint(progress, encoder, ws, lease, short_sink) == goose_wire_stream::DrainStatus.NeedOutput);
    assert(progress.bytes_written == 0 && sink.bytes.len == 0);
    assert(!goose_wire_stream::cancel(progress, ws) && ws.error.category == goose_wire_error::Category.Cancelled);
    discard(encoder, ws);
    assert(goose_wire_stream::reset(progress, ws) && goose_wire_workspace::reset(ws));
    assert(output(encoder, ws, expected));
}
fn scratch_fragments(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var output: u8[>..<] = [];
    let expected = "prefix:\x12\x34Ada\xFF";
    output.append("prefix:");
    let saved = goose_wire_workspace::mark(ws);
    ws.output_is_scratch = true;
    ws.limits.output_bytes = 0;
    let ok = goose_wire_msgpack::emit(output, 0x1234, 2, ws) &&
        goose_wire_msgpack::emit_bytes(output, "Ada", ws) && goose_wire_postcard::write_byte(output, 255, ws);
    assert(output == expected[..output.len]);
    if ok { assert(output == expected); }
    assert(ws.accounting.scratch_bytes == (output.len - 7) as u64);
    assert(ws.accounting.output_bytes == 0 && ws.accounting.result_bytes == 0);
    let accounting = ws.accounting;
    output.resize(7, 0);
    assert(goose_wire_workspace::restore(ws, saved));
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.work == accounting.work);
    return ok;
}
fn main() {
    plan_contract();
    enumerate("workspace.central", central_boundaries);
    enumerate("workspace.scratch_fragments", scratch_fragments);
    enumerate("json.chunked", parse_json);
    enumerate("cbor.document", parse_cbor);
    enumerate("messagepack.document", parse_msgpack);
    enumerate("postcard.document", parse_postcard);
    enumerate("raw.validation", validate_raw);
    enumerate("raw.canonical.atomic_append", canonical_raw);
    enumerate("cbor.canonical.atomic_append", canonical_cbor);
    enumerate("cbor.projected.atomic_append", projected_cbor);
    enumerate("messagepack.atomic_append", append_msgpack);
    enumerate("postcard.atomic_append", append_postcard);
    enumerate("value.materialize", materialize);
    enumerate("borrow.input", borrow_input);
    enumerate("borrow.retained", borrow_retained);
    enumerate("json.output.resume", output_json);
    enumerate("cbor.output.resume", output_cbor);
    enumerate("messagepack.output.resume", output_msgpack);
    enumerate("postcard.output.resume", output_postcard);
    var json = goose_wire_direct_json::Encoder {};
    var cbor = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::CBOR> {};
    var msgpack = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::MessagePack> {};
    var postcard = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::Postcard> {};
    sink_errors(json, "[\"Ada\",true]");
    sink_errors(cbor, "\x82\x63Ada\xF5");
    sink_errors(msgpack, "\x92\xA3Ada\xC3");
    sink_errors(postcard, "\x02\x03Ada\x01");
    cancel_then_reuse(json, "[\"Ada\",true]");
    cancel_then_reuse(cbor, "\x82\x63Ada\xF5");
    cancel_then_reuse(msgpack, "\x92\xA3Ada\xC3");
    cancel_then_reuse(postcard, "\x02\x03Ada\x01");
    print("controlled failure enumeration and exact sink-prefix assertions complete");
}
