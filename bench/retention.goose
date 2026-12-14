import std;
import os;
import goose_wire from "../goose_wire";
import goose_wire.model;
import goose_wire.tape;
import goose_wire.workspace;
import goose_wire.json_format;
import goose_wire.decode;
import goose_wire.raw;
import goose_wire.borrowed;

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

fn argument(index: i64) -> u8[>..] { var text: u8[>..] = []; arg(index, text); return text; }
fn main() {
    assert(arg_count() == 4);
    let path = argument(1);
    let mode = argument(2);
    let count, valid = parse_int(argument(3));
    assert(valid && count > 0 && (mode == "borrowed" || mode == "owned"));
    var input: u8[>..] = [];
    assert(read_file(path, input) && input.len == 64 * 1024 * 1024);
    var latencies: i64[>..] = [];
    var elapsed: i64 = 0;
    var checksum: u64 = 0;
    var retained_input: u64 = 0;
    var result_bytes: u64 = 0;
    var timed_copies: u64 = 0;
    var timed_moves: u64 = 0;
    var retained_live: u64 = 0;
    var retained_extent: u64 = 0;
    var parse_components = goose_wire_model::ComponentBytes {};
    var codec_components = goose_wire_model::ComponentBytes {};
    var parse_result_peak: u64 = 0;
    var parse_scratch_peak: u64 = 0;
    var codec_result_peak: u64 = 0;
    var codec_scratch_peak: u64 = 0;
    var parse_work: u64 = 0;
    var codec_work: u64 = 0;
    var parse_key_work: u64 = 0;
    var codec_key_work: u64 = 0;
    var parse_peak_tokens: u64 = 0;
    var codec_peak_tokens: u64 = 0;
    for i in count {
        var lease = goose_wire_raw::InputLease { input, i as u64 + 1 };
        var retained = goose_wire_borrowed::RetainedTextOwner {};
        var document = goose_wire_tape::DocumentOwner {};
        var parsews = goose_wire_workspace::DecodeWorkspace {};
        var codecws = goose_wire_workspace::DecodeWorkspace {};
        var parse_accounting = goose_wire_model::Accounting {};
        var codec_accounting = goose_wire_model::Accounting {};
        parsews.limits.work = 1024 * 1024 * 1024;
        let copy_start = bulk_copy_bytes();
        let move_start = bulk_move_bytes();
        let start = clock_ns();
        assert(goose_wire_json::parse_document(input, document, parsews));
        let cursor, made = goose_wire_decode::make(goose_wire_tape::ValueRef { document, document.epoch, 2 }, codecws);
        assert(made);
        let borrowed, accepted = goose_wire_borrowed::decode_text(cursor, lease, retained, codecws);
        assert(accepted);
        let view, readable = goose_wire_borrowed::text(borrowed, codecws);
        assert(readable);
        if mode == "owned" {
            let owned = goose_wire_model::Text { view };
            let stop = clock_ns();
            let copied = bulk_copy_bytes() - copy_start;
            let moved = bulk_move_bytes() - move_start;
            parse_accounting = parsews.accounting;
            codec_accounting = codecws.accounting;
            timed_copies += copied;
            timed_moves += moved;
            elapsed += stop - start;
            latencies.push(stop - start);
            assert(goose_wire_tape::reset(document, parsews) && goose_wire_raw::invalidate(lease));
            assert(owned.bytes == "Ada");
            checksum += owned.bytes.len as u64;
            result_bytes = owned.bytes.len as u64;
        } else {
            let stop = clock_ns();
            let copied = bulk_copy_bytes() - copy_start;
            let moved = bulk_move_bytes() - move_start;
            parse_accounting = parsews.accounting;
            codec_accounting = codecws.accounting;
            timed_copies += copied;
            timed_moves += moved;
            elapsed += stop - start;
            latencies.push(stop - start);
            assert(goose_wire_tape::reset(document, parsews));
            let after, still_readable = goose_wire_borrowed::text(borrowed, codecws);
            assert(still_readable && after == "Ada" && retained.used == 0 && retained.bytes.len == 0);
            match borrowed.span {
                Input span => { assert(span.length == 3); retained_input = span.lease.bytes.len as u64; },
                Retained => abort("contiguous tiny field unexpectedly copied")
            }
            checksum += after.len as u64;
            result_bytes = after.len as u64;
        }
        retained_live = max(retained_live, retained.used);
        retained_extent = max(retained_extent, retained.bytes.len as u64);
        observe_components(parse_components, parse_accounting.peak_components);
        observe_components(codec_components, codec_accounting.peak_components);
        parse_result_peak = max(parse_result_peak, parse_accounting.peak_result_bytes);
        parse_scratch_peak = max(parse_scratch_peak, parse_accounting.peak_scratch_bytes);
        codec_result_peak = max(codec_result_peak, codec_accounting.peak_result_bytes);
        codec_scratch_peak = max(codec_scratch_peak, codec_accounting.peak_scratch_bytes);
        parse_work = max(parse_work, parse_accounting.work);
        codec_work = max(codec_work, codec_accounting.work);
        parse_key_work = max(parse_key_work, parse_accounting.key_work);
        codec_key_work = max(codec_key_work, codec_accounting.key_work);
        parse_peak_tokens = max(parse_peak_tokens, parse_accounting.peak_tokens);
        codec_peak_tokens = max(codec_peak_tokens, codec_accounting.peak_tokens);
    }
    var memory_after_cleanup: u8[>..] = [];
    memory_snapshot(memory_after_cleanup);
    var protocol: u8[>..] = [];
    format(protocol, "{\"native_ns\":", elapsed, ",\"iterations\":", count,
        ",\"source_bytes\":", input.len, ",\"checksum\":", checksum,
        ",\"result_payload_bytes\":", result_bytes,
        ",\"source_bytes_required_by_result_lease\":", retained_input,
        ",\"retained_text_owner_live_payload_bytes_max\":", retained_live,
        ",\"retained_text_owner_grow_only_extent_bytes_max\":", retained_extent,
        ",\"parse_result_peak_logical_bytes\":", parse_result_peak,
        ",\"parse_scratch_peak_logical_bytes\":", parse_scratch_peak,
        ",\"codec_result_peak_logical_bytes\":", codec_result_peak,
        ",\"codec_scratch_peak_logical_bytes\":", codec_scratch_peak,
        ",\"parse_work_units_max\":", parse_work,
        ",\"codec_work_units_max\":", codec_work,
        ",\"parse_key_work_units_max\":", parse_key_work,
        ",\"codec_key_work_units_max\":", codec_key_work,
        ",\"parse_peak_tokens_max\":", parse_peak_tokens,
        ",\"codec_peak_tokens_max\":", codec_peak_tokens,
        ",\"timed_native_bulk_copy_requested_bytes_total\":", timed_copies,
        ",\"timed_native_bulk_move_requested_bytes_total\":", timed_moves);
    emit_components(protocol, "parse_component_peak_logical_bytes", parse_components);
    emit_components(protocol, "codec_component_peak_logical_bytes", codec_components);
    protocol.append(",\"native_memory_after_cleanup\":");
    protocol.append(memory_after_cleanup);
    protocol.append(",\"latencies_ns\":[");
    for latency, i in latencies { if i != 0 { protocol.push(','); } format(protocol, latency); }
    protocol.append("]}"); print(protocol);
}
