import std;
import model;
import error;
import workspace;
import tape;
import msgpack;
import msgpack_stream;

fn fixture(input: const u8[:]) {
    var expected_ws = goose_wire_workspace::DecodeWorkspace {};
    var expected = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_msgpack::parse_document(input, expected, expected_ws, goose_wire_msgpack::Options {}));
    for split in 0..(input.len + 1) {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var doc = goose_wire_tape::DocumentOwner {};
        var parser = goose_wire_msgpack_stream::Parser {};
        assert(goose_wire_msgpack_stream::begin(parser, doc, ws));
        let first = goose_wire_msgpack_stream::feed(parser, input[..split], false, doc, ws);
        assert(first.status == goose_wire_msgpack_stream::Status.NeedInput && first.consumed == split as u64);
        assert(!doc.published && ws.state == goose_wire_model::State.Suspended);
        let work = ws.accounting.work;
        let second = goose_wire_msgpack_stream::feed(parser, input[split..], true, doc, ws);
        assert(second.status == goose_wire_msgpack_stream::Status.ValueComplete);
        assert(second.consumed == (input.len - split) as u64);
        assert(doc.published && ws.accounting.input_bytes == input.len as u64 && ws.accounting.work >= work);
        assert(doc.tokens == expected.tokens && doc.bytes == expected.bytes && doc.validation_flags == 7);
        assert(ws.frames.len == 0 && ws.slots.len == 0 && ws.indices.len == 0 && ws.accounting.scratch_bytes == 0);
        let finished_work = ws.accounting.work;
        let again = goose_wire_msgpack_stream::feed(parser, [], true, doc, ws);
        assert(again.status == goose_wire_msgpack_stream::Status.ValueComplete && again.consumed == 0);
        assert(ws.accounting.work == finished_work);
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_msgpack_stream::begin(parser, doc, ws, false));
        let prefix = goose_wire_msgpack_stream::feed(parser, input[..split], false, doc, ws);
        assert(prefix.consumed == split as u64);
        if split == input.len {
            assert(prefix.status == goose_wire_msgpack_stream::Status.ValueComplete);
        } else {
            assert(prefix.status == goose_wire_msgpack_stream::Status.NeedInput);
            var offered: u8[>..<] = [];
            offered.append(input[split..]); offered.push(0xC1);
            let next = goose_wire_msgpack_stream::feed(parser, offered, false, doc, ws);
            assert(next.status == goose_wire_msgpack_stream::Status.ValueComplete && next.consumed == (input.len - split) as u64);
        }
        assert(ws.accounting.input_bytes == input.len as u64 && doc.tokens == expected.tokens && doc.bytes == expected.bytes);
    }
}
fn malformed(input: const u8[:], category: goose_wire_error::Category, offset: u64) {
    var expected_ws = goose_wire_workspace::DecodeWorkspace {};
    var expected = goose_wire_tape::DocumentOwner {};
    assert(!goose_wire_msgpack::parse_document(input, expected, expected_ws, goose_wire_msgpack::Options {}));
    assert(expected_ws.error.category == category && expected_ws.error.offset == offset && !expected.published);
    for split in 0..(input.len + 1) {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var doc = goose_wire_tape::DocumentOwner {};
        var parser = goose_wire_msgpack_stream::Parser {};
        assert(goose_wire_msgpack_stream::begin(parser, doc, ws));
        let first = goose_wire_msgpack_stream::feed(parser, input[..split], false, doc, ws);
        if first.status != goose_wire_msgpack_stream::Status.Error {
            assert(first.status == goose_wire_msgpack_stream::Status.NeedInput && first.consumed == split as u64);
            let second = goose_wire_msgpack_stream::feed(parser, input[split..], true, doc, ws);
            assert(second.status == goose_wire_msgpack_stream::Status.Error);
        }
        assert(ws.error.category == category && ws.error.offset == offset && !doc.published);
        assert(ws.frames.len == 0 && ws.slots.len == 0 && ws.indices.len == 0 && ws.accounting.scratch_bytes == 0);
        let work = ws.accounting.work;
        let accepted = ws.accounting.input_bytes;
        let again = goose_wire_msgpack_stream::feed(parser, [], true, doc, ws);
        assert(again.status == goose_wire_msgpack_stream::Status.Error && again.consumed == 0);
        assert(ws.error.category == category && ws.error.offset == offset);
        assert(ws.accounting.work == work && ws.accounting.input_bytes == accepted);
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_msgpack_stream::begin(parser, doc, ws));
        assert(goose_wire_msgpack_stream::feed(parser, [0xC0], true, doc, ws).status == goose_wire_msgpack_stream::Status.ValueComplete);
    }
}
fn ephemeral() {
    let input: u8[] = [0x93,0xDA,0,3,0xE2,0x82,0xAC,0xD2,0xFF,0xFF,0xFF,0xFE,0xC7,4,255,0,0,0,1];
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var parser = goose_wire_msgpack_stream::Parser {};
    assert(goose_wire_msgpack_stream::begin(parser, doc, ws));
    var byte: u8[1] = [0];
    for value in input {
        byte[0] = value;
        let result = goose_wire_msgpack_stream::feed(parser, byte, false, doc, ws);
        assert(result.status == goose_wire_msgpack_stream::Status.NeedInput && result.consumed == 1);
        byte[0] = 0xC1;
    }
    assert(!doc.published && parser.offset == input.len as u64);
    assert(goose_wire_msgpack_stream::feed(parser, [], true, doc, ws).status == goose_wire_msgpack_stream::Status.ValueComplete);
    assert(doc.bytes == "\xE2\x82\xAC\x00\x00\x00\x01");
    assert(doc.tokens[2].kind == goose_wire_model::I32 && doc.tokens[2].a == 0xFFFFFFFFFFFFFFFE && doc.tokens[2].b == 0xFFFFFFFFFFFFFFFF);
}
fn limited(input: const u8[:], limits: goose_wire_model::Limits) {
    var ws = goose_wire_workspace::DecodeWorkspace { limits: limits };
    var doc = goose_wire_tape::DocumentOwner {};
    var parser = goose_wire_msgpack_stream::Parser {};
    assert(goose_wire_msgpack_stream::begin(parser, doc, ws));
    let result = goose_wire_msgpack_stream::feed(parser, input, true, doc, ws);
    assert(result.status == goose_wire_msgpack_stream::Status.Error && ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(result.consumed == ws.accounting.input_bytes);
    assert(!doc.published && ws.accounting.work <= limits.work && ws.accounting.input_bytes <= limits.input_bytes);
    assert(ws.accounting.result_bytes <= limits.result_bytes && ws.accounting.scratch_bytes == 0);
}
fn lifetime_checks() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var parser = goose_wire_msgpack_stream::Parser {};
    assert(goose_wire_msgpack_stream::begin(parser, doc, ws));
    assert(goose_wire_msgpack_stream::feed(parser, [0xCD], false, doc, ws).status == goose_wire_msgpack_stream::Status.NeedInput);
    ws.options_id = 2;
    let options_error = goose_wire_msgpack_stream::feed(parser, [1,0], true, doc, ws);
    assert(options_error.status == goose_wire_msgpack_stream::Status.Error && options_error.consumed == 0 && ws.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_msgpack_stream::begin(parser, doc, ws));
    assert(goose_wire_msgpack_stream::feed(parser, [0xCD], false, doc, ws).status == goose_wire_msgpack_stream::Status.NeedInput);
    ws.limits.string_bytes--;
    assert(goose_wire_msgpack_stream::feed(parser, [1,0], true, doc, ws).consumed == 0);
    assert(ws.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_msgpack_stream::begin(parser, doc, ws));
    assert(goose_wire_msgpack_stream::feed(parser, [0x91], false, doc, ws).status == goose_wire_msgpack_stream::Status.NeedInput);
    assert(goose_wire_tape::reset(doc, ws));
    assert(goose_wire_msgpack_stream::feed(parser, [0], true, doc, ws).consumed == 0);
    assert(ws.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_msgpack_stream::begin(parser, doc, ws));
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_msgpack_stream::feed(parser, [0], true, doc, ws).consumed == 0);
    assert(ws.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_msgpack_stream::begin(parser, doc, ws));
    assert(!goose_wire_msgpack_stream::cancel(parser, doc, ws));
    assert(ws.error.category == goose_wire_error::Category.Cancelled && !doc.published);
    assert(goose_wire_msgpack_stream::feed(parser, [], true, doc, ws).status == goose_wire_msgpack_stream::Status.Error);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_msgpack_stream::begin(parser, doc, ws));
    ws.cancelled = true;
    assert(goose_wire_msgpack_stream::feed(parser, [], true, doc, ws).status == goose_wire_msgpack_stream::Status.Error);
    assert(ws.error.category == goose_wire_error::Category.Cancelled);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_msgpack_stream::begin(parser, doc, ws));
    var other = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_tape::begin(other, ws, goose_wire_model::Domain.Wire, 1));
    other.epoch = doc.epoch;
    assert(goose_wire_msgpack_stream::feed(parser, [0], true, other, ws).consumed == 0);
    assert(ws.error.category == goose_wire_error::Category.APIState && other.tokens.len == 0);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_msgpack_stream::begin(parser, doc, ws));
    var other_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::begin(other_ws, goose_wire_model::Format.MessagePack, other_ws.limits, 1));
    other_ws.generation = ws.generation;
    assert(goose_wire_msgpack_stream::feed(parser, [0], true, doc, other_ws).consumed == 0);
    assert(other_ws.error.category == goose_wire_error::Category.APIState && doc.tokens.len == 0);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_msgpack_stream::begin(parser, doc, ws, true, goose_wire_msgpack::Options { named_structs: false }));
    assert(goose_wire_msgpack_stream::feed(parser, [0xC0], true, doc, ws).status == goose_wire_msgpack_stream::Status.ValueComplete);
    assert(doc.profile == 2 && ws.options_id == 2);
}
fn main() {
    fixture([0xC0]); fixture([0xC2]); fixture([0xC3]); fixture([0]); fixture([127]); fixture([0xFF]); fixture([0xE0]);
    fixture([0xCC,255]); fixture([0xCD,1,0]); fixture([0xCE,0,1,0,0]);
    fixture([0xCF,255,255,255,255,255,255,255,255]);
    fixture([0xD0,0x80]); fixture([0xD1,0x80,0]); fixture([0xD2,0x80,0,0,0]); fixture([0xD3,0x80,0,0,0,0,0,0,0]);
    fixture([0xD0,1]); fixture([0xD1,0,1]); fixture([0xD2,0,0,0,1]); fixture([0xD3,0,0,0,0,0,0,0,1]);
    fixture([0xCA,0x7F,0xC0,0,1]); fixture([0xCB,0x80,0,0,0,0,0,0,0]);
    fixture([0xA0]); fixture([0xA3,0xE2,0x82,0xAC]); fixture([0xD9,1,97]); fixture([0xDA,0,1,97]); fixture([0xDB,0,0,0,1,97]);
    fixture([0xC4,0]); fixture([0xC4,2,0xC0,0xFF]); fixture([0xC5,0,1,255]); fixture([0xC6,0,0,0,1,255]);
    fixture([0x90]); fixture([0x80]); fixture([0x92,1,0x81,0xA1,97,0xC0]);
    fixture([0xDC,0,1,0]); fixture([0xDD,0,0,0,1,0]); fixture([0xDE,0,1,0,1]); fixture([0xDF,0,0,0,1,0,1]);
    fixture([0xD4,128,1]); fixture([0xD5,127,1,2]); fixture([0xD6,0,1,2,3,4]);
    fixture([0xD7,0,1,2,3,4,5,6,7,8]); fixture([0xD8,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0]);
    fixture([0xC7,0,254]); fixture([0xC8,0,1,1,42]); fixture([0xC9,0,0,0,2,1,42,43]);
    fixture([0xD6,255,0,0,0,1]); fixture([0xD7,255,0,0,0,4,0,0,0,1]);
    fixture([0xC7,12,255,0,0,0,1,255,255,255,255,255,255,255,255]);
    fixture([0x82,0,0,0xCA,0,0,0,0,1]);
    fixture([0x82,0xA0,0,0xC4,0,1]);
    fixture([0x82,0xCA,0x7F,0xC0,0,0,0,0xCA,0x7F,0xC0,0,1,1]);
    malformed([], goose_wire_error::Category.UnexpectedEnd, 0);
    malformed([0xC1], goose_wire_error::Category.Syntax, 0);
    malformed([0,0], goose_wire_error::Category.Syntax, 1);
    malformed([0xA1,0xC2], goose_wire_error::Category.InvalidText, 1);
    malformed([0xC7,0,255], goose_wire_error::Category.InvalidLength, 0);
    malformed([0xCC], goose_wire_error::Category.UnexpectedEnd, 1);
    malformed([0xCD,0], goose_wire_error::Category.UnexpectedEnd, 2);
    malformed([0xCE,0,0,0], goose_wire_error::Category.UnexpectedEnd, 4);
    malformed([0xCF,0,0,0,0,0,0,0], goose_wire_error::Category.UnexpectedEnd, 8);
    malformed([0xCA,0], goose_wire_error::Category.UnexpectedEnd, 2);
    malformed([0xCB,0], goose_wire_error::Category.UnexpectedEnd, 2);
    malformed([0xC4], goose_wire_error::Category.UnexpectedEnd, 1);
    malformed([0xC5,0], goose_wire_error::Category.UnexpectedEnd, 2);
    malformed([0xC6,0,0,0], goose_wire_error::Category.UnexpectedEnd, 4);
    malformed([0xC7,1], goose_wire_error::Category.UnexpectedEnd, 2);
    malformed([0xC8,0], goose_wire_error::Category.UnexpectedEnd, 2);
    malformed([0xC9,0,0,0], goose_wire_error::Category.UnexpectedEnd, 4);
    malformed([0xD4,1], goose_wire_error::Category.UnexpectedEnd, 2);
    malformed([0xD9,2,0xC2], goose_wire_error::Category.UnexpectedEnd, 3);
    malformed([0xDA,0], goose_wire_error::Category.UnexpectedEnd, 2);
    malformed([0xDB,0,0,0], goose_wire_error::Category.UnexpectedEnd, 4);
    malformed([0xDC,0], goose_wire_error::Category.UnexpectedEnd, 2);
    malformed([0xDD,0,0,0], goose_wire_error::Category.UnexpectedEnd, 4);
    malformed([0xDE,0], goose_wire_error::Category.UnexpectedEnd, 2);
    malformed([0xDF,0,0,0], goose_wire_error::Category.UnexpectedEnd, 4);
    malformed([0x91], goose_wire_error::Category.UnexpectedEnd, 1);
    malformed([0x81,0], goose_wire_error::Category.UnexpectedEnd, 2);
    malformed([0x95,0xC1], goose_wire_error::Category.Syntax, 1);
    malformed([0x8A,0xDD,0x44,0x40,0x3F,0x71], goose_wire_error::Category.LimitExceeded, 1);
    malformed([0xC4,2,0], goose_wire_error::Category.UnexpectedEnd, 3);
    malformed([0xD4,255,0], goose_wire_error::Category.InvalidLength, 0);
    malformed([0xC7,3,255], goose_wire_error::Category.InvalidLength, 0);
    malformed([0xD7,255,0xEE,0x6B,0x28,0,0,0,0,0], goose_wire_error::Category.Range, 2);
    malformed([0xC7,12,255,0x3B,0x9A,0xCA,0,0,0,0,0,0,0,0,0], goose_wire_error::Category.Range, 3);
    malformed([0xA1,0x80], goose_wire_error::Category.InvalidText, 1);
    malformed([0xA2,0xC0,0xAF], goose_wire_error::Category.InvalidText, 1);
    malformed([0xA3,0xED,0xA0,0x80], goose_wire_error::Category.InvalidText, 1);
    malformed([0xA4,0xF4,0x90,0x80,0x80], goose_wire_error::Category.InvalidText, 1);
    malformed([0x82,0,0,0xD0,0,1], goose_wire_error::Category.DuplicateField, 3);
    malformed([0x82,0xCA,0,0,0,0,0,0xCB,0x80,0,0,0,0,0,0,0,1], goose_wire_error::Category.DuplicateField, 7);
    malformed([0x82,0xCA,0x7F,0xC0,0,0,0,0xCB,0x7F,0xF8,0,0,0,0,0,0,1], goose_wire_error::Category.DuplicateField, 7);
    malformed([0x82,0x91,1,0,0x91,0xCC,1,1], goose_wire_error::Category.DuplicateField, 4);
    malformed([0x82,0x82,1,2,3,4,0,0x82,3,4,1,2,1], goose_wire_error::Category.DuplicateField, 7);
    ephemeral(); lifetime_checks();
    limited([0xCF,0,0,0,0,0,0,0,0], goose_wire_model::Limits { work: 3 });
    limited([0xCF,0,0,0,0,0,0,0,0], goose_wire_model::Limits { input_bytes: 2 });
    limited([0], goose_wire_model::Limits { scratch_bytes: 12 });
    limited([0], goose_wire_model::Limits { result_bytes: 31 });
    limited([0xD9,3,97,98,99], goose_wire_model::Limits { string_bytes: 2 });
    limited([0x91,0x91,0], goose_wire_model::Limits { depth: 1 });
    limited([0x92,0,0], goose_wire_model::Limits { elements: 1 });
    limited([0x81,0,0], goose_wire_model::Limits { members: 0 });
    limited([0xC4,2,0,0], goose_wire_model::Limits { work: 5 });
    limited([0xA3,0xE2,0x82,0xAC], goose_wire_model::Limits { work: 9 });
    print("incremental MessagePack tests passed");
}
