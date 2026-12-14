import std;
import model;
import error;
import workspace;
import tape;
import json_items;

struct Hooks {
    calls: u64 = 0,
    parent_identity: u64 = 0,
    last_epoch: u64 = 0,
    last_end: u64 = 0,
    peak_result: u64 = 0,
    previous_work: u64 = 0,
    reject_after: u64 = 0,
    cancel_after: u64 = 0,
    mixed: bool = false
}
fn on_item(hooks: Hooks&, value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    assert(goose_wire_tape::valid(value));
    assert(value.owner.identity != hooks.parent_identity && value.index == 0);
    assert(value.owner.validation_flags == 7);
    assert(value.epoch > hooks.last_epoch);
    let token, readable = goose_wire_tape::read(value, ws);
    assert(readable && token.next as i64 == value.owner.tokens.len);
    let source, located = goose_wire_tape::span(value, ws);
    assert(located && source.start >= hooks.last_end && source.start < source.end);
    assert(ws.accounting.work >= hooks.previous_work);
    hooks.previous_work = ws.accounting.work;
    hooks.last_epoch = value.epoch;
    hooks.last_end = source.end;
    hooks.peak_result = max(hooks.peak_result, ws.accounting.result_bytes);
    if hooks.mixed {
        let kinds: u8[6] = [goose_wire_model::DECIMAL, goose_wire_model::BOOL, goose_wire_model::NULL,
            goose_wire_model::TEXT, goose_wire_model::MAP, goose_wire_model::SEQUENCE];
        assert(hooks.calls < 6 && token.kind == kinds[hooks.calls as i64]);
        if hooks.calls == 3 {
            let text, text_ok = goose_wire_tape::bytes(value, ws);
            assert(text_ok && text == "𝄞");
        }
        if hooks.calls == 4 { assert(token.c == 1 && value.owner.tokens.len == 5); }
    }
    hooks.calls++;
    if hooks.cancel_after == hooks.calls { ws.cancelled = true; }
    if hooks.reject_after == hooks.calls { return false; }
    return goose_wire_workspace::work(ws, 3, source.start);
}
fn split_case(input: const u8[:], split: i64) -> u64 {
    var visitor = goose_wire_json_items::Visitor {};
    var parserdoc = goose_wire_tape::DocumentOwner {};
    var parsews = goose_wire_workspace::DecodeWorkspace {};
    var itemdoc = goose_wire_tape::DocumentOwner {};
    var itemws = goose_wire_workspace::DecodeWorkspace {};
    var hooks = Hooks { parent_identity: parserdoc.identity, mixed: true };
    assert(goose_wire_json_items::begin(visitor, parserdoc, parsews));
    let first = goose_wire_json_items::feed(visitor, input[..split], false, parserdoc, parsews, itemdoc, itemws, hooks, on_item);
    assert(first.status == goose_wire_json_items::Status.NeedInput && first.consumed == split as u64);
    assert(!parserdoc.published && !itemdoc.published && itemdoc.tokens.len == 0);
    let second = goose_wire_json_items::feed(visitor, input[split..], true, parserdoc, parsews, itemdoc, itemws, hooks, on_item);
    assert(second.status == goose_wire_json_items::Status.ValueComplete && second.count == 6);
    assert(second.consumed == (input.len - split) as u64 && hooks.calls == 6);
    assert(parsews.accounting.input_bytes == input.len as u64);
    assert(!parserdoc.published && parserdoc.tokens.len == 0 && parserdoc.bytes.len == 0);
    assert(!itemdoc.published && itemdoc.tokens.len == 0 && itemdoc.bytes.len == 0);
    assert(parsews.accounting.result_bytes == 0 && parsews.accounting.scratch_bytes == 0);
    assert(parsews.frames.len == 0 && parsews.indices.len == 0);
    assert(!goose_wire_tape::valid(goose_wire_tape::ValueRef { itemdoc, hooks.last_epoch, 0 }));
    let work = parsews.accounting.work;
    let again = goose_wire_json_items::feed(visitor, "ignored", true, parserdoc, parsews, itemdoc, itemws, hooks, on_item);
    assert(again.status == goose_wire_json_items::Status.ValueComplete && again.consumed == 0 && again.count == 6);
    assert(parsews.accounting.work == work && hooks.calls == 6);
    assert(parsews.accounting.retained_tokens == 0);
    return work;
}
fn tiny_items() {
    var visitor = goose_wire_json_items::Visitor {};
    var parserdoc = goose_wire_tape::DocumentOwner {};
    var parsews = goose_wire_workspace::DecodeWorkspace {};
    var itemdoc = goose_wire_tape::DocumentOwner {};
    var itemws = goose_wire_workspace::DecodeWorkspace {};
    var hooks = Hooks { parent_identity: parserdoc.identity };
    // Root 48 + decimal item 49 + independently published copy 49.
    parsews.limits.result_bytes = 146;
    parsews.limits.scratch_bytes = 30;
    parsews.limits.depth = 1;
    assert(goose_wire_json_items::begin(visitor, parserdoc, parsews));
    assert(goose_wire_json_items::feed(visitor, "[", false, parserdoc, parsews, itemdoc, itemws, hooks, on_item).status == goose_wire_json_items::Status.NeedInput);
    var previous_work: u64 = 0;
    for i in 10000 {
        let bytes = if i == 9999 { "0]" } else { "0," };
        let result = goose_wire_json_items::feed(visitor, bytes, false, parserdoc, parsews, itemdoc, itemws, hooks, on_item);
        assert(result.status == goose_wire_json_items::Status.NeedInput && result.consumed == 2);
        assert(result.count == (i + 1) as u64);
        assert(parserdoc.tokens.len == 1 && parserdoc.bytes.len == 0 && parserdoc.spans.len == 1);
        assert(itemdoc.tokens.len == 0 && itemdoc.bytes.len == 0 && itemdoc.spans.len == 0);
        assert(parsews.accounting.result_bytes == 48);
        assert(parsews.accounting.retained_tokens == 1);
        assert(parsews.accounting.work > previous_work);
        previous_work = parsews.accounting.work;
        if i != 9999 { assert(parsews.frames.len == 1 && parsews.frames[0].count == (i + 1) as u64); }
    }
    let result = goose_wire_json_items::feed(visitor, "", true, parserdoc, parsews, itemdoc, itemws, hooks, on_item);
    assert(result.status == goose_wire_json_items::Status.ValueComplete && hooks.calls == 10000);
    assert(hooks.peak_result == 146 && parsews.accounting.result_bytes == 0);
    assert(parsews.accounting.input_bytes == 20001 && parsews.accounting.tokens == 20001);
    assert(parsews.accounting.scratch_bytes == 0);
    assert(parsews.accounting.retained_tokens == 0 && parsews.accounting.peak_tokens == 3);
    assert(parsews.accounting.peak_result_bytes == 146 && parsews.accounting.peak_scratch_bytes == 30);
}
fn invalid_case(input: const u8[:], category: goose_wire_error::Category, count: u64) {
    for split in input.len + 1 {
        var visitor = goose_wire_json_items::Visitor {};
        var parserdoc = goose_wire_tape::DocumentOwner {};
        var parsews = goose_wire_workspace::DecodeWorkspace {};
        var itemdoc = goose_wire_tape::DocumentOwner {};
        var itemws = goose_wire_workspace::DecodeWorkspace {};
        var hooks = Hooks { parent_identity: parserdoc.identity };
        assert(goose_wire_json_items::begin(visitor, parserdoc, parsews));
        let first = goose_wire_json_items::feed(visitor, input[..split], false, parserdoc, parsews, itemdoc, itemws, hooks, on_item);
        let second = goose_wire_json_items::feed(visitor, input[split..], true, parserdoc, parsews, itemdoc, itemws, hooks, on_item);
        assert(second.status == goose_wire_json_items::Status.Error && second.count == count && hooks.calls == count);
        assert(parsews.error.category == category);
        assert(!parserdoc.published && !itemdoc.published && parserdoc.tokens.len == 0);
        assert(parsews.frames.len == 0 && parsews.indices.len == 0);
        assert(parsews.accounting.result_bytes == 0 && parsews.accounting.scratch_bytes == 0);
        if first.status == goose_wire_json_items::Status.Error { assert(second.consumed == 0); }
        let work = parsews.accounting.work;
        let again = goose_wire_json_items::feed(visitor, "", true, parserdoc, parsews, itemdoc, itemws, hooks, on_item);
        assert(again.status == goose_wire_json_items::Status.Error && hooks.calls == count && parsews.accounting.work == work);
    }
}
fn exact_and_next() {
    var visitor = goose_wire_json_items::Visitor {};
    var parserdoc = goose_wire_tape::DocumentOwner {};
    var parsews = goose_wire_workspace::DecodeWorkspace {};
    var itemdoc = goose_wire_tape::DocumentOwner {};
    var itemws = goose_wire_workspace::DecodeWorkspace {};
    var hooks = Hooks { parent_identity: parserdoc.identity };
    assert(goose_wire_json_items::begin(visitor, parserdoc, parsews, false));
    let next = goose_wire_json_items::feed(visitor, "[1] false", true, parserdoc, parsews, itemdoc, itemws, hooks, on_item);
    assert(next.status == goose_wire_json_items::Status.ValueComplete && next.consumed == 3 && next.count == 1);
    assert(parsews.accounting.input_bytes == 3 && visitor.parser.root_end == 3);
    var emptydoc = goose_wire_tape::DocumentOwner {};
    var emptyws = goose_wire_workspace::DecodeWorkspace {};
    var emptyitem = goose_wire_tape::DocumentOwner {};
    var emptyitemws = goose_wire_workspace::DecodeWorkspace {};
    var emptyhooks = Hooks {};
    let empty = goose_wire_json_items::visit_stream(" [] \n", emptydoc, emptyws, emptyitem, emptyitemws, emptyhooks, true, on_item);
    assert(empty.status == goose_wire_json_items::Status.ValueComplete && empty.count == 0 && empty.consumed == 5);
    assert(!emptydoc.published && !emptyitem.published && emptyhooks.calls == 0);
}
fn prefix_path_and_offsets() {
    var visitor = goose_wire_json_items::Visitor {};
    var parserdoc = goose_wire_tape::DocumentOwner {};
    var parsews = goose_wire_workspace::DecodeWorkspace {};
    var itemdoc = goose_wire_tape::DocumentOwner {};
    var itemws = goose_wire_workspace::DecodeWorkspace {};
    var hooks = Hooks { parent_identity: parserdoc.identity };
    assert(goose_wire_json_items::begin(visitor, parserdoc, parsews));
    let prefix = goose_wire_json_items::feed(visitor, "[0,0,0,", false, parserdoc, parsews, itemdoc, itemws, hooks, on_item);
    assert(prefix.count == 3 && hooks.last_end == 6);
    let broken = goose_wire_json_items::feed(visitor, "{\"unknown\":\"\\q\"}]", true, parserdoc, parsews, itemdoc, itemws, hooks, on_item);
    assert(broken.status == goose_wire_json_items::Status.Error && broken.count == 3);
    assert(parsews.error.offset == 20 && parsews.error.category == goose_wire_error::Category.Syntax);
    var pointer: u8[>..] = [];
    assert(goose_wire_error::json_pointer(pointer, parsews.error) && pointer == "/3/unknown");
}
fn limits_and_cancellation() {
    var measured_visitor = goose_wire_json_items::Visitor {};
    var measured_doc = goose_wire_tape::DocumentOwner {};
    var measured_ws = goose_wire_workspace::DecodeWorkspace {};
    var measured_item = goose_wire_tape::DocumentOwner {};
    var measured_itemws = goose_wire_workspace::DecodeWorkspace {};
    var measured_hooks = Hooks { parent_identity: measured_doc.identity };
    assert(goose_wire_json_items::begin(measured_visitor, measured_doc, measured_ws));
    let prefix = goose_wire_json_items::feed(measured_visitor, "[0,", false,
        measured_doc, measured_ws, measured_item, measured_itemws, measured_hooks, on_item);
    assert(prefix.status == goose_wire_json_items::Status.NeedInput && prefix.consumed == 3);
    assert(prefix.count == 1 && measured_hooks.calls == 1);
    // Admit one complete delivery, including callback work and its delimiter,
    // without pinning the parser's or decimal validator's implementation cost.
    let first_item_work = measured_ws.accounting.work;
    let completed = goose_wire_json_items::feed(measured_visitor, "0]", true,
        measured_doc, measured_ws, measured_item, measured_itemws, measured_hooks, on_item);
    assert(completed.status == goose_wire_json_items::Status.ValueComplete && completed.count == 2 && measured_hooks.calls == 2);
    assert(measured_ws.accounting.result_bytes == 0 && measured_ws.accounting.scratch_bytes == 0);
    for mode in 7 {
        var visitor = goose_wire_json_items::Visitor {};
        var parserdoc = goose_wire_tape::DocumentOwner {};
        var parsews = goose_wire_workspace::DecodeWorkspace {};
        var itemdoc = goose_wire_tape::DocumentOwner {};
        var itemws = goose_wire_workspace::DecodeWorkspace {};
        var hooks = Hooks { parent_identity: parserdoc.identity };
        if mode == 0 { parsews.limits.elements = 2; }
        if mode == 1 { parsews.limits.result_bytes = 145; }
        if mode == 2 { parsews.limits.work = 1; }
        if mode == 3 { hooks.reject_after = 1; }
        if mode == 4 { hooks.cancel_after = 1; }
        if mode == 6 { parsews.limits.work = first_item_work; }
        assert(goose_wire_json_items::begin(visitor, parserdoc, parsews));
        if mode == 5 { parsews.cancelled = true; }
        let result = goose_wire_json_items::feed(visitor, "[0,0,0]", true, parserdoc, parsews, itemdoc, itemws, hooks, on_item);
        assert(result.status == goose_wire_json_items::Status.Error);
        let expected = if mode == 3 { goose_wire_error::Category.Conversion } else if mode == 4 || mode == 5 {
            goose_wire_error::Category.Cancelled
        } else { goose_wire_error::Category.LimitExceeded };
        assert(parsews.error.category == expected);
        if mode == 0 {
            assert(hooks.calls == 2 && parsews.error.offset == 5);
            assert(parsews.error.path.len == 1 && parsews.error.path[0].id == 2);
        }
        if mode == 1 || mode == 2 || mode == 5 { assert(hooks.calls == 0); }
        if mode == 3 || mode == 4 || mode == 6 { assert(hooks.calls == 1); }
        assert(result.count == hooks.calls);
        if mode == 6 {
            assert(result.consumed == prefix.consumed && parsews.accounting.input_bytes == prefix.consumed);
            assert(parsews.accounting.work == first_item_work);
        }
        assert(!parserdoc.published && !itemdoc.published && itemdoc.tokens.len == 0 && parserdoc.tokens.len == 0);
        assert(itemdoc.bytes.len == 0 && parserdoc.bytes.len == 0 && parsews.accounting.retained_tokens == 0);
        assert(parsews.frames.len == 0 && parsews.indices.len == 0);
        assert(parsews.accounting.result_bytes == 0 && parsews.accounting.scratch_bytes == 0);
        let work = parsews.accounting.work;
        let again = goose_wire_json_items::feed(visitor, "[0,0,0]", true, parserdoc, parsews, itemdoc, itemws, hooks, on_item);
        assert(again.status == goose_wire_json_items::Status.Error && again.consumed == 0);
        assert(again.count == result.count && hooks.calls == result.count);
        assert(parsews.accounting.work == work && parsews.error.category == expected);
    }
}
fn stale_continuations() {
    for mode in 5 {
        var visitor = goose_wire_json_items::Visitor {};
        var parserdoc = goose_wire_tape::DocumentOwner {};
        var parsews = goose_wire_workspace::DecodeWorkspace {};
        var itemdoc = goose_wire_tape::DocumentOwner {};
        var itemws = goose_wire_workspace::DecodeWorkspace {};
        var hooks = Hooks { parent_identity: parserdoc.identity };
        assert(goose_wire_json_items::begin(visitor, parserdoc, parsews));
        assert(goose_wire_json_items::feed(visitor, "[0,", false, parserdoc, parsews, itemdoc, itemws, hooks, on_item).count == 1);
        if mode == 0 { assert(goose_wire_workspace::reset(parsews)); }
        if mode == 1 { assert(goose_wire_tape::reset(parserdoc, parsews)); }
        if mode == 2 { assert(goose_wire_workspace::reset(itemws)); }
        if mode == 3 { assert(goose_wire_tape::reset(itemdoc, itemws)); }
        if mode == 4 { parsews.limits.elements--; }
        let stale = goose_wire_json_items::feed(visitor, "0]", true, parserdoc, parsews, itemdoc, itemws, hooks, on_item);
        assert(stale.status == goose_wire_json_items::Status.Error && stale.consumed == 0 && hooks.calls == 1);
        assert(parsews.error.category == goose_wire_error::Category.APIState);
    }
}
fn scope_exhaustion() {
    for mode in 2 {
        var visitor = goose_wire_json_items::Visitor {};
        var parserdoc = goose_wire_tape::DocumentOwner {};
        var parsews = goose_wire_workspace::DecodeWorkspace {};
        var itemdoc = goose_wire_tape::DocumentOwner {};
        var itemws = goose_wire_workspace::DecodeWorkspace {};
        var hooks = Hooks { parent_identity: parserdoc.identity };
        // Begin and publication each advance the epoch; cleanup must retire it.
        if mode == 0 { itemdoc.epoch = 0xFFFFFFFFFFFFFFFD; }
        else { itemws.generation = 0xFFFFFFFFFFFFFFFF; }
        assert(goose_wire_json_items::begin(visitor, parserdoc, parsews));
        let result = goose_wire_json_items::feed(visitor, "[0]", true, parserdoc, parsews, itemdoc, itemws, hooks, on_item);
        assert(result.status == goose_wire_json_items::Status.Error && parsews.error.category == goose_wire_error::Category.APIState);
        assert(hooks.calls == (if mode == 0 { 1 as u64 } else { 0 as u64 }));
        assert(!itemdoc.published && itemdoc.tokens.len == 0 && parserdoc.tokens.len == 0);
        assert(parsews.accounting.result_bytes == 0 && parsews.accounting.retained_tokens == 0);
        assert(parsews.accounting.scratch_bytes == 0);
    }
}
fn main() {
    let mixed = " [0,true,null,\"\\uD834\\uDD1E\",{\"unknown\":[1,2]},[]] \n";
    var work: u64 = 0;
    for split in mixed.len + 1 {
        let current = split_case(mixed, split);
        if split != 0 { assert(current == work); }
        work = current;
    }
    tiny_items();
    invalid_case("[0,{\"unknown\":{\"a\":1,\"\\u0061\":2}}]", goose_wire_error::Category.DuplicateField, 1);
    invalid_case("[0,{\"unknown\":\"\\uD800\"}]", goose_wire_error::Category.InvalidText, 1);
    invalid_case("[0,\"\\q\"]", goose_wire_error::Category.Syntax, 1);
    invalid_case("[0,truex]", goose_wire_error::Category.Syntax, 1);
    invalid_case("[0,1e]", goose_wire_error::Category.Syntax, 1);
    invalid_case("[0,]", goose_wire_error::Category.Syntax, 1);
    invalid_case("[0", goose_wire_error::Category.UnexpectedEnd, 1);
    invalid_case("[true", goose_wire_error::Category.UnexpectedEnd, 1);
    invalid_case("[0,{\"unknown\":", goose_wire_error::Category.UnexpectedEnd, 1);
    invalid_case("[0] false", goose_wire_error::Category.Syntax, 1);
    invalid_case("{}", goose_wire_error::Category.TypeMismatch, 0);
    let invalid_utf8: u8[8] = ['[', '0', ',', '"', 0xED, 0xA0, '"', ']'];
    invalid_case(invalid_utf8, goose_wire_error::Category.InvalidText, 1);
    exact_and_next(); prefix_path_and_offsets(); limits_and_cancellation(); stale_continuations(); scope_exhaustion();
    print("completed JSON item prefixes, scoped views, split points and bounded logical retention passed");
}
