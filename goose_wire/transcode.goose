namespace goose_wire_transcode;
import std;
import binary;
import model;
import error;
import workspace;
import tape;
import number;
import json_format;
import cbor;
import msgpack;
import api;
import descriptor;
import source;
import stream;
import decode;
import transcode_events;
import name_index;

enum NumericPolicy { ExactIntegers, Binary64 }
struct Options {
    numeric: NumericPolicy = NumericPolicy.ExactIntegers,
    json: goose_wire_json::WriteOptions = goose_wire_json::WriteOptions {},
    cbor: goose_wire_cbor::Options = goose_wire_cbor::Options {},
    msgpack: goose_wire_msgpack::Options = goose_wire_msgpack::Options {}
}
struct Completion {
    success: bool = false,
    fidelity: goose_wire_model::Fidelity = goose_wire_model::Fidelity.Transformed,
    input_consumed: u64 = 0,
    bytes_written: u64 = 0,
    buffering: Buffering = Buffering {}
}
// A projection error owns its path before either tape or scratch is reset.
// Use the same owned structural path constructor as generated typed decoders.
fn token_error(document: goose_wire_tape::DocumentOwner&, index: u32,
               ws: goose_wire_workspace::DecodeWorkspace&) {
    // Writer token indices refer to the index-preserving wire projection.
    // Reattach them to the original published source before projection reset.
    ws.error.has_token = false;
    goose_wire_decode::decorate_error(goose_wire_tape::ValueRef { document, document.epoch, index }, ws);
}
fn json_capability(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    for token, index in document.tokens {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        if token.kind == goose_wire_model::TAG || token.kind == goose_wire_model::SIMPLE || token.kind == goose_wire_model::EXTENSION {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "source kind requires an explicit JSON representation adapter");
            token_error(document, index as u32, ws);
            return false;
        }
        if token.kind == goose_wire_model::MAP {
            var key = index as u32 + 1;
            while key < token.next {
                if !goose_wire_workspace::work(ws, 1, 0) { return false; }
                let entry = document.tokens[key];
                if entry.kind != goose_wire_model::TEXT {
                    goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "JSON keys require an explicit reversible text adapter");
                    token_error(document, key, ws);
                    return false;
                }
                key = document.tokens[entry.next].next;
            }
        }
    }
    return true;
}
fn parse(input: const u8[:], source: goose_wire_model::Format, document: goose_wire_tape::DocumentOwner&,
         ws: goose_wire_workspace::DecodeWorkspace&, options: Options) -> bool {
    match source {
        JSON => goose_wire_json::parse_document(input, document, ws),
        CBOR => goose_wire_cbor::parse_document(input, document, ws, ws.limits),
        MessagePack => goose_wire_msgpack::parse_document(input, document, ws, options.msgpack),
        _ => goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "wire transcoding requires a self-describing source"),
    }
}
fn write(document: goose_wire_tape::DocumentOwner&, target: goose_wire_model::Format,
         out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, options: Options) -> bool {
    ws.format = target;
    if target == goose_wire_model::Format.JSON && !json_capability(document, ws) { return false; }
    match target {
        JSON => goose_wire_json::write_document(document, out, ws, options.json),
        CBOR => goose_wire_cbor::encode_append(goose_wire_tape::root(document), out, ws, options.cbor, ws.limits),
        MessagePack => goose_wire_msgpack::write_document(goose_wire_tape::root(document), out, ws, options.msgpack),
        _ => goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "wire transcoding requires a self-describing target"),
    }
}
fn decimal_token(text: const u8[:], target: goose_wire_model::Format, options: Options,
                 ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Token, bool, bool {
    var token = goose_wire_model::Token { 0 };
    if !goose_wire_number::admit_bytes(0, text.len as u64, ws, 0) { return token, false, false; }
    // Wire decimal syntax forbids leading zeroes. Even the signed 128-bit
    // minimum takes only 40 bytes. Leave longer scans to the probed fallback.
    if text.len <= 40 {
        if !goose_wire_workspace::work(ws, text.len as u64, 0) { return token, false, false; }
        let integer, exact = goose_wire_number::integer_token(text, target);
        if !goose_wire_workspace::cancellation_probe(ws, text.len as u64, 0) { return token, false, false; }
        if exact { return integer, true, false; }
    }
    if options.numeric != NumericPolicy.Binary64 {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "decimal requires an explicit numeric projection policy");
        return token, false, false;
    }
    let value, ok = goose_wire_number::parse_f64(text, ws);
    if !ok { return token, false, false; }
    token.kind = goose_wire_model::F64;
    token.a = binary::bits_of_f64(value);
    return token, true, true;
}
// Projection is explicit and never labels observed maps as application structs.
// It retains the source document unmodified and charges all additional storage.
fn project(source: goose_wire_tape::DocumentOwner&, destination: goose_wire_tape::DocumentOwner&,
           target: goose_wire_model::Format, ws: goose_wire_workspace::DecodeWorkspace&, options: Options) -> bool, bool {
    if !source.published || source.domain != goose_wire_model::Domain.Wire {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "wire projection requires a published WireTape");
        return false, false;
    }
    if !goose_wire_tape::begin(destination, ws, goose_wire_model::Domain.Wire, source.profile) { return false, false; }
    destination.format = source.format;
    destination.source_length = source.source_length;
    var transformed = false;
    for input, index in source.tokens {
        if !goose_wire_workspace::work(ws, 1, 0) { return false, transformed; }
        var token = input;
        if input.kind == goose_wire_model::DECIMAL && target != goose_wire_model::Format.JSON {
            let bytes = source.bytes[(input.a as i64)..((input.a + input.b) as i64)];
            let converted, ok, lossy = decimal_token(bytes, target, options, ws);
            if !ok {
                token_error(source, index as u32, ws);
                return false, transformed;
            }
            token = converted;
            token.next = input.next;
            transformed = transformed || lossy;
        } else if input.kind == goose_wire_model::F16 && target == goose_wire_model::Format.MessagePack {
            token.kind = goose_wire_model::F32;
            token.a = binary::bits_of_f32(goose_wire_number::widen_half(input.a as u16));
            transformed = true;
        } else if (target == goose_wire_model::Format.MessagePack &&
                   (input.kind == goose_wire_model::TAG || input.kind == goose_wire_model::SIMPLE ||
                    input.kind == goose_wire_model::U128 || input.kind == goose_wire_model::I128)) ||
                  (target == goose_wire_model::Format.CBOR && input.kind == goose_wire_model::EXTENSION) {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "source kind requires an explicit destination representation adapter");
            token_error(source, index as u32, ws);
            return false, transformed;
        }
        if goose_wire_tape::text_kind(token.kind) {
            token.a = destination.bytes.len as u64;
            let bytes = source.bytes[(input.a as i64)..((input.a + input.b) as i64)];
            if !goose_wire_tape::append_bytes(destination, ws, bytes, 0, token.kind == goose_wire_model::TEXT) { return false, transformed; }
        }
        if !goose_wire_tape::append(destination, ws, token, source.spans[index]) { return false, transformed; }
    }
    return goose_wire_tape::finalize(destination, ws), transformed;
}
fn transcode_wire(input: const u8[:], source: goose_wire_model::Format, target: goose_wire_model::Format,
                  document: goose_wire_tape::DocumentOwner&, parse_ws: goose_wire_workspace::DecodeWorkspace&,
                  write_ws: goose_wire_workspace::DecodeWorkspace&, out: u8[>..<]&, options: Options) -> Completion {
    var completion = Completion {};
    completion.buffering.output_capacity = write_ws.limits.output_bytes;
    if !goose_wire_api::ready(parse_ws, write_ws) { return completion; }
    if !goose_wire_model::capabilities(source).self_describing || !goose_wire_model::capabilities(target).self_describing ||
       source == goose_wire_model::Format.Model || target == goose_wire_model::Format.Model {
        goose_wire_workspace::fail(parse_ws, goose_wire_error::Category.UnsupportedCapability, 0, "transcode_wire requires self-describing wire formats");
        return completion;
    }
    if !parse(input, source, document, parse_ws, options) { return completion; }
    completion.input_consumed = input.len as u64;
    let start = out.len;
    // Binary writers normalize observed widths/length forms. Cross-format
    // emission may erase scalar and container distinctions even when numeric
    // values compare equal. Only ordinary JSON-to-JSON is proven here.
    if source == goose_wire_model::Format.JSON && target == source &&
       options.json.style != goose_wire_json::Style.JCS && !options.json.decimal_binary64 {
        completion.fidelity = goose_wire_model::Fidelity.ExactSourceValue;
    }
    if source == target || target == goose_wire_model::Format.JSON {
        completion.success = write(document, target, out, write_ws, options);
    } else {
        var projected = goose_wire_tape::DocumentOwner {};
        let projected_ok, transformed = project(document, projected, target, write_ws, options);
        if projected_ok { completion.success = write(projected, target, out, write_ws, options); }
        if !completion.success && write_ws.error.has_token { token_error(document, write_ws.error.token, write_ws); }
        if !goose_wire_tape::reset(projected, write_ws) { completion.success = false; }
    }
    completion.bytes_written = (out.len - start) as u64;
    if !completion.success { out.resize(start, 0); completion.bytes_written = 0; }
    return completion;
}

