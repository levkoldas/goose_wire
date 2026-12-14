namespace goose_wire_source;
import std;
import model;
import error;
import workspace;
import tape;
import descriptor;
import json_format;
import cbor_stream;
import msgpack_stream;
import postcard_stream;

// Design §§8,18: a bounded FIFO, O(bytes + polls) work and O(1) metadata.
// Poll writes only into the offered mutable chunk; no borrowed transport span,
// runtime function, or grow-shrink slice survives a callback.
enum PollStatus { Data, WouldBlock, End, Error }
struct SourcePoll { count: u64, status: PollStatus }
enum Status { NeedInput, ValueComplete, Error }
struct FeedResult { consumed: u64, status: Status }
root struct SourceLease<S> {
    state: S&,
    identity: u64 = goose_wire_model::issue_identity(),
    epoch: u64 = 0,
    active: bool = true,
    buffer: u8[4096] = [0; 4096],
    position: i64 = 0,
    length: i64 = 0,
    ended: bool = false,
    polling: bool = false,
    failed: bool = false,
    fetched_bytes: u64 = 0,
    consumed_bytes: u64 = 0,
    committed_root_end: u64 = 0,
    reader_identity: u64 = 0,
    billing_workspace: u64 = 0,
    billing_generation: u64 = 0,
    billed_bytes: u64 = 0,
    // Inline storage remains physically retained even after release/discard.
    retained_bytes: u64 = 4096,
    peak_retained_bytes: u64 = 4096,
    count_known: bool = false,
    remaining_messages: u64 = 0
}
root struct PullState {
    identity: u64 = goose_wire_model::issue_identity(),
    generation: u64 = 0,
    state: goose_wire_model::State = goose_wire_model::State.Ready,
    workspace_id: u64 = 0,
    workspace_generation: u64 = 0,
    options_id: u64 = 0,
    limits: goose_wire_model::Limits = goose_wire_model::Limits {},
    name_profile: goose_wire_model::DynamicNameProfile = goose_wire_model::DynamicNameProfile.HostSecret,
    name_binding: u64 = 0,
    owner_id: u64 = 0,
    owner_epoch: u64 = 0,
    source_id: u64 = 0,
    source_epoch: u64 = 0,
    start: u64 = 0,
    consumed: u64 = 0,
    committed_root_end: u64 = 0,
    exact: bool = true,
    callback_done: bool = false,
    saved: goose_wire_workspace::Mark = goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 }
}
// Begin the native Postcard parser explicitly with this immutable descriptor
// graph, then retain this root wrapper throughout the pull operation. A counted
// source (or a transport frame exposed as count=1) is mandatory, including unit.
root struct PostcardInput {
    parser: goose_wire_postcard_stream::Parser&,
    graph: goose_wire_descriptor::DescriptorGraph&
}
fn normalize(result: goose_wire_json::FeedResult) -> FeedResult {
    return FeedResult { result.consumed, if result.status == goose_wire_json::Status.NeedInput { Status.NeedInput }
        else if result.status == goose_wire_json::Status.ValueComplete { Status.ValueComplete } else { Status.Error } };
}
fn normalize(result: goose_wire_cbor_stream::FeedResult) -> FeedResult {
    return FeedResult { result.consumed, if result.status == goose_wire_cbor_stream::Status.NeedInput { Status.NeedInput }
        else if result.status == goose_wire_cbor_stream::Status.ValueComplete { Status.ValueComplete } else { Status.Error } };
}
fn normalize(result: goose_wire_msgpack_stream::FeedResult) -> FeedResult {
    return FeedResult { result.consumed, if result.status == goose_wire_msgpack_stream::Status.NeedInput { Status.NeedInput }
        else if result.status == goose_wire_msgpack_stream::Status.ValueComplete { Status.ValueComplete } else { Status.Error } };
}
fn normalize(result: goose_wire_postcard_stream::FeedResult) -> FeedResult {
    return FeedResult { result.consumed, if result.status == goose_wire_postcard_stream::Status.NeedInput { Status.NeedInput }
        else if result.status == goose_wire_postcard_stream::Status.ValueComplete { Status.ValueComplete } else { Status.Error } };
}
fn feed(p: goose_wire_json::Parser&, bytes: const u8[:], final: bool, doc: goose_wire_tape::DocumentOwner&,
        ws: goose_wire_workspace::DecodeWorkspace&) -> FeedResult { return normalize(goose_wire_json::feed(p, bytes, final, doc, ws)); }
