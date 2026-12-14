import std;
import model;
import error;
import workspace;
import tape;
import descriptor;
import cbor_stream;
import msgpack_stream;
import postcard_stream;
import binary_items;

struct Collector {
    calls: u64 = 0, end: u64 = 0, epoch: u64 = 0, sum: u64 = 0,
    reject: bool = false, cancel: bool = false
}
fn collect(state: Collector&, value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let token, valid = goose_wire_tape::read(value, ws);
    let span, located = goose_wire_tape::span(value, ws);
    assert(valid && located && span.start >= state.end && value.epoch > state.epoch);
    assert(value.index == 0 && token.next == value.owner.tokens.len && value.owner.format == ws.format);
    if ws.format == goose_wire_model::Format.Postcard {
        assert(value.owner.domain == goose_wire_model::Domain.Model && value.owner.profile == 0);
    } else { assert(value.owner.validation_flags == 7); }
    if token.kind == goose_wire_model::TEXT {
        let text, ok = goose_wire_tape::bytes(value, ws);
        assert(ok && text == "Hi");
    } else if token.kind == goose_wire_model::MAP {
        assert(token.c == 1 && token.next == 4 && value.owner.tokens[2].kind == goose_wire_model::SEQUENCE);
        assert(value.owner.tokens[3].a == 7);
    } else if token.kind == goose_wire_model::UNIT { assert(span.start == span.end); }
    else { state.sum += token.a; }
    state.end = span.end;
    state.epoch = value.epoch;
    state.calls++;
    if state.cancel { ws.cancelled = true; }
    return !state.reject;
}
fn released(doc: goose_wire_tape::DocumentOwner&, item: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, state: Collector&) {
    assert(!doc.published && !item.published && doc.tokens.len == 0 && item.tokens.len == 0);
    assert(doc.bytes.len == 0 && item.bytes.len == 0 && ws.frames.len == 0 && ws.indices.len == 0);
    assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0 && ws.accounting.retained_tokens == 0);
    assert(!goose_wire_tape::valid(goose_wire_tape::ValueRef { item, state.epoch, 0 }));
}
fn split_wire<P>(parser: P&, input: const u8[:], split: i64) {
    var doc = goose_wire_tape::DocumentOwner {}; var item = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {}; var scoped = goose_wire_workspace::DecodeWorkspace {};
    var visitor = goose_wire_binary_items::Visitor<P> { parser: parser };
    var state = Collector {};
    assert(goose_wire_binary_items::begin(visitor, doc, ws));
    let first = goose_wire_binary_items::feed(visitor, input[..split], false, doc, ws, item, scoped, state, collect);
    assert(first.status == goose_wire_binary_items::Status.NeedInput && first.consumed == split as u64);
    let expected: u64 = if split < 2 { 0 } else if split < 5 { 1 } else if split < 10 { 2 } else { 3 };
    assert(first.count == expected && state.calls == expected && !item.published && !doc.published);
    let second = goose_wire_binary_items::feed(visitor, input[split..], true, doc, ws, item, scoped, state, collect);
    assert(second.status == goose_wire_binary_items::Status.ValueComplete && second.count == 3 && state.sum == 1);
    assert(second.consumed == (input.len - split) as u64 && state.end == 10);
    released(doc, item, ws, state);
    let again = goose_wire_binary_items::feed(visitor, input, true, doc, ws, item, scoped, state, collect);
    assert(again.status == goose_wire_binary_items::Status.ValueComplete && again.consumed == 0 && state.calls == 3);
}
fn invalid<P>(parser: P&, input: const u8[:], category: goose_wire_error::Category, expected: u64, offset: u64) {
    var doc = goose_wire_tape::DocumentOwner {}; var item = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {}; var scoped = goose_wire_workspace::DecodeWorkspace {};
    var visitor = goose_wire_binary_items::Visitor<P> { parser: parser };
    var state = Collector {};
    assert(goose_wire_binary_items::begin(visitor, doc, ws));
    let result = goose_wire_binary_items::feed(visitor, input, true, doc, ws, item, scoped, state, collect);
    assert(result.status == goose_wire_binary_items::Status.Error && result.count == expected && state.calls == expected);
    assert(ws.error.category == category && ws.error.offset == offset && ws.accounting.input_bytes == result.consumed);
    if category == goose_wire_error::Category.DuplicateField { assert(ws.error.path[0].id == 1); }
    released(doc, item, ws, state);
    let again = goose_wire_binary_items::feed(visitor, input, true, doc, ws, item, scoped, state, collect);
    assert(again.status == goose_wire_binary_items::Status.Error && again.consumed == 0 && state.calls == expected);
}
fn bounded<P>(parser: P&, header: const u8[:]) {
    var doc = goose_wire_tape::DocumentOwner {}; var item = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {}; var scoped = goose_wire_workspace::DecodeWorkspace {};
    var visitor = goose_wire_binary_items::Visitor<P> { parser: parser };
    var state = Collector {};
    ws.limits.result_bytes = 144;
    ws.limits.scratch_bytes = 30;
    ws.limits.key_work = 0;
    assert(goose_wire_binary_items::begin(visitor, doc, ws, false));
    let first = goose_wire_binary_items::feed(visitor, header, false, doc, ws, item, scoped, state, collect);
    assert(first.status == goose_wire_binary_items::Status.NeedInput && first.count == 0);
    for i in 1023 {
        let result = goose_wire_binary_items::feed(visitor, "\x01", false, doc, ws, item, scoped, state, collect);
        assert(result.status == goose_wire_binary_items::Status.NeedInput && result.count == (i + 1) as u64);
        assert(doc.tokens.len == 1 && item.tokens.len == 0 && ws.accounting.result_bytes == 48);
    }
    let last = goose_wire_binary_items::feed(visitor, "\x01\x02", false, doc, ws, item, scoped, state, collect);
    assert(last.status == goose_wire_binary_items::Status.ValueComplete && last.consumed == 1 && state.sum == 1024);
    assert(ws.accounting.peak_result_bytes == 144 && ws.accounting.peak_tokens == 3);
    assert(ws.accounting.peak_scratch_bytes == 30 && ws.accounting.key_work == 0);
    released(doc, item, ws, state);
}
fn postcard(kind: u8, input: const u8[:], split: i64, count: u64, expected: u64, ok: bool) {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    graph.types.push(goose_wire_descriptor::TypeDescriptor { 0, kind });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 1, kind: goose_wire_model::SEQUENCE, edge_count: 1 });
    graph.edges.push(0);
    var parser = goose_wire_postcard_stream::Parser {};
    var visitor = goose_wire_binary_items::Visitor<goose_wire_postcard_stream::Parser> { parser: parser };
    var doc = goose_wire_tape::DocumentOwner {}; var item = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {}; var scoped = goose_wire_workspace::DecodeWorkspace {};
    var state = Collector {};
    ws.limits.result_bytes = 144;
    assert(goose_wire_binary_items::begin(visitor, graph, 1, doc, ws));
    let first = goose_wire_binary_items::feed(visitor, input[..split], false, graph, doc, ws, item, scoped, state, collect);
    assert(first.status == goose_wire_binary_items::Status.NeedInput && first.consumed == split as u64);
    assert(state.calls == expected && doc.tokens.len <= 1 && item.tokens.len == 0);
    let last = goose_wire_binary_items::feed(visitor, input[split..], true, graph, doc, ws, item, scoped, state, collect);
    assert(last.status == (if ok { goose_wire_binary_items::Status.ValueComplete } else { goose_wire_binary_items::Status.Error }));
    assert(last.consumed == (input.len - split) as u64 && state.calls == count);
    if !ok { assert(ws.error.category == goose_wire_error::Category.UnexpectedEnd && ws.error.offset == input.len as u64); }
    else if kind == goose_wire_model::U16 { assert(state.sum == 301); }
    released(doc, item, ws, state);
}
fn descriptor_guard() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    graph.types.push(goose_wire_descriptor::TypeDescriptor { 0, goose_wire_model::U8 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 1, kind: goose_wire_model::SEQUENCE, edge_count: 1 });
    graph.edges.push(0);
    var different = goose_wire_descriptor::DescriptorGraph {};
    var parser = goose_wire_postcard_stream::Parser {};
    var visitor = goose_wire_binary_items::Visitor<goose_wire_postcard_stream::Parser> { parser: parser };
    var doc = goose_wire_tape::DocumentOwner {}; var item = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {}; var scoped = goose_wire_workspace::DecodeWorkspace {};
    var state = Collector {};
    assert(goose_wire_binary_items::begin(visitor, graph, 1, doc, ws));
    let prefix = goose_wire_binary_items::feed(visitor, "\x02\x01", false, graph, doc, ws, item, scoped, state, collect);
    assert(prefix.status == goose_wire_binary_items::Status.NeedInput && state.calls == 1);
    let stale = goose_wire_binary_items::feed(visitor, "\x02", true, different, doc, ws, item, scoped, state, collect);
    assert(stale.status == goose_wire_binary_items::Status.Error && stale.consumed == 0 && state.calls == 1);
    assert(ws.error.category == goose_wire_error::Category.APIState);
    assert(!goose_wire_binary_items::cancel(visitor, doc, ws));
    assert(!parser.checkpoint);
    released(doc, item, ws, state);
}
fn control() {
    for mode in 5 {
        var parser = goose_wire_cbor_stream::Parser {};
        var visitor = goose_wire_binary_items::Visitor<goose_wire_cbor_stream::Parser> { parser: parser };
        var doc = goose_wire_tape::DocumentOwner {}; var item = goose_wire_tape::DocumentOwner {};
        var ws = goose_wire_workspace::DecodeWorkspace {}; var scoped = goose_wire_workspace::DecodeWorkspace {};
        var state = Collector { reject: mode == 0, cancel: mode == 1 };
        if mode == 2 { ws.limits.elements = 1; }
        assert(goose_wire_binary_items::begin(visitor, doc, ws));
        if mode < 3 {
            let result = goose_wire_binary_items::feed(visitor, "\x9F\x01\x02\xFF", true, doc, ws, item, scoped, state, collect);
            assert(result.status == goose_wire_binary_items::Status.Error && result.consumed == 2 && state.calls == 1);
            assert(ws.error.category == (if mode == 0 { goose_wire_error::Category.Conversion } else if mode == 1 { goose_wire_error::Category.Cancelled } else { goose_wire_error::Category.LimitExceeded }));
        } else {
            let result = goose_wire_binary_items::feed(visitor, "\x9F\x01\x63a", false, doc, ws, item, scoped, state, collect);
            assert(result.status == goose_wire_binary_items::Status.NeedInput && state.calls == 1);
            if mode == 4 {
                assert(goose_wire_workspace::reset(scoped));
                let stale = goose_wire_binary_items::feed(visitor, "bc\xFF", true, doc, ws, item, scoped, state, collect);
                assert(stale.status == goose_wire_binary_items::Status.Error && stale.consumed == 0 && state.calls == 1);
            }
            assert(!goose_wire_binary_items::cancel(visitor, doc, ws));
            assert(ws.error.category == (if mode == 3 { goose_wire_error::Category.Cancelled } else { goose_wire_error::Category.APIState }));
        }
        released(doc, item, ws, state);
    }
}
fn main() {
    for split in 11 {
        var cbor = goose_wire_cbor_stream::Parser {};
        var msg = goose_wire_msgpack_stream::Parser {};
        split_wire(cbor, "\x9F\x01\x62Hi\xA1\x61x\x81\x07\xFF", split);
        split_wire(msg, "\x93\x01\xA2Hi\x81\xA1x\x91\x07", split);
    }
    for split in 5 { postcard(goose_wire_model::U16, "\x02\x01\xAC\x02", split, 2, if split < 2 { 0 } else if split == 4 { 2 } else { 1 }, true); }
    postcard(goose_wire_model::U16, "\x02\x01\xAC", 2, 1, 1, false);
    postcard(goose_wire_model::UNIT, "\x80\x08", 2, 1024, 1024, true);
    var cbor = goose_wire_cbor_stream::Parser {}; var msg = goose_wire_msgpack_stream::Parser {};
    bounded(cbor, "\x99\x04\x00"); bounded(msg, "\xDC\x04\x00");
    var dup_cbor = goose_wire_cbor_stream::Parser {}; var dup_msg = goose_wire_msgpack_stream::Parser {};
    invalid(dup_cbor, "\x82\x01\xA2\x01\x02\x18\x01\x03", goose_wire_error::Category.DuplicateField, 1, 5);
    invalid(dup_msg, "\x92\x01\x82\x01\x02\xCC\x01\x03", goose_wire_error::Category.DuplicateField, 1, 5);
    var truncated = goose_wire_cbor_stream::Parser {}; var trailing = goose_wire_msgpack_stream::Parser {};
    invalid(truncated, "\x82\x01\x63a", goose_wire_error::Category.UnexpectedEnd, 1, 4);
    invalid(trailing, "\x91\x01\x02", goose_wire_error::Category.Syntax, 1, 2);
    var scalar = goose_wire_msgpack_stream::Parser {}; var wrong = goose_wire_cbor_stream::Parser {};
    invalid(scalar, "\x01", goose_wire_error::Category.TypeMismatch, 0, 0);
    invalid(wrong, "\xA1\x01\x01", goose_wire_error::Category.TypeMismatch, 0, 0);
    control();
    descriptor_guard();
    print("bounded binary item visitors: splits, scoped commits, key equality, Postcard units and cleanup passed");
}
