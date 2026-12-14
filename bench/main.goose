import std;
import os;
import goose_wire from "../goose_wire";
import goose_wire.model;
import goose_wire.error;
import goose_wire.workspace;
import goose_wire.tape;
import goose_wire.descriptor;
import goose_wire.json_format;
import goose_wire.cbor;
import goose_wire.json_items;
import goose_wire.transcode;
import fuzz from "../fuzz";
import fuzz.formats;

extern fn bulk_copy_bytes() -> u64 = "gs_bulk_copy_bytes";
extern fn bulk_move_bytes() -> u64 = "gs_bulk_move_bytes";
extern fn memory_snapshot(out: u8[>..]&) = "gs_memory_snapshot_json";

fn observe_components(peak: goose_wire_model::ComponentBytes&, current: const goose_wire_model::ComponentBytes&) {
    peak.byte_spool = max(peak.byte_spool, current.byte_spool);
    peak.decoded_text = max(peak.decoded_text, current.decoded_text);
    peak.duplicate_indexes = max(peak.duplicate_indexes, current.duplicate_indexes);
    peak.normalization_metadata = max(peak.normalization_metadata, current.normalization_metadata);
}
fn emit_components(out: u8[>..]&, name: const u8[:], peak: const goose_wire_model::ComponentBytes&) {
    format(out, ",\"", name, "\":{\"byte_spool\":", peak.byte_spool,
        ",\"decoded_text\":", peak.decoded_text, ",\"duplicate_indexes\":", peak.duplicate_indexes,
        ",\"normalization_metadata\":", peak.normalization_metadata, "}");
}