// The selected Decode retains its concrete application type through Encode;
// no dynamic normalization tree or inferred ModelTape annotation intervenes.
// See design §20 and https://docs.rs/serde-transcode/latest/serde_transcode/.
// Arbitrary typed mappings/custom adapters are not proven injective, so success
// is conservatively Transformed rather than an unsupported ExactModel promise.
fn transcode_typed<Outcome, Decode, Encode>(input: const u8[:], source: goose_wire_model::Format,
        target: goose_wire_model::Format, graph: goose_wire_descriptor::DescriptorGraph&, root_type: u32,
        parse_ws: goose_wire_workspace::DecodeWorkspace&, decode_ws: goose_wire_workspace::DecodeWorkspace&,
        write_ws: goose_wire_workspace::DecodeWorkspace&, out: u8[>..<]&,
        options: goose_wire_api::Options = goose_wire_api::Options {}) -> Completion {
    var completion = Completion {};
    completion.buffering.typed_value = true;
    completion.buffering.output_capacity = write_ws.limits.output_bytes;
    if write_ws.identity == parse_ws.identity || write_ws.identity == decode_ws.identity ||
       write_ws.state != goose_wire_model::State.Ready {
        goose_wire_workspace::fail(write_ws, goose_wire_error::Category.APIState, 0, "typed transcoding requires a distinct ready output workspace");
        return completion;
    }
    let decoded = goose_wire_api::decode_exact<Outcome>(input, source, graph, root_type,
        parse_ws, decode_ws, options, Decode);
    match decoded {
        Value value => {
            completion.input_consumed = input.len as u64;
            let encoded = goose_wire_api::encode_append(value.value, target, out, write_ws, write_ws.limits, options, Encode);
            completion.success = encoded.success;
            completion.bytes_written = encoded.bytes_written;
        },
        Error => {},
    }
    return completion;
}

