namespace goose_wire_msgpack_stream;
import std;
import model;
import error;
import workspace;
import tape;
import unicode;
import msgpack;

// Headers retain only their accumulator; payload bytes are copied directly into
// the caller-owned tape. No offered chunk survives feed. Key normalization runs
// once after the root boundary, using the synchronous semantic equality policy.
enum Status { NeedInput, ValueComplete, Error }
struct FeedResult { consumed: u64, status: Status, item_ready: bool = false }
enum Phase { Marker, Scalar, Length, Extension, Payload, RootEnd }
struct Parser {
    state: goose_wire_model::State = goose_wire_model::State.Ready,
    phase: Phase = Phase.Marker,
    generation: u64 = 0,
    epoch: u64 = 0,
    options_id: u64 = 0,
    workspace_id: u64 = 0,
    owner_id: u64 = 0,
    limits: goose_wire_model::Limits = goose_wire_model::Limits {},
    exact: bool = true,
    event_source: u64 = 0,
    offset: u64 = 0,
    start: u64 = 0,
    payload_start: u64 = 0,
    width: u32 = 0,
    remaining: u32 = 0,
    bits: u64 = 0,
    length: u64 = 0,
    copied: u64 = 0,
    token: goose_wire_model::Token = goose_wire_model::Token { 0 },
    saved: goose_wire_workspace::Mark = goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 }
}
fn identity(options: goose_wire_msgpack::Options) -> u64 { return if options.named_structs { 1 } else { 2 }; }
fn fail(parser: Parser&, owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
        category: goose_wire_error::Category, offset: u64, detail: const u8[:]) -> bool {
    goose_wire_msgpack::fail(ws, category, offset, detail);
    if parser.owner_id == owner.identity && parser.workspace_id == ws.identity &&
       parser.generation == ws.generation && parser.epoch == owner.epoch { goose_wire_msgpack::attach_path(owner, ws); }
    parser.state = ws.state;
    return false;
}
fn close_frames(parser: Parser&, owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    while ws.frames.len > parser.saved.frames {
        let top = ws.frames.len - 1;
        if ws.frames[top].count != 0 {
            if ws.frames[top].kind == goose_wire_model::MAP && ws.frames[top].count % 2 != 0 {
                ws.frames[top].state = 1;
            }
            parser.phase = Phase.Marker;
            return true;
        }
        if !goose_wire_workspace::work(ws, 1, parser.offset) { return false; }
        owner.tokens[ws.frames[top].token].next = owner.tokens.len as u32;
        if !goose_wire_tape::close_span(owner, ws, ws.frames[top].token, parser.offset) { return false; }
        ws.frames.resize(top, goose_wire_workspace::Frame {});
        ws.accounting.scratch_bytes -= 30;
    }
    parser.phase = Phase.RootEnd;
    return true;
}
fn complete_token(parser: Parser&, owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if goose_wire_msgpack::signed_kind(parser.token.kind) && parser.token.a >> 63 != 0 {
        parser.token.b = 0xFFFFFFFFFFFFFFFF;
    }
    let container = goose_wire_model::compound(parser.token.kind);
    if container {
        let limit = if parser.token.kind == goose_wire_model::MAP { ws.limits.members } else { ws.limits.elements };
        if parser.length > limit {
            return fail(parser, owner, ws, goose_wire_error::Category.LimitExceeded, parser.start, "container count limit exceeded");
        }
        parser.token.c = parser.length;
        let children = parser.length * (if parser.token.kind == goose_wire_model::MAP { 2 } else { 1 });
        if !goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame {
                kind: parser.token.kind, token: owner.tokens.len as u32, count: children,
                mark: children }, parser.start) { return false; }
    }
    parser.token.next = owner.tokens.len as u32 + 1;
    if !goose_wire_tape::append_span(owner, ws, parser.token, parser.start, parser.offset) { return false; }
    return close_frames(parser, owner, ws);
}
fn complete_payload(parser: Parser&, owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let bytes = owner.bytes[(parser.token.a as i64)..((parser.token.a + parser.length) as i64)];
    if parser.token.kind == goose_wire_model::TEXT {
        if !goose_wire_unicode::validate_text(bytes, ws, parser.payload_start) { return false; }
    }
    if parser.token.kind == goose_wire_model::EXTENSION && parser.token.flags == 255 {
        if !goose_wire_workspace::work(ws, parser.length, parser.payload_start) { return false; }
        let value, valid = goose_wire_msgpack::timestamp(bytes, ws, parser.payload_start);
        if !valid { return false; }
    }
    parser.token.b = parser.length;
    return complete_token(parser, owner, ws);
}
fn payload(parser: Parser&, owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if parser.token.kind == goose_wire_model::EXTENSION && parser.token.flags == 255 &&
       parser.length != 4 && parser.length != 8 && parser.length != 12 {
        return fail(parser, owner, ws, goose_wire_error::Category.InvalidLength, parser.start,
            "timestamp requires 4, 8, or 12 payload bytes");
    }
    parser.payload_start = parser.offset;
    parser.token.a = owner.bytes.len as u64;
    parser.copied = 0;
    parser.phase = Phase.Payload;
    if parser.length == 0 { return complete_payload(parser, owner, ws); }
    return true;
}
fn body(parser: Parser&, owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if goose_wire_model::compound(parser.token.kind) { return complete_token(parser, owner, ws); }
    if parser.length > ws.limits.string_bytes ||
       !goose_wire_model::within(ws.accounting.result_bytes, parser.length, ws.limits.result_bytes) {
        return fail(parser, owner, ws, goose_wire_error::Category.LimitExceeded, parser.start, "payload byte limit exceeded");
    }
    if parser.token.kind == goose_wire_model::EXTENSION { parser.phase = Phase.Extension; return true; }
    return payload(parser, owner, ws);
}
fn marker(parser: Parser&, byte: u8, owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    parser.token = goose_wire_model::Token { kind: goose_wire_model::NULL };
    parser.length = 0;
    parser.width = 0;
    parser.bits = 0;
    if byte <= 0x7F { parser.token.kind = goose_wire_model::U8; parser.token.a = byte as u64; }
    else if byte >= 0xE0 { parser.token.kind = goose_wire_model::I8; parser.token.a = (byte as u64) | 0xFFFFFFFFFFFFFF00; }
    else if byte >= 0x80 && byte <= 0x9F {
        parser.token.kind = if byte < 0x90 { goose_wire_model::MAP } else { goose_wire_model::SEQUENCE };
        parser.length = (byte & 15) as u64;
        return body(parser, owner, ws);
    } else if byte >= 0xA0 && byte <= 0xBF {
        parser.token.kind = goose_wire_model::TEXT; parser.length = (byte & 31) as u64;
        return body(parser, owner, ws);
    } else if byte == 0xC1 {
        return fail(parser, owner, ws, goose_wire_error::Category.Syntax, parser.start, "reserved MessagePack marker C1");
    } else if byte == 0xC2 || byte == 0xC3 {
        parser.token.kind = goose_wire_model::BOOL; parser.token.a = (byte - 0xC2) as u64;
    } else if byte == 0xCA || byte == 0xCB {
        parser.token.kind = if byte == 0xCA { goose_wire_model::F32 } else { goose_wire_model::F64 };
        parser.width = if byte == 0xCA { 4 } else { 8 };
        parser.remaining = parser.width; parser.phase = Phase.Scalar; return true;
    } else if byte >= 0xCC && byte <= 0xD3 {
        let signed = byte >= 0xD0;
        let code = byte - (if signed { 0xD0 } else { 0xCC });
        parser.token.kind = ((if signed { goose_wire_model::I8 } else { goose_wire_model::U8 }) as u32 + code as u32) as u8;
        parser.width = 1 << (code as u32);
        parser.remaining = parser.width; parser.phase = Phase.Scalar; return true;
    } else if byte != 0xC0 {
        if byte >= 0xC4 && byte <= 0xC6 {
            parser.token.kind = goose_wire_model::BYTES; parser.width = 1 << ((byte - 0xC4) as u32);
        } else if byte >= 0xC7 && byte <= 0xC9 {
            parser.token.kind = goose_wire_model::EXTENSION; parser.width = 1 << ((byte - 0xC7) as u32);
        } else if byte >= 0xD4 && byte <= 0xD8 {
            parser.token.kind = goose_wire_model::EXTENSION; parser.length = 1 << ((byte - 0xD4) as u32);
            return body(parser, owner, ws);
        } else if byte >= 0xD9 && byte <= 0xDB {
            parser.token.kind = goose_wire_model::TEXT; parser.width = 1 << ((byte - 0xD9) as u32);
        } else {
            parser.token.kind = if byte < 0xDE { goose_wire_model::SEQUENCE } else { goose_wire_model::MAP };
            parser.width = if byte == 0xDC || byte == 0xDE { 2 } else { 4 };
        }
        parser.remaining = parser.width; parser.phase = Phase.Length; return true;
    }
    return complete_token(parser, owner, ws);
}
fn publish(parser: Parser&, owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    owner.source_length = parser.offset;
    // Event consumers check keys at each map boundary and reclaim the
    // unpublished builder. No incomplete tree can become a ValueRef.
    if parser.event_source != 0 {
        if parser.event_source != owner.source_identity || owner.tokens.len != 0 {
            return fail(parser, owner, ws, goose_wire_error::Category.APIState, parser.offset, "unconsumed MessagePack source events");
        }
        if !goose_wire_workspace::restore(ws, parser.saved) { return false; }
    } else {
        if !goose_wire_msgpack::semantic_keys(owner, ws, false, 0) { return false; }
        if !goose_wire_workspace::restore(ws, parser.saved) || !goose_wire_tape::finalize(owner, ws) { return false; }
        parser.epoch = owner.epoch;
        owner.validation_flags = 7;
    }
    ws.state = goose_wire_model::State.Complete;
    parser.state = goose_wire_model::State.Complete;
    return true;
}
fn begin(parser: Parser&, owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
         exact: bool = true, options: goose_wire_msgpack::Options = goose_wire_msgpack::Options {}) -> bool {
    let options_id = identity(options);
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.MessagePack, ws.limits, options_id) { return false; }
    if !goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Wire, options_id) { return false; }
    parser = Parser { state: goose_wire_model::State.Active, saved: goose_wire_workspace::mark(ws),
        generation: ws.generation, epoch: owner.epoch, options_id: options_id, exact: exact,
        workspace_id: ws.identity, owner_id: owner.identity, limits: ws.limits };
    return true;
}
fn feed_active(parser: Parser&, input: const u8[:], final: bool, owner: goose_wire_tape::DocumentOwner&,
               ws: goose_wire_workspace::DecodeWorkspace&, items: bool = false) -> FeedResult {
    if parser.state == goose_wire_model::State.Ready || parser.generation != ws.generation ||
       parser.epoch != owner.epoch || parser.options_id != ws.options_id ||
       parser.workspace_id != ws.identity || parser.owner_id != owner.identity ||
       parser.limits != ws.limits || ws.identity == 0 || owner.identity == 0 ||
       owner.profile != parser.options_id || owner.format != goose_wire_model::Format.MessagePack ||
       ws.format != goose_wire_model::Format.MessagePack || owner.retired || ws.retired {
        fail(parser, owner, ws, goose_wire_error::Category.APIState, parser.offset, "invalid MessagePack resumption");
        return FeedResult { 0, Status.Error };
    }
    if parser.state == goose_wire_model::State.Failed || parser.state == goose_wire_model::State.Cancelled {
        return FeedResult { 0, Status.Error };
    }
    if parser.state == goose_wire_model::State.Complete {
        if input.len == 0 && ws.state == goose_wire_model::State.Complete && (owner.published || parser.event_source != 0) {
            return FeedResult { 0, Status.ValueComplete };
        }
        fail(parser, owner, ws, goose_wire_error::Category.APIState, parser.offset, "MessagePack operation already complete");
        return FeedResult { 0, Status.Error };
    }
    if ws.state != parser.state || owner.published {
        fail(parser, owner, ws, goose_wire_error::Category.APIState, parser.offset, "MessagePack operation state changed");
        return FeedResult { 0, Status.Error };
    }
    parser.state = goose_wire_model::State.Active;
    ws.state = goose_wire_model::State.Active;
    if !goose_wire_workspace::work(ws, 0, parser.offset) { return FeedResult { 0, Status.Error }; }
    var at: i64 = 0;
    loop {
        // A partial scalar or payload is not yet a child, even when the
        // root count reached zero at its marker.
        if items && (parser.phase == Phase.Marker || parser.phase == Phase.RootEnd) &&
           owner.tokens.len > 1 && ws.frames.len <= parser.saved.frames + 1 {
            return FeedResult { at as u64, Status.NeedInput, true };
        }
        if parser.phase == Phase.RootEnd {
            if parser.event_source != 0 && !parser.exact && at != 0 { break; }
            if parser.exact && at < input.len {
                fail(parser, owner, ws, goose_wire_error::Category.Syntax, parser.offset, "trailing MessagePack input");
                return FeedResult { at as u64, Status.Error };
            }
            if !parser.exact || final {
                if items {
                    if !goose_wire_workspace::restore(ws, parser.saved) { return FeedResult { at as u64, Status.Error }; }
                    parser.state = goose_wire_model::State.Complete;
                    ws.state = goose_wire_model::State.Complete;
                } else if !publish(parser, owner, ws) { return FeedResult { at as u64, Status.Error }; }
                return FeedResult { at as u64, Status.ValueComplete };
            }
            break;
        }
        if at == input.len { break; }
        if parser.phase == Phase.Payload {
            let count = min(parser.length - parser.copied, (input.len - at) as u64);
            if !goose_wire_workspace::work(ws, count, parser.offset) ||
               !goose_wire_workspace::admit_input(ws, count, parser.offset) {
                return FeedResult { at as u64, Status.Error };
            }
            let start = at;
            let offset = parser.offset;
            at += count as i64;
            parser.offset += count;
            parser.copied += count;
            if !goose_wire_tape::append_bytes(owner, ws, input[start..at], offset, parser.token.kind == goose_wire_model::TEXT) {
                return FeedResult { at as u64, Status.Error };
            }
            if parser.copied == parser.length && !complete_payload(parser, owner, ws) {
                return FeedResult { at as u64, Status.Error };
            }
            continue;
        }
        if items && parser.offset == 0 && input[at] >> 4 != 9 && input[at] != 0xDC && input[at] != 0xDD {
            fail(parser, owner, ws, goose_wire_error::Category.TypeMismatch, 0, "MessagePack item visitor requires a top-level array");
            return FeedResult { 0, Status.Error };
        }
        if !goose_wire_workspace::work(ws, 1, parser.offset) ||
           !goose_wire_workspace::admit_input(ws, 1, parser.offset) {
            return FeedResult { at as u64, Status.Error };
        }
        let byte = input[at];
        at++;
        parser.offset++;
        var valid = true;
        if parser.phase == Phase.Marker {
            parser.start = parser.offset - 1;
            if ws.frames.len > parser.saved.frames {
                let top = ws.frames.len - 1;
                if ws.frames[top].kind == goose_wire_model::MAP && ws.frames[top].count % 2 == 0 {
                    ws.frames[top].position = owner.tokens.len as u64;
                    ws.frames[top].state = 0;
                }
                ws.frames[top].count--;
            }
            valid = marker(parser, byte, owner, ws);
        } else if parser.phase == Phase.Extension {
            parser.token.flags = byte;
            valid = payload(parser, owner, ws);
        } else {
            parser.bits = (parser.bits << 8) | byte as u64;
            parser.remaining--;
            if parser.remaining == 0 {
                if parser.phase == Phase.Length {
                    parser.length = parser.bits;
                    valid = body(parser, owner, ws);
                } else {
                    parser.token.a = parser.bits;
                    if goose_wire_msgpack::signed_kind(parser.token.kind) && parser.width < 8 &&
                       parser.bits >> (parser.width * 8 - 1) != 0 {
                        parser.token.a |= 0xFFFFFFFFFFFFFFFF << (parser.width * 8);
                    }
                    valid = complete_token(parser, owner, ws);
                }
            }
        }
        if !valid { return FeedResult { at as u64, Status.Error }; }
    }
    if final {
        fail(parser, owner, ws, goose_wire_error::Category.UnexpectedEnd, parser.offset, "truncated MessagePack value");
        return FeedResult { at as u64, Status.Error };
    }
    ws.state = goose_wire_model::State.Suspended;
    parser.state = goose_wire_model::State.Suspended;
    return FeedResult { at as u64, Status.NeedInput };
}
fn feed(parser: Parser&, input: const u8[:], final: bool, owner: goose_wire_tape::DocumentOwner&,
        ws: goose_wire_workspace::DecodeWorkspace&) -> FeedResult {
    return feed_until(parser, input, final, owner, ws, false);
}
fn feed_until(parser: Parser&, input: const u8[:], final: bool, owner: goose_wire_tape::DocumentOwner&,
              ws: goose_wire_workspace::DecodeWorkspace&, items: bool) -> FeedResult {
    let was_active = parser.state == goose_wire_model::State.Active || parser.state == goose_wire_model::State.Suspended;
    let matched = parser.generation == ws.generation && parser.epoch == owner.epoch &&
        parser.workspace_id == ws.identity && parser.owner_id == owner.identity;
    let result = feed_active(parser, input, final, owner, ws, items);
    if result.status == Status.Error {
        parser.state = ws.state;
        if was_active && matched {
            goose_wire_msgpack::attach_path(owner, ws);
            owner.published = false;
            if !goose_wire_workspace::restore(ws, parser.saved) { parser.state = ws.state; }
        }
    }
    return result;
}
fn cancel(parser: Parser&, owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if (parser.state != goose_wire_model::State.Active && parser.state != goose_wire_model::State.Suspended) ||
       parser.generation != ws.generation || parser.epoch != owner.epoch || parser.options_id != ws.options_id ||
       parser.workspace_id != ws.identity || parser.owner_id != owner.identity || parser.limits != ws.limits {
        return fail(parser, owner, ws, goose_wire_error::Category.APIState, parser.offset, "invalid MessagePack cancellation");
    }
    fail(parser, owner, ws, goose_wire_error::Category.Cancelled, parser.offset, "MessagePack operation cancelled");
    owner.published = false;
    if !goose_wire_workspace::restore(ws, parser.saved) { return false; }
    return false;
}
