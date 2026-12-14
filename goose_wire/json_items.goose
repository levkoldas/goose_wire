namespace goose_wire_json_items;
import std;
import model;
import error;
import workspace;
import tape;
import json_format;

enum Status { NeedInput, ValueComplete, Error }
struct FeedResult { consumed: u64, status: Status, count: u64 }
// All root owners remain independent caller locals: never embed a document or
// workspace in this owner. Callback state is supplied to each feed, not stored.
root struct Visitor {
    parser: goose_wire_json::Parser = goose_wire_json::Parser {},
    state: goose_wire_model::State = goose_wire_model::State.Ready,
    exact: bool = true,
    saved_exact: bool = true,
    count: u64 = 0,
    root_seen: bool = false,
    item_owner: u64 = 0,
    item_workspace: u64 = 0,
    item_epoch: u64 = 0,
    item_generation: u64 = 0
}
fn begin(visitor: Visitor&, parserdoc: goose_wire_tape::DocumentOwner&,
         parsews: goose_wire_workspace::DecodeWorkspace&, exact: bool = true) -> bool {
    if visitor.state != goose_wire_model::State.Ready {
        return goose_wire_workspace::fail(parsews, goose_wire_error::Category.APIState, 0, "begin requires a ready JSON item visitor");
    }
    // Keep the grammar parser exact so it never publishes at a transport edge.
    if !goose_wire_json::begin(visitor.parser, parserdoc, parsews, true) { return false; }
    visitor.exact = exact;
    visitor.saved_exact = exact;
    visitor.state = goose_wire_model::State.Active;
    return true;
}
fn failed(visitor: Visitor&, doc: goose_wire_tape::DocumentOwner&,
          ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if ws.error.path.len == 0 {
        goose_wire_json::fail(visitor.parser, doc, ws, ws.error.category, "");
        for segment in ws.path { if ws.error.path.len < 128 { ws.error.path.push(segment); } }
    }
    visitor.state = ws.state;
    if !goose_wire_workspace::restore(ws, visitor.parser.saved) { return false; }
    if !goose_wire_tape::truncate(doc, ws, 0, 0, 0) { return false; }
    return false;
}
fn fail(visitor: Visitor&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
        category: goose_wire_error::Category, detail: const u8[:]) -> bool {
    goose_wire_json::fail(visitor.parser, doc, ws, category, detail);
    return failed(visitor, doc, ws);
}
fn clear_item(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if goose_wire_tape::reset(doc, ws) { return true; }
    // Epoch exhaustion still unpublishes the owner. Reclaim its billed storage
    // even though that owner can never be used for another callback.
    if !goose_wire_tape::truncate(doc, ws, 0, 0, 0) { return false; }
    return false;
}
// There is one retained root record plus the unfinished item. Publishing copies
// the validated item exactly once; both copies and their source spans are charged
// simultaneously. Capacity may retain the largest historical item, not the sum.
// F(state, scoped_value, itemws) -> bool must not reset/reconfigure itemws. Work,
// output and candidate counters include callback work; itemws scratch is scoped.
fn deliver<S, F>(visitor: Visitor&, doc: goose_wire_tape::DocumentOwner&,
                ws: goose_wire_workspace::DecodeWorkspace&, itemdoc: goose_wire_tape::DocumentOwner&,
                itemws: goose_wire_workspace::DecodeWorkspace&, state: S&) -> bool {
    if ws.frames.len != 1 || ws.frames[0].count == visitor.count { return true; }
    return deliver_item(visitor, doc, ws, itemdoc, itemws, doc.profile, state, F);
}
// Shared with binary visitors after the native parser has completed a child
// and verified its format-specific semantic key policy.
fn deliver_item<V, S, F>(visitor: V&, doc: goose_wire_tape::DocumentOwner&,
                         ws: goose_wire_workspace::DecodeWorkspace&, itemdoc: goose_wire_tape::DocumentOwner&,
                         itemws: goose_wire_workspace::DecodeWorkspace&, profile: u64, state: S&) -> bool {
    if !goose_wire_tape::begin(itemdoc, ws, doc.domain, profile) { return false; }
    var copied = true;
    for token, index in doc.tokens[1..] {
        var rebased = token;
        rebased.next--;
        let source = doc.spans[index + 1];
        if !goose_wire_tape::append_span(itemdoc, ws, rebased, source.start, source.end) { copied = false; break; }
    }
    if copied { copied = goose_wire_tape::append_document_bytes(itemdoc, doc, ws, visitor.parser.offset); }
    if copied { copied = goose_wire_tape::finalize(itemdoc, ws); }
    if !copied {
        if !clear_item(itemdoc, ws) { return false; }
        visitor.item_epoch = itemdoc.epoch;
        return false;
    }
    if doc.domain == goose_wire_model::Domain.Wire {
        itemdoc.validation_flags = goose_wire_tape::VALID_SYNTAX | goose_wire_tape::VALID_UTF8 | goose_wire_tape::VALID_DUPLICATE_KEYS;
    }
    if !goose_wire_workspace::reset(itemws) {
        ws.error = itemws.error;
        ws.state = itemws.state;
        if !clear_item(itemdoc, ws) { return false; }
        visitor.item_epoch = itemdoc.epoch;
        return false;
    }
    itemws.format = ws.format;
    itemws.limits = ws.limits;
    itemws.options_id = ws.options_id;
    itemws.name_profile = ws.name_profile;
    itemws.name_binding = ws.name_binding;
    itemws.state = goose_wire_model::State.Active;
    itemws.accounting = ws.accounting;
    itemws.cancelled = ws.cancelled;
    let before = ws.accounting;
    let generation = itemws.generation;
    let epoch = itemdoc.epoch;
    let accepted = F(state, goose_wire_tape::root(itemdoc), itemws);
    let unchanged = generation == itemws.generation && epoch == itemdoc.epoch && itemdoc.published &&
        itemws.limits == ws.limits && itemws.options_id == ws.options_id &&
        itemws.accounting.work >= before.work && itemws.accounting.input_bytes >= before.input_bytes &&
        itemws.accounting.output_bytes >= before.output_bytes && itemws.accounting.tokens >= before.tokens &&
        itemws.accounting.candidates >= before.candidates && itemws.accounting.result_bytes >= before.result_bytes &&
        itemws.accounting.scratch_bytes >= before.scratch_bytes &&
        itemws.accounting.retained_tokens >= before.retained_tokens &&
        itemws.accounting.peak_result_bytes >= before.peak_result_bytes &&
        itemws.accounting.peak_scratch_bytes >= before.peak_scratch_bytes &&
        itemws.accounting.peak_tokens >= before.peak_tokens;
    let released = goose_wire_workspace::restore(itemws, goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, before.scratch_bytes, before.scratch_components });
    if unchanged && released {
        ws.accounting = itemws.accounting;
        ws.accounting.scratch_bytes = before.scratch_bytes;
        if itemws.error.category != goose_wire_error::Category.None { ws.error = itemws.error; ws.state = itemws.state; }
    } else {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, visitor.parser.offset, "callback changed its scoped owner or workspace");
    }
    let reset = clear_item(itemdoc, ws);
    visitor.item_epoch = itemdoc.epoch;
    visitor.item_generation = itemws.generation;
    // The hook has run exactly once, including when it rejects the item.
    visitor.count++;
    if !reset || !unchanged || !released { return false; }
    if itemws.cancelled {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Cancelled, visitor.parser.offset, "item callback cancelled");
    }
    if !accepted && ws.error.category == goose_wire_error::Category.None {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, visitor.parser.offset, "item callback rejected value");
    }
    if ws.error.category != goose_wire_error::Category.None { return false; }
    return goose_wire_tape::truncate(doc, ws, 1, 0, 0);
}
fn valid_scope<V>(visitor: V&, parserdoc: goose_wire_tape::DocumentOwner&, parsews: goose_wire_workspace::DecodeWorkspace&,
                  itemdoc: goose_wire_tape::DocumentOwner&, itemws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return parserdoc.identity != itemdoc.identity && parsews.identity != itemws.identity &&
       (visitor.item_owner == 0 || (visitor.item_owner == itemdoc.identity &&
        visitor.item_workspace == itemws.identity && visitor.item_epoch == itemdoc.epoch &&
        visitor.item_generation == itemws.generation));
}
fn bind_scope<V>(visitor: V&, itemdoc: goose_wire_tape::DocumentOwner&, itemws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if visitor.item_owner != 0 { return true; }
    if itemws.state != goose_wire_model::State.Ready || itemws.retired || itemdoc.retired || itemws.identity == 0 || itemdoc.identity == 0 {
        return false;
    }
    visitor.item_owner = itemdoc.identity;
    visitor.item_workspace = itemws.identity;
    visitor.item_epoch = itemdoc.epoch;
    visitor.item_generation = itemws.generation;
    return true;
}
fn feed<S, F>(visitor: Visitor&, input: const u8[:], final: bool,
              parserdoc: goose_wire_tape::DocumentOwner&, parsews: goose_wire_workspace::DecodeWorkspace&,
              itemdoc: goose_wire_tape::DocumentOwner&, itemws: goose_wire_workspace::DecodeWorkspace&,
              state: S&) -> FeedResult {
    if !visitor.parser.started || visitor.parser.workspace_id != parsews.identity || visitor.parser.generation != parsews.generation ||
       visitor.parser.owner_id != parserdoc.identity || visitor.parser.epoch != parserdoc.epoch || visitor.parser.options_id != parsews.options_id ||
       visitor.parser.limits != parsews.limits || visitor.exact != visitor.saved_exact ||
       !valid_scope(visitor, parserdoc, parsews, itemdoc, itemws) {
        goose_wire_workspace::fail(parsews, goose_wire_error::Category.APIState, visitor.parser.offset, "stale JSON item visitor continuation");
        return FeedResult { 0, Status.Error, visitor.count };
    }
    if visitor.state == goose_wire_model::State.Complete { return FeedResult { 0, Status.ValueComplete, visitor.count }; }
    if visitor.state == goose_wire_model::State.Failed || visitor.state == goose_wire_model::State.Cancelled {
        return FeedResult { 0, Status.Error, visitor.count };
    }
    if !bind_scope(visitor, itemdoc, itemws) {
        fail(visitor, parserdoc, parsews, goose_wire_error::Category.APIState, "item scope requires ready independent owners");
        return FeedResult { 0, Status.Error, visitor.count };
    }
    if !goose_wire_workspace::work(parsews, 0, visitor.parser.offset) {
        failed(visitor, parserdoc, parsews);
        return FeedResult { 0, Status.Error, visitor.count };
    }
    var at = 0;
    while at < input.len {
        let c = input[at];
        // Scalar boundaries are finished by the same grammar routines before
        // offering the still-unconsumed delimiter. This commits [1 before EOF,
        // and commits the last scalar before a root-closing bracket is patched.
        if ((visitor.parser.mode == 2 && goose_wire_json::number_complete(visitor.parser.number_state)) ||
            (visitor.parser.mode == 3 && visitor.parser.literal_position as i64 == goose_wire_json::literal_text(visitor.parser.literal).len)) &&
           goose_wire_json::delimiter(c) {
            if !goose_wire_json::finish_token(visitor.parser, parserdoc, parsews) ||
               !deliver(visitor, parserdoc, parsews, itemdoc, itemws, state, F) {
                failed(visitor, parserdoc, parsews);
                return FeedResult { at as u64, Status.Error, visitor.count };
            }
        }
        if !visitor.root_seen && !goose_wire_json::whitespace(c) {
            if c != '[' {
                fail(visitor, parserdoc, parsews, goose_wire_error::Category.TypeMismatch, "JSON item visitor requires a top-level array");
                return FeedResult { at as u64, Status.Error, visitor.count };
            }
            visitor.root_seen = true;
        }
        // No root ValueRef is exposed. Only this discarded internal root has
        // zero stored children; its live frame count was preserved until close.
        if c == ']' && visitor.parser.mode == 0 && parsews.frames.len == 1 &&
           (parsews.frames[0].state == 0 || parsews.frames[0].state == 2) {
            parsews.frames[0].count = 0;
        }
        let result = goose_wire_json::feed_active(visitor.parser, input[at..(at + 1)], false, parserdoc, parsews);
        at += result.consumed as i64;
        parserdoc.source_length = max(parserdoc.source_length, visitor.parser.offset);
        if result.status == goose_wire_json::Status.Error {
            failed(visitor, parserdoc, parsews);
            return FeedResult { at as u64, Status.Error, visitor.count };
        }
        if !deliver(visitor, parserdoc, parsews, itemdoc, itemws, state, F) {
            failed(visitor, parserdoc, parsews);
            return FeedResult { at as u64, Status.Error, visitor.count };
        }
        if visitor.parser.root_complete && !visitor.exact { break; }
    }
    if final && !visitor.parser.root_complete && visitor.parser.mode != 0 {
        if !goose_wire_json::finish_token(visitor.parser, parserdoc, parsews) ||
           !deliver(visitor, parserdoc, parsews, itemdoc, itemws, state, F) {
            failed(visitor, parserdoc, parsews);
            return FeedResult { at as u64, Status.Error, visitor.count };
        }
    }
    if visitor.parser.root_complete && (final || !visitor.exact) {
        if !goose_wire_tape::truncate(parserdoc, parsews, 0, 0, 0) {
            failed(visitor, parserdoc, parsews);
            return FeedResult { at as u64, Status.Error, visitor.count };
        }
        visitor.parser.done = true;
        visitor.state = goose_wire_model::State.Complete;
        parsews.state = goose_wire_model::State.Complete;
        return FeedResult { at as u64, Status.ValueComplete, visitor.count };
    }
    if final {
        fail(visitor, parserdoc, parsews, goose_wire_error::Category.UnexpectedEnd, "unfinished JSON document");
        return FeedResult { at as u64, Status.Error, visitor.count };
    }
    visitor.state = goose_wire_model::State.Suspended;
    parsews.state = goose_wire_model::State.Suspended;
    return FeedResult { at as u64, Status.NeedInput, visitor.count };
}
// Whole-slice convenience uses the same incremental visitor; accepted bytes are
// never retained or replayed. The result contains only completion and hook count.
fn visit_stream<S, F>(input: const u8[:], parserdoc: goose_wire_tape::DocumentOwner&,
                     parsews: goose_wire_workspace::DecodeWorkspace&, itemdoc: goose_wire_tape::DocumentOwner&,
                     itemws: goose_wire_workspace::DecodeWorkspace&, state: S&, exact: bool = true) -> FeedResult {
    var visitor = Visitor {};
    if !begin(visitor, parserdoc, parsews, exact) { return FeedResult { 0, Status.Error, 0 }; }
    return feed(visitor, input, true, parserdoc, parsews, itemdoc, itemws, state, F);
}
