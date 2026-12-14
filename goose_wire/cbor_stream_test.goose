import std;
import model;
import error;
import workspace;
import tape;
import cbor;
import cbor_stream;

fn same_document(a: goose_wire_tape::DocumentOwner&, b: goose_wire_tape::DocumentOwner&) {
    assert(a.published && b.published && a.tokens.len == b.tokens.len && a.bytes == b.bytes);
    assert(a.validation_flags == b.validation_flags && a.max_depth == b.max_depth);
    for token, i in a.tokens {
        let other = b.tokens[i];
        assert(token.kind == other.kind && token.flags == other.flags && token.reserved == other.reserved);
        assert(token.next == other.next && token.a == other.a && token.b == other.b && token.c == other.c);
    }
}
fn valid(input: const u8[:]) {
    var reference_ws = goose_wire_workspace::DecodeWorkspace {};
    var reference = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_cbor::parse_document(input, reference, reference_ws, goose_wire_model::Limits {}));
    for split in 0..(input.len + 1) {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var doc = goose_wire_tape::DocumentOwner {};
        var parser = goose_wire_cbor_stream::Parser {};
        assert(goose_wire_cbor_stream::begin(parser, doc, ws));
        let first = goose_wire_cbor_stream::feed(parser, input[..split], false, doc, ws);
        assert(first.status == goose_wire_cbor_stream::Status.NeedInput && first.consumed == split as u64);
        assert(!doc.published && ws.accounting.input_bytes == split as u64);
        let before = ws.accounting.work;
        let empty = goose_wire_cbor_stream::feed(parser, [], false, doc, ws);
        assert(empty.status == goose_wire_cbor_stream::Status.NeedInput && empty.consumed == 0);
        assert(ws.accounting.work == before);
        let second = goose_wire_cbor_stream::feed(parser, input[split..], true, doc, ws);
        assert(second.status == goose_wire_cbor_stream::Status.ValueComplete && second.consumed == (input.len - split) as u64);
        assert(parser.root_end == input.len as u64 && parser.offset == input.len as u64);
        assert(ws.accounting.input_bytes == input.len as u64 && ws.accounting.scratch_bytes == 0 && ws.frames.len == 0);
        assert(ws.accounting.work == reference_ws.accounting.work);
        same_document(doc, reference);
        let work = ws.accounting.work;
        let epoch = doc.epoch;
        let again = goose_wire_cbor_stream::feed(parser, [0xFF], true, doc, ws);
        assert(again.status == goose_wire_cbor_stream::Status.ValueComplete && again.consumed == 0);
        assert(ws.accounting.work == work && doc.epoch == epoch);
    }
    // Reusing and overwriting one transport buffer must not alter prior input.
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var parser = goose_wire_cbor_stream::Parser {};
    assert(goose_wire_cbor_stream::begin(parser, doc, ws));
    var transport: u8[1] = [0];
    for byte in input {
        transport[0] = byte;
        let result = goose_wire_cbor_stream::feed(parser, transport, false, doc, ws);
        assert(result.status == goose_wire_cbor_stream::Status.NeedInput && result.consumed == 1);
        transport[0] = 0xFF;
    }
    assert(goose_wire_cbor_stream::feed(parser, [], true, doc, ws).status == goose_wire_cbor_stream::Status.ValueComplete);
    same_document(doc, reference);
    assert(ws.accounting.work == reference_ws.accounting.work);
}
fn invalid(input: const u8[:], category: goose_wire_error::Category, expected_offset: i64 = -1) {
    var reference_ws = goose_wire_workspace::DecodeWorkspace {};
    var reference = goose_wire_tape::DocumentOwner {};
    assert(!goose_wire_cbor::parse_document(input, reference, reference_ws, goose_wire_model::Limits {}));
    assert(reference_ws.error.category == category);
    if category == goose_wire_error::Category.UnexpectedEnd { assert(reference_ws.error.offset == input.len as u64); }
    if expected_offset >= 0 { assert(reference_ws.error.offset == expected_offset as u64); }
    for split in 0..(input.len + 1) {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var doc = goose_wire_tape::DocumentOwner {};
        var parser = goose_wire_cbor_stream::Parser {};
        assert(goose_wire_cbor_stream::begin(parser, doc, ws));
        var result = goose_wire_cbor_stream::feed(parser, input[..split], false, doc, ws);
        if result.status == goose_wire_cbor_stream::Status.NeedInput {
            assert(result.consumed == split as u64 && !doc.published);
            result = goose_wire_cbor_stream::feed(parser, input[split..], true, doc, ws);
        }
        assert(result.status == goose_wire_cbor_stream::Status.Error && ws.error.category == category && !doc.published);
        assert(ws.error.offset == reference_ws.error.offset);
        if category == goose_wire_error::Category.UnexpectedEnd { assert(ws.error.path == reference_ws.error.path); }
        let input_bytes = ws.accounting.input_bytes;
        let work = ws.accounting.work;
        let error_offset = ws.error.offset;
        assert(ws.accounting.scratch_bytes == 0 && ws.frames.len == 0);
        for attempt in 0..3 {
            let again = goose_wire_cbor_stream::feed(parser, [0], true, doc, ws);
            assert(again.status == goose_wire_cbor_stream::Status.Error && again.consumed == 0);
            assert(ws.error.category == category && ws.error.offset == error_offset);
            assert(ws.accounting.input_bytes == input_bytes && ws.accounting.work == work);
        }
        assert(goose_wire_cbor_stream::reset(parser, ws));
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_cbor_stream::begin(parser, doc, ws));
        assert(goose_wire_cbor_stream::feed(parser, [0x20], true, doc, ws).status == goose_wire_cbor_stream::Status.ValueComplete);
        assert(doc.tokens[0].a == 0xFFFFFFFFFFFFFFFF && doc.tokens[0].b == 0xFFFFFFFFFFFFFFFF);
    }
}
fn major_types() {
    valid([0]);
    valid([0x18, 0x17]);
    valid([0x19, 1, 0]);
    valid([0x1A, 0, 1, 0, 0]);
    valid([0x1B, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]);
    valid([0x20]);
    valid([0x38, 0x18]);
    valid([0x3B, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF]);
    valid([0x40]);
    valid([0x43, 0, 0xFF, 0x80]);
    valid([0x60]);
    valid([0x62, 0xC2, 0xA2]);
    valid([0x67, 0xE2, 0x82, 0xAC, 0xF0, 0x9F, 0x98, 0x80]);
    valid([0x7B, 0, 0, 0, 0, 0, 0, 0, 3, 0xE2, 0x82, 0xAC]);
    valid([0x5F, 0x41, 0, 0x42, 0xFF, 0x80, 0xFF]);
    valid([0x7F, 0x61, 0x61, 0x62, 0xC2, 0xA2, 0xFF]);
    valid([0x7F, 0x78, 2, 0xC2, 0xA2, 0x60, 0xFF]);
    valid([0x5F, 0xFF]);
    valid([0x7F, 0xFF]);
    valid([0x80]);
    valid([0x9F, 1, 0x82, 2, 3, 0xFF]);
    valid([0xBF, 0x61, 0x61, 1, 0xFF]);
    valid([0x9F, 0xBF, 0xFF, 0x9F, 0xFF, 0xFF]);
    valid([0xD8, 0x2A, 1]);
    valid([0xC0, 0xC1, 0x80]);
    valid([0xC2, 0x49, 1, 0, 0, 0, 0, 0, 0, 0, 0]);
    valid([0xF4]);
    valid([0xF5]);
    valid([0xF6]);
    valid([0xF7]);
    valid([0xE0]);
    valid([0xF3]);
    valid([0xF8, 0x20]);
    valid([0xF8, 0xFF]);
    valid([0xF9, 0x7D, 1]);
    valid([0xFA, 0x7F, 0xC0, 0, 1]);
    valid([0xFB, 0x7F, 0xF8, 0, 0, 0, 0, 0, 1]);
    valid([0xA2, 0, 0, 0xF9, 0, 0, 1]);
    valid([0xA2, 0x41, 0x61, 0, 0x61, 0x61, 1]);
    var large: u8[>..<] = [0x59, 1, 0];
    for i in 0..256 { large.push(i as u8); }
    valid(large);
}
fn appendix_c_and_malformed() {
    invalid([0xF8, 0x1F], goose_wire_error::Category.Syntax, 1);
    invalid([0x7F, 0x61, 0xC2, 0x61, 0xA2, 0xFF], goose_wire_error::Category.InvalidText);
    invalid([0xA2, 0xF9, 0, 0, 0, 0xF9, 0x80, 0, 1], goose_wire_error::Category.DuplicateField);
    invalid([0xA2, 0xF9, 0x7E, 0, 0, 0xFA, 0x7F, 0xC0, 0, 0, 1], goose_wire_error::Category.DuplicateField);
    invalid([0xA2, 0xF9, 0x3C, 0, 0, 0xFB, 0x3F, 0xF0, 0, 0, 0, 0, 0, 0, 1], goose_wire_error::Category.DuplicateField);
    invalid([0xA2, 0x81, 0, 0, 0x81, 0, 1], goose_wire_error::Category.DuplicateField);
    invalid([0xA2, 0xC1, 0, 0, 0xC1, 0, 1], goose_wire_error::Category.DuplicateField);
    invalid([0xA2, 0xA2, 0, 1, 2, 3, 0, 0xA2, 2, 3, 0, 1, 1], goose_wire_error::Category.DuplicateField);
    invalid([0x1C], goose_wire_error::Category.Syntax);
    invalid([0x1D], goose_wire_error::Category.Syntax);
    invalid([0x1E], goose_wire_error::Category.Syntax);
    invalid([0x1F], goose_wire_error::Category.Syntax);
    invalid([0xFF], goose_wire_error::Category.Syntax);
    invalid([0xDF], goose_wire_error::Category.Syntax);
    invalid([0xF8, 0], goose_wire_error::Category.Syntax);
    invalid([0xBF, 0, 0xFF], goose_wire_error::Category.Syntax);
    invalid([0xA1, 0, 0xFF], goose_wire_error::Category.Syntax);
    invalid([0x81, 0xFF], goose_wire_error::Category.Syntax);
    invalid([0xC0, 0xFF], goose_wire_error::Category.Syntax);
    invalid([0x5F, 0x60, 0xFF], goose_wire_error::Category.Syntax);
    invalid([0x5F, 0x5F, 0xFF, 0xFF], goose_wire_error::Category.Syntax);
    invalid([0x7F, 0x7F, 0xFF, 0xFF], goose_wire_error::Category.Syntax);
    invalid([0x62, 0xC0, 0xAF], goose_wire_error::Category.InvalidText);
    invalid([0x63, 0xED, 0xA0, 0x80], goose_wire_error::Category.InvalidText);
    invalid([0x64, 0xF4, 0x90, 0x80, 0x80], goose_wire_error::Category.InvalidText);
    invalid([0x61, 0x80], goose_wire_error::Category.InvalidText);
    invalid([0x61, 0xC2], goose_wire_error::Category.InvalidText);
    invalid([], goose_wire_error::Category.UnexpectedEnd);
    invalid([0x19, 1], goose_wire_error::Category.UnexpectedEnd);
    invalid([0x42, 0], goose_wire_error::Category.UnexpectedEnd);
    invalid([0x9F, 1], goose_wire_error::Category.UnexpectedEnd);
    invalid([0xA1, 0], goose_wire_error::Category.UnexpectedEnd);
    invalid([0xF9, 0], goose_wire_error::Category.UnexpectedEnd);
    invalid([0x63, 0x80, 0], goose_wire_error::Category.UnexpectedEnd);
    invalid([0x7F, 0x62, 0xC2], goose_wire_error::Category.UnexpectedEnd);
    invalid("\x81\xA1\x61x\x19\x01", goose_wire_error::Category.UnexpectedEnd);
    invalid("\x81\xA1\x61x\x63AB", goose_wire_error::Category.UnexpectedEnd);
    invalid("\x7F\x61a\x62B\x80\xFF", goose_wire_error::Category.InvalidText, 5);
    invalid([0, 0], goose_wire_error::Category.Syntax);
}
fn next_and_exact() {
    let input: u8[8] = [0x82, 0x62, 0xC2, 0xA2, 0x20, 0x19, 1, 0];
    for split in 0..(input.len + 1) {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var doc = goose_wire_tape::DocumentOwner {};
        var parser = goose_wire_cbor_stream::Parser {};
        assert(goose_wire_cbor_stream::begin(parser, doc, ws, false));
        let first = goose_wire_cbor_stream::feed(parser, input[..split], false, doc, ws);
        var total = first.consumed;
        if first.status == goose_wire_cbor_stream::Status.NeedInput {
            let second = goose_wire_cbor_stream::feed(parser, input[split..], false, doc, ws);
            assert(second.status == goose_wire_cbor_stream::Status.ValueComplete);
            total += second.consumed;
        } else { assert(first.status == goose_wire_cbor_stream::Status.ValueComplete); }
        assert(total == 5 && parser.root_end == 5 && ws.accounting.input_bytes == 5 && doc.published);
        assert(goose_wire_cbor_stream::reset(parser, ws));
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_cbor_stream::begin(parser, doc, ws, false));
        let suffix = goose_wire_cbor_stream::feed(parser, input[(total as i64)..], true, doc, ws);
        assert(suffix.status == goose_wire_cbor_stream::Status.ValueComplete && suffix.consumed == 3 && doc.tokens[0].a == 256);
    }
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var parser = goose_wire_cbor_stream::Parser {};
    assert(goose_wire_cbor_stream::begin(parser, doc, ws));
    assert(goose_wire_cbor_stream::feed(parser, [0], false, doc, ws).status == goose_wire_cbor_stream::Status.NeedInput);
    assert(parser.root_complete && parser.root_end == 1 && !doc.published);
    let trailing = goose_wire_cbor_stream::feed(parser, [1], true, doc, ws);
    assert(trailing.status == goose_wire_cbor_stream::Status.Error && trailing.consumed == 0 && !doc.published);
    assert(ws.error.category == goose_wire_error::Category.Syntax && ws.error.offset == 1);
}
fn limits(input: const u8[:], budget: goose_wire_model::Limits) {
    for split in 0..(input.len + 1) {
        var ws = goose_wire_workspace::DecodeWorkspace { limits: budget };
        var doc = goose_wire_tape::DocumentOwner {};
        var parser = goose_wire_cbor_stream::Parser {};
        assert(goose_wire_cbor_stream::begin(parser, doc, ws));
        var result = goose_wire_cbor_stream::feed(parser, input[..split], false, doc, ws);
        if result.status == goose_wire_cbor_stream::Status.NeedInput {
            result = goose_wire_cbor_stream::feed(parser, input[split..], true, doc, ws);
        }
        assert(result.status == goose_wire_cbor_stream::Status.Error && ws.error.category == goose_wire_error::Category.LimitExceeded);
        assert(!doc.published && ws.accounting.scratch_bytes == 0 && ws.frames.len == 0);
        assert(ws.accounting.input_bytes <= budget.input_bytes && ws.accounting.result_bytes <= budget.result_bytes);
        assert(ws.accounting.work <= budget.work);
    }
}
fn cancellation_and_lifecycle() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var parser = goose_wire_cbor_stream::Parser {};
    assert(goose_wire_cbor_stream::begin(parser, doc, ws));
    assert(goose_wire_cbor_stream::feed(parser, [0x81, 0x7B, 0], false, doc, ws).status == goose_wire_cbor_stream::Status.NeedInput);
    assert(!goose_wire_cbor_stream::cancel(parser, doc, ws));
    assert(ws.error.category == goose_wire_error::Category.Cancelled && !doc.published && ws.frames.len == 0);
    assert(ws.accounting.scratch_bytes == 0);
    assert(goose_wire_cbor_stream::feed(parser, [0], true, doc, ws).consumed == 0);
    assert(goose_wire_cbor_stream::reset(parser, ws));
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_cbor_stream::begin(parser, doc, ws));
    ws.cancelled = true;
    let cancelled = goose_wire_cbor_stream::feed(parser, [0], true, doc, ws);
    assert(cancelled.status == goose_wire_cbor_stream::Status.Error && cancelled.consumed == 0);
    assert(ws.error.category == goose_wire_error::Category.Cancelled);
    assert(goose_wire_cbor_stream::reset(parser, ws));
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_cbor_stream::begin(parser, doc, ws));
    ws.options_id++;
    let changed = goose_wire_cbor_stream::feed(parser, [0], true, doc, ws);
    assert(changed.status == goose_wire_cbor_stream::Status.Error && changed.consumed == 0 && ws.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_cbor_stream::reset(parser, ws));
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_cbor_stream::begin(parser, doc, ws));
    ws.limits.string_bytes--;
    assert(goose_wire_cbor_stream::feed(parser, [0], true, doc, ws).consumed == 0);
    assert(ws.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_cbor_stream::reset(parser, ws));
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_cbor_stream::begin(parser, doc, ws));
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_cbor_stream::feed(parser, [0], true, doc, ws).consumed == 0);
    assert(ws.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_cbor_stream::reset(parser, ws));
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_cbor_stream::begin(parser, doc, ws));
    assert(goose_wire_tape::reset(doc, ws));
    assert(goose_wire_cbor_stream::feed(parser, [0], true, doc, ws).consumed == 0);
    assert(ws.error.category == goose_wire_error::Category.APIState);
}
fn owner_identity() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var other_ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var other_doc = goose_wire_tape::DocumentOwner {};
    var parser = goose_wire_cbor_stream::Parser {};
    assert(goose_wire_cbor_stream::begin(parser, doc, ws));
    assert(goose_wire_tape::begin(other_doc, ws, goose_wire_model::Domain.Wire, 1));
    assert(doc.epoch == other_doc.epoch && doc.identity != other_doc.identity);
    let wrong_doc = goose_wire_cbor_stream::feed(parser, [0], true, other_doc, ws);
    assert(wrong_doc.status == goose_wire_cbor_stream::Status.Error && wrong_doc.consumed == 0 && !other_doc.published);
    assert(goose_wire_cbor_stream::reset(parser, ws));
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_cbor_stream::begin(parser, doc, ws));
    assert(goose_wire_workspace::begin(other_ws, goose_wire_model::Format.CBOR, other_ws.limits, 1));
    // Align the generation deliberately: identity must still reject substitution.
    other_ws.generation = ws.generation;
    let wrong_ws = goose_wire_cbor_stream::feed(parser, [0], true, doc, other_ws);
    assert(wrong_ws.status == goose_wire_cbor_stream::Status.Error && wrong_ws.consumed == 0);
    assert(other_ws.error.category == goose_wire_error::Category.APIState && other_ws.accounting.input_bytes == 0);
}
fn main() {
    major_types();
    appendix_c_and_malformed();
    next_and_exact();
    limits([0x43, 1, 2, 3], goose_wire_model::Limits { input_bytes: 3 });
    limits([0x81, 0x81, 0], goose_wire_model::Limits { depth: 1 });
    limits([0x82, 0, 1], goose_wire_model::Limits { elements: 1 });
    limits([0xBF, 0, 0, 1, 1, 0xFF], goose_wire_model::Limits { members: 1 });
    limits([0x5F, 0x42, 0, 1, 0x42, 2, 3, 0xFF], goose_wire_model::Limits { string_bytes: 3 });
    limits([0x81, 0], goose_wire_model::Limits { result_bytes: 63 });
    limits([0], goose_wire_model::Limits { scratch_bytes: 7 });
    limits([0], goose_wire_model::Limits { work: 1 });
    cancellation_and_lifecycle();
    owner_identity();
    print("CBOR incremental split points, semantic keys, budgets, ownership and cancellation passed");
}