// Native feed events drive ordinary JSON and noncanonical indefinite CBOR
// before source-root completion. Retain only the open path, current scalar
// and keys of open maps on input, and a single event plus depth on output.
// Canonical/definite output and synchronous typed hooks explicitly capture a
// complete root. No emitted prefix is a successful message before Complete.
// See design §§18,20 and https://docs.rs/serde-transcode/latest/serde_transcode/.
enum BufferingScope { FullRoot, ScalarAndDepth, ScalarDepthAndKeys }
struct Buffering {
    input: BufferingScope = BufferingScope.FullRoot,
    output: BufferingScope = BufferingScope.FullRoot,
    transport_capacity: u64 = 4096,
    output_capacity: u64 = 0,
    // Typed codecs may retain their complete application result during Encode.
    typed_value: bool = false
}
enum StreamStatus { NeedInput, NeedOutput, Complete, Error }
enum Phase { Ready, Reading, Draining, Complete, Failed, Cancelled }
struct StreamCompletion {
    success: bool = false,
    fidelity: goose_wire_model::Fidelity = goose_wire_model::Fidelity.Transformed,
    input_consumed: u64 = 0,
    fetched_bytes: u64 = 0,
    committed_root_end: u64 = 0,
    bytes_written: u64 = 0,
    buffering: Buffering = Buffering {},
    error: goose_wire_error::Error = goose_wire_error::Error {}
}
root struct Stream<P> {
    parser: P&,
    document: goose_wire_tape::DocumentOwner&,
    reader: goose_wire_source::PullState&,
    pending: u8[>..<] = [],
    drain: goose_wire_stream::DrainState = goose_wire_stream::DrainState {},
    event_frames: goose_wire_transcode_events::Frame[>..<] = [],
    event_cursor: u32 = 0,
    event_token: u32 = 0,
    event_ordinal: u64 = 0,
    event_mode: bool = false,
    classified_bytes: u64 = 0,
    sink_finalized: bool = false,
    phase: Phase = Phase.Ready,
    target: goose_wire_model::Format = goose_wire_model::Format.Model,
    selected_target: goose_wire_model::Format = goose_wire_model::Format.Model,
    options: Options = Options {},
    selected_options: Options = Options {},
    typed_options: goose_wire_api::Options = goose_wire_api::Options {},
    selected_typed_options: goose_wire_api::Options = goose_wire_api::Options {},
    result: StreamCompletion = StreamCompletion {},
    typed: bool = false,
    sink_id: u64 = 0,
    sink_epoch: u64 = 0,
    write_id: u64 = 0,
    write_generation: u64 = 0,
    write_options: u64 = 0,
    write_limits: goose_wire_model::Limits = goose_wire_model::Limits {},
    write_name_profile: goose_wire_model::DynamicNameProfile = goose_wire_model::DynamicNameProfile.HostSecret,
    write_name_binding: u64 = 0,
    output_capacity: u64 = 0,
    codec_id: u64 = 0,
    codec_generation: u64 = 0,
    codec_options: u64 = 0,
    codec_limits: goose_wire_model::Limits = goose_wire_model::Limits {},
    codec_name_profile: goose_wire_model::DynamicNameProfile = goose_wire_model::DynamicNameProfile.HostSecret,
    codec_name_binding: u64 = 0,
    reserved_bytes: u64 = 0
}
fn stream_error<P>(operation: Stream<P>&, error: const goose_wire_error::Error&) -> StreamStatus {
    // A fixed owned diagnostic outlives parser/tape/workspace reset.
    if operation.result.error.category == goose_wire_error::Category.None { operation.result.error = error; }
    operation.result.success = false;
    operation.phase = if operation.result.error.category == goose_wire_error::Category.Cancelled { Phase.Cancelled } else { Phase.Failed };
    operation.result.bytes_written = operation.drain.bytes_written;
    return StreamStatus.Error;
}
fn begin_stream<P, S, K>(operation: Stream<P>&, source: goose_wire_source::SourceLease<S>&,
        sink: goose_wire_stream::SinkLease<K>&, parse_ws: goose_wire_workspace::DecodeWorkspace&,
        write_ws: goose_wire_workspace::DecodeWorkspace&, target: goose_wire_model::Format,
        output_capacity: u64, options: Options = Options {}, typed: bool = false) -> bool {
    if operation.phase != Phase.Ready || !sink.active || sink.identity == 0 ||
       parse_ws.identity == write_ws.identity || write_ws.state != goose_wire_model::State.Ready ||
       target == goose_wire_model::Format.Model || (!typed &&
       (parse_ws.format == goose_wire_model::Format.Postcard || target == goose_wire_model::Format.Postcard)) {
        return goose_wire_workspace::fail(write_ws, goose_wire_error::Category.APIState, 0, "stream requires a ready bridge, distinct output workspace and explicit typed Postcard codec");
    }
    if !goose_wire_name_index::bind(write_ws) { return false; }
    if !goose_wire_source::bind(operation.reader, operation.parser, source, operation.document, parse_ws) { return false; }
    operation.target = target;
    operation.selected_target = target;
    operation.options = options;
    operation.selected_options = options;
    operation.typed = typed;
    operation.sink_id = sink.identity;
    operation.sink_epoch = sink.epoch;
    operation.write_id = write_ws.identity;
    operation.write_generation = write_ws.generation;
    operation.write_options = write_ws.options_id;
    operation.write_limits = write_ws.limits;
    operation.write_name_profile = write_ws.name_profile;
    operation.write_name_binding = write_ws.name_binding;
    operation.output_capacity = output_capacity;
    operation.result = StreamCompletion { buffering: Buffering {
        output_capacity: output_capacity, typed_value: typed
    } };
    operation.phase = Phase.Reading;
    return true;
}
fn begin_wire_stream<P, S, K>(operation: Stream<P>&, source: goose_wire_source::SourceLease<S>&,
        sink: goose_wire_stream::SinkLease<K>&, parse_ws: goose_wire_workspace::DecodeWorkspace&,
        write_ws: goose_wire_workspace::DecodeWorkspace&, target: goose_wire_model::Format,
        output_capacity: u64, options: Options = Options {}) -> bool {
    if !goose_wire_model::capabilities(parse_ws.format).self_describing ||
       !goose_wire_model::capabilities(target).self_describing || parse_ws.format == goose_wire_model::Format.Model ||
       target == goose_wire_model::Format.Model {
        return goose_wire_workspace::fail(write_ws, goose_wire_error::Category.UnsupportedCapability, 0, "wire stream requires self-describing wire formats");
    }
    if !begin_stream(operation, source, sink, parse_ws, write_ws, target, output_capacity, options) { return false; }
    operation.event_mode = (target == goose_wire_model::Format.JSON && options.json.style != goose_wire_json::Style.JCS) ||
        (target == goose_wire_model::Format.CBOR && options.cbor.indefinite && !options.cbor.deterministic);
    if operation.event_mode {
        const if !same<P, goose_wire_source::PostcardInput> { operation.parser.event_source = source.identity; }
        operation.result.buffering.input = BufferingScope.ScalarDepthAndKeys;
        operation.result.buffering.output = BufferingScope.ScalarAndDepth;
        if !goose_wire_workspace::begin(write_ws, target, write_ws.limits, write_ws.options_id) ||
           !goose_wire_stream::bind(operation.drain, write_ws) {
            stream_error(operation, write_ws.error);
            return false;
        }
        operation.write_options = write_ws.options_id;
    }
    return true;
}
fn begin_typed_stream<P, S, K>(operation: Stream<P>&, source: goose_wire_source::SourceLease<S>&,
        sink: goose_wire_stream::SinkLease<K>&, parse_ws: goose_wire_workspace::DecodeWorkspace&,
        codec_ws: goose_wire_workspace::DecodeWorkspace&, write_ws: goose_wire_workspace::DecodeWorkspace&,
        target: goose_wire_model::Format, output_capacity: u64,
        options: goose_wire_api::Options = goose_wire_api::Options {}) -> bool {
    if codec_ws.identity == parse_ws.identity || codec_ws.identity == write_ws.identity ||
       codec_ws.state != goose_wire_model::State.Ready {
        return goose_wire_workspace::fail(codec_ws, goose_wire_error::Category.APIState, 0, "typed stream requires a distinct ready codec workspace");
    }
    if !goose_wire_name_index::bind(codec_ws) { return false; }
    if !begin_stream(operation, source, sink, parse_ws, write_ws, target, output_capacity, Options {}, true) { return false; }
    operation.typed_options = options;
    operation.selected_typed_options = options;
    operation.codec_id = codec_ws.identity;
    operation.codec_generation = codec_ws.generation;
    operation.codec_limits = codec_ws.limits;
    operation.codec_options = codec_ws.options_id;
    operation.codec_name_profile = codec_ws.name_profile;
    operation.codec_name_binding = codec_ws.name_binding;
    return true;
}
fn stream_matches<P, S, K>(operation: Stream<P>&, source: goose_wire_source::SourceLease<S>&,
        sink: goose_wire_stream::SinkLease<K>&, parse_ws: goose_wire_workspace::DecodeWorkspace&,
        write_ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    const if !same<P, goose_wire_source::PostcardInput> {
        if operation.parser.event_source != (if operation.event_mode { source.identity } else { 0 }) { return false; }
    }
    return goose_wire_source::matches(operation.reader, source, operation.document, parse_ws) &&
        operation.target == operation.selected_target && operation.options == operation.selected_options &&
        operation.typed_options == operation.selected_typed_options &&
        operation.result.buffering.output_capacity == operation.output_capacity &&
        sink.active && sink.identity == operation.sink_id && sink.epoch == operation.sink_epoch &&
        write_ws.identity == operation.write_id && write_ws.generation == operation.write_generation &&
        write_ws.limits == operation.write_limits && write_ws.options_id == operation.write_options &&
        write_ws.name_profile == operation.write_name_profile && write_ws.name_binding == operation.write_name_binding &&
        !write_ws.output_polling;
}
fn stream_input<P, S, K, Read>(operation: Stream<P>&, source: goose_wire_source::SourceLease<S>&,
        sink: goose_wire_stream::SinkLease<K>&, parse_ws: goose_wire_workspace::DecodeWorkspace&,
        write_ws: goose_wire_workspace::DecodeWorkspace&) -> StreamStatus {
    if !stream_matches(operation, source, sink, parse_ws, write_ws) {
        goose_wire_workspace::fail(write_ws, goose_wire_error::Category.APIState, operation.result.bytes_written, "transcode continuation owners or options changed");
        return stream_error(operation, write_ws.error);
    }
    if operation.phase == Phase.Complete { return StreamStatus.Complete; }
    if operation.phase == Phase.Failed || operation.phase == Phase.Cancelled { return StreamStatus.Error; }
    if operation.phase == Phase.Reading {
        let status = goose_wire_source::poll(operation.reader, operation.parser, source, operation.document, parse_ws, Read);
        operation.result.input_consumed = operation.reader.consumed;
        operation.result.fetched_bytes = source.fetched_bytes;
        operation.result.committed_root_end = operation.reader.committed_root_end;
        if status == goose_wire_source::Status.Error { return stream_error(operation, parse_ws.error); }
        if !stream_matches(operation, source, sink, parse_ws, write_ws) {
            goose_wire_workspace::fail(write_ws, goose_wire_error::Category.APIState, operation.result.bytes_written, "transcode owners or options changed during source poll");
            return stream_error(operation, write_ws.error);
        }
        if status == goose_wire_source::Status.NeedInput { return StreamStatus.NeedInput; }
    }
    return StreamStatus.NeedOutput;
}
// Reserve the caller-selected spool ceiling BEFORE native writers can grow it.
// This is an admission reservation, not a claim of physically retained bytes.
// Native writers are synchronous; their complete spool is then immutable.
fn reserve_output<P>(operation: Stream<P>&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let capacity = min(operation.result.buffering.output_capacity, operation.write_limits.output_bytes);
    if !goose_wire_workspace::reserve_result(ws, capacity, 0) { return false; }
    operation.reserved_bytes = capacity;
    ws.limits.output_bytes = capacity;
    return true;
}
fn output_ready<P>(operation: Stream<P>&, ws: goose_wire_workspace::DecodeWorkspace&, success: bool) -> bool {
    ws.limits = operation.write_limits;
    operation.write_options = ws.options_id;
    if !success { return false; }
    let length = operation.pending.len as u64;
    if length > operation.reserved_bytes {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "codec exceeded its admitted output spool");
    }
    if !goose_wire_workspace::release_result(ws, operation.reserved_bytes - length, 0) { return false; }
    operation.reserved_bytes = length;
    if !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.ByteSpool, length, true, 0) { return false; }
    operation.classified_bytes = length;
    if !goose_wire_stream::bind(operation.drain, ws) { return false; }
    operation.phase = Phase.Draining;
    return true;
}
fn stream_output<P, S, K, Write>(operation: Stream<P>&, source: goose_wire_source::SourceLease<S>&,
        sink: goose_wire_stream::SinkLease<K>&, parse_ws: goose_wire_workspace::DecodeWorkspace&,
        ws: goose_wire_workspace::DecodeWorkspace&) -> StreamStatus {
    if !stream_matches(operation, source, sink, parse_ws, ws) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, operation.result.bytes_written, "transcode owners or options changed during codec");
        return stream_error(operation, ws.error);
    }
    let status = goose_wire_stream::poll(operation.drain, operation.pending, true, ws, sink, Write);
    operation.result.bytes_written = operation.drain.bytes_written;
    if status == goose_wire_stream::DrainStatus.Error { return stream_error(operation, ws.error); }
    if !stream_matches(operation, source, sink, parse_ws, ws) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, operation.result.bytes_written, "transcode owners or options changed during sink poll");
        return stream_error(operation, ws.error);
    }
    if status == goose_wire_stream::DrainStatus.NeedOutput { return StreamStatus.NeedOutput; }
    operation.result.success = true;
    operation.phase = Phase.Complete;
    return StreamStatus.Complete;
}
// Diagnostic context is captured from the event cursor while its source tape
// is still alive. Source transport/parser errors already own their paths.
fn event_error_path<P>(operation: Stream<P>&, ws: goose_wire_workspace::DecodeWorkspace&,
                      index: u32, source_location: bool) {
    if ws.error.category == goose_wire_error::Category.None { return; }
    ws.error.has_token = operation.event_ordinal <= 0xFFFFFFFF;
    if ws.error.has_token { ws.error.token = operation.event_ordinal as u32; }
    if source_location && index < operation.document.spans.len as u32 {
        ws.error.offset = operation.reader.start + operation.document.spans[index].start;
    }
    if ws.error.path.len != 0 { return; }
    for frame, at in operation.event_frames {
        if frame.source == index || ws.error.path.len == 128 { break; }
        let current = source_location && at == operation.event_frames.len - 1 && index == operation.event_cursor;
        let child = if current || frame.children == 0 { frame.children } else { frame.children - 1 };
        if frame.kind == goose_wire_model::SEQUENCE {
            ws.error.path.push(goose_wire_error::Segment { goose_wire_error::SegmentKind.Index, child });
        } else if frame.kind == goose_wire_model::MAP {
            var segment = goose_wire_error::Segment { goose_wire_error::SegmentKind.Key, child / 2 };
            if child % 2 != 0 && frame.key < operation.document.tokens.len as u32 {
                let key = operation.document.tokens[frame.key];
                if key.kind == goose_wire_model::TEXT {
                    segment.kind = goose_wire_error::SegmentKind.Field;
                    goose_wire_error::set_excerpt(segment, operation.document.bytes[(key.a as i64)..((key.a + key.b) as i64)]);
                }
                else { goose_wire_error::describe_key(segment, key); }
            }
            ws.error.path.push(segment);
        }
    }
}
fn event_reserve<P>(operation: Stream<P>&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if ws.accounting.output_bytes > ws.limits.output_bytes {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "event output budget exhausted");
    }
    let capacity = min(operation.output_capacity, ws.limits.output_bytes - ws.accounting.output_bytes);
    if !goose_wire_workspace::reserve_result(ws, capacity, 0) { return false; }
    operation.reserved_bytes = capacity;
    // JSON's existing scalar emitters admit every append against this chunk
    // ceiling. CBOR's scratch emitters additionally use cbor_size below.
    ws.limits.output_bytes = ws.accounting.output_bytes + capacity;
    return true;
}
fn event_ready<P>(operation: Stream<P>&, ws: goose_wire_workspace::DecodeWorkspace&, success: bool) -> bool {
    ws.limits = operation.write_limits;
    let length = operation.pending.len as u64;
    if length != 0 {
        if !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.ByteSpool, length, true, 0) { return false; }
        operation.classified_bytes = length;
    }
    if !success { return false; }
    if length > operation.reserved_bytes {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "event exceeded its admitted chunk");
    }
    if !goose_wire_workspace::release_result(ws, operation.reserved_bytes - length, 0) { return false; }
    operation.reserved_bytes = length;
    operation.phase = Phase.Draining;
    return true;
}
fn event_value<P>(operation: Stream<P>&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let index = operation.event_cursor;
    operation.event_token = index;
    var token = operation.document.tokens[index];
    let byte_array = operation.target == goose_wire_model::Format.JSON && token.kind == goose_wire_model::BYTES;
    if (operation.event_frames.len != 0 &&
        !goose_wire_transcode_events::admit_child(operation.event_frames[operation.event_frames.len - 1], ws)) ||
       ((token.kind == goose_wire_model::TEXT || (operation.target == goose_wire_model::Format.CBOR && token.kind == goose_wire_model::BYTES)) &&
        !goose_wire_workspace::admit_extent(ws, 0, token.b, ws.limits.string_bytes, 0, "event string limit exceeded")) ||
       (byte_array && !goose_wire_workspace::admit_extent(ws, 0, token.b, ws.limits.elements, 0, "JSON byte array element limit exceeded")) ||
       (operation.target == goose_wire_model::Format.JSON && token.kind == goose_wire_model::DECIMAL &&
        !goose_wire_number::admit_bytes(0, token.b, ws, 0)) {
        event_error_path(operation, ws, index, true);
        return false;
    }
    let bytes = if goose_wire_tape::text_kind(token.kind) {
        operation.document.bytes[(token.a as i64)..((token.a + token.b) as i64)]
    } else { operation.document.bytes[..0] };
    if token.kind == goose_wire_model::DECIMAL && operation.target == goose_wire_model::Format.CBOR {
        let projected, success, lossy = decimal_token(bytes, operation.target, operation.options, ws);
        if !success { event_error_path(operation, ws, index, true); return false; }
        token = projected;
    }
    let compound = goose_wire_model::compound(token.kind);
    let bignum = operation.target == goose_wire_model::Format.CBOR && goose_wire_cbor::needs_bignum(token);
    if (compound || byte_array || bignum) &&
       !goose_wire_workspace::output_depth(ws, operation.event_frames.len as u64, 1) {
        event_error_path(operation, ws, index, true);
        return false;
    }
    if !event_reserve(operation, ws) { event_error_path(operation, ws, index, true); return false; }
    let saved = goose_wire_workspace::mark(ws);
    var success = true;
    if operation.target == goose_wire_model::Format.JSON {
        if operation.event_frames.len != 0 {
            let parent = operation.event_frames[operation.event_frames.len - 1];
            success = goose_wire_transcode_events::json_prefix(parent, token, operation.pending, ws,
                operation.options.json, operation.event_frames.len as u64);
        }
        if success {
            if token.kind == goose_wire_model::SEQUENCE || token.kind == goose_wire_model::MAP {
                success = goose_wire_json::emit_byte(operation.pending, if token.kind == goose_wire_model::SEQUENCE { '[' } else { '{' }, ws);
            } else {
                success = goose_wire_transcode_events::json_scalar(token, bytes, operation.pending, ws,
                    operation.options.json, operation.event_frames.len as u64);
            }
        }
    } else {
        let length, supported = goose_wire_transcode_events::cbor_size(token, bytes.len as u64);
        if !supported {
            success = goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "source kind requires an explicit CBOR representation adapter");
        } else if !goose_wire_model::within(ws.accounting.output_bytes, length, ws.limits.output_bytes) {
            success = goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "CBOR event chunk or output budget exceeded");
        } else {
            success = goose_wire_transcode_events::cbor_token(token, bytes, operation.pending, ws);
            if success { ws.accounting.output_bytes += length; }
        }
    }
    // Native CBOR primitives reserve temporary scratch for their emitted bytes;
    // the pending chunk has its own result reservation and survives this mark.
    if !goose_wire_workspace::restore(ws, saved) { success = false; }
    if success && compound && !goose_wire_workspace::reserve(ws, storage_size(goose_wire_transcode_events::Frame { 0, 0 }), 0) { success = false; }
    if success {
        if operation.event_frames.len != 0 {
            let at = operation.event_frames.len - 1;
            if operation.event_frames[at].kind == goose_wire_model::MAP && operation.event_frames[at].children % 2 == 0 {
                operation.event_frames[at].key = index;
            }
            operation.event_frames[at].children++;
        }
        if compound {
            let in_key = operation.event_frames.len != 0 &&
                goose_wire_transcode_events::retain_child(operation.event_frames[operation.event_frames.len - 1]);
            operation.event_frames.push(goose_wire_transcode_events::Frame {
                source: index, kind: token.kind, byte_start: operation.document.bytes.len,
                in_key: in_key, ordinal: operation.event_ordinal
            });
            ws.accounting.max_depth = max(ws.accounting.max_depth, operation.event_frames.len as u32);
        }
        operation.event_cursor++;
    } else { event_error_path(operation, ws, index, true); }
    return event_ready(operation, ws, success);
}
fn event_close<P>(operation: Stream<P>&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let at = operation.event_frames.len - 1;
    let frame = operation.event_frames[at];
    operation.event_token = frame.source;
    operation.event_ordinal = frame.ordinal;
    if !event_reserve(operation, ws) { event_error_path(operation, ws, frame.source, true); return false; }
    let saved = goose_wire_workspace::mark(ws);
    var success = true;
    if operation.target == goose_wire_model::Format.JSON {
        if frame.children != 0 {
            success = goose_wire_json::newline(operation.pending, ws, operation.options.json, at as u64);
        }
        if success { success = goose_wire_json::emit_byte(operation.pending, if frame.kind == goose_wire_model::SEQUENCE { ']' } else { '}' }, ws); }
    } else if frame.kind != goose_wire_model::TAG {
        if !goose_wire_model::within(ws.accounting.output_bytes, 1, ws.limits.output_bytes) {
            success = goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "CBOR event output budget exceeded");
        } else {
            success = goose_wire_cbor::emit_byte(operation.pending, ws, 0xFF);
            if success { ws.accounting.output_bytes++; }
        }
    }
    if !goose_wire_workspace::restore(ws, saved) { success = false; }
    if success {
        operation.event_frames.resize(at, goose_wire_transcode_events::Frame { 0, 0 });
        if !goose_wire_workspace::release_scratch(ws, storage_size(frame), 0) { success = false; }
    } else { event_error_path(operation, ws, frame.source, true); }
    return event_ready(operation, ws, success);
}
// poll_step admits at most one byte, hence at most one new token before the
// next sink operation. Reclaim its entire tail as soon as the sink owns a
// pending copy. Native frame counts and input/work ledgers never rewind.
fn reclaim_event<P>(operation: Stream<P>&, ws: goose_wire_workspace::DecodeWorkspace&, byte_start: i64) -> bool {
    var keep = operation.event_token;
    if operation.event_frames.len != 0 {
        let parent = operation.event_frames[operation.event_frames.len - 1];
        if goose_wire_transcode_events::retain_child(parent) { return true; }
        if parent.kind == goose_wire_model::MAP && operation.document.format != goose_wire_model::Format.JSON {
            // Native key comparison walks alternating key/value intervals.
            // Project away each irrelevant value without retaining its bytes.
            operation.document.tokens[keep] = goose_wire_model::Token { kind: goose_wire_model::NULL, next: keep + 1 };
            keep++;
        }
    }
    operation.event_cursor = keep;
    return goose_wire_tape::truncate(operation.document, ws, keep, byte_start, 0);
}
fn poll_events<P, S, K, Read, Write>(operation: Stream<P>&, source: goose_wire_source::SourceLease<S>&,
        sink: goose_wire_stream::SinkLease<K>&, parse_ws: goose_wire_workspace::DecodeWorkspace&,
        ws: goose_wire_workspace::DecodeWorkspace&) -> StreamStatus {
    if !stream_matches(operation, source, sink, parse_ws, ws) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, operation.result.bytes_written, "event transcode continuation changed");
        return stream_error(operation, ws.error);
    }
    if operation.phase == Phase.Complete { return StreamStatus.Complete; }
    if operation.phase == Phase.Failed || operation.phase == Phase.Cancelled { return StreamStatus.Error; }
    loop {
        if operation.phase == Phase.Draining {
            let final = operation.reader.state == goose_wire_model::State.Complete &&
                operation.event_cursor == operation.document.tokens.len as u32 && operation.event_frames.len == 0;
            let status = goose_wire_stream::poll(operation.drain, operation.pending, final, ws, sink, Write);
            operation.result.bytes_written = operation.drain.bytes_written;
            if status == goose_wire_stream::DrainStatus.Error {
                event_error_path(operation, ws, operation.event_token, false);
                return stream_error(operation, ws.error);
            }
            if !stream_matches(operation, source, sink, parse_ws, ws) {
                goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, operation.result.bytes_written, "event sink changed its continuation");
                return stream_error(operation, ws.error);
            }
            if status == goose_wire_stream::DrainStatus.NeedOutput { return StreamStatus.NeedOutput; }
            if !goose_wire_workspace::release_component(ws, goose_wire_model::MemoryComponent.ByteSpool, operation.classified_bytes, true, 0) ||
               !goose_wire_workspace::release_result(ws, operation.reserved_bytes, 0) { return stream_error(operation, ws.error); }
            operation.classified_bytes = 0;
            operation.reserved_bytes = 0;
            operation.pending.resize(0, 0);
            operation.drain.position = 0;
            operation.drain.length = 0;
            if final {
                operation.result.success = true;
                operation.phase = Phase.Complete;
                if operation.document.format == goose_wire_model::Format.JSON && operation.target == goose_wire_model::Format.JSON &&
                   !operation.options.json.decimal_binary64 {
                    operation.result.fidelity = goose_wire_model::Fidelity.ExactSourceValue;
                }
                return StreamStatus.Complete;
            }
            operation.phase = Phase.Reading;
        }
        // The last scalar and several definite-length ancestors can all
        // finish on the same byte. Consume the scalar before closing frames.
        if operation.event_cursor < operation.document.tokens.len as u32 {
            let token = operation.document.tokens[operation.event_cursor];
            let byte_start = if goose_wire_tape::text_kind(token.kind) { token.a as i64 } else { operation.document.bytes.len };
            operation.event_ordinal = parse_ws.accounting.wire_tokens - 1;
            if !event_value(operation, ws) { return stream_error(operation, ws.error); }
            if !goose_wire_model::compound(token.kind) && !reclaim_event(operation, parse_ws, byte_start) {
                return stream_error(operation, parse_ws.error);
            }
            continue;
        }
        if operation.event_frames.len > parse_ws.frames.len {
            let frame = operation.event_frames[operation.event_frames.len - 1];
            if !goose_wire_transcode_events::check_keys(frame, operation.document, parse_ws) {
                goose_wire_source::failed(operation.reader, source, operation.document, parse_ws);
                goose_wire_source::terminal(operation.parser, parse_ws);
                return stream_error(operation, parse_ws.error);
            }
            if !event_close(operation, ws) { return stream_error(operation, ws.error); }
            if !reclaim_event(operation, parse_ws, frame.byte_start) { return stream_error(operation, parse_ws.error); }
            continue;
        }
        if operation.reader.state == goose_wire_model::State.Complete {
            if operation.event_frames.len != 0 {
                goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, operation.reader.consumed, "completed native root left an event container open");
                return stream_error(operation, ws.error);
            }
            operation.phase = Phase.Draining;
            continue;
        }
        let before = operation.reader.consumed;
        let status = goose_wire_source::poll_step(operation.reader, operation.parser, source, operation.document, parse_ws, 1, Read);
        operation.result.input_consumed = operation.reader.consumed;
        operation.result.fetched_bytes = source.fetched_bytes;
        operation.result.committed_root_end = operation.reader.committed_root_end;
        if status == goose_wire_source::Status.Error { return stream_error(operation, parse_ws.error); }
        if !stream_matches(operation, source, sink, parse_ws, ws) {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, operation.result.bytes_written, "event source changed its continuation");
            return stream_error(operation, ws.error);
        }
        if status == goose_wire_source::Status.NeedInput && before == operation.reader.consumed { return StreamStatus.NeedInput; }
    }
}
fn poll_wire<P, S, K, Read, Write>(operation: Stream<P>&, source: goose_wire_source::SourceLease<S>&,
        sink: goose_wire_stream::SinkLease<K>&, parse_ws: goose_wire_workspace::DecodeWorkspace&,
        write_ws: goose_wire_workspace::DecodeWorkspace&) -> StreamStatus {
    if operation.typed {
        goose_wire_workspace::fail(write_ws, goose_wire_error::Category.APIState, 0, "typed bridge requires poll_typed");
        return stream_error(operation, write_ws.error);
    }
    if operation.event_mode { return poll_events(operation, source, sink, parse_ws, write_ws, Read, Write); }
    let input = stream_input(operation, source, sink, parse_ws, write_ws, Read);
    if input != StreamStatus.NeedOutput { return input; }
    if operation.phase == Phase.Reading {
        if !reserve_output(operation, write_ws) { return stream_error(operation, write_ws.error); }
        var success = false;
        if operation.document.format == operation.target || operation.target == goose_wire_model::Format.JSON {
            success = write(operation.document, operation.target, operation.pending, write_ws, operation.options);
        } else {
            var projected = goose_wire_tape::DocumentOwner {};
            let projected_ok, transformed = project(operation.document, projected, operation.target, write_ws, operation.options);
            if projected_ok { success = write(projected, operation.target, operation.pending, write_ws, operation.options); }
            if !success && write_ws.error.has_token { token_error(operation.document, write_ws.error.token, write_ws); }
            if !goose_wire_tape::reset(projected, write_ws) { success = false; }
        }
        if !output_ready(operation, write_ws, success) { return stream_error(operation, write_ws.error); }
        if operation.document.format == goose_wire_model::Format.JSON && operation.target == goose_wire_model::Format.JSON &&
           operation.options.json.style != goose_wire_json::Style.JCS && !operation.options.json.decimal_binary64 {
            operation.result.fidelity = goose_wire_model::Fidelity.ExactSourceValue;
        }
    }
    return stream_output(operation, source, sink, parse_ws, write_ws, Write);
}
fn poll_typed<Outcome, P, S, K, Read, Decode, Encode, Write>(operation: Stream<P>&,
        source: goose_wire_source::SourceLease<S>&, sink: goose_wire_stream::SinkLease<K>&,
        parse_ws: goose_wire_workspace::DecodeWorkspace&, codec_ws: goose_wire_workspace::DecodeWorkspace&,
        write_ws: goose_wire_workspace::DecodeWorkspace&) -> StreamStatus {
    if !operation.typed || codec_ws.identity != operation.codec_id ||
       codec_ws.generation != operation.codec_generation || codec_ws.limits != operation.codec_limits ||
       codec_ws.options_id != operation.codec_options ||
       codec_ws.name_profile != operation.codec_name_profile || codec_ws.name_binding != operation.codec_name_binding {
        goose_wire_workspace::fail(write_ws, goose_wire_error::Category.APIState, 0, "typed bridge codec workspace changed");
        return stream_error(operation, write_ws.error);
    }
    let input = stream_input(operation, source, sink, parse_ws, write_ws, Read);
    if input != StreamStatus.NeedOutput { return input; }
    if operation.phase == Phase.Reading {
        if !goose_wire_workspace::test_failure(codec_ws, goose_wire_model::TestFailurePoint.Conversion, operation.reader.consumed) {
            return stream_error(operation, codec_ws.error);
        }
        let decoded = Decode(goose_wire_tape::root(operation.document), codec_ws);
        operation.codec_options = codec_ws.options_id;
        match decoded {
            Error failure => {
                if failure.error.category == goose_wire_error::Category.None {
                    goose_wire_workspace::fail(codec_ws, goose_wire_error::Category.APIState, operation.reader.consumed, "typed decoder failed without a diagnostic");
                    return stream_error(operation, codec_ws.error);
                }
                codec_ws.error = copy(failure.error);
                codec_ws.state = if failure.error.category == goose_wire_error::Category.Cancelled { goose_wire_model::State.Cancelled } else { goose_wire_model::State.Failed };
                return stream_error(operation, failure.error);
            },
            Value value => {
                if codec_ws.state != goose_wire_model::State.Complete || codec_ws.error.category != goose_wire_error::Category.None ||
                   codec_ws.limits != operation.codec_limits ||
                   codec_ws.name_profile != operation.codec_name_profile || codec_ws.name_binding != operation.codec_name_binding {
                    goose_wire_workspace::fail(codec_ws, goose_wire_error::Category.APIState, 0, "typed decoder did not complete its root");
                    return stream_error(operation, codec_ws.error);
                }
                if !stream_matches(operation, source, sink, parse_ws, write_ws) {
                    goose_wire_workspace::fail(write_ws, goose_wire_error::Category.APIState, 0, "transcode owners or options changed during decode");
                    return stream_error(operation, write_ws.error);
                }
                if !reserve_output(operation, write_ws) { return stream_error(operation, write_ws.error); }
                let encoded = goose_wire_api::to_bytes(value.value, operation.target, write_ws,
                    write_ws.limits, operation.typed_options, Encode);
                var success = false;
                match encoded {
                    Value bytes => {
                        let length = bytes.value.len as u64;
                        if length > operation.reserved_bytes {
                            goose_wire_workspace::fail(write_ws, goose_wire_error::Category.APIState, 0, "codec exceeded its admitted output spool");
                        } else if goose_wire_workspace::work(write_ws, length, 0) {
                            operation.pending.append(bytes.value);
                            success = true;
                        }
                        // Drop the backend's temporary result reservation;
                        // the separately admitted pending spool survives.
                        if !goose_wire_workspace::release_result(write_ws, length, 0) { success = false; }
                    },
                    Error failure => {
                        write_ws.error = copy(failure.error);
                        write_ws.state = if failure.error.category == goose_wire_error::Category.Cancelled {
                            goose_wire_model::State.Cancelled
                        } else { goose_wire_model::State.Failed };
                    },
                }
                if !output_ready(operation, write_ws, success) { return stream_error(operation, write_ws.error); }
            },
        }
    }
    return stream_output(operation, source, sink, parse_ws, write_ws, Write);
}
// Hash/sign sinks may update from a prefix, but their finalizer is gated on the
// completed native source AND drain. A syntactically complete emitted prefix
// followed by invalid/truncated/trailing input never publishes a digest.
fn complete_sink<P, S, K, Finish>(operation: Stream<P>&, source: goose_wire_source::SourceLease<S>&,
        sink: goose_wire_stream::SinkLease<K>&, parse_ws: goose_wire_workspace::DecodeWorkspace&,
        write_ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !stream_matches(operation, source, sink, parse_ws, write_ws) ||
       operation.phase != Phase.Complete || !operation.result.success || operation.sink_finalized ||
       operation.reader.state != goose_wire_model::State.Complete || operation.drain.state != goose_wire_model::State.Complete ||
       parse_ws.state != goose_wire_model::State.Complete || parse_ws.error.category != goose_wire_error::Category.None ||
       write_ws.state != goose_wire_model::State.Complete || write_ws.error.category != goose_wire_error::Category.None {
        goose_wire_workspace::fail(write_ws, goose_wire_error::Category.APIState, operation.result.bytes_written,
            "digest/sign completion requires a successful unfinalized matching transcode");
        stream_error(operation, write_ws.error);
        return false;
    }
    operation.sink_finalized = true;
    write_ws.output_polling = true;
    let success = Finish(sink.state);
    write_ws.output_polling = false;
    if !success || !stream_matches(operation, source, sink, parse_ws, write_ws) ||
       write_ws.state != goose_wire_model::State.Complete || write_ws.error.category != goose_wire_error::Category.None {
        goose_wire_workspace::fail(write_ws, goose_wire_error::Category.Conversion, operation.result.bytes_written,
            "transcode sink finalization failed or changed its continuation");
        stream_error(operation, write_ws.error);
        return false;
    }
    return true;
}
fn cancel<P, S, K>(operation: Stream<P>&, source: goose_wire_source::SourceLease<S>&,
        sink: goose_wire_stream::SinkLease<K>&, parse_ws: goose_wire_workspace::DecodeWorkspace&,
        write_ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !stream_matches(operation, source, sink, parse_ws, write_ws) ||
       (operation.phase != Phase.Reading && operation.phase != Phase.Draining) {
        return goose_wire_workspace::fail(write_ws, goose_wire_error::Category.APIState, operation.result.bytes_written, "cannot cancel unrelated or terminal transcode");
    }
    if operation.phase == Phase.Reading {
        goose_wire_source::cancel(operation.reader, operation.parser, source, operation.document, parse_ws);
        stream_error(operation, parse_ws.error);
    } else {
        goose_wire_stream::cancel(operation.drain, write_ws);
        if operation.event_mode {
            event_error_path(operation, write_ws, operation.event_token, false);
            if operation.reader.state == goose_wire_model::State.Active || operation.reader.state == goose_wire_model::State.Suspended {
                goose_wire_source::cancel(operation.reader, operation.parser, source, operation.document, parse_ws);
            }
        }
        stream_error(operation, write_ws.error);
    }
    return false;
}
// The caller resets the three workspaces only AFTER detaching this bridge.
// A completed source retains its unread suffix; failed sources require discard.
// The owned completion/error remains available after this cleanup.
fn reset<P, S>(operation: Stream<P>&, source: goose_wire_source::SourceLease<S>&,
        parse_ws: goose_wire_workspace::DecodeWorkspace&, write_ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if operation.phase != Phase.Complete && operation.phase != Phase.Failed && operation.phase != Phase.Cancelled {
        return goose_wire_workspace::fail(write_ws, goose_wire_error::Category.APIState, 0, "cancel active transcode before reset");
    }
    if write_ws.identity != operation.write_id || write_ws.generation != operation.write_generation {
        return goose_wire_workspace::fail(write_ws, goose_wire_error::Category.APIState, 0, "reset requires original output workspace");
    }
    if operation.reader.state == goose_wire_model::State.Active || operation.reader.state == goose_wire_model::State.Suspended {
        goose_wire_source::cancel(operation.reader, operation.parser, source, operation.document, parse_ws);
    }
    if operation.drain.state == goose_wire_model::State.Active || operation.drain.state == goose_wire_model::State.Suspended {
        goose_wire_stream::cancel(operation.drain, write_ws);
    }
    if !goose_wire_source::reset(operation.reader, source, parse_ws) ||
       !goose_wire_tape::reset(operation.document, parse_ws) ||
       !goose_wire_workspace::release_component(write_ws, goose_wire_model::MemoryComponent.ByteSpool, operation.classified_bytes, true, operation.drain.bytes_written) ||
       !goose_wire_workspace::release_result(write_ws, operation.reserved_bytes, operation.drain.bytes_written) ||
       !goose_wire_stream::reset(operation.drain, write_ws) { return false; }
    operation.pending.resize(0, 0);
    operation.reserved_bytes = 0;
    operation.classified_bytes = 0;
    if !goose_wire_workspace::release_scratch(write_ws, operation.event_frames.len as u64 *
        storage_size(goose_wire_transcode_events::Frame { 0, 0 }), operation.drain.bytes_written) { return false; }
    operation.event_frames.resize(0, goose_wire_transcode_events::Frame { 0, 0 });
    operation.event_cursor = 0;
    operation.event_token = 0;
    operation.event_ordinal = 0;
    operation.event_mode = false;
    operation.sink_finalized = false;
    operation.phase = Phase.Ready;
    return true;
}