struct Sample {
    elapsed: i64 = 0,
    endpoint: goose_wire_model::Accounting = goose_wire_model::Accounting {},
    retained_result: u64 = 0,
    retained_source_document: u64 = 0,
    output_bytes: u64 = 0,
    document_payload_bytes: u64 = 0,
    writer_scratch_peak: u64 = 0,
    writer_result_peak: u64 = 0,
    writer_work: u64 = 0,
    writer_key_work: u64 = 0,
    document_token_bytes: u64 = 0,
    document_span_bytes: u64 = 0,
    document_annotation_bytes: u64 = 0,
    stream_items_consumed: u64 = 0,
    timed_bulk_copy_bytes: u64 = 0,
    timed_bulk_move_bytes: u64 = 0,
    writer_components: goose_wire_model::ComponentBytes = goose_wire_model::ComponentBytes {},
    checksum: u64 = 0
}
fn observe(sample: Sample&, ws: goose_wire_workspace::DecodeWorkspace&, doc: goose_wire_tape::DocumentOwner&, out: const u8[:], encode: bool) {
    let a = ws.accounting;
    sample.endpoint.input_bytes = max(sample.endpoint.input_bytes, a.input_bytes);
    sample.endpoint.output_bytes = max(sample.endpoint.output_bytes, a.output_bytes);
    sample.endpoint.scratch_bytes = max(sample.endpoint.scratch_bytes, a.scratch_bytes);
    sample.endpoint.result_bytes = max(sample.endpoint.result_bytes, a.result_bytes);
    sample.endpoint.tokens = max(sample.endpoint.tokens, a.tokens);
    sample.endpoint.model_tokens = max(sample.endpoint.model_tokens, a.model_tokens);
    sample.endpoint.wire_tokens = max(sample.endpoint.wire_tokens, a.wire_tokens);
    sample.endpoint.retained_tokens = max(sample.endpoint.retained_tokens, a.retained_tokens);
    sample.endpoint.peak_scratch_bytes = max(sample.endpoint.peak_scratch_bytes, a.peak_scratch_bytes);
    sample.endpoint.peak_result_bytes = max(sample.endpoint.peak_result_bytes, a.peak_result_bytes);
    sample.endpoint.peak_tokens = max(sample.endpoint.peak_tokens, a.peak_tokens);
    sample.endpoint.max_depth = max(sample.endpoint.max_depth, a.max_depth);
    sample.endpoint.candidates = max(sample.endpoint.candidates, a.candidates);
    sample.endpoint.work = max(sample.endpoint.work, a.work);
    sample.endpoint.key_work = max(sample.endpoint.key_work, a.key_work);
    observe_components(sample.endpoint.peak_components, a.peak_components);
    let token_bytes = bytes_of(doc.tokens).len as u64;
    let span_bytes = bytes_of(doc.spans).len as u64;
    let annotation_bytes = bytes_of(doc.annotations).len as u64;
    let logical = token_bytes + doc.bytes.len as u64 + span_bytes + annotation_bytes;
    sample.document_token_bytes = max(sample.document_token_bytes, token_bytes);
    sample.document_span_bytes = max(sample.document_span_bytes, span_bytes);
    sample.document_annotation_bytes = max(sample.document_annotation_bytes, annotation_bytes);
    if encode { sample.retained_source_document = max(sample.retained_source_document, logical); }
    else { sample.retained_result = max(sample.retained_result, logical); }
    sample.output_bytes = max(sample.output_bytes, out.len as u64);
    sample.document_payload_bytes = max(sample.document_payload_bytes, doc.bytes.len as u64);
    // Outside timed regions; keeps every iteration's result observable.
    sample.checksum ^= (doc.tokens.len as u64 + out.len as u64);
}
fn consume_item(checksum: u64&, value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let token, ok = goose_wire_tape::read(value, ws);
    if ok { checksum += token.a + token.b + token.c + token.next as u64; }
    return ok;
}
fn operation(kind: u8, name: const u8[:], input: const u8[:], doc: goose_wire_tape::DocumentOwner&,
             ws: goose_wire_workspace::DecodeWorkspace&, schema: goose_wire_descriptor::DescriptorGraph&,
             out: u8[>..<]&, sample: Sample&, latencies: i64[>..]&) {
    var writer_ws = goose_wire_workspace::DecodeWorkspace {};
    var item_ws = goose_wire_workspace::DecodeWorkspace {};
    var item_doc = goose_wire_tape::DocumentOwner {};
    var visitor = goose_wire_json_items::Visitor {};
    var checksum: u64 = 0;
    let copy_start = bulk_copy_bytes();
    let move_start = bulk_move_bytes();
    let start = clock_ns();
    var ok = false;
    if name == "encode" { ok = harness_formats::encode(kind, doc, out, ws, schema); }
    else if name == "canonical" {
        assert(kind == 1);
        ok = goose_wire_cbor::encode_append(goose_wire_tape::root(doc), out, ws, goose_wire_cbor::Options { deterministic: true }, ws.limits);
    }
    else if name == "syntax" || name == "syntax-scalar" {
        assert(kind == 0);
        ok = goose_wire_json::validate(input, ws, if name == "syntax-scalar" { goose_wire_json::Scanner.Scalar } else { goose_wire_json::Scanner.Block }).valid;
    } else if name == "transform" {
        let source = if kind == 0 { goose_wire_model::Format.JSON } else if kind == 1 { goose_wire_model::Format.CBOR } else { goose_wire_model::Format.MessagePack };
        let transformed = goose_wire_transcode::transcode_wire(input, source, source, doc, ws, writer_ws, out, goose_wire_transcode::Options {});
        ok = transformed.success;
    } else if name == "stream" {
        assert(kind == 0);
        ok = goose_wire_json_items::begin(visitor, doc, ws);
        var offset = 0;
        while ok && offset < input.len {
            let end = min(offset + 4096, input.len);
            let result = goose_wire_json_items::feed(visitor, input[offset..end], end == input.len,
                doc, ws, item_doc, item_ws, checksum, consume_item);
            ok = result.status != goose_wire_json_items::Status.Error && result.consumed == (end - offset) as u64;
            offset = end;
        }
        ok = ok && visitor.state == goose_wire_model::State.Complete;
    } else { ok = harness_formats::parse(kind, input, doc, ws, schema); }
    let stop = clock_ns();
    let copied = bulk_copy_bytes() - copy_start;
    let moved = bulk_move_bytes() - move_start;
    sample.timed_bulk_copy_bytes += copied;
    sample.timed_bulk_move_bytes += moved;
    sample.stream_items_consumed += visitor.count;
    if !ok { write_stderr(ws.error.detail); write_stderr(writer_ws.error.detail); abort("benchmark operation failed"); }
    assert(stop >= start);
    sample.elapsed += stop - start;
    latencies.push(stop - start);
    sample.checksum += checksum;
    sample.writer_scratch_peak = max(sample.writer_scratch_peak, writer_ws.accounting.peak_scratch_bytes);
    sample.writer_result_peak = max(sample.writer_result_peak, writer_ws.accounting.peak_result_bytes);
    sample.writer_work = max(sample.writer_work, writer_ws.accounting.work);
    sample.writer_key_work = max(sample.writer_key_work, writer_ws.accounting.key_work);
    observe_components(sample.writer_components, writer_ws.accounting.peak_components);
    observe(sample, ws, doc, out, name == "encode" || name == "canonical");
}
fn main() {
    assert(arg_count() == 8);
    let format_name = harness_formats::argument(1);
    let operation_name = harness_formats::argument(2);
    let temperature = harness_formats::argument(3);
    let input_path = harness_formats::argument(4);
    let iterations = harness_formats::argument(5);
    let output_path = harness_formats::argument(6);
    let sample_id = harness_formats::argument(7);
    let kind = harness_formats::format(format_name);
    assert(operation_name == "syntax" || operation_name == "syntax-scalar" || operation_name == "dynamic" || operation_name == "encode" ||
           operation_name == "transform" || operation_name == "stream" || operation_name == "canonical");
    let encode = operation_name == "encode" || operation_name == "canonical";
    assert(temperature == "cold" || temperature == "reused");
    let count, valid = parse_int(iterations);
    assert(valid && count > 0);
    var input: u8[>..] = [];
    assert(read_file(input_path, input));
    var schema = goose_wire_descriptor::DescriptorGraph {};
    harness_formats::graph(schema);
    var sample = Sample {};
    var latencies: i64[>..] = [];
    // An encode source is parsed once outside timing and remains immutable.
    var source = goose_wire_tape::DocumentOwner {};
    var setup = goose_wire_workspace::DecodeWorkspace {};
    if encode { assert(harness_formats::parse(kind, input, source, setup, schema)); }
    var result = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var output: u8[>..<] = [];
    if temperature == "reused" {
        // One untimed operation establishes reusable capacities.
        var warmup = Sample {};
        var warmup_times: i64[>..] = [];
        if encode { operation(kind, operation_name, input, source, ws, schema, output, warmup, warmup_times); }
        else { operation(kind, operation_name, input, result, ws, schema, output, warmup, warmup_times); }
        for i in count {
            if !encode { assert(goose_wire_tape::reset(result, ws)); }
            assert(goose_wire_workspace::reset(ws));
            output.resize(0, 0);
            if encode { operation(kind, operation_name, input, source, ws, schema, output, sample, latencies); }
            else { operation(kind, operation_name, input, result, ws, schema, output, sample, latencies); }
        }
    } else {
        for i in count {
            var fresh_ws = goose_wire_workspace::DecodeWorkspace {};
            var fresh_doc = goose_wire_tape::DocumentOwner {};
            var fresh_out: u8[>..<] = [];
            if encode { operation(kind, operation_name, input, source, fresh_ws, schema, fresh_out, sample, latencies); }
            else { operation(kind, operation_name, input, fresh_doc, fresh_ws, schema, fresh_out, sample, latencies); }
            // Persist only the last output, outside timing, for exact SHA-256.
            if i == count - 1 { output.append(fresh_out); }
        }
    }
    assert(write_file(output_path, output));
    output.resize(0, 0);
    assert(goose_wire_tape::reset(result, ws) && goose_wire_tape::reset(source, setup));
    assert(goose_wire_workspace::reset(ws) && goose_wire_workspace::reset(setup));
    var memory_after_cleanup: u8[>..] = [];
    memory_snapshot(memory_after_cleanup);
    // The seventh argument is a caller-provided sample identity, copied in
    // the Python record rather than interpolated into this numeric protocol.
    assert(sample_id.len > 0);
    var protocol: u8[>..] = [];
    format(protocol, "{\"native_ns\":", sample.elapsed,
          ",\"iterations\":", count,
          ",\"source_bytes\":", input.len,
          ",\"retained_result_logical_bytes\":", sample.retained_result,
          ",\"retained_source_document_logical_bytes\":", sample.retained_source_document,
          ",\"output_logical_bytes_before_cleanup_max\":", sample.output_bytes,
          ",\"document_payload_bytes\":", sample.document_payload_bytes,
          ",\"document_token_logical_bytes\":", sample.document_token_bytes,
          ",\"document_span_logical_bytes\":", sample.document_span_bytes,
          ",\"document_annotation_logical_bytes\":", sample.document_annotation_bytes,
          ",\"transform_writer_work_units_max\":", sample.writer_work,
          ",\"transform_writer_key_work_units_max\":", sample.writer_key_work,
          ",\"transform_writer_peak_scratch_logical_bytes\":", sample.writer_scratch_peak,
          ",\"transform_writer_peak_result_logical_bytes\":", sample.writer_result_peak,
          ",\"checksum\":", sample.checksum,
          ",\"stream_items_consumed\":", sample.stream_items_consumed,
          ",\"timed_native_bulk_copy_requested_bytes_total\":", sample.timed_bulk_copy_bytes,
          ",\"timed_native_bulk_move_requested_bytes_total\":", sample.timed_bulk_move_bytes,
          ",\"operation_peak\":{\"peak_scratch_bytes\":", sample.endpoint.peak_scratch_bytes,
          ",\"peak_result_bytes\":", sample.endpoint.peak_result_bytes,
          ",\"peak_tokens\":", sample.endpoint.peak_tokens, "}",
          ",\"endpoint_max\":{\"input_bytes\":", sample.endpoint.input_bytes,
          ",\"output_bytes\":", sample.endpoint.output_bytes,
          ",\"scratch_bytes\":", sample.endpoint.scratch_bytes,
          ",\"result_bytes\":", sample.endpoint.result_bytes,
          ",\"tokens\":", sample.endpoint.tokens,
          ",\"model_tokens\":", sample.endpoint.model_tokens,
          ",\"wire_tokens\":", sample.endpoint.wire_tokens,
          ",\"retained_tokens\":", sample.endpoint.retained_tokens,
          ",\"peak_scratch_bytes\":", sample.endpoint.peak_scratch_bytes,
          ",\"peak_result_bytes\":", sample.endpoint.peak_result_bytes,
          ",\"peak_tokens\":", sample.endpoint.peak_tokens,
          ",\"max_depth\":", sample.endpoint.max_depth,
          ",\"candidates\":", sample.endpoint.candidates,
          ",\"work\":", sample.endpoint.work,
          ",\"key_work\":", sample.endpoint.key_work, "}");
    emit_components(protocol, "parse_or_encode_component_peak_logical_bytes", sample.endpoint.peak_components);
    emit_components(protocol, "writer_component_peak_logical_bytes", sample.writer_components);
    protocol.append(",\"native_memory_after_cleanup\":");
    protocol.append(memory_after_cleanup);
    protocol.append(",\"latencies_ns\":[");
    for latency, i in latencies {
        if i != 0 { protocol.push(','); }
        format(protocol, latency);
    }
    protocol.append("]}");
    print(protocol);
}
