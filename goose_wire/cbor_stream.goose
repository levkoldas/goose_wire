namespace goose_wire_cbor_stream;
import std;
import model;
import error;
import workspace;
import tape;
import unicode;
import cbor;
import cbor_keys;
import name_index;

enum Status { NeedInput, ValueComplete, Error }
struct FeedResult { consumed: u64, status: Status, item_ready: bool = false }
// The tape is the declared materialization. Only an unfinished argument and
// payload cursor survive a transport boundary; accepted source is never kept.
root struct Parser {
    state: goose_wire_model::State = goose_wire_model::State.Ready,
    retired: bool = false,
    generation: u64 = 0,
    operation: u64 = 0,
    workspace_generation: u64 = 0,
    workspace_identity: u64 = 0,
    owner_identity: u64 = 0,
    epoch: u64 = 0,
    options_id: u64 = 1,
    exact: bool = true,
    saved_exact: bool = true,
    event_source: u64 = 0,
    limits: goose_wire_model::Limits = goose_wire_model::Limits {},
    name_profile: goose_wire_model::DynamicNameProfile = goose_wire_model::DynamicNameProfile.HostSecret,
    name_binding: u64 = 0,
    saved: goose_wire_workspace::Mark = goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 },
    checkpoint: bool = false,
    offset: u64 = 0,
    root_end: u64 = 0,
    root_complete: bool = false,
    child_admitted: bool = false,
    // Item header, argument bytes, string payload, indefinite-string header.
    mode: u8 = 0,
    major: u8 = 0,
    info: u8 = 0,
    argument: u64 = 0,
    argument_left: u8 = 0,
    header_offset: u64 = 0,
    chunk: bool = false,
    string_major: u8 = 0,
    string_start: u64 = 0,
    indefinite: bool = false,
    byte_start: u64 = 0,
    remaining: u64 = 0,
    chunk_start: u64 = 0,
    chunk_offset: u64 = 0,
    utf_position: u64 = 0,
    invalid_text: bool = false
}
fn same_limits(a: const goose_wire_model::Limits&, b: const goose_wire_model::Limits&) -> bool {
    a.input_bytes == b.input_bytes && a.scratch_bytes == b.scratch_bytes &&
    a.output_bytes == b.output_bytes && a.result_bytes == b.result_bytes &&
    a.depth == b.depth && a.elements == b.elements && a.members == b.members &&
    a.string_bytes == b.string_bytes && a.numeric_bytes == b.numeric_bytes &&
    a.candidates == b.candidates && a.work == b.work && a.pieces == b.pieces &&
    a.candidate_errors == b.candidate_errors && a.error_detail == b.error_detail &&
    a.key_work == b.key_work
}
fn release(p: Parser&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !p.checkpoint { return true; }
    if !goose_wire_workspace::restore(ws, p.saved) { return false; }
    p.checkpoint = false;
    return true;
}
fn failed(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    goose_wire_cbor::error_path(doc, ws, p.saved.frames, p.child_admitted);
    doc.published = false;
    p.state = if ws.error.category == goose_wire_error::Category.Cancelled {
        goose_wire_model::State.Cancelled
    } else { goose_wire_model::State.Failed };
    return release(p, ws);
}
fn fail(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
        category: goose_wire_error::Category, offset: u64, detail: const u8[:]) -> bool {
    goose_wire_workspace::fail(ws, category, offset, detail);
    failed(p, doc, ws);
    return false;
}
fn begin(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
         exact: bool = true, options_id: u64 = 1) -> bool {
    if p.retired || p.state != goose_wire_model::State.Ready {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "begin requires a ready CBOR parser");
    }
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.CBOR, ws.limits, options_id) { return false; }
    if !goose_wire_name_index::bind(ws) { return false; }
    if !goose_wire_tape::begin(doc, ws, goose_wire_model::Domain.Wire, 1) { return false; }
    p.operation = p.generation;
    p.workspace_generation = ws.generation;
    p.workspace_identity = ws.identity;
    p.owner_identity = doc.identity;
    p.epoch = doc.epoch;
    p.options_id = options_id;
    p.exact = exact;
    p.saved_exact = exact;
    p.limits = ws.limits;
    p.name_profile = ws.name_profile;
    p.name_binding = ws.name_binding;
    p.saved = goose_wire_workspace::mark(ws);
    p.checkpoint = true;
    p.state = goose_wire_model::State.Active;
    return true;
}
fn finish_string(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_tape::append_span(doc, ws, goose_wire_model::Token {
        kind: if p.string_major == 2 { goose_wire_model::BYTES } else { goose_wire_model::TEXT },
        next: doc.tokens.len as u32 + 1, a: p.byte_start, b: doc.bytes.len as u64 - p.byte_start }, p.string_start, p.offset) { return false; }
    p.mode = 0;
    return true;
}
fn payload(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, length: u64) -> bool {
    if !goose_wire_model::within(doc.bytes.len as u64 - p.byte_start, length, ws.limits.string_bytes) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, p.offset, "CBOR string byte limit exceeded");
    }
    p.remaining = length;
    p.chunk_start = doc.bytes.len as u64;
    p.chunk_offset = p.offset;
    p.utf_position = p.chunk_start;
    p.invalid_text = false;
    p.mode = 2;
    return true;
}
fn decoded_header(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if p.chunk { return payload(p, doc, ws, p.argument); }
    if ws.frames.len > p.saved.frames {
        let parent = ws.frames.len - 1;
        if ws.frames[parent].kind == 5 && ws.frames[parent].count % 2 == 0 {
            ws.frames[parent].position = doc.tokens.len as u64;
        }
        ws.frames[parent].count++;
    }
    p.child_admitted = true;
    let major = p.major;
    let info = p.info;
    let value = p.argument;
    if major == 2 || major == 3 {
        p.string_major = major;
        p.string_start = p.header_offset;
        p.byte_start = doc.bytes.len as u64;
        p.indefinite = info == 31;
        if p.indefinite { p.mode = 3; return true; }
        return payload(p, doc, ws, value);
    }
    var token = goose_wire_model::Token { kind: goose_wire_model::U64, next: doc.tokens.len as u32 + 1, a: value };
    if major == 1 {
        token.kind = if value <= 0x7FFFFFFFFFFFFFFF { goose_wire_model::I64 } else { goose_wire_model::I128 };
        token.a = ~value;
        token.b = 0xFFFFFFFFFFFFFFFF;
    } else if major == 4 || major == 5 || major == 6 {
        token.kind = if major == 4 { goose_wire_model::SEQUENCE } else if major == 5 { goose_wire_model::MAP } else { goose_wire_model::TAG };
        token.a = if major == 6 { value } else { 0 };
        let limit = if major == 5 { ws.limits.members } else { ws.limits.elements };
        if major != 6 && info != 31 && value > limit {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, p.header_offset, "CBOR declared container count exceeds limit");
        }
        if major == 5 && info != 31 && value > 0x7FFFFFFFFFFFFFFF {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, p.header_offset, "CBOR map count overflows child count");
        }
        let expected = if major == 6 { 1 } else if major == 5 { value * 2 } else { value };
        let index = doc.tokens.len as u32;
        if !goose_wire_tape::append_span(doc, ws, token, p.header_offset, p.offset) ||
           !goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame {
               kind: major, state: if info == 31 { 1 } else { 0 }, token: index,
               mark: expected, position: p.header_offset }, p.header_offset) { return false; }
        p.mode = 0;
        return true;
    } else if major == 7 {
        if info == 24 && value < 32 {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, p.offset - 1, "two-byte CBOR simple value below 32 is reserved");
        }
        token.kind = goose_wire_model::SIMPLE;
        if info == 25 { token.kind = goose_wire_model::F16; }
        else if info == 26 { token.kind = goose_wire_model::F32; }
        else if info == 27 { token.kind = goose_wire_model::F64; }
        else if value == 20 || value == 21 { token.kind = goose_wire_model::BOOL; token.a = value - 20; }
        else if value == 22 { token.kind = goose_wire_model::NULL; token.a = 0; }
    }
    p.mode = 0;
    return goose_wire_tape::append_span(doc, ws, token, p.header_offset, p.offset);
}
fn header(p: Parser&, byte: u8, chunk: bool, doc: goose_wire_tape::DocumentOwner&,
          ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    p.header_offset = p.offset - 1;
    p.major = byte >> 5;
    p.info = byte & 31;
    p.chunk = chunk;
    if !chunk { p.child_admitted = false; }
    if chunk {
        if p.major != p.string_major || p.info >= 28 {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, p.header_offset, "indefinite string requires definite same-type chunks");
        }
    } else if p.info >= 28 && p.info <= 30 || p.info == 31 && (p.major < 2 || p.major > 5) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, p.header_offset, "illegal CBOR break or reserved additional information");
    }
    p.argument = if p.info < 24 { p.info as u64 } else { 0 };
    if p.info >= 24 && p.info <= 27 {
        p.argument_left = (1 << (p.info - 24)) as u8;
        p.mode = 1;
        return true;
    }
    return decoded_header(p, doc, ws);
}
fn validate_text(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    while !p.invalid_text && p.utf_position < doc.bytes.len as u64 {
        let first = doc.bytes[p.utf_position as i64];
        let count: u64 = if first < 0x80 { 1 } else if first >= 0xC2 && first <= 0xDF { 2 }
            else if first >= 0xE0 && first <= 0xEF { 3 } else if first >= 0xF0 && first <= 0xF4 { 4 } else { 1 };
        if count > doc.bytes.len as u64 - p.utf_position && p.remaining != 0 { return true; }
        if !goose_wire_workspace::work(ws, count, p.chunk_offset) { return false; }
        let scalar, next, ok = goose_wire_unicode::scan_scalar(doc.bytes, p.utf_position as i64);
        if !ok {
            // A declared chunk must arrive in full before text validity wins
            // over truncation, matching the synchronous grammar's precedence.
            p.invalid_text = true;
            break;
        }
        p.utf_position = next as u64;
        if !goose_wire_workspace::cancellation_probe(ws, count, p.chunk_offset) { return false; }
    }
    if p.invalid_text && p.remaining == 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText,
            p.chunk_offset + (p.utf_position - p.chunk_start), "each CBOR text chunk must be valid UTF-8");
    }
    return true;
}
fn close_frame(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let frame = ws.frames[ws.frames.len - 1];
    doc.tokens[frame.token as i64].next = doc.tokens.len as u32;
    doc.tokens[frame.token as i64].c = if frame.kind == 5 { frame.count / 2 } else { frame.count };
    if !goose_wire_tape::close_span(doc, ws, frame.token, p.offset) { return false; }
    ws.frames.pop();
    ws.accounting.scratch_bytes -= 30;
    return true;
}
fn publish(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    doc.source_length = p.offset;
    // In event mode the bound consumer checks each map's semantic keys before
    // dropping it. Never publish or commit a root with unchecked events.
    if p.event_source != 0 {
        if p.event_source != doc.source_identity || doc.tokens.len != 0 {
            return fail(p, doc, ws, goose_wire_error::Category.APIState, p.offset, "unconsumed CBOR source events");
        }
        if !release(p, ws) { return false; }
        p.state = goose_wire_model::State.Complete;
        ws.state = goose_wire_model::State.Complete;
        return true;
    }
    var keys = goose_wire_cbor_keys::SemanticKeyView {};
    var ok = goose_wire_cbor_keys::build(keys, doc, ws);
    if !ok && ws.error.has_token && ws.error.token as u64 < doc.spans.len as u64 {
        ws.error.offset = doc.spans[ws.error.token].start;
    }
    if !release(p, ws) { return false; }
    if ok {
        p.saved = goose_wire_workspace::mark(ws);
        p.checkpoint = true;
        ok = goose_wire_tape::finalize(doc, ws);
    }
    if !ok { failed(p, doc, ws); return false; }
    p.epoch = doc.epoch;
    if !release(p, ws) { return false; }
    doc.validation_flags = goose_wire_tape::VALID_SYNTAX | goose_wire_tape::VALID_UTF8 | goose_wire_tape::VALID_DUPLICATE_KEYS;
    p.state = goose_wire_model::State.Complete;
    ws.state = goose_wire_model::State.Complete;
    return true;
}
fn feed(p: Parser&, input: const u8[:], final: bool, doc: goose_wire_tape::DocumentOwner&,
        ws: goose_wire_workspace::DecodeWorkspace&) -> FeedResult {
    return feed_until(p, input, final, doc, ws, false);
}
// Item mode yields before trailing-input checks, including the last child of
// a definite array. The consumer validates keys and drops each child; there
// is no root tape to publish in that mode.
fn feed_until(p: Parser&, input: const u8[:], final: bool, doc: goose_wire_tape::DocumentOwner&,
              ws: goose_wire_workspace::DecodeWorkspace&, items: bool) -> FeedResult {
    if p.operation != p.generation || p.workspace_generation != ws.generation || p.epoch != doc.epoch ||
       p.workspace_identity != ws.identity || p.owner_identity != doc.identity ||
       p.name_profile != ws.name_profile || p.name_binding != ws.name_binding ||
       p.options_id != ws.options_id || p.exact != p.saved_exact || !same_limits(p.limits, ws.limits) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "stale CBOR parser continuation");
        p.state = goose_wire_model::State.Failed;
        return FeedResult { 0, Status.Error };
    }
    if p.state == goose_wire_model::State.Complete { return FeedResult { 0, Status.ValueComplete }; }
    if p.state == goose_wire_model::State.Failed || p.state == goose_wire_model::State.Cancelled { return FeedResult { 0, Status.Error }; }
    if (p.state != goose_wire_model::State.Active && p.state != goose_wire_model::State.Suspended) || doc.published ||
       (ws.state != goose_wire_model::State.Active && ws.state != goose_wire_model::State.Suspended) {
        fail(p, doc, ws, goose_wire_error::Category.APIState, p.offset, "invalid CBOR parser continuation");
        return FeedResult { 0, Status.Error };
    }
    p.state = goose_wire_model::State.Active;
    ws.state = goose_wire_model::State.Active;
    var at: i64 = 0;
    loop {
        if ws.cancelled {
            fail(p, doc, ws, goose_wire_error::Category.Cancelled, p.offset, "operation cancelled");
            return FeedResult { at as u64, Status.Error };
        }
        if p.mode == 2 && p.remaining == 0 {
            if p.indefinite { p.mode = 3; }
            else if !finish_string(p, doc, ws) { failed(p, doc, ws); return FeedResult { at as u64, Status.Error }; }
        }
        if p.mode == 0 {
            p.child_admitted = false;
            while ws.frames.len > p.saved.frames {
                let frame = ws.frames[ws.frames.len - 1];
                if frame.state != 0 || frame.count != frame.mark { break; }
                if !close_frame(p, doc, ws) { failed(p, doc, ws); return FeedResult { at as u64, Status.Error }; }
            }
            if ws.frames.len == p.saved.frames && doc.tokens.len != 0 {
                p.root_complete = true;
                p.root_end = p.offset;
            }
            if items && doc.tokens.len > 1 && ws.frames.len <= p.saved.frames + 1 {
                return FeedResult { at as u64, Status.NeedInput, true };
            }
        }
        if p.root_complete {
            // Yield a just-finished root to the consumer before decode_next
            // commits its boundary, without accepting any read-ahead byte.
            if p.event_source != 0 && !p.exact && at != 0 { break; }
            if !p.exact || final && at == input.len {
                if items {
                    if !release(p, ws) { return FeedResult { at as u64, Status.Error }; }
                    p.state = goose_wire_model::State.Complete;
                    ws.state = goose_wire_model::State.Complete;
                } else if !publish(p, doc, ws) { return FeedResult { at as u64, Status.Error }; }
                return FeedResult { at as u64, Status.ValueComplete };
            }
            if at < input.len {
                fail(p, doc, ws, goose_wire_error::Category.Syntax, p.offset, "trailing CBOR input");
                return FeedResult { at as u64, Status.Error };
            }
        }
        if at == input.len { break; }
        if p.mode == 2 {
            let count = min(p.remaining, (input.len - at) as u64);
            if !goose_wire_workspace::admit_input(ws, count, p.offset) || !goose_wire_workspace::work(ws, count, p.offset) {
                failed(p, doc, ws); return FeedResult { at as u64, Status.Error };
            }
            let start = at;
            at += count as i64;
            p.offset += count;
            p.remaining -= count;
            if !goose_wire_tape::append_bytes(doc, ws, input[start..at], p.offset - count, p.string_major == 3) ||
               p.string_major == 3 && !validate_text(p, doc, ws) {
                failed(p, doc, ws); return FeedResult { at as u64, Status.Error };
            }
            continue;
        }
        let byte = input[at];
        if items && p.offset == 0 && byte >> 5 != 4 {
            fail(p, doc, ws, goose_wire_error::Category.TypeMismatch, 0, "CBOR item visitor requires a top-level array");
            return FeedResult { 0, Status.Error };
        }
        // An indefinite container break closes the frame, not another child.
        var closing = false;
        if p.mode == 0 && ws.frames.len > p.saved.frames {
            let frame = ws.frames[ws.frames.len - 1];
            closing = frame.state == 1 && byte == 255;
            if closing && frame.kind == 5 && frame.count % 2 != 0 {
                fail(p, doc, ws, goose_wire_error::Category.Syntax, p.offset, "CBOR map ends without a value");
                return FeedResult { at as u64, Status.Error };
            }
            if !closing {
                let limit = if frame.kind == 5 { ws.limits.members } else if frame.kind == 6 { 1 } else { ws.limits.elements };
                if (if frame.kind == 5 { frame.count / 2 } else { frame.count }) >= limit &&
                   (frame.kind != 5 || frame.count % 2 == 0) {
                    fail(p, doc, ws, goose_wire_error::Category.LimitExceeded, p.offset, "CBOR container count limit exceeded");
                    return FeedResult { at as u64, Status.Error };
                }
            }
        }
        if !goose_wire_workspace::admit_input(ws, 1, p.offset) || !goose_wire_workspace::work(ws, 1, p.offset) {
            failed(p, doc, ws); return FeedResult { at as u64, Status.Error };
        }
        at++;
        p.offset++;
        var ok = true;
        if closing { ok = close_frame(p, doc, ws); }
        else if p.mode == 1 {
            p.argument = (p.argument << 8) | byte as u64;
            p.argument_left--;
            if p.argument_left == 0 { ok = decoded_header(p, doc, ws); }
        } else if p.mode == 3 && byte == 255 { ok = finish_string(p, doc, ws); }
        else { ok = header(p, byte, p.mode == 3, doc, ws); }
        if !ok { failed(p, doc, ws); return FeedResult { at as u64, Status.Error }; }
    }
    if final {
        fail(p, doc, ws, goose_wire_error::Category.UnexpectedEnd, p.offset, "truncated CBOR item");
        return FeedResult { at as u64, Status.Error };
    }
    p.state = goose_wire_model::State.Suspended;
    ws.state = goose_wire_model::State.Suspended;
    return FeedResult { at as u64, Status.NeedInput };
}
fn cancel(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if p.workspace_generation != ws.generation || p.workspace_identity != ws.identity ||
       p.owner_identity != doc.identity || p.epoch != doc.epoch {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "stale CBOR parser cancellation");
    }
    if p.state != goose_wire_model::State.Active && p.state != goose_wire_model::State.Suspended {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "cancel requires an active CBOR parser");
    }
    return fail(p, doc, ws, goose_wire_error::Category.Cancelled, p.offset, "CBOR parsing cancelled");
}
fn reset(p: Parser&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if p.state == goose_wire_model::State.Active || p.state == goose_wire_model::State.Suspended {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "cancel active CBOR parsing before reset");
    }
    if p.retired || p.generation == 0xFFFFFFFFFFFFFFFF {
        p.retired = true;
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "CBOR parser generation exhausted");
    }
    if p.checkpoint && p.workspace_generation == ws.generation && p.workspace_identity == ws.identity && !release(p, ws) { return false; }
    let generation = p.generation + 1;
    p.state = goose_wire_model::State.Ready;
    p.generation = generation;
    p.offset = 0;
    p.root_end = 0;
    p.root_complete = false;
    p.event_source = 0;
    p.child_admitted = false;
    p.mode = 0;
    p.checkpoint = false;
    return true;
}
