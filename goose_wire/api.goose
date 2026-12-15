namespace goose_wire_api;
import std;
import model;
import error;
import workspace;
import tape;
import encode;
import decode;
import descriptor;
import json_format;
import cbor;
import msgpack;
import postcard;
import direct_json;
import direct_binary;
import value;

// Static callbacks are the final generic parameters, never runtime fn values.
// Encode has the generated encode_Type(value, backend, ws, limits) signature.
// Decode has the generated decode_Type(ValueRef, ws) -> Outcome.. signature.
// Only owned generated outcomes belong here; borrowed results use caller-owned
// document APIs. Root-owned values use decode_with_seed/decode_in_place instead.
struct Options {
    json: goose_wire_json::WriteOptions = goose_wire_json::WriteOptions {},
    cbor: goose_wire_cbor::Options = goose_wire_cbor::Options {},
    msgpack: goose_wire_msgpack::Options = goose_wire_msgpack::Options {},
    postcard: goose_wire_direct_binary::Postcard = goose_wire_direct_binary::Postcard {}
}
struct Completion { success: bool = false, bytes_written: u64 = 0 }
enum BytesOutcome { Value { value: const u8[] }, Error { error: goose_wire_error::Error } }

// Completion is backend-defined, including non-byte token/count/value backends.
// Finish(backend, ws, success) returns the selected owned result, not a guessed
// output member. The generated Encode callback owns begin/finish/abort.
fn encode<Result, T, E, Encode, Finish>(value: T&, backend: E&,
        ws: goose_wire_workspace::DecodeWorkspace&, limits: goose_wire_model::Limits) -> Result {
    let success = goose_wire_workspace::test_failure(ws, goose_wire_model::TestFailurePoint.Conversion, 0) &&
        Encode(value, backend, ws, limits);
    return Finish(backend, ws, success);
}
fn to_bytes_with_backend<T, E, Encode>(value: T&, backend: E&, ws: goose_wire_workspace::DecodeWorkspace&,
                         limits: goose_wire_model::Limits) -> BytesOutcome.. {
    if !goose_wire_workspace::test_failure(ws, goose_wire_model::TestFailurePoint.Conversion, 0) || !Encode(value, backend, ws, limits) {
        if ws.error.category == goose_wire_error::Category.None {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "encoder failed without an error");
        }
        return BytesOutcome.Error { error: copy(ws.error) };
    }
    if ws.state != goose_wire_model::State.Complete || ws.error.category != goose_wire_error::Category.None {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "encoder returned without completing its root");
        return BytesOutcome.Error { error: copy(ws.error) };
    }
    let output, valid = goose_wire_encode::output_view(backend, ws);
    if !valid { return BytesOutcome.Error { error: copy(ws.error) }; }
    return BytesOutcome.Value { value: output };
}
// Static document bridge. A program imports just its chosen format and
// passes its write_value and generated encoder. Schema-directed writers
// can bind the graph and root in a local function, without a runtime registry.
fn to_document_bytes<T, O, Encode, Write>(value: T&, target: goose_wire_model::Format,
        ws: goose_wire_workspace::DecodeWorkspace&, limits: goose_wire_model::Limits, options: O) -> BytesOutcome.. {
    if ws.state != goose_wire_model::State.Ready {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "buffered encoding requires a ready workspace");
        return BytesOutcome.Error { error: copy(ws.error) };
    }
    ws.limits = limits;
    var model_ws = goose_wire_workspace::DecodeWorkspace { limits: limits, accounting: ws.accounting,
        test_failure_plan: ws.test_failure_plan, test_cancellation_plan: ws.test_cancellation_plan,
        cancelled: ws.cancelled, name_profile: ws.name_profile };
    var document = goose_wire_tape::DocumentOwner {
        model_human_readable: goose_wire_model::capabilities(target).human_readable, recording_target: target };
    let recorded = goose_wire_workspace::test_failure(model_ws, goose_wire_model::TestFailurePoint.Conversion, 0) &&
        Encode(value, document, model_ws, limits);
    ws.test_failure_plan = model_ws.test_failure_plan;
    ws.test_cancellation_plan = model_ws.test_cancellation_plan;
    ws.cancelled = model_ws.cancelled;
    if !recorded || model_ws.state != goose_wire_model::State.Complete || !document.published {
        if model_ws.error.category == goose_wire_error::Category.None {
            goose_wire_workspace::fail(model_ws, goose_wire_error::Category.APIState, 0, "model encoder did not publish a complete root");
        }
        goose_wire_tape::reset(document, model_ws);
        ws.accounting = model_ws.accounting;
        ws.format = model_ws.format;
        ws.error = copy(model_ws.error);
        ws.state = model_ws.state;
        return BytesOutcome.Error { error: copy(ws.error) };
    }
    // Separate native operation states, one cumulative budget ledger. The
    // retained model is live throughout writing and is released below.
    ws.accounting = model_ws.accounting;
    let saved = goose_wire_workspace::mark(ws);
    let before_result = ws.accounting.result_bytes;
    var output: u8[>..<] = [];
    var success = Write(goose_wire_tape::root(document), output, ws, options);
    if success && (ws.format != target || ws.state != goose_wire_model::State.Complete ||
       ws.error.category != goose_wire_error::Category.None || ws.accounting.result_bytes - before_result != output.len) {
        success = goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "writer did not complete the selected format and result");
    }
    if !success && ws.error.category == goose_wire_error::Category.None {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "document writer failed without an error");
    }
    if !goose_wire_workspace::restore(ws, saved) { success = false; }
    if !success && !goose_wire_workspace::release_result(ws, ws.accounting.result_bytes - before_result, 0) {
        return BytesOutcome.Error { error: copy(ws.error) };
    }
    // Return the ledger to the model owner for release of all live storage,
    // including its text component, without rewinding writer work or peaks.
    model_ws.accounting = ws.accounting;
    let released = goose_wire_tape::reset(document, model_ws);
    ws.accounting = model_ws.accounting;
    if !released {
        goose_wire_workspace::fail(ws, model_ws.error.category, model_ws.error.offset, model_ws.error.detail);
        return BytesOutcome.Error { error: copy(ws.error) };
    }
    if success { ws.state = goose_wire_model::State.Complete; }
    if !success { return BytesOutcome.Error { error: copy(ws.error) }; }
    return BytesOutcome.Value { value: output[..] };
}
fn buffered_json(root: goose_wire_tape::ValueRef, output: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
                 options: goose_wire_json::WriteOptions) -> bool {
    var graph = goose_wire_json::Output {};
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.JSON, ws.limits, 2) ||
       !goose_wire_json::write_walk(root, graph, ws, options) ||
       !goose_wire_workspace::reserve_result(ws, graph.pieces[graph.root].size, 0) ||
       !goose_wire_json::drain_output(graph, output, ws) {
        goose_wire_json::write_error_path(root.owner, ws);
        return false;
    }
    ws.state = goose_wire_model::State.Complete;
    return true;
}
fn buffered_cbor(root: goose_wire_tape::ValueRef, output: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
                 options: goose_wire_cbor::Options) -> bool {
    var graph = goose_wire_cbor::Output {};
    if !goose_wire_cbor::prepare_output(root, graph, ws, options, ws.limits) { return false; }
    let size = graph.pieces[graph.root].size;
    if !goose_wire_workspace::admit_extent(ws, ws.accounting.output_bytes, size, ws.limits.output_bytes,
            0, "CBOR output byte limit exceeded") || !goose_wire_workspace::reserve_result(ws, size, 0) ||
       !goose_wire_cbor::drain(graph, graph.root, output, ws, false) { return false; }
    ws.state = goose_wire_model::State.Complete;
    return true;
}
fn to_bytes<T, Encode>(value: T&, target: goose_wire_model::Format,
        ws: goose_wire_workspace::DecodeWorkspace&, limits: goose_wire_model::Limits,
        options: Options = Options {}) -> BytesOutcome.. {
    match target {
        JSON => {
            if options.json.style == goose_wire_json::Style.JCS || options.json.decimal_binary64 {
                return to_document_bytes(value, target, ws, limits, options.json, Encode, buffered_json);
            }
            var backend = goose_wire_direct_json::Encoder { options: options.json };
            return to_bytes_with_backend(value, backend, ws, limits, Encode);
        },
        CBOR => {
            if options.cbor.deterministic || options.cbor.indefinite {
                return to_document_bytes(value, target, ws, limits, options.cbor, Encode, buffered_cbor);
            }
            var backend = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::CBOR> {};
            return to_bytes_with_backend(value, backend, ws, limits, Encode);
        },
        MessagePack => {
            var backend = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::MessagePack> {
                profile: goose_wire_direct_binary::MessagePack { named_structs: options.msgpack.named_structs }
            };
            return to_bytes_with_backend(value, backend, ws, limits, Encode);
        },
        Postcard => {
            var backend = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::Postcard> { profile: options.postcard };
            return to_bytes_with_backend(value, backend, ws, limits, Encode);
        },
        _ => {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "to_bytes requires a wire backend");
            return BytesOutcome.Error { error: copy(ws.error) };
        },
    }
}
fn encode_append<T, Encode>(value: T&, target: goose_wire_model::Format, output: u8[>..<]&,
        ws: goose_wire_workspace::DecodeWorkspace&, limits: goose_wire_model::Limits,
        options: Options = Options {}) -> Completion {
    let result = to_bytes(value, target, ws, limits, options, Encode);
    match result {
        Value encoded => {
            output.append(encoded.value);
            return Completion { true, encoded.value.len as u64 };
        },
        Error failure => { return Completion {}; },
    }
}
// The slice is the entire writable capacity, not an already-filled prefix.
// A capacity failure writes exactly min(encoded length, capacity) bytes; bytes
// outside that prefix are untouched. Hooks run once, never a counting replay.
fn encode_fixed<T, Encode>(value: T&, target: goose_wire_model::Format, output: u8[:],
        ws: goose_wire_workspace::DecodeWorkspace&, limits: goose_wire_model::Limits,
        options: Options = Options {}) -> Completion {
    let result = to_bytes(value, target, ws, limits, options, Encode);
    match result {
        Value encoded => {
            let count = min(output.len, encoded.value.len);
            for byte, index in encoded.value[..count] { output[index] = byte; }
            if !goose_wire_workspace::release_result(ws, (encoded.value.len - count) as u64, 0) { return Completion { false, count as u64 }; }
            if count != encoded.value.len {
                goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, count as u64, "fixed output capacity exceeded");
                return Completion { false, count as u64 };
            }
            return Completion { true, count as u64 };
        },
        Error failure => { return Completion {}; },
    }
}