fn feed(p: goose_wire_cbor_stream::Parser&, bytes: const u8[:], final: bool, doc: goose_wire_tape::DocumentOwner&,
        ws: goose_wire_workspace::DecodeWorkspace&) -> FeedResult { return normalize(goose_wire_cbor_stream::feed(p, bytes, final, doc, ws)); }
fn feed(p: goose_wire_msgpack_stream::Parser&, bytes: const u8[:], final: bool, doc: goose_wire_tape::DocumentOwner&,
        ws: goose_wire_workspace::DecodeWorkspace&) -> FeedResult { return normalize(goose_wire_msgpack_stream::feed(p, bytes, final, doc, ws)); }
fn feed(p: PostcardInput&, bytes: const u8[:], final: bool, doc: goose_wire_tape::DocumentOwner&,
        ws: goose_wire_workspace::DecodeWorkspace&) -> FeedResult { return normalize(goose_wire_postcard_stream::feed(p.parser, bytes, final, p.graph, doc, ws)); }
fn exact(p: goose_wire_json::Parser&) -> bool { return p.exact; }
fn exact(p: goose_wire_cbor_stream::Parser&) -> bool { return p.exact; }
fn exact(p: goose_wire_msgpack_stream::Parser&) -> bool { return p.exact; }
fn exact(p: PostcardInput&) -> bool { return p.parser.exact; }
fn offset(p: goose_wire_json::Parser&) -> u64 { return p.offset; }
fn offset(p: goose_wire_cbor_stream::Parser&) -> u64 { return p.offset; }
fn offset(p: goose_wire_msgpack_stream::Parser&) -> u64 { return p.offset; }
fn offset(p: PostcardInput&) -> u64 { return p.parser.offset; }
fn root_end(p: goose_wire_json::Parser&) -> u64 { return p.root_end; }
fn root_end(p: goose_wire_cbor_stream::Parser&) -> u64 { return p.root_end; }
fn root_end(p: goose_wire_msgpack_stream::Parser&) -> u64 { return p.offset; }
fn root_end(p: PostcardInput&) -> u64 { return p.parser.root_end; }
fn counted(p: goose_wire_json::Parser&) -> bool { return false; }
fn counted(p: goose_wire_cbor_stream::Parser&) -> bool { return false; }
fn counted(p: goose_wire_msgpack_stream::Parser&) -> bool { return false; }
fn counted(p: PostcardInput&) -> bool { return true; }

