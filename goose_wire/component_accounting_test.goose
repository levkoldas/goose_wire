import std;
import model;
import error;
import workspace;
import tape;
import json_format;
import cbor;
import cbor_keys;
import msgpack;
import stream;
import encode;
import value;

// DOCX §21 paragraph 1068: peaks describe simultaneous live acquisitions, not
// cumulative allocations or sums of independent owner high-water marks.
fn simultaneous_scopes() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, goose_wire_model::Limits {}, 0));
    let kind = goose_wire_model::MemoryComponent.NormalizationMetadata;
    assert(goose_wire_workspace::reserve_component(ws, kind, 12, 0));
    assert(goose_wire_workspace::release_component_scratch(ws, kind, 12, 0));
    assert(goose_wire_workspace::reserve_result(ws, 9, 0));
    assert(goose_wire_workspace::retain_component(ws, kind, 9, true, 0));
    assert(ws.accounting.peak_components.normalization_metadata == 12);
    let saved = goose_wire_workspace::mark(ws);
    assert(goose_wire_workspace::reserve_component(ws, kind, 7, 0));
    assert(ws.accounting.peak_components.normalization_metadata == 16);
    let consumed = ws.accounting.work;
    assert(goose_wire_workspace::restore(ws, saved));
    assert(ws.accounting.scratch_components.normalization_metadata == 0);
    assert(ws.accounting.result_components.normalization_metadata == 9);
    assert(ws.accounting.peak_components.normalization_metadata == 16 && ws.accounting.work == consumed);
    assert(goose_wire_workspace::release_component(ws, kind, 9, true, 0));
    assert(goose_wire_workspace::release_result(ws, 9, 0));
    assert(ws.accounting.result_components.normalization_metadata == 0);
    assert(ws.accounting.peak_components.normalization_metadata == 16);
    assert(goose_wire_workspace::reset(ws));
    assert(ws.accounting.peak_components.normalization_metadata == 0);
}
fn mixed_text_arena() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, goose_wire_model::Limits {}, 0));
    assert(goose_wire_tape::begin(doc, ws, goose_wire_model::Domain.Model, 0));
    assert(goose_wire_tape::append_bytes(doc, ws, "abc", 0, true));
    assert(goose_wire_tape::append_bytes(doc, ws, "de", 0, true));
    assert(doc.text_regions.len == 1 && doc.decoded_text_bytes == 5);
    assert(goose_wire_tape::append_bytes(doc, ws, "123", 0));
    assert(goose_wire_tape::append_bytes(doc, ws, "xy", 0, true));
    assert(doc.text_regions.len == 2 && ws.accounting.result_components.decoded_text == 7);
    assert(ws.accounting.peak_components.decoded_text == 7);
    let reserved = ws.accounting.result_bytes;
    assert(goose_wire_tape::truncate(doc, ws, 0, 9, 0));
    assert(doc.decoded_text_bytes == 6 && ws.accounting.result_components.decoded_text == 6);
    assert(ws.accounting.result_bytes == reserved - 1);
    assert(goose_wire_tape::truncate(doc, ws, 0, 6, 0));
    assert(doc.decoded_text_bytes == 5 && doc.text_regions.len == 1);
    assert(goose_wire_tape::truncate(doc, ws, 0, 2, 0));
    assert(doc.decoded_text_bytes == 2 && ws.accounting.result_components.decoded_text == 2);
    assert(ws.accounting.peak_components.decoded_text == 7);
    assert(goose_wire_tape::reset(doc, ws));
    assert(ws.accounting.result_bytes == 0 && ws.accounting.result_components.decoded_text == 0);
    assert(ws.accounting.peak_components.decoded_text == 7);
}
fn copied_arena_overlap() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var source = goose_wire_tape::DocumentOwner {};
    var target = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, goose_wire_model::Limits {}, 0));
    assert(goose_wire_tape::begin(source, ws, goose_wire_model::Domain.Model, 0));
    assert(goose_wire_tape::append_bytes(source, ws, "name", 0, true));
    assert(goose_wire_tape::append_bytes(source, ws, "123", 0));
    assert(goose_wire_tape::append_bytes(source, ws, "data", 0, true));
    assert(goose_wire_tape::begin(target, ws, goose_wire_model::Domain.Model, 0));
    assert(goose_wire_tape::append_document_bytes(target, source, ws, 0));
    assert(target.bytes == source.bytes && target.decoded_text_bytes == 8);
    assert(ws.accounting.result_components.decoded_text == 16 && ws.accounting.peak_components.decoded_text == 16);
    assert(goose_wire_tape::reset(source, ws));
    assert(ws.accounting.result_components.decoded_text == 8 && ws.accounting.peak_components.decoded_text == 16);
    assert(goose_wire_tape::reset(target, ws));
    assert(ws.accounting.result_components.decoded_text == 0);
}
fn nested_duplicate_indexes() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_workspace::configure_name_profile(ws, goose_wire_model::DynamicNameProfile.BoundedSort));
    assert(goose_wire_json::parse_document("{\"a\":{\"a\":0,\"b\":0,\"c\":0,\"d\":0,\"e\":0,\"f\":0,\"g\":0,\"h\":0,\"i\":0},\"b\":0,\"c\":0,\"d\":0,\"e\":0,\"f\":0,\"g\":0,\"h\":0,\"i\":0}", doc, ws));
    // Nine names select the sorted path (up to eight use linear comparison).
    // Outer key a (4), nine inner keys (36), and inner merge scratch (36)
    // coexist: 76, not two independent 72-byte object peaks added together.
    // The later outer merge uses 72 after the inner indexes have been released.
    assert(ws.accounting.peak_components.duplicate_indexes == 76);
    assert(ws.accounting.peak_scratch_bytes == 2 * 30 + 76);
    assert(ws.accounting.scratch_components.duplicate_indexes == 0);
    assert(ws.accounting.result_components.decoded_text == 18 && ws.accounting.peak_components.decoded_text == 18);
    assert(goose_wire_tape::reset(doc, ws));
    assert(ws.accounting.result_components.decoded_text == 0);
    assert(ws.accounting.peak_components.duplicate_indexes == 76);
    assert(goose_wire_workspace::reset(ws));
    let validation = goose_wire_json::validate("{\"a\":1,\"b\":2,\"c\":3,\"d\":4,\"e\":5,\"f\":6,\"g\":7,\"h\":8,\"a\":9}", ws);
    assert(!validation.valid && ws.error.category == goose_wire_error::Category.DuplicateField);
    assert(ws.accounting.scratch_components.decoded_text == 0 && ws.accounting.scratch_components.duplicate_indexes == 0);
    assert(ws.accounting.peak_components.decoded_text == 9 && ws.accounting.peak_components.duplicate_indexes == 72);
}
fn semantic_metadata_acquisition() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_cbor::parse_document("\xA2\x01\x02\x03\x04", doc, ws, goose_wire_model::Limits {}));
    assert(goose_wire_workspace::reset(ws));
    let saved = goose_wire_workspace::mark(ws);
    var view = goose_wire_cbor_keys::SemanticKeyView {};
    assert(goose_wire_cbor_keys::build(view, doc, ws));
    let expected = doc.tokens.len as u64 * (storage_size(goose_wire_cbor_keys::Node {}) + 4) + view.order.len as u64 * 4;
    assert(view.metadata_bytes == expected);
    assert(ws.accounting.scratch_components.normalization_metadata == expected);
    assert(ws.accounting.peak_components.normalization_metadata == expected);
    assert(ws.accounting.peak_components.duplicate_indexes == 8);
    assert(goose_wire_workspace::restore(ws, saved));
    assert(ws.accounting.scratch_components.normalization_metadata == 0);
    assert(ws.accounting.peak_components.normalization_metadata == expected);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_msgpack::semantic_keys(doc, ws, false, 0));
    assert(ws.accounting.peak_components.normalization_metadata == doc.tokens.len as u64 * 4);
    assert(ws.accounting.peak_components.duplicate_indexes == doc.tokens.len as u64 * 12);
    assert(ws.accounting.scratch_components.normalization_metadata == 0 && ws.accounting.scratch_components.duplicate_indexes == 0);
}
fn bounded_spool_and_overflow() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var writer = goose_wire_stream::CapturedWriter {};
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, goose_wire_model::Limits {}, 0));
    assert(goose_wire_stream::bind(writer.progress, ws));
    assert(goose_wire_stream::append(writer, ws, "abc"));
    assert(goose_wire_stream::append(writer, ws, "de"));
    assert(ws.accounting.scratch_components.byte_spool == 5 && ws.accounting.peak_components.byte_spool == 5);
    assert(!goose_wire_stream::cancel(writer, ws));
    assert(goose_wire_stream::reset(writer, ws));
    assert(ws.accounting.scratch_components.byte_spool == 0 && ws.accounting.peak_components.byte_spool == 5);
    assert(goose_wire_workspace::reset(ws));
    ws.accounting.scratch_components.byte_spool = 0xFFFFFFFFFFFFFFFE;
    assert(goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.ByteSpool, 1, false, 0));
    assert(!goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.ByteSpool, 1, true, 9));
    assert(ws.accounting.scratch_components.byte_spool == 0xFFFFFFFFFFFFFFFF && ws.accounting.result_components.byte_spool == 0);
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.error.offset == 9);
}
fn binary_text_not_opaque_bytes() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_cbor::parse_document("\x82\x63abc\x43xyz", doc, ws, goose_wire_model::Limits {}));
    assert(ws.accounting.result_components.decoded_text == 3 && ws.accounting.peak_components.decoded_text == 3);
    assert(goose_wire_tape::reset(doc, ws));
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_msgpack::parse_document("\x92\xA3abc\xC4\x03xyz", doc, ws, goose_wire_msgpack::Options {}));
    assert(ws.accounting.result_components.decoded_text == 3 && ws.accounting.peak_components.decoded_text == 3);
}
fn text_admission_and_scanner_boundary() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    let exact = storage_size(goose_wire_tape::TextRegion { 0, 0, 0 }) + 1;
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, goose_wire_model::Limits { result_bytes: exact }, 0));
    assert(goose_wire_tape::begin(doc, ws, goose_wire_model::Domain.Model, 0));
    assert(goose_wire_tape::append_bytes(doc, ws, "a", 0, true));
    assert(!goose_wire_tape::append_bytes(doc, ws, "b", 8, true));
    assert(doc.bytes == "a" && doc.decoded_text_bytes == 1 && doc.text_regions.len == 1);
    assert(ws.accounting.result_bytes == exact && ws.accounting.result_components.decoded_text == 1);
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.error.offset == 8);
    assert(goose_wire_tape::reset(doc, ws));
    assert(ws.accounting.result_bytes == 0 && ws.accounting.result_components.decoded_text == 0);
    for limit in 24..34 {
        var scalar_ws = goose_wire_workspace::DecodeWorkspace {};
        var block_ws = goose_wire_workspace::DecodeWorkspace {};
        scalar_ws.limits.result_bytes = limit as u64;
        block_ws.limits.result_bytes = limit as u64;
        var scalar_doc = goose_wire_tape::DocumentOwner {};
        var block_doc = goose_wire_tape::DocumentOwner {};
        var scalar = goose_wire_json::Parser { scanner: goose_wire_json::Scanner.Scalar };
        var block_parser = goose_wire_json::Parser { scanner: goose_wire_json::Scanner.Block };
        assert(goose_wire_json::begin(scalar, scalar_doc, scalar_ws));
        assert(goose_wire_json::begin(block_parser, block_doc, block_ws));
        let a = goose_wire_json::feed(scalar, "\"abcdefgh\"", true, scalar_doc, scalar_ws);
        let b = goose_wire_json::feed(block_parser, "\"abcdefgh\"", true, block_doc, block_ws);
        assert(a.status == b.status && a.consumed == b.consumed);
        assert(scalar_ws.error.category == block_ws.error.category && scalar_ws.error.offset == block_ws.error.offset);
        assert(scalar_ws.accounting.peak_components.decoded_text == block_ws.accounting.peak_components.decoded_text);
    }
}
fn frozen_text_not_annotations() {
    var source_ws = goose_wire_workspace::DecodeWorkspace {};
    var source = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_encode::begin(source, source_ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(source, source_ws, goose_wire_model::NEWTYPE, true, 1, 7));
    assert(goose_wire_encode::identity(source, source_ws, 0, "Greeting", ""));
    assert(goose_wire_encode::text(source, source_ws, "Ada"));
    assert(goose_wire_encode::end_compound(source, source_ws));
    assert(goose_wire_encode::finish(source, source_ws));
    assert(source_ws.accounting.result_components.decoded_text == 3);
    var ws = goose_wire_workspace::DecodeWorkspace {};
    match goose_wire_value::materialize(goose_wire_tape::root(source), ws) {
        Error failure => { print(failure.error.detail); assert(false); },
        Value result => {
            assert(ws.accounting.result_components.decoded_text == 3);
            var clone = goose_wire_tape::DocumentOwner {};
            assert(goose_wire_value::load(result.value, clone, ws, goose_wire_model::Limits {}));
            assert(clone.bytes == "GreetingAda" && clone.decoded_text_bytes == 3);
            assert(ws.accounting.result_components.decoded_text == 6 && ws.accounting.peak_components.decoded_text == 6);
            assert(goose_wire_tape::reset(clone, ws));
            assert(ws.accounting.result_components.decoded_text == 3 && ws.accounting.peak_components.decoded_text == 6);
        },
    }
}
fn main() {
    simultaneous_scopes();
    mixed_text_arena();
    copied_arena_overlap();
    nested_duplicate_indexes();
    semantic_metadata_acquisition();
    bounded_spool_and_overflow();
    binary_text_not_opaque_bytes();
    text_admission_and_scanner_boundary();
    frozen_text_not_annotations();
    print("simultaneous semantic component accounting passed");
}