// Shared native grammar; Postcard alone needs the exact directional descriptor.
// The graph may be empty for self-describing sources. No observed map is relabeled
// as a struct; only the explicitly supplied Postcard descriptor emits model data.
fn parse(input: const u8[:], source: goose_wire_model::Format, exact: bool,
        document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
        graph: goose_wire_descriptor::DescriptorGraph&, root_type: u32, options: Options) -> u64, bool {
    match source {
        JSON => {
            if exact { return input.len as u64, goose_wire_json::parse_document(input, document, ws); }
            return goose_wire_json::parse_next(input, document, ws);
        },
        CBOR => { return goose_wire_cbor::decode(input, document, ws, ws.limits, exact); },
        MessagePack => {
            var cursor: u64 = 0;
            let ok = goose_wire_msgpack::parse_inner(input, cursor, document, ws, exact, options.msgpack);
            return cursor, ok;
        },
        Postcard => {
            if exact { return input.len as u64, goose_wire_postcard::decode_exact(input, graph, root_type, document, ws, ws.limits); }
            var cursor: i64 = 0;
            let ok = goose_wire_postcard::decode_next(input, cursor, graph, root_type, document, ws, ws.limits);
            return cursor as u64, ok;
        },
        _ => {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "slice decoding requires a wire source");
            return 0, false;
        },
    }
}
fn ready(parse_ws: goose_wire_workspace::DecodeWorkspace&, decode_ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if parse_ws.identity == decode_ws.identity || parse_ws.state != goose_wire_model::State.Ready ||
       decode_ws.state != goose_wire_model::State.Ready {
        return goose_wire_workspace::fail(decode_ws, goose_wire_error::Category.APIState, 0, "decoding requires distinct ready parse and codec workspaces");
    }
    return true;
}
fn decode_owned<Outcome, Decode>(input: const u8[:], source: goose_wire_model::Format, exact: bool,
        cursor: u64&, graph: goose_wire_descriptor::DescriptorGraph&, root_type: u32,
        parse_ws: goose_wire_workspace::DecodeWorkspace&, decode_ws: goose_wire_workspace::DecodeWorkspace&,
        options: Options) -> Outcome.. {
    if !ready(parse_ws, decode_ws) { return Outcome.Error { error: copy(decode_ws.error) }; }
    if cursor > input.len as u64 {
        goose_wire_workspace::fail(decode_ws, goose_wire_error::Category.APIState, cursor, "input cursor escapes slice");
        return Outcome.Error { error: copy(decode_ws.error) };
    }
    var document = goose_wire_tape::DocumentOwner {};
    let consumed, ok = parse(input[(cursor as i64)..], source, exact, document, parse_ws, graph, root_type, options);
    // Spans stay relative to the parsed slice. Typed diagnostics add the
    // source base once, without a second traversal of every later record.
    if ok { document.source_base = cursor; }
    return finish_owned<Outcome>(document, consumed, ok, cursor, parse_ws, decode_ws, Decode);
}
// Exact document decoding deliberately takes the native parser, not a
// discriminated union of all formats' policies. Borrowed outcomes instead
// call the generated reader with a caller-owned document and borrow context.
fn from_document_bytes<Outcome, O, Parse, Decode>(input: const u8[:], parse_ws: goose_wire_workspace::DecodeWorkspace&,
        decode_ws: goose_wire_workspace::DecodeWorkspace&, options: O) -> Outcome.. {
    if !ready(parse_ws, decode_ws) { return Outcome.Error { error: copy(decode_ws.error) }; }
    var document = goose_wire_tape::DocumentOwner {};
    var cursor: u64 = 0;
    let ok = Parse(input, document, parse_ws, options);
    return finish_owned<Outcome>(document, input.len as u64, ok, cursor, parse_ws, decode_ws, Decode);
}
fn finish_owned<Outcome, Decode>(document: goose_wire_tape::DocumentOwner&, consumed: u64, parsed: bool,
        cursor: u64&, parse_ws: goose_wire_workspace::DecodeWorkspace&, decode_ws: goose_wire_workspace::DecodeWorkspace&) -> Outcome.. {
    let ok = parsed && document.published && parse_ws.state == goose_wire_model::State.Complete &&
        parse_ws.error.category == goose_wire_error::Category.None;
    if !ok && parse_ws.error.category == goose_wire_error::Category.None {
        goose_wire_workspace::fail(parse_ws, goose_wire_error::Category.APIState, 0, "parser did not publish a complete document");
    }
    if !ok {
        parse_ws.error.offset += cursor;
        goose_wire_tape::reset(document, parse_ws);
        return Outcome.Error { error: copy(parse_ws.error) };
    }
    if !goose_wire_workspace::test_failure(decode_ws, goose_wire_model::TestFailurePoint.Conversion, cursor) {
        goose_wire_tape::reset(document, parse_ws);
        return Outcome.Error { error: copy(decode_ws.error) };
    }
    let result = Decode(goose_wire_tape::root(document), decode_ws);
    match result {
        Value decoded => {
            if decode_ws.state != goose_wire_model::State.Complete || decode_ws.error.category != goose_wire_error::Category.None {
                goose_wire_workspace::fail(decode_ws, goose_wire_error::Category.APIState, cursor, "decoder returned without consuming its root");
                goose_wire_tape::reset(document, parse_ws);
                return Outcome.Error { error: copy(decode_ws.error) };
            }
            if !goose_wire_tape::reset(document, parse_ws) { return Outcome.Error { error: copy(parse_ws.error) }; }
            cursor += consumed;
            return result;
        },
        Error failed => {
            decode_ws.error = copy(failed.error);
            decode_ws.state = if failed.error.category == goose_wire_error::Category.Cancelled { goose_wire_model::State.Cancelled } else { goose_wire_model::State.Failed };
            goose_wire_tape::reset(document, parse_ws);
            return Outcome.Error { error: copy(failed.error) };
        },
    }
}
fn decode_next<Outcome, Decode>(input: const u8[:], source: goose_wire_model::Format, cursor: u64&,
        graph: goose_wire_descriptor::DescriptorGraph&, root_type: u32,
        parse_ws: goose_wire_workspace::DecodeWorkspace&, decode_ws: goose_wire_workspace::DecodeWorkspace&,
        options: Options = Options {}) -> Outcome.. {
    return decode_owned<Outcome>(input, source, false, cursor, graph, root_type, parse_ws, decode_ws, options, Decode);
}
fn decode_exact<Outcome, Decode>(input: const u8[:], source: goose_wire_model::Format,
        graph: goose_wire_descriptor::DescriptorGraph&, root_type: u32,
        parse_ws: goose_wire_workspace::DecodeWorkspace&, decode_ws: goose_wire_workspace::DecodeWorkspace&,
        options: Options = Options {}) -> Outcome.. {
    var cursor: u64 = 0;
    return decode_owned<Outcome>(input, source, true, cursor, graph, root_type, parse_ws, decode_ws, options, Decode);
}
fn decode_slice<Outcome, Decode>(input: const u8[:], source: goose_wire_model::Format,
        graph: goose_wire_descriptor::DescriptorGraph&, root_type: u32,
        parse_ws: goose_wire_workspace::DecodeWorkspace&, decode_ws: goose_wire_workspace::DecodeWorkspace&,
        options: Options = Options {}) -> Outcome.. {
    return decode_exact<Outcome>(input, source, graph, root_type, parse_ws, decode_ws, options, Decode);
}
// Seed(cursor, ws, state) updates caller-owned state exactly once, after exact
// syntax validation. On failure accepted updates remain. Root-owned destinations
// are legal because they are never returned or assigned by this helper.
// This is deliberately not assignment of an arbitrary frozen Outcome.Value.
// Stateful seed precedent: https://docs.rs/serde/latest/serde/de/trait.DeserializeSeed.html
fn decode_with_seed<S, Seed>(input: const u8[:], source: goose_wire_model::Format, state: S&,
        graph: goose_wire_descriptor::DescriptorGraph&, root_type: u32,
        parse_ws: goose_wire_workspace::DecodeWorkspace&, decode_ws: goose_wire_workspace::DecodeWorkspace&,
        options: Options = Options {}) -> bool {
    if !ready(parse_ws, decode_ws) { return false; }
    var document = goose_wire_tape::DocumentOwner {};
    let consumed, parsed = parse(input, source, true, document, parse_ws, graph, root_type, options);
    if !parsed { goose_wire_tape::reset(document, parse_ws); return false; }
    if !goose_wire_workspace::begin(decode_ws, source, decode_ws.limits, document.profile) {
        goose_wire_tape::reset(document, parse_ws); return false;
    }
    let saved = goose_wire_workspace::mark(decode_ws);
    defer assert(goose_wire_workspace::restore(decode_ws, saved));
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(document), decode_ws);
    var success = made;
    if success { success = goose_wire_decode::with_seed(cursor, decode_ws, state, Seed); }
    if !success && decode_ws.error.category == goose_wire_error::Category.None {
        goose_wire_workspace::fail(decode_ws, goose_wire_error::Category.APIState, 0, "seed failed without an error");
    }
    if success { success = goose_wire_decode::complete(cursor, decode_ws); }
    if !success { goose_wire_decode::decorate_error(goose_wire_tape::root(document), decode_ws); }
    if !goose_wire_tape::reset(document, parse_ws) { return false; }
    return success;
}
// Update has the same cursor protocol as Seed. A failed update may leave any
// prefix explicitly changed by Update; the framework neither resets the target
// nor fabricates defaults. Applications implement transactions in their callback.
fn decode_in_place<T, Update>(input: const u8[:], source: goose_wire_model::Format, target: T&,
        graph: goose_wire_descriptor::DescriptorGraph&, root_type: u32,
        parse_ws: goose_wire_workspace::DecodeWorkspace&, decode_ws: goose_wire_workspace::DecodeWorkspace&,
        options: Options = Options {}) -> bool {
    return decode_with_seed(input, source, target, graph, root_type, parse_ws, decode_ws, options, Update);
}

