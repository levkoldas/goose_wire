namespace goose_wire_binary_items;
import std;
import model;
import error;
import workspace;
import tape;
import descriptor;
import cbor_stream;
import cbor_keys;
import msgpack;
import msgpack_stream;
import postcard_stream;
import json_items;
import source;

enum Status { NeedInput, ValueComplete, Error }
struct FeedResult { consumed: u64, status: Status, count: u64 }
// The parser, both documents and both workspaces remain independent caller
// roots. No input slice or callback state survives a feed. As for JSON, count
// is the number of invocations, including a callback that rejected its item.
root struct Visitor<P> {
    parser: P&,
    descriptor: goose_wire_descriptor::DescriptorGraph? = null,
    state: goose_wire_model::State = goose_wire_model::State.Ready,
    owner: u64 = 0, epoch: u64 = 0, workspace: u64 = 0, generation: u64 = 0,
    exact: bool = true, profile: u64 = 0, item_profile: u64 = 0,
    item_owner: u64 = 0, item_epoch: u64 = 0,
    item_workspace: u64 = 0, item_generation: u64 = 0,
    count: u64 = 0
}
fn bind<P>(visitor: Visitor<P>&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) {
    visitor.owner = doc.identity;
    visitor.epoch = doc.epoch;
    visitor.workspace = ws.identity;
    visitor.generation = ws.generation;
    visitor.exact = visitor.parser.exact;
    visitor.profile = doc.profile;
    visitor.item_profile = doc.profile;
    visitor.state = goose_wire_model::State.Active;
}
fn begin(visitor: Visitor<goose_wire_cbor_stream::Parser>&, doc: goose_wire_tape::DocumentOwner&,
         ws: goose_wire_workspace::DecodeWorkspace&, exact: bool = true) -> bool {
    if visitor.state != goose_wire_model::State.Ready { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "CBOR item visitor is not ready"); }
    if !goose_wire_cbor_stream::begin(visitor.parser, doc, ws, exact) { return false; }
    bind(visitor, doc, ws);
    return true;
}
fn begin(visitor: Visitor<goose_wire_msgpack_stream::Parser>&, doc: goose_wire_tape::DocumentOwner&,
         ws: goose_wire_workspace::DecodeWorkspace&, exact: bool = true, options: goose_wire_msgpack::Options = goose_wire_msgpack::Options {}) -> bool {
    if visitor.state != goose_wire_model::State.Ready { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "MessagePack item visitor is not ready"); }
    if !goose_wire_msgpack_stream::begin(visitor.parser, doc, ws, exact, options) { return false; }
    bind(visitor, doc, ws);
    return true;
}
fn begin(visitor: Visitor<goose_wire_postcard_stream::Parser>&, graph: goose_wire_descriptor::DescriptorGraph&, type_id: u32,
         doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, exact: bool = true) -> bool {
    if visitor.state != goose_wire_model::State.Ready { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "Postcard item visitor is not ready"); }
    if !goose_wire_postcard_stream::begin(visitor.parser, graph, type_id, doc, ws, exact) { return false; }
    let root = graph.types[type_id];
    if root.kind != goose_wire_model::SEQUENCE || root.edge_count != 1 {
        return goose_wire_postcard_stream::fail(visitor.parser, graph, doc, ws, goose_wire_error::Category.TypeMismatch, 0, "Postcard item visitor requires a sequence descriptor");
    }
    bind(visitor, doc, ws);
    visitor.descriptor .= graph;
    visitor.item_profile = graph.edges[root.edge_start];
    return true;
}
// A completed wire subtree must pass the same structural key comparison as
// a full document before it is published or reclaimed by an event consumer.
fn validate_binary(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, root: u32) -> bool {
    // Native scalar decoding and tape publication check the payload. No map
    // can be nested inside a scalar, so it needs no key index or hashing.
    if !goose_wire_model::compound(doc.tokens[root].kind) { return true; }
    let saved = goose_wire_workspace::mark(ws);
    var valid = false;
    if doc.format == goose_wire_model::Format.CBOR {
        var keys = goose_wire_cbor_keys::SemanticKeyView {};
        valid = goose_wire_cbor_keys::build(keys, doc, ws, root);
    } else {
        valid = goose_wire_msgpack::semantic_keys(doc, ws, false, root);
    }
    if !goose_wire_workspace::restore(ws, saved) { return false; }
    if !valid {
        let index = if ws.error.has_token { ws.error.token } else { root };
        ws.error.offset = doc.source_base + doc.spans[index].start;
        // A reused builder slot is not a stable index into the input stream.
        ws.error.has_token = false;
    }
    return valid;
}
fn matches<P>(visitor: Visitor<P>&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return visitor.state != goose_wire_model::State.Ready && visitor.owner == doc.identity && visitor.epoch == doc.epoch &&
        visitor.workspace == ws.identity && visitor.generation == ws.generation && visitor.profile == doc.profile &&
        visitor.parser.options_id == ws.options_id && visitor.parser.limits == ws.limits && visitor.exact == visitor.parser.exact;
}
fn failed<P>(visitor: Visitor<P>&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
             consumed: u64) -> FeedResult {
    visitor.state = ws.state;
    visitor.parser.state = ws.state;
    const if !same<P, goose_wire_msgpack_stream::Parser> {
        // An abandoned item must not leave a live checkpoint for parser reset.
        visitor.parser.checkpoint = false;
    }
    if !goose_wire_workspace::restore(ws, visitor.parser.saved) {
        return FeedResult { consumed, Status.Error, visitor.count };
    }
    if !goose_wire_tape::truncate(doc, ws, 0, 0, 0) {
        return FeedResult { consumed, Status.Error, visitor.count };
    }
    return FeedResult { consumed, Status.Error, visitor.count };
}
fn cancel<P>(visitor: Visitor<P>&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !matches(visitor, doc, ws) || (visitor.state != goose_wire_model::State.Active && visitor.state != goose_wire_model::State.Suspended) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, visitor.parser.offset, "invalid binary item cancellation");
    }
    goose_wire_workspace::fail(ws, goose_wire_error::Category.Cancelled, visitor.parser.offset, "binary item visit cancelled");
    failed(visitor, doc, ws, 0);
    return false;
}
fn drive<P, S, F, Step>(visitor: Visitor<P>&, input: const u8[:], final: bool,
                        doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
                        itemdoc: goose_wire_tape::DocumentOwner&, itemws: goose_wire_workspace::DecodeWorkspace&, state: S&) -> FeedResult {
    if !matches(visitor, doc, ws) || !goose_wire_json_items::valid_scope(visitor, doc, ws, itemdoc, itemws) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, visitor.parser.offset, "stale binary item continuation");
        return FeedResult { 0, Status.Error, visitor.count };
    }
    if visitor.state == goose_wire_model::State.Complete { return FeedResult { 0, Status.ValueComplete, visitor.count }; }
    if visitor.state == goose_wire_model::State.Failed || visitor.state == goose_wire_model::State.Cancelled {
        return FeedResult { 0, Status.Error, visitor.count };
    }
    if !goose_wire_json_items::bind_scope(visitor, itemdoc, itemws) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, visitor.parser.offset, "item scope requires ready independent owners");
        return failed(visitor, doc, ws, 0);
    }
    var at: u64 = 0;
    loop {
        let result = Step(visitor.parser, input[(at as i64)..], final, doc, ws);
        at += result.consumed;
        if !result.item_ready {
            let status = goose_wire_source::normalize(result).status;
            if status == goose_wire_source::Status.Error { return failed(visitor, doc, ws, at); }
            visitor.state = ws.state;
            if status == goose_wire_source::Status.NeedInput { return FeedResult { at, Status.NeedInput, visitor.count }; }
            if !goose_wire_tape::truncate(doc, ws, 0, 0, 0) { return failed(visitor, doc, ws, at); }
            return FeedResult { at, Status.ValueComplete, visitor.count };
        }
        if doc.domain == goose_wire_model::Domain.Wire && !validate_binary(doc, ws, 1) {
            if ws.error.path.len < 128 { ws.error.path.push(goose_wire_error::Segment { goose_wire_error::SegmentKind.Index }); }
            var index = ws.error.path.len - 1;
            while index > 0 { ws.error.path[index] = ws.error.path[index - 1]; index--; }
            ws.error.path[0] = goose_wire_error::Segment { goose_wire_error::SegmentKind.Index, visitor.count };
            return failed(visitor, doc, ws, at);
        }
        let ordinal = visitor.count;
        if !goose_wire_json_items::deliver_item(visitor, doc, ws, itemdoc, itemws, visitor.item_profile, state, F) {
            if ws.error.path.len == 0 { ws.error.path.push(goose_wire_error::Segment { goose_wire_error::SegmentKind.Index, ordinal }); }
            return failed(visitor, doc, ws, at);
        }
    }
}
fn feed<P, S, F>(visitor: Visitor<P>&, input: const u8[:], final: bool,
                 doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
                 itemdoc: goose_wire_tape::DocumentOwner&, itemws: goose_wire_workspace::DecodeWorkspace&, state: S&) -> FeedResult {
    const if same<P, goose_wire_cbor_stream::Parser> {
        fn step(p: goose_wire_cbor_stream::Parser&, bytes: const u8[:], end: bool, owner: goose_wire_tape::DocumentOwner&,
                workspace: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_cbor_stream::FeedResult {
            return goose_wire_cbor_stream::feed_until(p, bytes, end, owner, workspace, true);
        }
        return drive(visitor, input, final, doc, ws, itemdoc, itemws, state, F, step);
    } else {
        fn step(p: goose_wire_msgpack_stream::Parser&, bytes: const u8[:], end: bool, owner: goose_wire_tape::DocumentOwner&,
                workspace: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_msgpack_stream::FeedResult {
            return goose_wire_msgpack_stream::feed_until(p, bytes, end, owner, workspace, true);
        }
        return drive(visitor, input, final, doc, ws, itemdoc, itemws, state, F, step);
    }
}
fn feed<S, F>(visitor: Visitor<goose_wire_postcard_stream::Parser>&, input: const u8[:], final: bool,
              graph: goose_wire_descriptor::DescriptorGraph&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
              itemdoc: goose_wire_tape::DocumentOwner&, itemws: goose_wire_workspace::DecodeWorkspace&, state: S&) -> FeedResult {
    if visitor.descriptor .!= graph {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, visitor.parser.offset, "Postcard item descriptor changed");
        return FeedResult { 0, Status.Error, visitor.count };
    }
    fn step(p: goose_wire_postcard_stream::Parser&, bytes: const u8[:], end: bool, owner: goose_wire_tape::DocumentOwner&,
            workspace: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_postcard_stream::FeedResult {
        return goose_wire_postcard_stream::feed_until(p, bytes, end, graph, owner, workspace, true);
    }
    return drive(visitor, input, final, doc, ws, itemdoc, itemws, state, F, step);
}