// Set once at the transport boundary, not once per decoder invocation. Zero
// byte Postcard messages consume this count, never inferred EOF messages.
fn set_message_count<S>(source: SourceLease<S>&, count: u64) -> bool {
    if !source.active || source.reader_identity != 0 || source.fetched_bytes != 0 || source.count_known { return false; }
    source.count_known = true;
    source.remaining_messages = count;
    return true;
}
fn release<S>(source: SourceLease<S>&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if source.polling || source.reader_identity != 0 || source.position != source.length ||
       (source.billed_bytes != 0 && source.billing_workspace != ws.identity) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, source.consumed_bytes, "release requires a detached, consumed source; use discard to abandon unread bytes");
    }
    if source.billed_bytes != 0 && source.billing_workspace == ws.identity && source.billing_generation == ws.generation {
        if !goose_wire_workspace::release_result(ws, source.billed_bytes, source.consumed_bytes) { return false; }
    }
    source.billed_bytes = 0;
    return true;
}
// Explicitly abandon unread data and permanently retire the lease. Construct a
// new lease to replace transport state; End never reopens on reset of a reader.
fn discard<S>(source: SourceLease<S>&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if source.polling || source.reader_identity != 0 ||
       (source.billed_bytes != 0 && source.billing_workspace != ws.identity) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, source.consumed_bytes, "discard requires a detached source and its billing workspace");
    }
    source.position = source.length;
    if !release(source, ws) { return false; }
    source.active = false;
    source.position = 0;
    source.length = 0;
    if source.epoch != 0xFFFFFFFFFFFFFFFF { source.epoch++; }
    return true;
}
fn bind<P, S>(reader: PullState&, p: P&, source: SourceLease<S>&,
              doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if reader.state != goose_wire_model::State.Ready || reader.identity == 0 || !source.active || source.identity == 0 ||
       source.failed || source.polling || source.reader_identity != 0 || doc.published || doc.storage != goose_wire_tape::Storage.Result ||
       ws.state != goose_wire_model::State.Active || offset(p) != 0 ||
       doc.billing_workspace != ws.identity || doc.billing_generation != ws.generation ||
       (source.billed_bytes != 0 && source.billing_workspace != ws.identity) ||
       (counted(p) && (!source.count_known || source.remaining_messages == 0)) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, source.consumed_bytes, "pull requires a begun parser, live lease and explicit Postcard message count");
    }
    if !goose_wire_tape::bind_source(doc, source.identity, source.epoch, source.consumed_bytes, ws) { return false; }
    // Reserve the entire bounded buffer before parsing or polling, including
    // decode_next operations that consume only a previously fetched suffix.
    // Result billing survives native parser scratch rollback.
    if source.billing_workspace != ws.identity || source.billing_generation != ws.generation { source.billed_bytes = 0; }
    if source.billed_bytes == 0 {
        if !goose_wire_workspace::reserve_result(ws, 4096, source.consumed_bytes) { return false; }
        source.billing_workspace = ws.identity;
        source.billing_generation = ws.generation;
        source.billed_bytes = 4096;
    }
    reader.workspace_id = ws.identity;
    reader.workspace_generation = ws.generation;
    reader.options_id = ws.options_id;
    reader.limits = ws.limits;
    reader.name_profile = ws.name_profile;
    reader.name_binding = ws.name_binding;
    reader.owner_id = doc.identity;
    reader.owner_epoch = doc.epoch;
    reader.source_id = source.identity;
    reader.source_epoch = source.epoch;
    reader.start = source.consumed_bytes;
    reader.exact = exact(p);
    reader.saved = goose_wire_workspace::mark(ws);
    reader.state = goose_wire_model::State.Active;
    source.reader_identity = reader.identity;
    return true;
}
fn matches<S>(reader: PullState&, source: SourceLease<S>&, doc: goose_wire_tape::DocumentOwner&,
              ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    // Failure cleanup resets the builder and clears its provenance. Only that
    // terminal state accepts cleared fields; live/completed documents retain
    // the actual transport lease snapshot, never the document's owner ID.
    let cleared = source.failed &&
        (reader.state == goose_wire_model::State.Failed || reader.state == goose_wire_model::State.Cancelled);
    return reader.workspace_id == ws.identity && reader.workspace_generation == ws.generation &&
        reader.options_id == ws.options_id && reader.limits == ws.limits &&
        reader.name_profile == ws.name_profile && reader.name_binding == ws.name_binding && reader.owner_id == doc.identity &&
        reader.owner_epoch == doc.epoch && reader.source_id == source.identity && reader.source_epoch == source.epoch &&
        doc.source_identity == (if cleared { 0 } else { reader.source_id }) &&
        doc.source_epoch == (if cleared { 0 } else { reader.source_epoch }) &&
        doc.source_base == (if cleared { 0 } else { reader.start }) &&
        source.active && !source.polling && source.reader_identity == reader.identity;
}
// Transport errors must capture native structural context before the outer
// failure path releases frames and resets the document's owned key bytes.
fn transport_error(p: goose_wire_json::Parser&, doc: goose_wire_tape::DocumentOwner&,
                   ws: goose_wire_workspace::DecodeWorkspace&, at: u64) {
    goose_wire_json::fail(p, doc, ws, goose_wire_error::Category.IO, "source error after consumed prefix");
    ws.error.offset = at;
}
fn transport_error(p: goose_wire_cbor_stream::Parser&, doc: goose_wire_tape::DocumentOwner&,
                   ws: goose_wire_workspace::DecodeWorkspace&, at: u64) {
    goose_wire_cbor_stream::fail(p, doc, ws, goose_wire_error::Category.IO, at, "source error after consumed prefix");
}
fn transport_error(p: goose_wire_msgpack_stream::Parser&, doc: goose_wire_tape::DocumentOwner&,
                   ws: goose_wire_workspace::DecodeWorkspace&, at: u64) {
    goose_wire_msgpack_stream::fail(p, doc, ws, goose_wire_error::Category.IO, at, "source error after consumed prefix");
}
fn transport_error(p: PostcardInput&, doc: goose_wire_tape::DocumentOwner&,
                   ws: goose_wire_workspace::DecodeWorkspace&, at: u64) {
    goose_wire_postcard_stream::fail(p.parser, p.graph, doc, ws, goose_wire_error::Category.IO, at, "source error after consumed prefix");
}
// The native parsers have already unwound their own failures. Restoring this
// outer mark is also the cancellation/transport failure path, with owned error
// detail captured first. Result storage is explicitly reset, not hidden scratch.
fn failed<S>(reader: PullState&, source: SourceLease<S>&, doc: goose_wire_tape::DocumentOwner&,
             ws: goose_wire_workspace::DecodeWorkspace&) -> Status {
    doc.published = false;
    if !goose_wire_workspace::restore(ws, reader.saved) { reader.state = ws.state; return Status.Error; }
    if !goose_wire_tape::reset(doc, ws) { reader.state = ws.state; return Status.Error; }
    reader.owner_epoch = doc.epoch;
    reader.state = ws.state;
    source.failed = true;
    return Status.Error;
}
fn poll_active<P, S, F>(reader: PullState&, p: P&, source: SourceLease<S>&,
                doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, max_feed: u64 = 0) -> Status {
    if !matches(reader, source, doc, ws) || exact(p) != reader.exact || offset(p) != reader.consumed {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, reader.start + reader.consumed, "pull source, parser, owner or options changed");
        return Status.Error;
    }
    if reader.state == goose_wire_model::State.Complete { return Status.ValueComplete; }
    if reader.state == goose_wire_model::State.Failed || reader.state == goose_wire_model::State.Cancelled { return Status.Error; }
    if reader.state != goose_wire_model::State.Active && reader.state != goose_wire_model::State.Suspended {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, reader.start + reader.consumed, "pull is not active");
        return Status.Error;
    }
    var polled = false;
    loop {
        let available = (source.length - source.position) as u64;
        let count = if max_feed == 0 { available } else { min(available, max_feed) };
        let stop = source.position + count as i64;
        let offered = source.buffer[source.position..stop];
        let result = feed(p, offered, source.ended && stop == source.length, doc, ws);
        if result.consumed > offered.len as u64 {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, reader.start + reader.consumed, "parser consumed beyond offered source bytes");
            return failed(reader, source, doc, ws);
        }
        source.position += result.consumed as i64;
        source.consumed_bytes += result.consumed;
        reader.consumed += result.consumed;
        if result.status == Status.Error {
            if goose_wire_model::within(reader.start, ws.error.offset, 0xFFFFFFFFFFFFFFFF) { ws.error.offset += reader.start; }
            return failed(reader, source, doc, ws);
        }
        if result.status == Status.ValueComplete {
            reader.owner_epoch = doc.epoch;
            reader.committed_root_end = reader.start + root_end(p);
            source.committed_root_end = reader.committed_root_end;
            if counted(p) { source.remaining_messages--; }
            reader.state = goose_wire_model::State.Complete;
            return Status.ValueComplete;
        }
        if max_feed != 0 && result.consumed != 0 {
            reader.state = goose_wire_model::State.Suspended;
            return Status.NeedInput;
        }
        if source.position != source.length || source.ended {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, source.consumed_bytes, "parser made no progress or requested input after final");
            return failed(reader, source, doc, ws);
        }
        if max_feed != 0 && polled {
            reader.state = goose_wire_model::State.Suspended;
            return Status.NeedInput;
        }
        if !goose_wire_model::within(source.fetched_bytes, 4096, 0xFFFFFFFFFFFFFFFF) ||
           !goose_wire_workspace::work(ws, 1, source.consumed_bytes) ||
           !goose_wire_workspace::test_failure(ws, goose_wire_model::TestFailurePoint.SourcePoll, source.consumed_bytes) {
            if ws.error.category == goose_wire_error::Category.None {
                goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, source.consumed_bytes, "fetched byte counter exhausted");
            }
            return failed(reader, source, doc, ws);
        }
        source.position = 0;
        source.length = 0;
        source.polling = true;
        let incoming = F(source.state, source.buffer[..]);
        source.polling = false;
        polled = true;
        if incoming.count > 4096 || (incoming.status != PollStatus.Data && incoming.count != 0) ||
           (incoming.status == PollStatus.Data && incoming.count == 0) {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, source.consumed_bytes, "invalid source count or no-progress Data");
            return failed(reader, source, doc, ws);
        }
        if incoming.status == PollStatus.Data {
            source.length = incoming.count as i64;
            source.fetched_bytes += incoming.count;
        }
        if ws.error.category != goose_wire_error::Category.None { return failed(reader, source, doc, ws); }
        if incoming.status == PollStatus.Error {
            transport_error(p, doc, ws, source.consumed_bytes);
            return failed(reader, source, doc, ws);
        }
        if incoming.status == PollStatus.End { source.ended = true; }
        if incoming.status == PollStatus.WouldBlock { reader.state = goose_wire_model::State.Suspended; return Status.NeedInput; }
    }
}
// Terminalize native continuations after the outer failure mark has reclaimed
// scratch. This is bookkeeping only; all syntax still passes through feed.
fn terminal(p: goose_wire_json::Parser&, ws: goose_wire_workspace::DecodeWorkspace&) { p.validation.valid = false; }
fn terminal(p: goose_wire_cbor_stream::Parser&, ws: goose_wire_workspace::DecodeWorkspace&) {
    p.state = ws.state;
    p.checkpoint = false;
}
fn terminal(p: goose_wire_msgpack_stream::Parser&, ws: goose_wire_workspace::DecodeWorkspace&) { p.state = ws.state; }
fn terminal(p: PostcardInput&, ws: goose_wire_workspace::DecodeWorkspace&) {
    p.parser.state = ws.state;
    p.parser.checkpoint = false;
}
fn poll_bounded<P, S, F>(reader: PullState&, p: P&, source: SourceLease<S>&,
                doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, max_feed: u64) -> Status {
    let result = poll_active(reader, p, source, doc, ws, max_feed, F);
    if result == Status.Error && matches(reader, source, doc, ws) &&
       (reader.state == goose_wire_model::State.Failed || reader.state == goose_wire_model::State.Cancelled) {
        terminal(p, ws);
    }
    return result;
}
fn poll<P, S, F>(reader: PullState&, p: P&, source: SourceLease<S>&,
                doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> Status {
    return poll_bounded(reader, p, source, doc, ws, 0, F);
}
// A cooperative parser step: NeedInput can mean either transport suspension or
// a positive-consumption yield. Preserve unread FIFO bytes, feed at most
// max_feed bytes, and invoke the transport callback at most once per call.
// Consumers inspect only their own native event cursors between these steps;
// unfinished document tokens are never published as ValueRef values.
fn poll_step<P, S, F>(reader: PullState&, p: P&, source: SourceLease<S>&,
                doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, max_feed: u64) -> Status {
    if max_feed == 0 {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, source.consumed_bytes, "pull step requires a positive feed bound");
        return Status.Error;
    }
    return poll_bounded(reader, p, source, doc, ws, max_feed, F);
}
fn cancel<P, S>(reader: PullState&, p: P&, source: SourceLease<S>&, doc: goose_wire_tape::DocumentOwner&,
             ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !matches(reader, source, doc, ws) || exact(p) != reader.exact || offset(p) != reader.consumed ||
       (reader.state != goose_wire_model::State.Active && reader.state != goose_wire_model::State.Suspended) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, reader.start + reader.consumed, "cannot cancel unrelated or terminal pull");
    }
    goose_wire_workspace::fail(ws, goose_wire_error::Category.Cancelled, source.consumed_bytes, "pull source cancelled");
    failed(reader, source, doc, ws);
    terminal(p, ws);
    return false;
}
// Detach only a terminal operation. Unread fetched bytes and permanent End stay
// in the lease for decode_next. A failed/cancelled transport needs discard.
fn reset<S>(reader: PullState&, source: SourceLease<S>&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if source.reader_identity != reader.identity || reader.source_id != source.identity || source.polling ||
       reader.workspace_id != ws.identity || reader.workspace_generation != ws.generation ||
       (reader.state != goose_wire_model::State.Complete && reader.state != goose_wire_model::State.Failed && reader.state != goose_wire_model::State.Cancelled) ||
       reader.generation == 0xFFFFFFFFFFFFFFFF {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, source.consumed_bytes, "reset requires a terminal pull with matching source");
    }
    source.reader_identity = 0;
    reader.generation++;
    reader.state = goose_wire_model::State.Ready;
    reader.workspace_id = 0;
    reader.workspace_generation = 0;
    reader.options_id = 0;
    reader.limits = goose_wire_model::Limits {};
    reader.name_profile = goose_wire_model::DynamicNameProfile.HostSecret;
    reader.name_binding = 0;
    reader.owner_id = 0;
    reader.owner_epoch = 0;
    reader.source_id = 0;
    reader.source_epoch = 0;
    reader.start = 0;
    reader.consumed = 0;
    reader.committed_root_end = 0;
    reader.exact = true;
    reader.callback_done = false;
    reader.saved = goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 };
    return true;
}
// Callback-scoped complete-root conversion. C runs at most once, never on a
// partial application value, and shares the native decoder's resource ledger.
fn visit<P, S, F, V, C>(reader: PullState&, p: P&, source: SourceLease<S>&,
                      doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, state: V&) -> Status {
    let result = poll(reader, p, source, doc, ws, F);
    if result != Status.ValueComplete || reader.callback_done { return result; }
    reader.callback_done = true;
    if !goose_wire_workspace::test_failure(ws, goose_wire_model::TestFailurePoint.Conversion, source.consumed_bytes) ||
       !goose_wire_workspace::work(ws, 1, source.consumed_bytes) { return failed(reader, source, doc, ws); }
    if !C(state, goose_wire_tape::root(doc), ws) || ws.error.category != goose_wire_error::Category.None {
        if ws.error.category == goose_wire_error::Category.None {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, source.consumed_bytes, "source decode callback failed");
        }
        return failed(reader, source, doc, ws);
    }
    if !goose_wire_workspace::restore(ws, reader.saved) { return failed(reader, source, doc, ws); }
    return Status.ValueComplete;
}
