import std;
import model;
import error;
import workspace;
import tape;
import encode;
import decode;
import json_format;
import cbor;
import cbor_stream;
import msgpack;
import msgpack_stream;
import descriptor;
import postcard;

fn field(parent: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, expected: const u8[:]) -> goose_wire_decode::Cursor {
    let key, found = goose_wire_decode::next_key(parent, ws);
    assert(found);
    let text, accepted = goose_wire_decode::text(key, ws);
    assert(accepted && text == expected);
    assert(goose_wire_decode::finish_child(parent, key, ws));
    let value, exists = goose_wire_decode::next_value(parent, ws);
    assert(exists);
    return value;
}
fn assert_span(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, index: u32, start: u64, end: u64) {
    let source, found = goose_wire_tape::span(goose_wire_tape::ValueRef { doc, doc.epoch, index }, ws);
    assert(found && source.start == start && source.end == end);
}
fn nested_range() {
    let input = "  {\"outer\":[0,{\"a~\\/b\":300}]} \n";
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_json::parse_document(input, doc, ws));
    assert(doc.spans.len == doc.tokens.len && doc.source_length == input.len as u64);
    assert_span(doc, ws, 0, 2, 29);
    assert_span(doc, ws, 2, 11, 28);
    assert_span(doc, ws, 4, 14, 27);
    assert_span(doc, ws, 6, 23, 26);
    assert(goose_wire_workspace::reset(ws));
    let root, made = goose_wire_decode::make(goose_wire_tape::root(doc), ws);
    assert(made && goose_wire_decode::open(root, ws, true));
    let array = field(root, ws, "outer");
    assert(goose_wire_decode::open(array, ws, false));
    let first, found_first = goose_wire_decode::next_element(array, ws);
    assert(found_first);
    let zero, accepted_zero = goose_wire_decode::unsigned(first, ws, 8);
    assert(accepted_zero && zero == 0 && goose_wire_decode::finish_child(array, first, ws));
    let object, found_object = goose_wire_decode::next_element(array, ws);
    assert(found_object && goose_wire_decode::open(object, ws, true));
    let number = field(object, ws, "a~/b");
    let value, accepted = goose_wire_decode::unsigned(number, ws, 8);
    assert(!accepted && ws.error.category == goose_wire_error::Category.Range);
    assert(ws.error.has_token && ws.error.token == 6 && ws.error.offset == 23);
    assert(ws.error.format == goose_wire_model::Format.JSON && ws.error.path.len == 3);
    var pointer: u8[>..<] = [];
    assert(goose_wire_error::json_pointer(pointer, ws.error) && pointer == "/outer/1/a~0~1b");
    assert(goose_wire_tape::reset(doc, ws));
    assert(doc.spans.len == 0 && doc.source_length == 0 && doc.bytes.len == 0);
    pointer.resize(0, 0);
    assert(goose_wire_error::json_pointer(pointer, ws.error) && pointer == "/outer/1/a~0~1b");
    assert(ws.error.offset == 23 && ws.error.category == goose_wire_error::Category.Range);
    assert(!goose_wire_tape::valid(number.value));
    assert(goose_wire_workspace::reset(ws));
    let stale, located = goose_wire_tape::span(number.value, ws);
    assert(!located && ws.error.category == goose_wire_error::Category.APIState);
}
fn missing_and_explicit_paths() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_json::parse_document(" {\"nested\":{}}  ", doc, ws));
    assert(goose_wire_workspace::reset(ws));
    let root, made = goose_wire_decode::make(goose_wire_tape::root(doc), ws);
    assert(made && goose_wire_decode::open(root, ws, true));
    let nested = field(root, ws, "nested");
    assert(!goose_wire_workspace::fail(ws, goose_wire_error::Category.MissingField, 0, "required field absent"));
    assert(!goose_wire_decode::decorate_error(nested.value, ws));
    assert(ws.error.has_token && ws.error.token == 2 && ws.error.offset == 13);
    var pointer: u8[>..<] = [];
    assert(goose_wire_error::json_pointer(pointer, ws.error) && pointer == "/nested");
    assert(!goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 99, "later failure"));
    assert(!goose_wire_decode::decorate_error(root.value, ws));
    assert(ws.error.category == goose_wire_error::Category.MissingField && ws.error.offset == 13 && ws.error.token == 2);
    assert(goose_wire_workspace::reset(ws));
    ws.path.push(goose_wire_error::Segment { goose_wire_error::SegmentKind.Index, 42 });
    let cursor, accepted = goose_wire_decode::make(goose_wire_tape::root(doc), ws);
    assert(accepted);
    let value, valid = goose_wire_decode::unsigned(cursor, ws, 8);
    assert(!valid && ws.error.category == goose_wire_error::Category.TypeMismatch && ws.error.offset == 1);
    pointer.resize(0, 0);
    assert(goose_wire_error::json_pointer(pointer, ws.error) && pointer == "/42");
}
fn json_stream_spans() {
    let input = " [\"x\",-12,true,null,{}] ";
    var expected_ws = goose_wire_workspace::DecodeWorkspace {};
    var expected = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_json::parse_document(input, expected, expected_ws));
    for split in 0..(input.len + 1) {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var doc = goose_wire_tape::DocumentOwner {};
        var parser = goose_wire_json::Parser {};
        assert(goose_wire_json::begin(parser, doc, ws));
        assert(goose_wire_json::feed(parser, input[..split], false, doc, ws).status == goose_wire_json::Status.NeedInput);
        assert(goose_wire_json::feed(parser, input[split..], true, doc, ws).status == goose_wire_json::Status.ValueComplete);
        assert(doc.source_length == expected.source_length && doc.spans == expected.spans);
        assert_span(doc, ws, 0, 1, 23);
        assert_span(doc, ws, 1, 2, 5);
        assert_span(doc, ws, 2, 6, 9);
        assert_span(doc, ws, 3, 10, 14);
        assert_span(doc, ws, 4, 15, 19);
        assert_span(doc, ws, 5, 20, 22);
    }
}
fn cbor_spans(input: const u8[:]) {
    var expected_ws = goose_wire_workspace::DecodeWorkspace {};
    var expected = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_cbor::parse_document(input, expected, expected_ws, goose_wire_model::Limits {}));
    for split in 0..(input.len + 1) {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var doc = goose_wire_tape::DocumentOwner {};
        var parser = goose_wire_cbor_stream::Parser {};
        assert(goose_wire_cbor_stream::begin(parser, doc, ws));
        assert(goose_wire_cbor_stream::feed(parser, input[..split], false, doc, ws).status == goose_wire_cbor_stream::Status.NeedInput);
        assert(goose_wire_cbor_stream::feed(parser, input[split..], true, doc, ws).status == goose_wire_cbor_stream::Status.ValueComplete);
        assert(doc.spans == expected.spans && doc.source_length == input.len as u64);
    }
}
fn binary_spans() {
    cbor_spans("\x82\x01\xA1\x61x\x19\x01\x2C");
    cbor_spans("\x9F\xBF\x61x\x7F\x61a\x61b\xFF\xFF\xFF");
    let input = "\x92\x01\x81\xA1x\xCD\x01\x2C";
    var expected_ws = goose_wire_workspace::DecodeWorkspace {};
    var expected = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_msgpack::parse_document(input, expected, expected_ws, goose_wire_msgpack::Options {}));
    assert_span(expected, expected_ws, 0, 0, 8);
    assert_span(expected, expected_ws, 2, 2, 8);
    assert_span(expected, expected_ws, 4, 5, 8);
    for split in 0..(input.len + 1) {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var doc = goose_wire_tape::DocumentOwner {};
        var parser = goose_wire_msgpack_stream::Parser {};
        assert(goose_wire_msgpack_stream::begin(parser, doc, ws));
        assert(goose_wire_msgpack_stream::feed(parser, input[..split], false, doc, ws).status == goose_wire_msgpack_stream::Status.NeedInput);
        assert(goose_wire_msgpack_stream::feed(parser, input[split..], true, doc, ws).status == goose_wire_msgpack_stream::Status.ValueComplete);
        assert(doc.spans == expected.spans && doc.source_length == input.len as u64);
    }
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var offset: u64 = 1;
    assert(goose_wire_msgpack::parse_next("\x00\x91\xC3", offset, doc, ws, goose_wire_msgpack::Options {}));
    assert(offset == 3 && doc.source_length == 3);
    assert_span(doc, ws, 0, 1, 3);
    assert(goose_wire_workspace::reset(ws));
    let root, made = goose_wire_decode::make(goose_wire_tape::root(doc), ws);
    assert(made && goose_wire_decode::open(root, ws, false));
    let child, found = goose_wire_decode::next_element(root, ws);
    assert(found);
    let number, accepted = goose_wire_decode::unsigned(child, ws, 8);
    assert(!accepted && ws.error.category == goose_wire_error::Category.TypeMismatch && ws.error.offset == 2);
    assert(ws.error.has_token && ws.error.token == 1 && ws.error.path[0].id == 0);
}
fn postcard_spans() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::U16 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 1, kind: goose_wire_model::STRUCT, field_count: 1 });
    graph.strings.append("n");
    graph.fields.push(goose_wire_descriptor::FieldDescriptor { id: 0, declared_type_id: 0, type_id: 0, name_length: 1 });
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var offset: i64 = 1;
    assert(goose_wire_postcard::decode_next("\x00\xAC\x02", offset, graph, 1, doc, ws, goose_wire_model::Limits {}));
    assert(offset == 3 && doc.spans.len == 3 && doc.source_length == 3);
    assert_span(doc, ws, 0, 1, 3);
    assert_span(doc, ws, 1, 1, 1);
    assert_span(doc, ws, 2, 1, 3);
    assert(goose_wire_workspace::reset(ws));
    let root, made = goose_wire_decode::make(goose_wire_tape::root(doc), ws);
    assert(made && goose_wire_decode::open(root, ws, true));
    let number = field(root, ws, "n");
    let value, accepted = goose_wire_decode::unsigned(number, ws, 8);
    assert(!accepted && ws.error.category == goose_wire_error::Category.Range && ws.error.offset == 1);
    var pointer: u8[>..<] = [];
    assert(goose_wire_error::json_pointer(pointer, ws.error) && pointer == "/n");
}
fn syntax_offsets_and_admission() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(!goose_wire_json::parse_document("[1,]", doc, ws));
    assert(ws.error.category == goose_wire_error::Category.Syntax && ws.error.offset == 3);
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_cbor::parse_document("\x81\x18", doc, ws, goose_wire_model::Limits {}));
    assert(ws.error.category == goose_wire_error::Category.UnexpectedEnd && ws.error.offset == 2);
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_msgpack::parse_document("\x91\xC1", doc, ws, goose_wire_msgpack::Options {}));
    assert(ws.error.category == goose_wire_error::Category.Syntax && ws.error.offset == 1);
    assert(goose_wire_workspace::reset(ws));
    ws.limits.result_bytes = 47;
    assert(!goose_wire_json::parse_document("true", doc, ws));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && doc.tokens.len == 0 && doc.spans.len == 0);
    assert(goose_wire_workspace::reset(ws));
    ws.limits = goose_wire_model::Limits {};
    assert(goose_wire_tape::begin(doc, ws, goose_wire_model::Domain.Wire, 0));
    assert(goose_wire_tape::append_span(doc, ws, goose_wire_model::Token { kind: goose_wire_model::BOOL, next: 1 }, 3, 4));
    doc.source_length = 3;
    assert(!goose_wire_tape::finalize(doc, ws));
    assert(ws.error.category == goose_wire_error::Category.InvalidLength);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_encode::begin(doc, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::boolean(doc, ws, true) && goose_wire_encode::finish(doc, ws));
    assert(doc.spans.len == 0);
    let tokens: goose_wire_model::Token[1] = [doc.tokens[0]];
    assert(bytes_of(tokens).len == 32);
}
fn candidate_errors() {
    var set = goose_wire_error::CandidateErrors {};
    var mismatch = goose_wire_error::Error {};
    assert(!goose_wire_error::set(mismatch, goose_wire_error::Category.Range, goose_wire_model::Format.JSON, 9, "first", 4096));
    mismatch.path.push(goose_wire_error::Segment { goose_wire_error::SegmentKind.Index, 1 });
    assert(goose_wire_error::retain_candidate(set, mismatch, 2, 4, 8, 4096));
    mismatch.offset = 12;
    assert(goose_wire_error::retain_candidate(set, mismatch, 1, 4, 8, 4096));
    assert(set.best_variant == 1 && set.best.offset == 12);
    mismatch.path.push(goose_wire_error::Segment { goose_wire_error::SegmentKind.Index, 2 });
    assert(goose_wire_error::retain_candidate(set, mismatch, 3, 4, 8, 4096));
    assert(set.best_variant == 3);
    mismatch.offset = 20;
    assert(goose_wire_error::retain_candidate(set, mismatch, 7, 5, 8, 4096));
    assert(set.best_variant == 7);
    for i in 0..20 { assert(goose_wire_error::retain_candidate(set, mismatch, i as u32, 1, 100, 4096)); }
    assert(set.causes.len == 8 && set.detail.len <= 4096);
    let failure = goose_wire_error::no_matching(set, goose_wire_model::Format.JSON, 0);
    assert(failure.category == goose_wire_error::Category.NoMatchingVariant && failure.offset == 20);
    assert(failure.path.len == 2 && failure.causes.len == 8);
    let cause = failure.causes[0];
    assert(failure.detail[(cause.detail_start as i64)..((cause.detail_start + cause.detail_length) as i64)] == "first");
    mismatch.category = goose_wire_error::Category.LimitExceeded;
    assert(!goose_wire_error::retain_candidate(set, mismatch, 0, 100, 8, 4096));
    assert(set.best_variant == 7);
    var bounded = goose_wire_error::CandidateErrors {};
    mismatch.category = goose_wire_error::Category.Conversion;
    while mismatch.detail.len < 4096 { mismatch.detail.push('x'); }
    for i in 0..10 { assert(goose_wire_error::retain_candidate(bounded, mismatch, i as u32, 0, 8, 4096)); }
    assert(bounded.detail.len == 4096 && bounded.causes.len == 8);
    assert(bounded.causes[0].detail_length == 4096 && bounded.causes[1].detail_length == 0);
    var silent = goose_wire_error::CandidateErrors {};
    assert(goose_wire_error::retain_candidate(silent, mismatch, 0, 0, 0, 4096));
    assert(silent.have_best && silent.causes.len == 0 && silent.detail.len == 0);
}
fn main() {
    nested_range();
    missing_and_explicit_paths();
    json_stream_spans();
    binary_spans();
    postcard_spans();
    syntax_offsets_and_admission();
    candidate_errors();
    let line, column, located = goose_wire_error::line_column("one\né?", 6);
    assert(located && line == 2 && column == 3);
    let eof_line, eof_column, eof = goose_wire_error::line_column("", 0);
    assert(eof && eof_line == 1 && eof_column == 1);
    let invalid_line, invalid_column, invalid = goose_wire_error::line_column("x", 2);
    assert(!invalid && invalid_line == 0 && invalid_column == 0);
    print("owned typed diagnostics, source spans and candidate causes passed");
}
