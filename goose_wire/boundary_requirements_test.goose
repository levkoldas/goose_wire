import std;
import binary;
import model;
import error;
import workspace;
import tape;
import json_format;
import cbor;
import cbor_keys;
import msgpack;
import postcard;
import descriptor;
import raw;
import encode;
import direct_binary;
import direct_json;
import unicode;
import number;
import numeric_limb;
import name_index;
import stream;

// DOCX §19 paragraphs 912–918: equality succeeds, one-past fails before the
// protected mutation, and counter arithmetic cannot wrap into an admission.
// Overflow cases use real short inputs and exposed admission counters, never
// forged huge slices or allocations proportional to an untrusted declaration.
fn output_bytes() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.JSON, goose_wire_model::Limits { output_bytes: 4 }, 0));
    var out: u8[>..<] = [];
    assert(goose_wire_json::emit(out, "true", ws));
    assert(out == "true" && ws.accounting.output_bytes == 4);
    assert(!goose_wire_json::emit(out, "!", ws));
    assert(out == "true" && ws.accounting.output_bytes == 4 && ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.JSON, goose_wire_model::Limits { output_bytes: 0xFFFFFFFFFFFFFFFF }, 0));
    out.resize(0, 0);
    ws.accounting.output_bytes = 0xFFFFFFFFFFFFFFFE;
    assert(goose_wire_json::emit(out, "x", ws));
    assert(ws.accounting.output_bytes == 0xFFFFFFFFFFFFFFFF);
    assert(!goose_wire_json::emit(out, "y", ws));
    assert(out == "x" && ws.accounting.output_bytes == 0xFFFFFFFFFFFFFFFF);
    var parsews = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_cbor::parse_document("\xF5", doc, parsews, goose_wire_model::Limits {}));
    var goodws = goose_wire_workspace::DecodeWorkspace {};
    var good: u8[>..<] = [0x44];
    assert(goose_wire_cbor::encode_append(goose_wire_tape::root(doc), good, goodws, goose_wire_cbor::Options {}, goose_wire_model::Limits { output_bytes: 1 }));
    assert(good == "D\xF5" && goodws.accounting.output_bytes == 1);
    var badws = goose_wire_workspace::DecodeWorkspace {};
    var bad: u8[>..<] = [0x44];
    assert(!goose_wire_cbor::encode_append(goose_wire_tape::root(doc), bad, badws, goose_wire_cbor::Options {}, goose_wire_model::Limits { output_bytes: 0 }));
    assert(bad == "D" && badws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(badws.accounting.scratch_bytes == 0 && badws.accounting.output_bytes == 0);
}
fn depth_boundaries() {
    var exact = goose_wire_workspace::DecodeWorkspace {};
    exact.limits.depth = 2;
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_json::parse_document("[[0]]", doc, exact));
    assert(exact.accounting.max_depth == 2);
    var shortws = goose_wire_workspace::DecodeWorkspace {};
    shortws.limits.depth = 1;
    var shortdoc = goose_wire_tape::DocumentOwner {};
    assert(!goose_wire_json::parse_document("[[0]]", shortdoc, shortws));
    assert(shortws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(shortws.accounting.max_depth == 1 && shortws.frames.len == 0 && shortdoc.tokens.len == 1);
    var edge = goose_wire_workspace::DecodeWorkspace {};
    edge.limits.depth = 0xFFFFFFFF;
    var out: u8[>..<] = ['p'];
    assert(goose_wire_raw::write_checked("[]", out, edge, 0xFFFFFFFE, goose_wire_json::WriteOptions {}));
    assert(out == "p[]" && edge.accounting.max_depth == 0xFFFFFFFF);
    var over = goose_wire_workspace::DecodeWorkspace {};
    over.limits.depth = 0xFFFFFFFF;
    var prefix: u8[>..<] = ['p'];
    assert(!goose_wire_raw::write_checked("[]", prefix, over, 0xFFFFFFFF, goose_wire_json::WriteOptions {}));
    assert(prefix == "p" && over.error.category == goose_wire_error::Category.LimitExceeded);
    assert(over.frames.len == 0 && over.accounting.peak_tokens == 0 && over.accounting.scratch_bytes == 0);
    assert(!goose_wire_workspace::admit_depth(over, 0xFFFFFFFFFFFFFFFF, 1, 17));
    assert(over.frames.len == 0 && over.accounting.max_depth == 0);
}
fn element_and_member_limits() {
    var elements = goose_wire_workspace::DecodeWorkspace {};
    elements.limits.elements = 2;
    var array = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_json::parse_document("[0,1]", array, elements));
    assert(array.tokens[0].c == 2 && array.tokens.len == 3);
    var excess = goose_wire_workspace::DecodeWorkspace {};
    excess.limits.elements = 2;
    var excess_array = goose_wire_tape::DocumentOwner {};
    assert(!goose_wire_json::parse_document("[0,1,2]", excess_array, excess));
    assert(excess.error.category == goose_wire_error::Category.LimitExceeded && excess_array.tokens.len == 3);
    assert(excess_array.bytes == "01" && excess.frames.len == 0);
    var members = goose_wire_workspace::DecodeWorkspace {};
    members.limits.members = 1;
    var object = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_json::parse_document("{\"a\":0}", object, members));
    assert(object.tokens[0].c == 1 && object.tokens.len == 3);
    var extra = goose_wire_workspace::DecodeWorkspace {};
    extra.limits.members = 1;
    var extra_object = goose_wire_tape::DocumentOwner {};
    assert(!goose_wire_json::parse_document("{\"a\":0,\"b\":1}", extra_object, extra));
    assert(extra.error.category == goose_wire_error::Category.LimitExceeded && extra_object.tokens.len == 3);
    assert(extra_object.bytes == "a0" && extra.accounting.scratch_components.duplicate_indexes == 0);
    var declared = goose_wire_workspace::DecodeWorkspace {};
    var declared_doc = goose_wire_tape::DocumentOwner {};
    assert(!goose_wire_cbor::parse_document("\x9B\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF", declared_doc, declared,
        goose_wire_model::Limits { elements: 0xFFFFFFFFFFFFFFFE }));
    assert(declared.error.category == goose_wire_error::Category.LimitExceeded);
    assert(declared_doc.tokens.len == 0 && declared.accounting.peak_tokens == 0 && declared.frames.len == 0);
    var pair = goose_wire_workspace::DecodeWorkspace {};
    var pair_doc = goose_wire_tape::DocumentOwner {};
    assert(!goose_wire_cbor::parse_document("\xBB\x80\x00\x00\x00\x00\x00\x00\x00", pair_doc, pair,
        goose_wire_model::Limits { members: 0xFFFFFFFFFFFFFFFF }));
    assert(pair.error.category == goose_wire_error::Category.InvalidLength);
    assert(pair_doc.tokens.len == 0 && pair.accounting.peak_tokens == 0 && pair.frames.len == 0);
    var packed = goose_wire_workspace::DecodeWorkspace {};
    packed.limits.members = 0xFFFFFFFF;
    var packed_doc = goose_wire_tape::DocumentOwner {};
    assert(!goose_wire_msgpack::parse_document("\xDF\xFF\xFF\xFF\xFF", packed_doc, packed, goose_wire_msgpack::Options {}));
    assert(packed.error.category == goose_wire_error::Category.UnexpectedEnd);
    assert(packed_doc.tokens.len == 0 && packed.frames.len == 0);
    var counter = goose_wire_workspace::DecodeWorkspace {};
    counter.limits.elements = 0xFFFFFFFFFFFFFFFF;
    counter.limits.members = 0xFFFFFFFFFFFFFFFF;
    assert(goose_wire_workspace::admit_extent(counter, 0xFFFFFFFFFFFFFFFE, 1, counter.limits.elements, 0, "element limit"));
    assert(!goose_wire_workspace::admit_extent(counter, 0xFFFFFFFFFFFFFFFE, 2, counter.limits.elements, 19, "element limit"));
    assert(counter.error.category == goose_wire_error::Category.LimitExceeded && counter.error.offset == 19);
    assert(goose_wire_workspace::reset(counter));
    assert(goose_wire_workspace::admit_extent(counter, 0xFFFFFFFFFFFFFFFE, 1, counter.limits.members, 0, "member limit"));
    assert(!goose_wire_workspace::admit_extent(counter, 0xFFFFFFFFFFFFFFFE, 2, counter.limits.members, 20, "member limit"));
    assert(counter.error.offset == 20 && counter.tokens.len == 0 && counter.frames.len == 0);
}
fn decoded_string_limits() {
    var exact = goose_wire_workspace::DecodeWorkspace {};
    exact.limits.string_bytes = 2;
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_json::parse_document("\"\\u00e9\"", doc, exact));
    assert(doc.bytes == "\xC3\xA9" && exact.accounting.input_bytes == 8 && doc.decoded_text_bytes == 2);
    var extra = goose_wire_workspace::DecodeWorkspace {};
    extra.limits.string_bytes = 2;
    var other = goose_wire_tape::DocumentOwner {};
    assert(!goose_wire_json::parse_document("\"\\u00e9a\"", other, extra));
    assert(extra.error.category == goose_wire_error::Category.LimitExceeded && other.bytes == "\xC3\xA9");
    assert(other.decoded_text_bytes == 2 && other.tokens.len == 0);
    var cborws = goose_wire_workspace::DecodeWorkspace {};
    var cbordoc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_cbor::parse_document("\x62\xC3\xA9", cbordoc, cborws, goose_wire_model::Limits { string_bytes: 2 }));
    var shortws = goose_wire_workspace::DecodeWorkspace {};
    var shortdoc = goose_wire_tape::DocumentOwner {};
    assert(!goose_wire_cbor::parse_document("\x63\xC3\xA9a", shortdoc, shortws, goose_wire_model::Limits { string_bytes: 2 }));
    assert(shortws.error.category == goose_wire_error::Category.LimitExceeded && shortdoc.bytes.len == 0);
    var graph = goose_wire_descriptor::DescriptorGraph {};
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::TEXT });
    var postws = goose_wire_workspace::DecodeWorkspace {};
    var postdoc = goose_wire_tape::DocumentOwner {};
    var at: i64 = 0;
    assert(goose_wire_postcard::decode_next("\x02\xC3\xA9", at, graph, 0, postdoc, postws, goose_wire_model::Limits { string_bytes: 2 }));
    assert(at == 3 && postdoc.decoded_text_bytes == 2);
    var counter = goose_wire_workspace::DecodeWorkspace {};
    counter.limits.string_bytes = 0xFFFFFFFFFFFFFFFF;
    assert(goose_wire_workspace::admit_extent(counter, 0xFFFFFFFFFFFFFFFE, 1, counter.limits.string_bytes, 0, "string limit"));
    assert(!goose_wire_workspace::admit_extent(counter, 0xFFFFFFFFFFFFFFFE, 2, counter.limits.string_bytes, 21, "string limit"));
    assert(counter.error.offset == 21 && counter.bytes.len == 0 && counter.accounting.scratch_bytes == 0);
    assert(goose_wire_workspace::reset(counter));
    assert(goose_wire_tape::admit_byte_count(0x7FFFFFFFFFFFFFFE, 1, counter, 0));
    assert(!goose_wire_tape::admit_byte_count(0x7FFFFFFFFFFFFFFE, 2, counter, 22));
    assert(counter.error.category == goose_wire_error::Category.LimitExceeded && counter.accounting.scratch_bytes == 0);
}
fn numeric_and_diagnostic_limits() {
    var exact = goose_wire_workspace::DecodeWorkspace {};
    exact.limits.numeric_bytes = 2;
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_json::parse_document("12", doc, exact));
    assert(doc.bytes == "12" && doc.tokens.len == 1);
    var extra = goose_wire_workspace::DecodeWorkspace {};
    extra.limits.numeric_bytes = 2;
    var rejected = goose_wire_tape::DocumentOwner {};
    assert(!goose_wire_json::parse_document("123", rejected, extra));
    assert(extra.error.category == goose_wire_error::Category.LimitExceeded && rejected.bytes == "12" && rejected.tokens.len == 0);
    var counter = goose_wire_workspace::DecodeWorkspace {};
    counter.limits.numeric_bytes = 0xFFFFFFFFFFFFFFFF;
    let decimal, scanned = goose_wire_number::scan("12", counter);
    assert(scanned && decimal.digits == 2);
    assert(goose_wire_number::admit_bytes(goose_wire_number::MAX_NUMERIC_BYTES - 1, 1, counter, 0));
    assert(!goose_wire_number::admit_bytes(goose_wire_number::MAX_NUMERIC_BYTES - 1, 2, counter, 22));
    assert(counter.error.offset == 22 && counter.numeric_numerator.len == 0);
    assert(goose_wire_workspace::reset(counter));
    assert(!goose_wire_number::admit_bytes(0xFFFFFFFFFFFFFFFE, 2, counter, 23));
    assert(counter.error.category == goose_wire_error::Category.LimitExceeded && counter.accounting.work == 0);
    var detail: u8[>..<] = [];
    for i in 4097 { detail.push('x'); }
    var diag = goose_wire_workspace::DecodeWorkspace {};
    diag.limits.error_detail = 0xFFFFFFFF;
    diag.limits.work = 0;
    diag.limits.scratch_bytes = 0;
    assert(!goose_wire_workspace::fail(diag, goose_wire_error::Category.Range, 23, detail[..4096]));
    assert(diag.error.detail.len == 4096 && diag.accounting.error_detail_bytes == 4096);
    assert(goose_wire_workspace::reset(diag));
    assert(!goose_wire_workspace::fail(diag, goose_wire_error::Category.Range, 24, detail));
    assert(diag.error.detail.len == 4096 && diag.error.offset == 24);
    assert(diag.accounting.scratch_bytes == 0 && diag.accounting.work == 0);
}
fn output_piece_boundaries() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.JSON, goose_wire_model::Limits { pieces: 2 }, 0));
    var output = goose_wire_json::Output {};
    let first, a = goose_wire_json::add_piece(output, ws, 0, 0);
    let second, b = goose_wire_json::add_piece(output, ws, 0, 0);
    assert(a && b && first == 0 && second == 1 && output.pieces.len == 2);
    let retained = ws.accounting.scratch_bytes;
    let peak = ws.accounting.peak_components.normalization_metadata;
    let ignored, rejected = goose_wire_json::add_piece(output, ws, 0, 0);
    assert(!rejected && output.pieces.len == 2 && ws.accounting.scratch_bytes == retained);
    assert(ws.accounting.peak_components.normalization_metadata == peak && ws.error.category == goose_wire_error::Category.LimitExceeded);
    var index = goose_wire_workspace::DecodeWorkspace {};
    index.limits.pieces = 0xFFFFFFFFFFFFFFFF;
    assert(goose_wire_workspace::admit_pieces(index, 0xFFFFFFFE, 1, 0));
    assert(!goose_wire_workspace::admit_pieces(index, 0xFFFFFFFF, 1, 25));
    assert(index.error.offset == 25 && index.accounting.scratch_bytes == 0 && index.indices.len == 0);
    var directws = goose_wire_workspace::DecodeWorkspace {};
    var encoder = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::CBOR> {};
    assert(goose_wire_encode::begin(encoder, directws, goose_wire_model::Limits {}));
    encoder.events = 0xFFFFFFFF;
    assert(!goose_wire_encode::boolean(encoder, directws, true));
    assert(encoder.pieces.len == 0 && encoder.spool.len == 0 && directws.accounting.scratch_bytes == 0);
}
fn checked_arithmetic_and_charge_before() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, goose_wire_model::Limits {}, 0));
    var values: u64[>..<] = [];
    assert(goose_wire_workspace::reserve_array(ws, 4, 8, 0));
    values.resize(4, 0);
    let peak = ws.accounting.peak_scratch_bytes;
    assert(!goose_wire_workspace::reserve_array(ws, 0x2000000000000000, 8, 26));
    assert(values.len == 4 && ws.accounting.scratch_bytes == 32 && ws.accounting.peak_scratch_bytes == peak);
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.error.offset == 26);
    let a, a_ok = binary::read_bytes("abc", 0x7FFFFFFFFFFFFFFF, 2);
    let b, b_ok = binary::read_bytes("abc", -9223372036854775807 - 1, 1);
    let c, c_ok = binary::read_bytes("abc", 1, -9223372036854775807 - 1);
    assert(!a_ok && !b_ok && !c_ok && a.len == 0 && b.len == 0 && c.len == 0);
    var offsetws = goose_wire_workspace::DecodeWorkspace {};
    assert(!goose_wire_unicode::validate_text("abcd", offsetws, 0xFFFFFFFFFFFFFFFE));
    assert(offsetws.error.category == goose_wire_error::Category.LimitExceeded && offsetws.accounting.work == 0);
    var widthws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::begin(widthws, goose_wire_model::Format.MessagePack, goose_wire_model::Limits {}, 0));
    var widthout: u8[>..<] = [];
    assert(goose_wire_msgpack::emit(widthout, 0, 8, widthws));
    assert(widthout.len == 8 && widthws.accounting.output_bytes == 8);
    assert(!goose_wire_msgpack::emit(widthout, 0, 9, widthws));
    assert(widthout.len == 8 && widthws.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_workspace::reset(widthws));
    assert(goose_wire_workspace::begin(widthws, goose_wire_model::Format.MessagePack, goose_wire_model::Limits { work: 0 }, 0));
    assert(!goose_wire_msgpack::emit(widthout, 0, 0xFFFFFFFF, widthws));
    assert(widthout.len == 8 && widthws.error.category == goose_wire_error::Category.APIState && widthws.accounting.work == 0);
    var textws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::begin(textws, goose_wire_model::Format.JSON, goose_wire_model::Limits { work: 0 }, 0));
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_tape::begin(doc, textws, goose_wire_model::Domain.Wire, 0));
    var parser = goose_wire_json::Parser {};
    assert(!goose_wire_json::scalar_bytes(parser, doc, textws, "x"));
    assert(doc.bytes.len == 0 && doc.text_regions.len == 0 && textws.accounting.result_bytes == 0);
    var limbws = goose_wire_workspace::DecodeWorkspace {};
    limbws.limits.work = 0;
    limbws.numeric_numerator.push(7);
    assert(!goose_wire_numeric_limb::multiply(limbws.numeric_numerator, 10, 0, limbws, 27));
    assert(limbws.numeric_numerator.len == 1 && limbws.numeric_numerator[0] == 7 && limbws.accounting.work == 0);
    var hashws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::begin(hashws, goose_wire_model::Format.JSON, goose_wire_model::Limits { key_work: 0 }, 0));
    let hash, hashed = goose_wire_name_index::hash("name", hashws, 28);
    assert(!hashed && hashws.error.category == goose_wire_error::Category.LimitExceeded && hashws.accounting.key_work == 0);
    var replay = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::begin(replay, goose_wire_model::Format.Model, goose_wire_model::Limits { work: 0 }, 0));
    assert(!goose_wire_workspace::begin_candidate(replay, 29));
    assert(replay.accounting.candidates == 0 && replay.accounting.work == 0);
    var injected = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::configure_test_failure(injected, goose_wire_model::TestFailureMode.FailAt, 2));
    var encoder = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::CBOR> {};
    assert(goose_wire_encode::begin(encoder, injected, goose_wire_model::Limits {}));
    assert(!goose_wire_encode::boolean(encoder, injected, true));
    assert(injected.test_failure_plan.last_point == goose_wire_model::TestFailurePoint.OutputPiece);
    assert(encoder.pieces.len == 0 && encoder.spool.len == 0 && injected.accounting.scratch_bytes == 0);
}
fn long_utf8_cancellation() {
    var text: u8[>..<] = [];
    for i in 1024 { text.append("\xF0\x9F\x98\x80"); }
    // Keep a live container frame to exercise scratch unwind even though
    // syntax validation no longer allocates storage for the string payload.
    var input: u8[>..<] = ['[', '"'];
    input.append(text); input.append("\"]");
    var parsews = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::configure_test_cancellation(parsews, 128));
    let validated = goose_wire_json::validate(input, parsews);
    assert(!validated.valid && parsews.error.category == goose_wire_error::Category.Cancelled);
    assert(parsews.test_cancellation_plan.fired && parsews.accounting.input_bytes > 1 && parsews.accounting.input_bytes < input.len as u64);
    assert(parsews.accounting.cancellation_probe_work >= 128 && parsews.accounting.max_probe_block <= goose_wire_model::CANCELLATION_PROBE_WORK);
    assert(parsews.accounting.peak_scratch_bytes > 0 && parsews.accounting.scratch_bytes == 0 && parsews.accounting.result_bytes == 0);
    assert(parsews.accounting.scratch_components.decoded_text == 0);
    let spent = parsews.accounting.work;
    let completed = parsews.accounting.cancellation_probe_work;
    assert(goose_wire_workspace::release_scratch(parsews, 0, 0));
    assert(!goose_wire_workspace::fail(parsews, goose_wire_error::Category.Syntax, 999, "later error"));
    assert(parsews.error.category == goose_wire_error::Category.Cancelled && parsews.state == goose_wire_model::State.Cancelled);
    assert(parsews.accounting.work == spent && parsews.accounting.cancellation_probe_work == completed);
    var writews = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::configure_test_cancellation(writews, 64));
    var prefix: u8[>..<] = ['p'];
    assert(!goose_wire_json::write_string(text, prefix, writews));
    assert(prefix == "p" && writews.error.category == goose_wire_error::Category.Cancelled);
    assert(writews.accounting.cancellation_probe_work >= 64 && writews.accounting.cancellation_probe_work < text.len as u64);
    var copyws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::configure_test_cancellation(copyws, text.len as u64 * 2 + 64));
    var encoder = goose_wire_direct_json::Encoder {};
    assert(goose_wire_encode::begin(encoder, copyws, goose_wire_model::Limits {}));
    assert(!goose_wire_encode::text(encoder, copyws, text));
    assert(copyws.test_cancellation_plan.fired && copyws.accounting.cancellation_probe_work > text.len as u64 * 2);
    assert(encoder.output.len == 0 && copyws.accounting.result_bytes == 0);
    assert(copyws.error.category == goose_wire_error::Category.Cancelled && copyws.accounting.max_probe_block <= goose_wire_model::CANCELLATION_PROBE_WORK);
    var arenaws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::configure_test_cancellation(arenaws, 512));
    assert(goose_wire_workspace::begin(arenaws, goose_wire_model::Format.Model, goose_wire_model::Limits {}, 0));
    var arena = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_tape::begin(arena, arenaws, goose_wire_model::Domain.Model, 0));
    assert(!goose_wire_tape::append_bytes(arena, arenaws, text, 38, true));
    assert(arenaws.error.category == goose_wire_error::Category.Cancelled && arena.bytes.len == 512);
    assert(arenaws.accounting.cancellation_probe_work == arena.bytes.len as u64);
    assert(arenaws.accounting.max_probe_block == 256 && arena.decoded_text_bytes == 512);
    assert(arenaws.accounting.peak_components.decoded_text == 512);
    assert(arenaws.accounting.result_bytes == 512 + storage_size(goose_wire_tape::TextRegion { 0, 0, 0 }));
    let copy_work = arenaws.accounting.work;
    let copy_probes = arenaws.accounting.cancellation_probes;
    assert(goose_wire_tape::reset(arena, arenaws));
    assert(arenaws.accounting.result_bytes == 0 && arenaws.accounting.result_components.decoded_text == 0);
    assert(arenaws.accounting.work == copy_work && arenaws.accounting.cancellation_probes == copy_probes);
    assert(arenaws.accounting.peak_components.decoded_text == 512);
}
fn exact_numeric_cancellation() {
    var text: u8[>..<] = [];
    for i in 4090 { text.push('1'); }
    text.append("e-4089");
    assert(text.len == 4096);
    var scanws = goose_wire_workspace::DecodeWorkspace {};
    scanws.limits.numeric_bytes = 4096;
    let decimal, valid = goose_wire_number::scan(text, scanws);
    assert(valid && decimal.digits == 4090);
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::configure_test_cancellation(ws, 1024));
    let saved = goose_wire_workspace::mark(ws);
    let bits, converted = goose_wire_number::exact_bits(text, decimal, 52, 1023, -1074, 0x7FF0000000000000, ws, 37);
    assert(!converted && ws.error.category == goose_wire_error::Category.Cancelled && ws.error.offset == 37);
    assert(ws.test_cancellation_plan.fired && ws.accounting.cancellation_probe_work >= 1024 && ws.accounting.cancellation_probe_work < 1280);
    assert(ws.accounting.max_probe_block <= 128 && ws.accounting.max_probe_block <= goose_wire_model::CANCELLATION_PROBE_WORK);
    assert(ws.numeric_numerator.len == 0 && ws.numeric_denominator.len == 0 && ws.numeric_comparison.len == 0);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.peak_scratch_bytes > 0);
    let spent = ws.accounting.work;
    let peak = ws.accounting.peak_scratch_bytes;
    let probes = ws.accounting.cancellation_probes;
    assert(goose_wire_workspace::restore(ws, saved));
    assert(ws.accounting.work == spent && ws.accounting.peak_scratch_bytes == peak && ws.accounting.cancellation_probes == probes);
    assert(goose_wire_workspace::reset(ws));
    let number, recovered = goose_wire_number::parse_f64("1.25", ws);
    assert(recovered && number == 1.25);
}
struct ShortSink { bytes: u8[..64] = [], calls: u32 = 0 }
fn captured(value: u8, writer: goose_wire_stream::CapturedWriter&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    assert(value == 7);
    return goose_wire_stream::append(writer, ws, "abcdefghij");
}
fn accept_two(sink: ShortSink&, bytes: const u8[:]) -> goose_wire_stream::SinkPoll {
    sink.calls++;
    let count = min(bytes.len, 2);
    for byte in bytes[..count] { sink.bytes.push(byte); }
    return goose_wire_stream::SinkPoll { count as u64, goose_wire_stream::PollStatus.Ready };
}
fn stream_cancellation_prefix() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::configure_test_cancellation(ws, 13));
    var writer = goose_wire_stream::CapturedWriter {};
    var sink = ShortSink {};
    var lease = goose_wire_stream::SinkLease<ShortSink> { state: sink };
    let value: u8 = 7;
    assert(goose_wire_stream::capture(writer, ws, 9, value, captured));
    assert(ws.accounting.cancellation_probe_work == 10);
    assert(goose_wire_stream::drain(writer, ws, 0, 9, lease, accept_two) == goose_wire_stream::DrainStatus.Error);
    assert(sink.bytes == "abcdef" && sink.calls == 3 && writer.progress.bytes_written == 6);
    assert(ws.error.category == goose_wire_error::Category.Cancelled && writer.progress.state == goose_wire_model::State.Cancelled);
    assert(ws.accounting.max_probe_block <= goose_wire_model::CANCELLATION_PROBE_WORK);
    let work = ws.accounting.work;
    let completed = ws.accounting.cancellation_probe_work;
    let peak = ws.accounting.peak_components.byte_spool;
    assert(goose_wire_stream::reset(writer, ws));
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.scratch_components.byte_spool == 0);
    assert(ws.accounting.work == work && ws.accounting.cancellation_probe_work == completed && ws.accounting.peak_components.byte_spool == peak);
    // A schema-directed unit body has no bytes: cancellation still runs at
    // finalization, even though the ordinary sink-poll loop has no iterations.
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Postcard, goose_wire_model::Limits {}, 10));
    var empty = goose_wire_stream::DrainState {};
    assert(goose_wire_stream::bind(empty, ws));
    sink = ShortSink {};
    ws.cancelled = true;
    assert(goose_wire_stream::poll(empty, "", true, ws, lease, accept_two) == goose_wire_stream::DrainStatus.Error);
    assert(ws.error.category == goose_wire_error::Category.Cancelled && sink.calls == 0 && empty.bytes_written == 0);
}
fn utf8_block_edges() {
    var input: u8[>..<] = [];
    var ws = goose_wire_workspace::DecodeWorkspace {};
    for n in 252..258 {
        input.resize(n, 'x');
        for scalar in ["\xC2\x80", "\xE0\xA0\x80", "\xF4\x8F\xBF\xBF"] {
            input.append(scalar);
            input.append("abc");
            assert(goose_wire_workspace::reset(ws));
            assert(goose_wire_unicode::validate_text(input, ws, 17));
            assert(ws.accounting.work == input.len as u64 && ws.accounting.cancellation_probe_work == input.len as u64);
            assert(ws.accounting.max_probe_block <= goose_wire_model::CANCELLATION_PROBE_WORK);
            input.resize(n, 0);
        }
        for bad in ["\xC2", "\xE0\x9F\x80", "\xED\xA0\x80", "\xF4\x90\x80\x80", "\xF0\x80\x80\x80\x80"] {
            input.append(bad);
            assert(goose_wire_workspace::reset(ws));
            assert(!goose_wire_unicode::validate_text(input, ws, 17));
            assert(ws.error.category == goose_wire_error::Category.InvalidText && ws.error.offset == 17 + n as u64);
            input.resize(n, 0);
        }
    }
    assert(goose_wire_workspace::reset(ws));
    ws.limits.work = 3;
    assert(!goose_wire_unicode::validate_text("ab\xFFcd", ws, 10));
    assert(ws.error.category == goose_wire_error::Category.InvalidText && ws.error.offset == 12);
    assert(goose_wire_workspace::reset(ws));
    ws.limits.work = 3;
    assert(!goose_wire_unicode::validate_text("abc\xFF", ws, 10));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.error.offset == 13);
}
fn main() {
    output_bytes();
    depth_boundaries();
    element_and_member_limits();
    decoded_string_limits();
    numeric_and_diagnostic_limits();
    output_piece_boundaries();
    checked_arithmetic_and_charge_before();
    long_utf8_cancellation();
    exact_numeric_cancellation();
    stream_cancellation_prefix();
    utf8_block_edges();
    print("independent exact/one-past/overflow admissions and bounded cancellation passed");
}
