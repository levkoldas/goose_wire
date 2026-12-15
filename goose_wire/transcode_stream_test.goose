import std;
import transcode;
import source;
import stream;
import model;
import error;
import workspace;
import tape;
import json_format;
import cbor_stream;
import cbor;
import msgpack_stream;
import postcard_stream;
import descriptor;
import api;
import encode;
import decode;
import integer;

struct Input {
    bytes: u8[..128] = [], position: i64 = 0, chunk: i64 = 1,
    calls: u64 = 0, ends: u64 = 0, pause: bool = true,
    blocked: bool = false, fail_at: i64 = -1
}
struct Output {
    bytes: u8[..256] = [], chunk: i64 = 1, calls: u64 = 0,
    fail_at: i64 = -1, no_progress: bool = false, finalizations: u64 = 0
}
fn read_input(input: Input&, bytes: u8[:]) -> goose_wire_source::SourcePoll {
    input.calls++;
    if input.pause || input.blocked {
        input.pause = false;
        return goose_wire_source::SourcePoll { 0, goose_wire_source::PollStatus.WouldBlock };
    }
    if input.fail_at >= 0 && input.position >= input.fail_at {
        return goose_wire_source::SourcePoll { 0, goose_wire_source::PollStatus.Error };
    }
    if input.position == input.bytes.len {
        input.ends++;
        return goose_wire_source::SourcePoll { 0, goose_wire_source::PollStatus.End };
    }
    let count = min(input.chunk, min(bytes.len, input.bytes.len - input.position));
    for i in count { bytes[i] = input.bytes[input.position + i]; }
    input.position += count;
    input.pause = true;
    return goose_wire_source::SourcePoll { count as u64, goose_wire_source::PollStatus.Data };
}
fn write_output(output: Output&, bytes: const u8[:]) -> goose_wire_stream::SinkPoll {
    output.calls++;
    if output.no_progress { return goose_wire_stream::SinkPoll { 0, goose_wire_stream::PollStatus.Ready }; }
    if output.calls == 1 { return goose_wire_stream::SinkPoll { 0, goose_wire_stream::PollStatus.WouldBlock }; }
    var count = min(output.chunk, bytes.len);
    if output.fail_at >= 0 { count = min(count, max(0, output.fail_at - output.bytes.len)); }
    output.bytes.append(bytes[..count]);
    let status = if output.fail_at >= 0 && output.bytes.len == output.fail_at {
        goose_wire_stream::PollStatus.Error
    } else { goose_wire_stream::PollStatus.WouldBlock };
    return goose_wire_stream::SinkPoll { count as u64, status };
}
fn finalize_output(output: Output&) -> bool {
    output.finalizations++;
    return true;
}
fn finish<P>(operation: goose_wire_transcode::Stream<P>&, source: goose_wire_source::SourceLease<Input>&,
        sink: goose_wire_stream::SinkLease<Output>&, parse_ws: goose_wire_workspace::DecodeWorkspace&,
        write_ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_transcode::StreamStatus {
    var status = goose_wire_transcode::StreamStatus.NeedInput;
    var polls: u64 = 0;
    while status == goose_wire_transcode::StreamStatus.NeedInput || status == goose_wire_transcode::StreamStatus.NeedOutput {
        assert(polls < 1024);
        polls++;
        status = goose_wire_transcode::poll_wire(operation, source, sink, parse_ws, write_ws, read_input, write_output);
    }
    return status;
}
fn fixture<P>(parser: P&, document: goose_wire_tape::DocumentOwner&, parse_ws: goose_wire_workspace::DecodeWorkspace&,
        bytes: const u8[:], target: goose_wire_model::Format, expected: const u8[:], chunk: i64,
        options: goose_wire_transcode::Options = goose_wire_transcode::Options {}) {
    var input = Input { chunk: chunk };
    input.bytes.append(bytes);
    var output = Output { chunk: chunk };
    var source = goose_wire_source::SourceLease<Input> { state: input };
    var sink = goose_wire_stream::SinkLease<Output> { state: output };
    var reader = goose_wire_source::PullState {};
    var write_ws = goose_wire_workspace::DecodeWorkspace {};
    var operation = goose_wire_transcode::Stream<P> { parser: parser, document: document, reader: reader };
    assert(goose_wire_transcode::begin_wire_stream(operation, source, sink, parse_ws, write_ws, target, 128, options));
    assert(goose_wire_transcode::poll_wire(operation, source, sink, parse_ws, write_ws, read_input, write_output) == goose_wire_transcode::StreamStatus.NeedInput);
    assert(output.calls == 0 && output.bytes.len == 0);
    assert(finish(operation, source, sink, parse_ws, write_ws) == goose_wire_transcode::StreamStatus.Complete);
    assert(output.bytes == expected && operation.result.success);
    assert(operation.result.input_consumed == bytes.len as u64 && operation.result.fetched_bytes == bytes.len as u64);
    assert(operation.result.committed_root_end == bytes.len as u64 && operation.result.bytes_written == expected.len as u64);
    assert(operation.result.buffering.input == (if target == goose_wire_model::Format.JSON || options.cbor.indefinite {
        goose_wire_transcode::BufferingScope.ScalarDepthAndKeys
    } else { goose_wire_transcode::BufferingScope.FullRoot }));
    assert(operation.result.buffering.output == (if target == goose_wire_model::Format.JSON || options.cbor.indefinite {
        goose_wire_transcode::BufferingScope.ScalarAndDepth
    } else { goose_wire_transcode::BufferingScope.FullRoot }));
    assert(operation.result.buffering.transport_capacity == 4096 && operation.result.buffering.output_capacity == 128);
    assert(!operation.result.buffering.typed_value && input.ends == 1);
    let fidelity = if parse_ws.format == goose_wire_model::Format.JSON && target == goose_wire_model::Format.JSON {
        goose_wire_model::Fidelity.ExactSourceValue
    } else { goose_wire_model::Fidelity.Transformed };
    assert(operation.result.fidelity == fidelity);
    let calls = output.calls;
    let source_calls = input.calls;
    let work = write_ws.accounting.work;
    assert(goose_wire_transcode::poll_wire(operation, source, sink, parse_ws, write_ws, read_input, write_output) == goose_wire_transcode::StreamStatus.Complete);
    assert(output.calls == calls && input.calls == source_calls && write_ws.accounting.work == work);
    assert(goose_wire_transcode::reset(operation, source, parse_ws, write_ws));
    assert(goose_wire_source::release(source, parse_ws));
    assert(write_ws.accounting.result_bytes == 0 && parse_ws.accounting.result_bytes == 0);
}
fn wire_matrix() {
    let json: const u8[:] = "{\"x\":[1,2]}";
    let cbor: const u8[:] = "\xA1\x61x\x82\x01\x02";
    let msgpack: const u8[:] = "\x81\xA1x\x92\x01\x02";
    for chunk in 1..5 {
        for profile in 0..4 {
            let target = if profile == 0 { goose_wire_model::Format.JSON }
                else if profile == 2 { goose_wire_model::Format.MessagePack } else { goose_wire_model::Format.CBOR };
            let options = goose_wire_transcode::Options { cbor: goose_wire_cbor::Options { indefinite: profile == 3 } };
            let expected: const u8[:] = if profile == 3 { "\xBF\x61x\x9F\x01\x02\xFF\xFF" }
                else if target == goose_wire_model::Format.JSON { json }
                else if target == goose_wire_model::Format.CBOR { cbor } else { msgpack };
            {
                var ws = goose_wire_workspace::DecodeWorkspace {};
                var document = goose_wire_tape::DocumentOwner {};
                var parser = goose_wire_json::Parser {};
                assert(goose_wire_json::begin(parser, document, ws));
                fixture(parser, document, ws, json, target, expected, chunk, options);
            }
            {
                var ws = goose_wire_workspace::DecodeWorkspace {};
                var document = goose_wire_tape::DocumentOwner {};
                var parser = goose_wire_cbor_stream::Parser {};
                assert(goose_wire_cbor_stream::begin(parser, document, ws));
                fixture(parser, document, ws, cbor, target, expected, chunk, options);
            }
            {
                var ws = goose_wire_workspace::DecodeWorkspace {};
                var document = goose_wire_tape::DocumentOwner {};
                var parser = goose_wire_msgpack_stream::Parser {};
                assert(goose_wire_msgpack_stream::begin(parser, document, ws));
                fixture(parser, document, ws, msgpack, target, expected, chunk, options);
            }
        }
    }
}
fn suffix_and_reuse() {
    for profile in 0..3 {
        var parse_ws = goose_wire_workspace::DecodeWorkspace {};
        var write_ws = goose_wire_workspace::DecodeWorkspace {};
        var document = goose_wire_tape::DocumentOwner {};
        var parser = goose_wire_json::Parser {};
        var reader = goose_wire_source::PullState {};
        var input = Input { chunk: 128, pause: false };
        input.bytes.append("[1][2]");
        var output = Output {};
        var source = goose_wire_source::SourceLease<Input> { state: input };
        var sink = goose_wire_stream::SinkLease<Output> { state: output };
        var operation = goose_wire_transcode::Stream<goose_wire_json::Parser> { parser: parser, document: document, reader: reader };
        let target = if profile == 0 { goose_wire_model::Format.JSON } else { goose_wire_model::Format.CBOR };
        let options = goose_wire_transcode::Options { cbor: goose_wire_cbor::Options { indefinite: profile == 2 } };
        for root in 0..2 {
            assert(goose_wire_json::begin(parser, document, parse_ws, false));
            assert(goose_wire_transcode::begin_wire_stream(operation, source, sink, parse_ws, write_ws, target, 32, options));
            assert(finish(operation, source, sink, parse_ws, write_ws) == goose_wire_transcode::StreamStatus.Complete);
            assert(operation.result.input_consumed == 3 && operation.result.fetched_bytes == 6);
            assert(operation.result.committed_root_end == (root as u64 + 1) * 3);
            assert(source.position == (root + 1) * 3 && source.length == 6 && input.calls == 1 && input.ends == 0);
            assert(goose_wire_transcode::reset(operation, source, parse_ws, write_ws));
            assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(write_ws));
        }
        let expected: const u8[:] = if profile == 0 { "[1][2]" }
            else if profile == 1 { "\x81\x01\x81\x02" } else { "\x9F\x01\xFF\x9F\x02\xFF" };
        assert(output.bytes == expected);
        assert(goose_wire_source::release(source, parse_ws));
    }
}
fn failures() {
    for scenario in 0..6 {
        var parse_ws = goose_wire_workspace::DecodeWorkspace {};
        var write_ws = goose_wire_workspace::DecodeWorkspace {};
        var document = goose_wire_tape::DocumentOwner {};
        var parser = goose_wire_json::Parser {};
        var reader = goose_wire_source::PullState {};
        var input = Input { chunk: 2, fail_at: if scenario == 0 { 2 } else { -1 } };
        input.bytes.append(if scenario == 1 { "[1]x" } else { "[1,2,3]" });
        var output = Output { chunk: 3, fail_at: if scenario == 2 { 2 } else { -1 }, no_progress: scenario == 3 };
        var source = goose_wire_source::SourceLease<Input> { state: input };
        var sink = goose_wire_stream::SinkLease<Output> { state: output };
        var operation = goose_wire_transcode::Stream<goose_wire_json::Parser> { parser: parser, document: document, reader: reader };
        assert(goose_wire_json::begin(parser, document, parse_ws));
        assert(goose_wire_transcode::begin_wire_stream(operation, source, sink, parse_ws, write_ws, goose_wire_model::Format.CBOR, if scenario == 4 { 1 } else { 32 }));
        if scenario == 5 {
            assert(goose_wire_transcode::poll_wire(operation, source, sink, parse_ws, write_ws, read_input, write_output) == goose_wire_transcode::StreamStatus.NeedInput);
            assert(!goose_wire_transcode::cancel(operation, source, sink, parse_ws, write_ws));
        } else { assert(finish(operation, source, sink, parse_ws, write_ws) == goose_wire_transcode::StreamStatus.Error); }
        let expected = if scenario == 0 || scenario == 2 { goose_wire_error::Category.IO }
            else if scenario == 1 { goose_wire_error::Category.Syntax }
            else if scenario == 3 { goose_wire_error::Category.APIState }
            else if scenario == 4 { goose_wire_error::Category.LimitExceeded } else { goose_wire_error::Category.Cancelled };
        assert(operation.result.error.category == expected && !operation.result.success);
        if scenario == 0 { assert(operation.result.input_consumed == 2 && operation.result.error.offset == 2); }
        if scenario == 2 { assert(output.bytes == "\x83\x01" && operation.result.bytes_written == 2 && operation.result.error.offset == 2); }
        else { assert(output.bytes.len == 0 && operation.result.bytes_written == 0); }
        let calls = input.calls;
        let writes = output.calls;
        assert(goose_wire_transcode::poll_wire(operation, source, sink, parse_ws, write_ws, read_input, write_output) == goose_wire_transcode::StreamStatus.Error);
        assert(input.calls == calls && output.calls == writes);
        assert(goose_wire_transcode::reset(operation, source, parse_ws, write_ws));
        assert(goose_wire_source::discard(source, parse_ws));
        assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(write_ws));
        assert(operation.result.error.category == expected);
    }
}
fn nested_failures() {
    for malformed in [false, true] {
        var parse_ws = goose_wire_workspace::DecodeWorkspace {};
        var write_ws = goose_wire_workspace::DecodeWorkspace {};
        var document = goose_wire_tape::DocumentOwner {};
        var parser = goose_wire_cbor_stream::Parser {};
        var reader = goose_wire_source::PullState {};
        var input = Input {};
        // {"x": [tag(1, 0)]} versus malformed {"x": [reserved]}.
        input.bytes.append(if malformed { "\xA1\x61x\x81\x1C" } else { "\xA1\x61x\x81\xC1\x00" });
        var output = Output {};
        var source = goose_wire_source::SourceLease<Input> { state: input };
        var sink = goose_wire_stream::SinkLease<Output> { state: output };
        var operation = goose_wire_transcode::Stream<goose_wire_cbor_stream::Parser> { parser: parser, document: document, reader: reader };
        assert(goose_wire_cbor_stream::begin(parser, document, parse_ws));
        assert(goose_wire_transcode::begin_wire_stream(operation, source, sink, parse_ws, write_ws, goose_wire_model::Format.JSON, 32));
        assert(finish(operation, source, sink, parse_ws, write_ws) == goose_wire_transcode::StreamStatus.Error);
        assert(operation.result.error.category == (if malformed { goose_wire_error::Category.Syntax } else { goose_wire_error::Category.UnsupportedCapability }));
        assert(operation.result.error.offset == 4 && output.bytes == "{\"x\":[");
        assert(operation.result.error.path.len == 2);
        var pointer: u8[..64] = [];
        assert(goose_wire_error::json_pointer(pointer, operation.result.error) && pointer == "/x/0");
        assert(goose_wire_transcode::reset(operation, source, parse_ws, write_ws));
        assert(goose_wire_source::discard(source, parse_ws));
        assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(write_ws));
        pointer.resize(0, 0);
        assert(goose_wire_error::json_pointer(pointer, operation.result.error) && pointer == "/x/0");
    }
}
fn continuation_guards() {
    for changed in 0..5 {
        var parse_ws = goose_wire_workspace::DecodeWorkspace {};
        var write_ws = goose_wire_workspace::DecodeWorkspace {};
        var document = goose_wire_tape::DocumentOwner {};
        var parser = goose_wire_json::Parser {};
        var reader = goose_wire_source::PullState {};
        var input = Input {};
        input.bytes.append("[1]");
        var output = Output {};
        var source = goose_wire_source::SourceLease<Input> { state: input };
        var sink = goose_wire_stream::SinkLease<Output> { state: output };
        var other_source = goose_wire_source::SourceLease<Input> { state: input };
        var other_sink = goose_wire_stream::SinkLease<Output> { state: output };
        var operation = goose_wire_transcode::Stream<goose_wire_json::Parser> { parser: parser, document: document, reader: reader };
        assert(goose_wire_json::begin(parser, document, parse_ws));
        assert(goose_wire_transcode::begin_wire_stream(operation, source, sink, parse_ws, write_ws, goose_wire_model::Format.CBOR, 32));
        assert(goose_wire_transcode::poll_wire(operation, source, sink, parse_ws, write_ws, read_input, write_output) == goose_wire_transcode::StreamStatus.NeedInput);
        if changed == 0 { operation.options.numeric = goose_wire_transcode::NumericPolicy.Binary64; }
        if changed == 1 { operation.result.buffering.output_capacity = 64; }
        if changed == 2 { write_ws.limits.output_bytes = 31; }
        let reads = input.calls;
        var status = goose_wire_transcode::StreamStatus.NeedInput;
        if changed == 3 {
            status = goose_wire_transcode::poll_wire(operation, other_source, sink, parse_ws, write_ws, read_input, write_output);
        } else if changed == 4 {
            status = goose_wire_transcode::poll_wire(operation, source, other_sink, parse_ws, write_ws, read_input, write_output);
        } else {
            status = goose_wire_transcode::poll_wire(operation, source, sink, parse_ws, write_ws, read_input, write_output);
        }
        assert(status == goose_wire_transcode::StreamStatus.Error && operation.result.error.category == goose_wire_error::Category.APIState);
        assert(input.calls == reads && output.calls == 0 && source.consumed_bytes == 0);
        assert(goose_wire_transcode::reset(operation, source, parse_ws, write_ws));
        assert(goose_wire_source::discard(source, parse_ws));
    }
}
fn cancel_committed_output() {
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    var write_ws = goose_wire_workspace::DecodeWorkspace {};
    var document = goose_wire_tape::DocumentOwner {};
    var parser = goose_wire_json::Parser {};
    var reader = goose_wire_source::PullState {};
    var input = Input { chunk: 128, pause: false };
    input.bytes.append("[1,2,3]");
    var output = Output {};
    var source = goose_wire_source::SourceLease<Input> { state: input };
    var sink = goose_wire_stream::SinkLease<Output> { state: output };
    var operation = goose_wire_transcode::Stream<goose_wire_json::Parser> { parser: parser, document: document, reader: reader };
    assert(goose_wire_json::begin(parser, document, parse_ws));
    assert(goose_wire_transcode::begin_wire_stream(operation, source, sink, parse_ws, write_ws, goose_wire_model::Format.CBOR, 32));
    assert(goose_wire_transcode::poll_wire(operation, source, sink, parse_ws, write_ws, read_input, write_output) == goose_wire_transcode::StreamStatus.NeedInput);
    assert(goose_wire_transcode::poll_wire(operation, source, sink, parse_ws, write_ws, read_input, write_output) == goose_wire_transcode::StreamStatus.NeedOutput);
    assert(goose_wire_transcode::poll_wire(operation, source, sink, parse_ws, write_ws, read_input, write_output) == goose_wire_transcode::StreamStatus.NeedOutput);
    assert(output.bytes == "\x83" && operation.result.bytes_written == 1);
    assert(!goose_wire_transcode::cancel(operation, source, sink, parse_ws, write_ws));
    assert(operation.result.error.category == goose_wire_error::Category.Cancelled && operation.result.bytes_written == 1);
    assert(goose_wire_transcode::reset(operation, source, parse_ws, write_ws));
    assert(goose_wire_source::release(source, parse_ws));
    assert(write_ws.accounting.result_bytes == 0 && output.bytes == "\x83");
}
fn numeric_projection_and_absolute_paths() {
    for binary64 in [false, true] {
        var parse_ws = goose_wire_workspace::DecodeWorkspace {};
        var write_ws = goose_wire_workspace::DecodeWorkspace {};
        var document = goose_wire_tape::DocumentOwner {};
        var parser = goose_wire_json::Parser {};
        var reader = goose_wire_source::PullState {};
        var input = Input { chunk: 128, pause: false };
        input.bytes.append("[1]{\"x\":[0.1]}");
        var output = Output {};
        var source = goose_wire_source::SourceLease<Input> { state: input };
        var sink = goose_wire_stream::SinkLease<Output> { state: output };
        var operation = goose_wire_transcode::Stream<goose_wire_json::Parser> { parser: parser, document: document, reader: reader };
        assert(goose_wire_json::begin(parser, document, parse_ws, false));
        assert(goose_wire_transcode::begin_wire_stream(operation, source, sink, parse_ws, write_ws, goose_wire_model::Format.CBOR, 32));
        assert(finish(operation, source, sink, parse_ws, write_ws) == goose_wire_transcode::StreamStatus.Complete);
        assert(goose_wire_transcode::reset(operation, source, parse_ws, write_ws));
        assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(write_ws));
        assert(goose_wire_json::begin(parser, document, parse_ws, false));
        let policy = if binary64 { goose_wire_transcode::NumericPolicy.Binary64 } else { goose_wire_transcode::NumericPolicy.ExactIntegers };
        assert(goose_wire_transcode::begin_wire_stream(operation, source, sink, parse_ws, write_ws,
            goose_wire_model::Format.CBOR, 32, goose_wire_transcode::Options { numeric: policy }));
        let status = finish(operation, source, sink, parse_ws, write_ws);
        assert(operation.result.input_consumed == 11 && operation.result.committed_root_end == 14);
        assert(document.source_base == 3 && document.spans[0].start == 0 && document.source_length == 11);
        if binary64 {
            assert(status == goose_wire_transcode::StreamStatus.Complete && operation.result.fidelity == goose_wire_model::Fidelity.Transformed);
            assert(output.bytes == "\x81\x01\xA1\x61x\x81\xFB\x3F\xB9\x99\x99\x99\x99\x99\x9A");
        } else {
            assert(status == goose_wire_transcode::StreamStatus.Error && operation.result.bytes_written == 0);
            assert(output.bytes == "\x81\x01" && operation.result.error.offset == 9);
            var pointer: u8[..64] = [];
            assert(goose_wire_error::json_pointer(pointer, operation.result.error) && pointer == "/x/0");
        }
        assert(input.calls == 1);
        assert(goose_wire_transcode::reset(operation, source, parse_ws, write_ws));
        assert(goose_wire_source::release(source, parse_ws));
    }
}
var decodes: u64 = 0;
var encodes: u64 = 0;
enum NumberOutcome { Value { value: u16 }, Error { error: goose_wire_error::Error } }
fn decode_number(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> NumberOutcome.. {
    decodes++;
    if !goose_wire_workspace::begin(ws, value.owner.format, ws.limits, value.owner.profile) {
        return NumberOutcome.Error { error: copy(ws.error) };
    }
    let cursor, made = goose_wire_decode::make(value, ws);
    if !made { return NumberOutcome.Error { error: copy(ws.error) }; }
    let number, ok = goose_wire_decode::unsigned(cursor, ws, 16);
    if !ok || !goose_wire_decode::complete(cursor, ws) { return NumberOutcome.Error { error: copy(ws.error) }; }
    return NumberOutcome.Value { value: number as u16 };
}
fn encode_number<E>(value: u16&, backend: E&, ws: goose_wire_workspace::DecodeWorkspace&, limits: goose_wire_model::Limits) -> bool {
    encodes++;
    if !goose_wire_encode::begin(backend, ws, limits) { return false; }
    if !goose_wire_encode::unsigned(backend, ws, goose_wire_model::U16, goose_wire_integer::from_u64(value)) || !goose_wire_encode::finish(backend, ws) {
        goose_wire_encode::abort(backend, ws);
        return false;
    }
    return true;
}
fn typed_fixture<P>(parser: P&, document: goose_wire_tape::DocumentOwner&, parse_ws: goose_wire_workspace::DecodeWorkspace&,
        bytes: const u8[:], target: goose_wire_model::Format) {
    var codec_ws = goose_wire_workspace::DecodeWorkspace {};
    var write_ws = goose_wire_workspace::DecodeWorkspace {};
    var reader = goose_wire_source::PullState {};
    var input = Input {};
    input.bytes.append(bytes);
    var output = Output {};
    var source = goose_wire_source::SourceLease<Input> { state: input };
    var sink = goose_wire_stream::SinkLease<Output> { state: output };
    var operation = goose_wire_transcode::Stream<P> { parser: parser, document: document, reader: reader };
    if goose_wire_source::counted(parser) { assert(goose_wire_source::set_message_count(source, 1)); }
    if parse_ws.format == goose_wire_model::Format.Postcard || target == goose_wire_model::Format.Postcard {
        assert(!goose_wire_transcode::begin_wire_stream(operation, source, sink, parse_ws, write_ws, target, 32));
        assert(write_ws.error.category == goose_wire_error::Category.UnsupportedCapability && input.calls == 0);
        assert(goose_wire_workspace::reset(write_ws));
    }
    assert(goose_wire_transcode::begin_typed_stream(operation, source, sink, parse_ws, codec_ws, write_ws, target, 32));
    let before_decode = decodes;
    let before_encode = encodes;
    var status = goose_wire_transcode::StreamStatus.NeedInput;
    var polls: u64 = 0;
    while status == goose_wire_transcode::StreamStatus.NeedInput || status == goose_wire_transcode::StreamStatus.NeedOutput {
        assert(polls < 128);
        polls++;
        status = goose_wire_transcode::poll_typed<NumberOutcome..>(operation, source, sink, parse_ws, codec_ws, write_ws,
            read_input, decode_number, encode_number, write_output);
    }
    assert(status == goose_wire_transcode::StreamStatus.Complete && decodes == before_decode + 1 && encodes == before_encode + 1);
    let expected: const u8[:] = if target == goose_wire_model::Format.JSON { "256" }
        else if target == goose_wire_model::Format.CBOR { "\x19\x01\x00" }
        else if target == goose_wire_model::Format.MessagePack { "\xCD\x01\x00" } else { "\x80\x02" };
    assert(output.bytes == expected && operation.result.bytes_written == expected.len as u64);
    assert(operation.result.fidelity == goose_wire_model::Fidelity.Transformed && operation.result.buffering.typed_value);
    assert(operation.result.input_consumed == bytes.len as u64 && operation.result.committed_root_end == bytes.len as u64);
    assert(source.remaining_messages == 0);
    assert(goose_wire_transcode::poll_typed<NumberOutcome..>(operation, source, sink, parse_ws, codec_ws, write_ws,
        read_input, decode_number, encode_number, write_output) == goose_wire_transcode::StreamStatus.Complete);
    assert(decodes == before_decode + 1 && encodes == before_encode + 1);
    assert(goose_wire_transcode::reset(operation, source, parse_ws, write_ws));
    assert(goose_wire_source::release(source, parse_ws));
    assert(write_ws.accounting.result_bytes == 0);
}
fn typed_matrix() {
    for target in [goose_wire_model::Format.JSON, goose_wire_model::Format.CBOR, goose_wire_model::Format.MessagePack, goose_wire_model::Format.Postcard] {
        {
            var ws = goose_wire_workspace::DecodeWorkspace {};
            var document = goose_wire_tape::DocumentOwner {};
            var parser = goose_wire_json::Parser {};
            assert(goose_wire_json::begin(parser, document, ws));
            typed_fixture(parser, document, ws, "256", target);
        }
        {
            var ws = goose_wire_workspace::DecodeWorkspace {};
            var document = goose_wire_tape::DocumentOwner {};
            var parser = goose_wire_cbor_stream::Parser {};
            assert(goose_wire_cbor_stream::begin(parser, document, ws));
            typed_fixture(parser, document, ws, "\x19\x01\x00", target);
        }
        {
            var ws = goose_wire_workspace::DecodeWorkspace {};
            var document = goose_wire_tape::DocumentOwner {};
            var parser = goose_wire_msgpack_stream::Parser {};
            assert(goose_wire_msgpack_stream::begin(parser, document, ws));
            typed_fixture(parser, document, ws, "\xCD\x01\x00", target);
        }
        {
            var graph = goose_wire_descriptor::DescriptorGraph {};
            graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::U16 });
            var ws = goose_wire_workspace::DecodeWorkspace {};
            var document = goose_wire_tape::DocumentOwner {};
            var native = goose_wire_postcard_stream::Parser {};
            var parser = goose_wire_source::PostcardInput { parser: native, graph: graph };
            assert(goose_wire_postcard_stream::begin(native, graph, 0, document, ws));
            typed_fixture(parser, document, ws, "\x80\x02", target);
        }
    }
}
fn early_output_and_completion() {
    for mode in 0..3 {
        let target = if mode == 0 { goose_wire_model::Format.CBOR } else { goose_wire_model::Format.JSON };
        let pretty = mode == 2;
        let prefix: const u8[:] = if mode == 0 { "\x9F\x01" } else if pretty { "[\n  1" } else { "[1" };
        let expected: const u8[:] = if mode == 0 { "\x9F\x01\xBF\x61s\x62ok\xFF\x9F\x02\x03\xFF\xFF" }
            else if pretty { "[\n  1,\n  {\n    \"s\": \"ok\"\n  },\n  [\n    2,\n    3\n  ]\n]" }
            else { "[1,{\"s\":\"ok\"},[2,3]]" };
        for failure in 0..8 {
            var parse_ws = goose_wire_workspace::DecodeWorkspace {};
            var write_ws = goose_wire_workspace::DecodeWorkspace {};
            var document = goose_wire_tape::DocumentOwner {};
            var parser = goose_wire_json::Parser {};
            var reader = goose_wire_source::PullState {};
            var input = Input { chunk: 3, pause: false };
            input.bytes.append(if failure == 1 { "[1,2" } else if failure == 2 { "[1,2]x" }
                else { "[1,{\"s\":\"ok\"},[2,3]]" });
            var output = Output {};
            var source = goose_wire_source::SourceLease<Input> { state: input };
            var sink = goose_wire_stream::SinkLease<Output> { state: output };
            var operation = goose_wire_transcode::Stream<goose_wire_json::Parser> { parser: parser, document: document, reader: reader };
            assert(goose_wire_json::begin(parser, document, parse_ws));
            let capacity: u64 = if failure == 6 { if pretty { 4 } else { 2 } } else { 32 };
            let options = goose_wire_transcode::Options {
                json: goose_wire_json::WriteOptions { style: if pretty { goose_wire_json::Style.Pretty } else { goose_wire_json::Style.Compact } },
                cbor: goose_wire_cbor::Options { indefinite: true }
            };
            assert(goose_wire_transcode::begin_wire_stream(operation, source, sink, parse_ws, write_ws, target, capacity, options));
            var status = goose_wire_transcode::poll_wire(operation, source, sink, parse_ws, write_ws, read_input, write_output);
            assert(status == goose_wire_transcode::StreamStatus.NeedOutput && input.position == 3);
            input.blocked = true;
            var polls: u64 = 0;
            while status == goose_wire_transcode::StreamStatus.NeedOutput {
                assert(polls < 128);
                polls++;
                status = goose_wire_transcode::poll_wire(operation, source, sink, parse_ws, write_ws, read_input, write_output);
            }
            // Actual transport writes precede root completion and final input;
            // the native document is still unpublished and its suffix unfetched.
            assert(status == goose_wire_transcode::StreamStatus.NeedInput && output.bytes == prefix);
            assert(input.ends == 0 && !document.published && source.fetched_bytes == 3 && source.consumed_bytes == 3);
            assert(operation.result.bytes_written == prefix.len as u64 && !operation.result.success && output.finalizations == 0);
            assert(operation.result.buffering.input == goose_wire_transcode::BufferingScope.ScalarDepthAndKeys);
            assert(document.tokens.len == 1 && document.bytes.len == 0);
            assert(operation.result.buffering.output == goose_wire_transcode::BufferingScope.ScalarAndDepth);
            assert(write_ws.accounting.result_bytes == 0 && write_ws.accounting.result_components.byte_spool == 0);
            if failure == 5 {
                assert(!goose_wire_transcode::cancel(operation, source, sink, parse_ws, write_ws));
                status = goose_wire_transcode::StreamStatus.Error;
            } else if failure == 7 {
                assert(!goose_wire_transcode::complete_sink(operation, source, sink, parse_ws, write_ws, finalize_output));
                status = goose_wire_transcode::StreamStatus.Error;
            } else {
                input.blocked = false;
                input.chunk = 128;
                if failure == 3 { input.fail_at = 3; }
                if failure == 4 { output.fail_at = prefix.len + 1; }
                status = finish(operation, source, sink, parse_ws, write_ws);
            }
            if failure == 0 {
                assert(status == goose_wire_transcode::StreamStatus.Complete && operation.result.success && output.bytes == expected);
                assert(input.ends == 1 && operation.result.committed_root_end == input.bytes.len as u64);
                assert(goose_wire_transcode::complete_sink(operation, source, sink, parse_ws, write_ws, finalize_output));
                assert(output.finalizations == 1);
            } else {
                let category = if failure == 1 { goose_wire_error::Category.UnexpectedEnd }
                    else if failure == 2 { goose_wire_error::Category.Syntax }
                    else if failure == 3 || failure == 4 { goose_wire_error::Category.IO }
                    else if failure == 5 { goose_wire_error::Category.Cancelled }
                    else if failure == 6 { goose_wire_error::Category.LimitExceeded } else { goose_wire_error::Category.APIState };
                assert(status == goose_wire_transcode::StreamStatus.Error && !operation.result.success && operation.result.error.category == category);
                assert(operation.result.bytes_written == output.bytes.len as u64 && output.bytes[..prefix.len] == prefix);
                // Even a complete-looking earlier scope cannot finalize a
                // hash/sign sink after a later grammar, transport or sink error.
                assert(!goose_wire_transcode::complete_sink(operation, source, sink, parse_ws, write_ws, finalize_output));
                assert(output.finalizations == 0 && operation.result.error.category == category);
            }
            let committed = output.bytes.len;
            assert(goose_wire_transcode::reset(operation, source, parse_ws, write_ws));
            assert(goose_wire_source::discard(source, parse_ws));
            assert(output.bytes.len == committed && write_ws.accounting.result_bytes == 0 && write_ws.accounting.scratch_bytes == 0);
            assert(write_ws.accounting.result_components.byte_spool == 0 && write_ws.accounting.scratch_components.byte_spool == 0);
        }
    }
}
fn scalar_chunks_and_declared_fallbacks() {
    let text: const u8[:] = "[100,101,102,103,104,105,106,107,108,109,110,111,112,113,114,115,116,117,118,119]";
    for mode in 0..4 {
        var parse_ws = goose_wire_workspace::DecodeWorkspace {};
        var write_ws = goose_wire_workspace::DecodeWorkspace {};
        var document = goose_wire_tape::DocumentOwner {};
        var parser = goose_wire_json::Parser {};
        var reader = goose_wire_source::PullState {};
        var input = Input { chunk: 128, pause: false };
        input.bytes.append(text);
        var output = Output {};
        var source = goose_wire_source::SourceLease<Input> { state: input };
        var sink = goose_wire_stream::SinkLease<Output> { state: output };
        var operation = goose_wire_transcode::Stream<goose_wire_json::Parser> { parser: parser, document: document, reader: reader };
        let target = if mode == 0 || mode == 2 { goose_wire_model::Format.CBOR } else { goose_wire_model::Format.JSON };
        let options = goose_wire_transcode::Options {
            cbor: goose_wire_cbor::Options { indefinite: mode == 0 },
            json: goose_wire_json::WriteOptions { style: if mode == 3 { goose_wire_json::Style.JCS } else { goose_wire_json::Style.Compact },
                decimal_binary64: mode == 3 }
        };
        // The fixed transport plus an open array and one three-byte scalar.
        if mode < 2 { parse_ws.limits.result_bytes = 4096 + 48 * 2 + 3; }
        assert(goose_wire_json::begin(parser, document, parse_ws));
        assert(goose_wire_transcode::begin_wire_stream(operation, source, sink, parse_ws, write_ws, target, 8, options));
        let result = finish(operation, source, sink, parse_ws, write_ws);
        if mode < 2 {
            let expected: const u8[:] = if mode == 0 {
                "\x9F\x18d\x18e\x18f\x18g\x18h\x18i\x18j\x18k\x18l\x18m\x18n\x18o\x18p\x18q\x18r\x18s\x18t\x18u\x18v\x18w\xFF"
            } else { text };
            assert(result == goose_wire_transcode::StreamStatus.Complete && output.bytes == expected && output.bytes.len > 8);
            assert(operation.result.buffering.output == goose_wire_transcode::BufferingScope.ScalarAndDepth);
            assert(parse_ws.accounting.wire_tokens == 21 && parse_ws.accounting.peak_tokens == 2);
            assert(parse_ws.accounting.result_bytes == 4096 && parse_ws.accounting.retained_tokens == 0);
            assert(!document.published && document.tokens.len == 0 && document.bytes.len == 0);
            assert(write_ws.accounting.peak_components.byte_spool > 0 && write_ws.accounting.peak_components.byte_spool <= 8);
        } else {
            assert(result == goose_wire_transcode::StreamStatus.Error && operation.result.error.category == goose_wire_error::Category.LimitExceeded);
            assert(operation.result.buffering.output == goose_wire_transcode::BufferingScope.FullRoot);
            assert(output.bytes.len == 0 && output.calls == 0 && operation.result.bytes_written == 0);
        }
        assert(goose_wire_transcode::reset(operation, source, parse_ws, write_ws));
        assert(goose_wire_source::discard(source, parse_ws));
        assert(write_ws.accounting.result_bytes == 0 && write_ws.accounting.scratch_bytes == 0);
    }
}
fn reject_event<P>(parser: P&, doc: goose_wire_tape::DocumentOwner&, parse_ws: goose_wire_workspace::DecodeWorkspace&,
        bytes: const u8[:], target: goose_wire_model::Format, limits: goose_wire_model::Limits,
        prefix: const u8[:], offset: u64, duplicate: bool = false,
        segment: goose_wire_error::SegmentKind = goose_wire_error::SegmentKind.Index) {
    var input = Input { chunk: 3 };
    input.bytes.append(bytes);
    var output = Output {};
    var source = goose_wire_source::SourceLease<Input> { state: input };
    var sink = goose_wire_stream::SinkLease<Output> { state: output };
    var reader = goose_wire_source::PullState {};
    var write_ws = goose_wire_workspace::DecodeWorkspace { limits: limits };
    var operation = goose_wire_transcode::Stream<P> { parser: parser, document: doc, reader: reader };
    let options = goose_wire_transcode::Options { cbor: goose_wire_cbor::Options { indefinite: true } };
    assert(goose_wire_transcode::begin_wire_stream(operation, source, sink, parse_ws, write_ws, target, 128, options));
    assert(finish(operation, source, sink, parse_ws, write_ws) == goose_wire_transcode::StreamStatus.Error);
    assert(!operation.result.success && !doc.published && operation.result.error.offset == offset);
    assert(output.bytes == prefix && operation.result.bytes_written == prefix.len as u64);
    if duplicate {
        assert(operation.result.error.category == goose_wire_error::Category.DuplicateField);
        assert(source.failed && source.committed_root_end == 0 && parse_ws.accounting.retained_tokens == 0);
    } else {
        assert(operation.result.error.category == goose_wire_error::Category.LimitExceeded);
        assert(parse_ws.error.category == goose_wire_error::Category.None && write_ws.error.category == goose_wire_error::Category.LimitExceeded);
        assert(write_ws.accounting.output_bytes == prefix.len as u64);
        var pointer: u8[..128] = [];
        assert(operation.result.error.path.len > 0 && operation.result.error.path[0].kind == segment);
        if segment == goose_wire_error::SegmentKind.Key {
            assert(operation.result.error.path[0].id == 1);
            assert(operation.result.error.has_token && operation.result.error.token == 3);
        } else if segment == goose_wire_error::SegmentKind.Field {
            assert(operation.result.error.path[0].truncated && operation.result.error.path[0].excerpt.len == 64);
            assert(!goose_wire_error::json_pointer(pointer, operation.result.error) && pointer.len == 0);
            assert(operation.result.error.has_token && operation.result.error.token == 4);
        } else {
            assert(goose_wire_error::json_pointer(pointer, operation.result.error) && pointer == "/1");
            assert(operation.result.error.has_token && operation.result.error.token == 2);
        }
    }
    assert(goose_wire_transcode::reset(operation, source, parse_ws, write_ws));
    assert(goose_wire_source::discard(source, parse_ws));
    assert(parse_ws.accounting.result_bytes == 0 && parse_ws.accounting.scratch_bytes == 0);
    assert(write_ws.accounting.result_bytes == 0 && write_ws.accounting.scratch_bytes == 0);
}
fn independent_event_limits() {
    for target in [goose_wire_model::Format.JSON, goose_wire_model::Format.CBOR] {
        let json = target == goose_wire_model::Format.JSON;
        for scenario in 0..4 {
            var ws = goose_wire_workspace::DecodeWorkspace {};
            var doc = goose_wire_tape::DocumentOwner {};
            var parser = goose_wire_json::Parser {};
            assert(goose_wire_json::begin(parser, doc, ws));
            if scenario == 0 {
                reject_event(parser, doc, ws, "[1,2]", target, goose_wire_model::Limits { elements: 1 },
                    if json { "[1" } else { "\x9F\x01" }, 3);
            } else if scenario == 1 {
                reject_event(parser, doc, ws, "{\"a\":0,\"b\":1}", target, goose_wire_model::Limits { members: 1 },
                    if json { "{\"a\":0" } else { "\xBF\x61a\x00" }, 7, false, goose_wire_error::SegmentKind.Key);
            } else if scenario == 2 {
                reject_event(parser, doc, ws, "[\"a\",\"\\u00A2\"]", target, goose_wire_model::Limits { string_bytes: 1 },
                    if json { "[\"a\"" } else { "\x9F\x61a" }, 5);
            } else {
                reject_event(parser, doc, ws, "[1,23]", target, goose_wire_model::Limits { numeric_bytes: 1 },
                    if json { "[1" } else { "\x9F\x01" }, 3);
            }
        }
    }
    // A projected integer larger than a major-type argument is a tag
    // containing a byte string, even on the event path.
    for limits in [goose_wire_model::Limits { depth: 1 }, goose_wire_model::Limits { string_bytes: 8 }] {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var doc = goose_wire_tape::DocumentOwner {};
        var parser = goose_wire_json::Parser {};
        assert(goose_wire_json::begin(parser, doc, ws));
        reject_event(parser, doc, ws, "[1,18446744073709551616]", goose_wire_model::Format.CBOR, limits, "\x9F\x01", 3);
    }
    {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var doc = goose_wire_tape::DocumentOwner {};
        var parser = goose_wire_json::Parser {};
        assert(goose_wire_json::begin(parser, doc, ws));
        var input: u8[..128] = "{\"";
        for i in 65 { input.push('a'); }
        input.append("\":[1,2]}");
        reject_event(parser, doc, ws, input, goose_wire_model::Format.JSON, goose_wire_model::Limits { elements: 1 },
            input[..71], 72, false, goose_wire_error::SegmentKind.Field);
    }
    // The byte-string mapping inserts an additional JSON array, subject to
    // both budgets even though the source grammar only sees a scalar.
    for limits in [goose_wire_model::Limits { elements: 2 }, goose_wire_model::Limits { depth: 1 }] {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var doc = goose_wire_tape::DocumentOwner {};
        var parser = goose_wire_cbor_stream::Parser {};
        assert(goose_wire_cbor_stream::begin(parser, doc, ws));
        reject_event(parser, doc, ws, "\x82\x01\x43abc", goose_wire_model::Format.JSON, limits, "[1", 2);
    }
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var parser = goose_wire_cbor_stream::Parser {};
    assert(goose_wire_cbor_stream::begin(parser, doc, ws));
    reject_event(parser, doc, ws, "\x82\x41a\x42bc", goose_wire_model::Format.CBOR,
        goose_wire_model::Limits { string_bytes: 1 }, "\x9F\x41a", 3);
}
fn bounded_event_maps() {
    var json: u8[..128] = "[";
    var cbor: u8[..128] = [0x86];
    var msgpack: u8[..128] = [0x96];
    for i in 6 {
        if i != 0 { json.push(','); }
        json.append("{\"k\":[\"x\",\"y\"]}");
        cbor.append("\xA1\x61k\x82\x61x\x61y");
        msgpack.append("\x81\xA1k\x92\xA1x\xA1y");
    }
    json.push(']');
    // A single map fits with the enclosing sequence, not the full root or
    // even all six key names retained after their respective maps close.
    for format in [goose_wire_model::Format.JSON, goose_wire_model::Format.CBOR, goose_wire_model::Format.MessagePack] {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        ws.limits.result_bytes = 4096 + 5 * 48 + 24 + 2;
        var doc = goose_wire_tape::DocumentOwner {};
        if format == goose_wire_model::Format.JSON {
            var parser = goose_wire_json::Parser {};
            assert(goose_wire_json::begin(parser, doc, ws));
            fixture(parser, doc, ws, json, goose_wire_model::Format.JSON, json, 2);
        } else if format == goose_wire_model::Format.CBOR {
            var parser = goose_wire_cbor_stream::Parser {};
            assert(goose_wire_cbor_stream::begin(parser, doc, ws));
            fixture(parser, doc, ws, cbor, goose_wire_model::Format.JSON, json, 2);
        } else {
            var parser = goose_wire_msgpack_stream::Parser {};
            assert(goose_wire_msgpack_stream::begin(parser, doc, ws));
            fixture(parser, doc, ws, msgpack, goose_wire_model::Format.JSON, json, 2);
        }
        assert(ws.accounting.peak_tokens == 5 && ws.accounting.wire_tokens == 31);
        assert(ws.accounting.peak_components.decoded_text == 2);
    }
}
fn event_duplicate_keys() {
    {
        // While inside a compound key, even the values of maps are significant.
        // The tag's single child and its map ancestors finish on the same byte.
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var doc = goose_wire_tape::DocumentOwner {};
        var parser = goose_wire_cbor_stream::Parser {};
        assert(goose_wire_cbor_stream::begin(parser, doc, ws));
        fixture(parser, doc, ws, "\xA2\xA1\x61k\x01\x00\xA1\x61k\x02\xC1\x80", goose_wire_model::Format.CBOR,
            "\xBF\xBF\x61k\x01\xFF\x00\xBF\x61k\x02\xFF\xC1\x9F\xFF\xFF", 1,
            goose_wire_transcode::Options { cbor: goose_wire_cbor::Options { indefinite: true } });
    }
    {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var doc = goose_wire_tape::DocumentOwner {};
        var parser = goose_wire_json::Parser {};
        assert(goose_wire_json::begin(parser, doc, ws));
        reject_event(parser, doc, ws, "{\"a\":[1],\"\\u0061\":\"v\"}", goose_wire_model::Format.JSON,
            goose_wire_model::Limits {}, "{\"a\":[1],\"a\":\"v\"", 21, true);
    }
    // A map nested in a sequence has two structurally identical array keys,
    // with different integer widths. Its first value has already been drained.
    let prefix = "\x9F\x00\xBF\x9F\x01\xFF\x9F\x00\xFF\x9F\x01\xFF\x9F\x01\xFF";
    {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var doc = goose_wire_tape::DocumentOwner {};
        var parser = goose_wire_cbor_stream::Parser {};
        assert(goose_wire_cbor_stream::begin(parser, doc, ws, false));
        reject_event(parser, doc, ws, "\x82\x00\xA2\x81\x01\x81\x00\x81\x18\x01\x81\x01", goose_wire_model::Format.CBOR,
            goose_wire_model::Limits {}, prefix, 7, true);
    }
    {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var doc = goose_wire_tape::DocumentOwner {};
        var parser = goose_wire_msgpack_stream::Parser {};
        assert(goose_wire_msgpack_stream::begin(parser, doc, ws, false));
        reject_event(parser, doc, ws, "\x92\x00\x82\x91\x01\x91\x00\x91\xCC\x01\x91\x01", goose_wire_model::Format.CBOR,
            goose_wire_model::Limits {}, prefix, 7, true);
    }
}
fn event_absolute_error_after_suffix() {
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    var write_ws = goose_wire_workspace::DecodeWorkspace {};
    var document = goose_wire_tape::DocumentOwner {};
    var parser = goose_wire_cbor_stream::Parser {};
    var reader = goose_wire_source::PullState {};
    var input = Input { chunk: 128, pause: false };
    input.bytes.append("\x00\xA1\x61x\x81\xC1\x00");
    var output = Output {};
    var source = goose_wire_source::SourceLease<Input> { state: input };
    var sink = goose_wire_stream::SinkLease<Output> { state: output };
    var operation = goose_wire_transcode::Stream<goose_wire_cbor_stream::Parser> { parser: parser, document: document, reader: reader };
    assert(goose_wire_cbor_stream::begin(parser, document, parse_ws, false));
    assert(goose_wire_transcode::begin_wire_stream(operation, source, sink, parse_ws, write_ws, goose_wire_model::Format.JSON, 32));
    assert(finish(operation, source, sink, parse_ws, write_ws) == goose_wire_transcode::StreamStatus.Complete);
    assert(source.position == 1 && source.length == 7 && source.committed_root_end == 1);
    assert(goose_wire_transcode::reset(operation, source, parse_ws, write_ws));
    assert(goose_wire_cbor_stream::reset(parser, parse_ws));
    assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(write_ws));
    assert(goose_wire_cbor_stream::begin(parser, document, parse_ws, false));
    assert(goose_wire_transcode::begin_wire_stream(operation, source, sink, parse_ws, write_ws, goose_wire_model::Format.JSON, 32));
    assert(finish(operation, source, sink, parse_ws, write_ws) == goose_wire_transcode::StreamStatus.Error);
    assert(operation.result.error.category == goose_wire_error::Category.UnsupportedCapability && operation.result.error.offset == 5);
    assert(operation.result.input_consumed == 5 && operation.result.committed_root_end == 0 && source.committed_root_end == 1);
    assert(source.position == 6 && source.length == 7 && input.calls == 1);
    assert(output.bytes == "0{\"x\":[" && operation.result.bytes_written == 6);
    var pointer: u8[..64] = [];
    assert(goose_wire_error::json_pointer(pointer, operation.result.error) && pointer == "/x/0");
    assert(goose_wire_transcode::reset(operation, source, parse_ws, write_ws));
    assert(goose_wire_source::discard(source, parse_ws));
    assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(write_ws));
    pointer.resize(0, 0);
    assert(goose_wire_error::json_pointer(pointer, operation.result.error) && pointer == "/x/0");
}
struct ChangingSink {
    workspace: goose_wire_workspace::DecodeWorkspace&,
    bytes: u8[..8] = [],
    calls: u64 = 0,
    change_profile: bool
}
fn change_during_ready(sink: ChangingSink&, bytes: const u8[:]) -> goose_wire_stream::SinkPoll {
    sink.calls++;
    assert(bytes.len != 0);
    sink.bytes.push(bytes[0]);
    if sink.change_profile { sink.workspace.name_profile = goose_wire_model::DynamicNameProfile.BoundedSort; }
    else { sink.workspace.name_binding = sink.workspace.name_binding ^ 1; }
    return goose_wire_stream::SinkPoll { 1, goose_wire_stream::PollStatus.Ready };
}
fn ready_sink_snapshot_guards() {
    for compound in [false, true] {
        for change_profile in [false, true] {
            var parse_ws = goose_wire_workspace::DecodeWorkspace {};
            var write_ws = goose_wire_workspace::DecodeWorkspace {};
            var document = goose_wire_tape::DocumentOwner {};
            var parser = goose_wire_json::Parser {};
            var reader = goose_wire_source::PullState {};
            var input = Input { chunk: 128, pause: false };
            input.bytes.append(if compound { "[1,2,3]" } else { "1" });
            var output = ChangingSink { workspace: write_ws, change_profile: change_profile };
            var source = goose_wire_source::SourceLease<Input> { state: input };
            var sink = goose_wire_stream::SinkLease<ChangingSink> { state: output };
            var operation = goose_wire_transcode::Stream<goose_wire_json::Parser> { parser: parser, document: document, reader: reader };
            assert(goose_wire_json::begin(parser, document, parse_ws));
            assert(goose_wire_transcode::begin_wire_stream(operation, source, sink, parse_ws, write_ws, goose_wire_model::Format.CBOR, 32));
            var status = goose_wire_transcode::StreamStatus.NeedInput;
            while status == goose_wire_transcode::StreamStatus.NeedInput || status == goose_wire_transcode::StreamStatus.NeedOutput {
                status = goose_wire_transcode::poll_wire(operation, source, sink, parse_ws, write_ws, read_input, change_during_ready);
            }
            // Ready must not permit a second callback after mutation; the
            // one-byte scalar must not incorrectly complete on its last write.
            assert(status == goose_wire_transcode::StreamStatus.Error && output.calls == 1 && output.bytes.len == 1);
            assert(operation.result.error.category == goose_wire_error::Category.APIState && operation.result.bytes_written == 1);
            assert(goose_wire_transcode::reset(operation, source, parse_ws, write_ws));
            assert(goose_wire_source::release(source, parse_ws));
            assert(write_ws.accounting.result_bytes == 0);
        }
    }
}
fn main() {
    wire_matrix();
    suffix_and_reuse();
    failures();
    nested_failures();
    continuation_guards();
    cancel_committed_output();
    numeric_projection_and_absolute_paths();
    typed_matrix();
    early_output_and_completion();
    scalar_chunks_and_declared_fallbacks();
    independent_event_limits();
    bounded_event_maps();
    event_duplicate_keys();
    event_absolute_error_after_suffix();
    ready_sink_snapshot_guards();
    print("pull transcode: native chunks, all wire formats, typed Postcard, suffixes, backpressure and owned errors passed");
}