// Atomic replacement applies only where Goose permits whole-value assignment.
// Root owners and frozen variable-size targets use explicit seed transactions.
fn decode_replace<Outcome, T, Decode>(input: const u8[:], source: goose_wire_model::Format, target: T&,
        graph: goose_wire_descriptor::DescriptorGraph&, root_type: u32,
        parse_ws: goose_wire_workspace::DecodeWorkspace&, decode_ws: goose_wire_workspace::DecodeWorkspace&,
        options: Options = Options {}) -> bool {
    let result = decode_exact<Outcome>(input, source, graph, root_type, parse_ws, decode_ws, options, Decode);
    match result {
        Value decoded => { target = decoded.value; return true; },
        Error failure => {
            decode_ws.error = copy(failure.error);
            decode_ws.state = if failure.error.category == goose_wire_error::Category.Cancelled { goose_wire_model::State.Cancelled } else { goose_wire_model::State.Failed };
            return false;
        },
    }
}
fn to_value<T, Encode>(value: T&, ws: goose_wire_workspace::DecodeWorkspace&, limits: goose_wire_model::Limits,
                      human_readable: bool = false) -> goose_wire_value::Materialized.. {
    var document = goose_wire_tape::DocumentOwner { model_human_readable: human_readable };
    if !goose_wire_workspace::test_failure(ws, goose_wire_model::TestFailurePoint.Conversion, 0) ||
       !Encode(value, document, ws, limits) {
        if ws.error.category == goose_wire_error::Category.None {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "model encoder failed without an error");
        }
        goose_wire_tape::reset(document, ws);
        return goose_wire_value::Materialized.Error { ws.error };
    }
    let result = goose_wire_value::materialize(goose_wire_tape::root(document), ws);
    if !goose_wire_tape::reset(document, ws) { return goose_wire_value::Materialized.Error { ws.error }; }
    return result;
}
fn from_value<Outcome, Decode>(value: goose_wire_value::FrozenValue&, load_ws: goose_wire_workspace::DecodeWorkspace&,
                              decode_ws: goose_wire_workspace::DecodeWorkspace&) -> Outcome.. {
    if !ready(load_ws, decode_ws) { return Outcome.Error { error: copy(decode_ws.error) }; }
    var document = goose_wire_tape::DocumentOwner {};
    if !goose_wire_value::load(value, document, load_ws, load_ws.limits) {
        goose_wire_tape::reset(document, load_ws);
        return Outcome.Error { error: copy(load_ws.error) };
    }
    if !goose_wire_workspace::test_failure(decode_ws, goose_wire_model::TestFailurePoint.Conversion, 0) {
        goose_wire_tape::reset(document, load_ws);
        return Outcome.Error { error: copy(decode_ws.error) };
    }
    let result = Decode(goose_wire_tape::root(document), decode_ws);
    if !goose_wire_tape::reset(document, load_ws) { return Outcome.Error { error: copy(load_ws.error) }; }
    match result {
        Value decoded => {
            if decode_ws.state != goose_wire_model::State.Complete || decode_ws.error.category != goose_wire_error::Category.None {
                goose_wire_workspace::fail(decode_ws, goose_wire_error::Category.APIState, 0, "value decoder did not consume its root");
                return Outcome.Error { error: copy(decode_ws.error) };
            }
        },
        Error failure => {
            decode_ws.error = copy(failure.error);
            decode_ws.state = if failure.error.category == goose_wire_error::Category.Cancelled { goose_wire_model::State.Cancelled } else { goose_wire_model::State.Failed };
        },
    }
    return result;
}
