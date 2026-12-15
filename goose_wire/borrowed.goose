namespace goose_wire_borrowed;
import std;
import model;
import error;
import workspace;
import tape;
import decode;
import raw;

root struct RetainedTextOwner {
    bytes: u8[>..] = [],
    identity: u64 = goose_wire_model::issue_identity(),
    epoch: u64 = 0,
    active: bool = true,
    used: u64 = 0,
    decoded_text: u64 = 0,
    current_ticket: u64 = 0,
    next_ticket: u64 = 1
}
// Binding snapshots are carried by cursors, never by workspace-owned storage.
// Input borrows require an immutable caller lease; streamed/escaped payloads
// use the caller's grow-only retained owner, whose existing slices survive append.
enum Context {
    None,
    Input {
        lease: goose_wire_raw::InputLease&, lease_identity: u64, lease_epoch: u64,
        owner: RetainedTextOwner&, owner_identity: u64, owner_epoch: u64,
        base_offset: u64
    },
    Retained { owner: RetainedTextOwner&, owner_identity: u64, owner_epoch: u64 }
}
// Stack-like arena checkpoints with an explicit live frontier:
// https://github.com/privateMwb/ArenaAllocator (ArenaScope).
// Checkpoint/commit/rollback are O(1), allocation-free. The physical grow-only
// high water is never truncated: only unpublished suffixes can be reused.
// A committed/closed or out-of-order ticket cannot rewind published storage.
struct RetentionMark {
    owner_identity: u64 = 0, owner_epoch: u64 = 0,
    ticket: u64 = 0, parent_ticket: u64 = 0, position: u64 = 0, text_position: u64 = 0
}
fn disabled_mark(mark: const RetentionMark&) -> bool {
    return (mark.owner_identity | mark.owner_epoch | mark.ticket | mark.parent_ticket | mark.position | mark.text_position) == 0;
}
fn owner_checkpoint(owner: RetainedTextOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> RetentionMark, bool {
    if !owner.active || owner.identity == 0 || owner.next_ticket == 0 ||
       owner.used > owner.bytes.len as u64 || owner.decoded_text > owner.used {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "retained owner cannot open a checkpoint");
        return RetentionMark {}, false;
    }
    if !goose_wire_workspace::work(ws, 1, 0) { return RetentionMark {}, false; }
    let result = RetentionMark { owner.identity, owner.epoch, owner.next_ticket, owner.current_ticket, owner.used, owner.decoded_text };
    owner.current_ticket = owner.next_ticket;
    if owner.next_ticket == 0xFFFFFFFFFFFFFFFF { owner.next_ticket = 0; }
    else { owner.next_ticket++; }
    return result, true;
}
fn mark_valid(owner: RetainedTextOwner&, mark: RetentionMark, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !owner.active || owner.identity == 0 || owner.identity != mark.owner_identity ||
       owner.epoch != mark.owner_epoch || mark.ticket == 0 || owner.current_ticket != mark.ticket ||
       mark.parent_ticket >= mark.ticket || mark.position > owner.used || owner.used > owner.bytes.len as u64 ||
       mark.text_position > owner.decoded_text || owner.decoded_text > owner.used {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "stale or out-of-order retention checkpoint");
    }
    return true;
}
fn checkpoint(context: Context, ws: goose_wire_workspace::DecodeWorkspace&) -> RetentionMark, bool {
    if !context_valid(context, ws) { return RetentionMark {}, false; }
    match context {
        None => { return RetentionMark {}, true; },
        Input value => { return owner_checkpoint(value.owner, ws); },
        Retained value => { return owner_checkpoint(value.owner, ws); },
    }
}
fn retained_delta(context: Context, mark: RetentionMark,
                  ws: goose_wire_workspace::DecodeWorkspace&) -> u64, bool {
    if !context_valid(context, ws) { return 0, false; }
    match context {
        None => {
            if disabled_mark(mark) { return 0, true; }
        },
        Input value => {
            if !mark_valid(value.owner, mark, ws) { return 0, false; }
            return value.owner.used - mark.position, true;
        },
        Retained value => {
            if !mark_valid(value.owner, mark, ws) { return 0, false; }
            return value.owner.used - mark.position, true;
        },
    }
    return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "retention checkpoint has no owner");
}
fn finish_owner(owner: RetainedTextOwner&, mark: RetentionMark,
                ws: goose_wire_workspace::DecodeWorkspace&, rewind: bool) -> bool {
    if !mark_valid(owner, mark, ws) { return false; }
    if rewind {
        if !goose_wire_workspace::release_component(ws, goose_wire_model::MemoryComponent.DecodedText,
            owner.decoded_text - mark.text_position, true, 0) { return false; }
        owner.used = mark.position;
        owner.decoded_text = mark.text_position;
    }
    owner.current_ticket = mark.parent_ticket;
    return true;
}
fn finish_context(context: Context, mark: RetentionMark,
                  ws: goose_wire_workspace::DecodeWorkspace&, rewind: bool) -> bool {
    match context {
        None => {
            if disabled_mark(mark) { return true; }
        },
        Input value => { return finish_owner(value.owner, mark, ws, rewind); },
        Retained value => { return finish_owner(value.owner, mark, ws, rewind); },
    }
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "retention checkpoint has no owner");
}
fn commit(context: Context, mark: RetentionMark, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !context_valid(context, ws) { return false; }
    return finish_context(context, mark, ws, false);
}
fn rollback(context: Context, mark: RetentionMark, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    // An expired INPUT lease must not prevent cleanup of the retained suffix.
    // The retained owner/ticket still must be exactly the captured live owner.
    return finish_context(context, mark, ws, true);
}
fn publication_checkpoint(context: Context, ws: goose_wire_workspace::DecodeWorkspace&) -> RetentionMark, bool {
    let mark, opened = checkpoint(context, ws);
    if !opened { return mark, false; }
    if mark.parent_ticket != 0 {
        if !rollback(context, mark, ws) { return RetentionMark {}, false; }
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "borrowed publication cannot escape an open retention transaction");
        return RetentionMark {}, false;
    }
    return mark, true;
}
fn publish(context: Context, mark: RetentionMark, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if mark.parent_ticket != 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "nested retention checkpoint cannot publish");
    }
    return commit(context, mark, ws);
}
fn context_valid(context: Context, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    match context {
        None => { return true; },
        Input value => {
            if value.lease.active && !value.lease.retired && value.lease_identity != 0 &&
               value.lease.identity == value.lease_identity && value.lease.epoch == value.lease_epoch &&
               value.owner.active && value.owner_identity != 0 &&
               value.owner.identity == value.owner_identity && value.owner.epoch == value.owner_epoch &&
               value.base_offset <= value.lease.bytes.len as u64 { return true; }
        },
        Retained value => {
            if value.owner.active && value.owner_identity != 0 &&
               value.owner.identity == value.owner_identity && value.owner.epoch == value.owner_epoch { return true; }
        },
    }
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "expired cursor borrowing context");
}
fn bind_input(cursor: goose_wire_decode::Cursor, lease: goose_wire_raw::InputLease&, owner: RetainedTextOwner&,
              ws: goose_wire_workspace::DecodeWorkspace&, base_offset: u64 = 0) -> goose_wire_decode::Cursor, bool {
    if !goose_wire_decode::check(cursor, ws) { return cursor, false; }
    let context = Context.Input { lease, lease.identity, lease.epoch, owner, owner.identity, owner.epoch, base_offset };
    if !context_valid(context, ws) { return cursor, false; }
    var result = cursor;
    result.borrowing = context;
    return result, true;
}
fn bind_retained(cursor: goose_wire_decode::Cursor, owner: RetainedTextOwner&,
                 ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_decode::Cursor, bool {
    if !goose_wire_decode::check(cursor, ws) { return cursor, false; }
    let context = Context.Retained { owner, owner.identity, owner.epoch };
    if !context_valid(context, ws) { return cursor, false; }
    var result = cursor;
    result.borrowing = context;
    return result, true;
}
enum Span {
    Input { lease: goose_wire_raw::InputLease&, identity: u64, epoch: u64, start: u64, length: u64 },
    Retained { owner: RetainedTextOwner&, identity: u64, epoch: u64, start: u64, length: u64 }
}
struct BorrowedText { span: Span }
struct BorrowedBytes { span: Span }
// Construct the storable native borrow before origin branches merge. This is
// the same slice header, without payload allocation or copying.
struct NativeView { bytes: const u8[:] }
fn retire(owner: RetainedTextOwner&) {
    owner.active = false;
    if owner.epoch != 0xFFFFFFFFFFFFFFFF { owner.epoch++; }
}
fn view(span: Span, ws: goose_wire_workspace::DecodeWorkspace&) -> NativeView, bool {
    match span {
        Input value => {
            if !value.lease.active || value.lease.retired || value.identity == 0 ||
               value.identity != value.lease.identity || value.epoch != value.lease.epoch ||
               value.start > value.lease.bytes.len as u64 || value.length > value.lease.bytes.len as u64 - value.start {
                goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "expired immutable input lease");
                return NativeView { "" }, false;
            }
            return NativeView { value.lease.bytes[(value.start as i64)..((value.start + value.length) as i64)] }, true;
        },
        Retained value => {
            if !value.owner.active || value.identity == 0 ||
               value.identity != value.owner.identity || value.epoch != value.owner.epoch ||
               value.start > value.owner.used || value.length > value.owner.used - value.start {
                goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "expired retained text owner");
                return NativeView { "" }, false;
            }
            return NativeView { value.owner.bytes[(value.start as i64)..((value.start + value.length) as i64)] }, true;
        },
    }
}
fn text(value: BorrowedText, ws: goose_wire_workspace::DecodeWorkspace&) -> const u8[:], bool {
    let result, valid = view(value.span, ws);
    return result.bytes, valid;
}
fn bytes(value: BorrowedBytes, ws: goose_wire_workspace::DecodeWorkspace&) -> const u8[:], bool {
    let result, valid = view(value.span, ws);
    return result.bytes, valid;
}
fn retain_content(content: const u8[:], owner: RetainedTextOwner&,
                  ws: goose_wire_workspace::DecodeWorkspace&, decoded_text: bool = true) -> Span, bool {
    let empty = Span.Retained { owner, owner.identity, owner.epoch, 0, 0 };
    if ws.error.category != goose_wire_error::Category.None { return empty, false; }
    if !owner.active || owner.identity == 0 || owner.used > owner.bytes.len as u64 {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "retention requires an active caller owner");
        return empty, false;
    }
    if content.len as u64 > ws.limits.string_bytes ||
       !goose_wire_model::within(owner.used, content.len as u64, ws.limits.result_bytes) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "retained text owner budget exceeded");
        return empty, false;
    }
    if !goose_wire_workspace::admit_native_bytes(ws, owner.used, content.len as u64, 0) ||
       !goose_wire_workspace::work(ws, content.len as u64, 0) ||
       !goose_wire_workspace::reserve_result(ws, content.len as u64, 0) { return empty, false; }
    if decoded_text && !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.DecodedText,
        content.len as u64, true, 0) {
        if !goose_wire_workspace::release_result(ws, content.len as u64, 0) { return empty, false; }
        return empty, false;
    }
    let start = owner.used;
    let reused = min(content.len, owner.bytes.len - start as i64);
    // Publish only after the last block. Cancellation can leave reusable
    // storage beyond the live frontier, never a half-published span.
    var at = 0;
    while at < content.len {
        let end = at + min(goose_wire_model::CANCELLATION_PROBE_WORK as i64, content.len - at);
        let split = max(at, min(end, reused));
        for i in at..split { owner.bytes[start as i64 + i] = content[i]; }
        if split < end { owner.bytes.append(content[split..end]); }
        if !goose_wire_workspace::cancellation_probe(ws, (end - at) as u64, end as u64) {
            if decoded_text && !goose_wire_workspace::release_component(ws, goose_wire_model::MemoryComponent.DecodedText,
                content.len as u64, true, 0) { return empty, false; }
            if !goose_wire_workspace::release_result(ws, content.len as u64, 0) { return empty, false; }
            return empty, false;
        }
        at = end;
    }
    owner.used += content.len as u64;
    if decoded_text { owner.decoded_text += content.len as u64; }
    return Span.Retained { owner, owner.identity, owner.epoch, start, content.len as u64 }, true;
}
fn retain_only(value: goose_wire_tape::ValueRef, expected: u8, owner: RetainedTextOwner&,
               ws: goose_wire_workspace::DecodeWorkspace&) -> Span, bool {
    let empty = Span.Retained { owner, owner.identity, owner.epoch, 0, 0 };
    let token, ok = goose_wire_tape::read(value, ws);
    if !ok { return empty, false; }
    if token.kind != expected || (expected != goose_wire_model::TEXT && expected != goose_wire_model::BYTES) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "retained value has the wrong text/byte kind");
        return empty, false;
    }
    let content, available = goose_wire_tape::bytes(value, ws);
    if !available { return empty, false; }
    return retain_content(content, owner, ws, expected == goose_wire_model::TEXT);
}
fn decode_byte_sequence(cursor: goose_wire_decode::Cursor, owner: RetainedTextOwner&,
                        ws: goose_wire_workspace::DecodeWorkspace&) -> NativeView, bool {
    let token, available = goose_wire_decode::peek(cursor, ws);
    if !available { return NativeView { "" }, false; }
    if token.kind != goose_wire_model::SEQUENCE || !goose_wire_model::json_family(cursor.value.owner.format) {
        goose_wire_decode::mismatch_value(cursor, ws, goose_wire_model::BYTES, token.kind);
        return NativeView { "" }, false;
    }
    if token.c > ws.limits.string_bytes || !goose_wire_model::within(owner.used, token.c, ws.limits.result_bytes) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "retained byte sequence exceeds its budget");
        return NativeView { "" }, false;
    }
    let mark, opened = owner_checkpoint(owner, ws);
    if !opened { return NativeView { "" }, false; }
    var admitted = false;
    fn failed() -> NativeView, bool {
        if !finish_owner(owner, mark, ws, true) { return NativeView { "" }, false; }
        if admitted && !goose_wire_workspace::release_result(ws, token.c, 0) { return NativeView { "" }, false; }
        return NativeView { "" }, false;
    }
    if !goose_wire_workspace::reserve_result(ws, token.c, 0) { return failed(); }
    admitted = true;
    if !goose_wire_workspace::work(ws, token.c, 0) || !goose_wire_decode::open(cursor, ws, false) { return failed(); }
    for index in token.c {
        let path_mark = ws.path.len;
        var segment = goose_wire_error::Segment { goose_wire_error::SegmentKind.Index, index as u64 };
        if ws.path.len as u64 >= ws.limits.depth {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "byte-sequence diagnostic path depth exceeded");
            return failed();
        }
        let path_bytes = storage_size(segment);
        if !goose_wire_workspace::reserve(ws, path_bytes, 0) { return failed(); }
        ws.path.push(segment);
        defer {
            ws.path.resize(path_mark, goose_wire_error::Segment { goose_wire_error::SegmentKind.Index });
            assert(goose_wire_workspace::release_scratch(ws, path_bytes, 0));
        }
        let child, present = goose_wire_decode::next_element(cursor, ws);
        if !present { return failed(); }
        let byte, valid = goose_wire_decode::unsigned(child, ws, 8);
        if !valid || !goose_wire_decode::finish_child(cursor, child, ws) { return failed(); }
        if owner.used < owner.bytes.len as u64 { owner.bytes[owner.used as i64] = byte as u8; }
        else { owner.bytes.push(byte as u8); }
        owner.used++;
    }
    if !goose_wire_decode::close(cursor, ws) { return failed(); }
    if !finish_owner(owner, mark, ws, false) { return failed(); }
    return NativeView { owner.bytes[(mark.position as i64)..(owner.used as i64)] }, true;
}
fn decode_span(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&,
               expected: u8, borrowing: Context) -> NativeView, bool {
    if !context_valid(borrowing, ws) { return NativeView { "" }, false; }
    let token, available = goose_wire_decode::peek(cursor, ws);
    if !available { return NativeView { "" }, false; }
    match borrowing {
        None => {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "native borrowed results require explicit caller owners");
            return NativeView { "" }, false;
        },
        Input value => {
            if expected == goose_wire_model::BYTES && token.kind == goose_wire_model::SEQUENCE &&
               goose_wire_model::json_family(cursor.value.owner.format) { return decode_byte_sequence(cursor, value.owner, ws); }
            let retained, ok = retain(cursor.value, expected, value.lease, value.owner, ws, value.base_offset);
            if !ok { return NativeView { "" }, false; }
            let bytes, valid = view(retained, ws);
            if !valid { return NativeView { "" }, false; }
            return bytes, goose_wire_decode::consume(cursor, ws);
        },
        Retained value => {
            if expected == goose_wire_model::BYTES && token.kind == goose_wire_model::SEQUENCE &&
               goose_wire_model::json_family(cursor.value.owner.format) { return decode_byte_sequence(cursor, value.owner, ws); }
            let retained, ok = retain_only(cursor.value, expected, value.owner, ws);
            if !ok { return NativeView { "" }, false; }
            let bytes, valid = view(retained, ws);
            if !valid { return NativeView { "" }, false; }
            return bytes, goose_wire_decode::consume(cursor, ws);
        },
    }
}
fn retain(value: goose_wire_tape::ValueRef, expected: u8, lease: goose_wire_raw::InputLease&,
          owner: RetainedTextOwner&, ws: goose_wire_workspace::DecodeWorkspace&, base_offset: u64) -> Span, bool {
    let empty = Span.Input { lease, lease.identity, lease.epoch, 0, 0 };
    if !lease.active || lease.retired || lease.identity == 0 || !owner.active || owner.identity == 0 {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "borrowing requires active caller owners");
        return empty, false;
    }
    let token, ok = goose_wire_tape::read(value, ws);
    if !ok { return empty, false; }
    if token.kind != expected {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "borrowed value has the wrong text/byte kind");
        return empty, false;
    }
    if token.b > ws.limits.string_bytes {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "borrowed text/byte budget exceeded");
        return empty, false;
    }
    let content, content_ok = goose_wire_tape::bytes(value, ws);
    if !content_ok { return empty, false; }
    let source, has_source = goose_wire_tape::span(value, ws);
    if has_source {
        if !goose_wire_model::within(base_offset, source.end, lease.bytes.len as u64) {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "source span does not fit the supplied immutable lease");
            return empty, false;
        }
        let end = base_offset + source.end;
        let start = base_offset + source.start;
        var payload: i64 = -1;
        if goose_wire_model::json_family(value.owner.format) && expected == goose_wire_model::TEXT {
            if end - start == token.b + 2 && lease.bytes[start as i64] == lease.bytes[(end - 1) as i64] &&
               (lease.bytes[start as i64] == '"' || value.owner.format == goose_wire_model::Format.JSON5 && lease.bytes[start as i64] == 39) {
                payload = (start + 1) as i64;
            } else if value.owner.format == goose_wire_model::Format.JSON5 && end - start == token.b {
                // Unquoted IdentifierName, with no escapes to decode.
                payload = start as i64;
            }
        } else if end - start >= token.b &&
                  !(value.owner.format == goose_wire_model::Format.CBOR && end > start && (lease.bytes[start as i64] & 31) == 31) {
            payload = (end - token.b) as i64;
        }
        if payload >= 0 {
            if !goose_wire_workspace::work(ws, token.b, source.start) { return empty, false; }
            var at = 0;
            while at < content.len {
                let stop = at + min(goose_wire_model::CANCELLATION_PROBE_WORK as i64, content.len - at);
                let equal = lease.bytes[payload + at..payload + stop] == content[at..stop];
                if !goose_wire_workspace::cancellation_probe(ws, (stop - at) as u64, source.start) { return empty, false; }
                if !equal { break; }
                at = stop;
            }
            if at == content.len { return Span.Input { lease, lease.identity, lease.epoch, payload as u64, token.b }, true; }
        }
    } else if ws.error.category != goose_wire_error::Category.None { return empty, false; }
    return retain_content(content, owner, ws, expected == goose_wire_model::TEXT);
}
fn decode_text(cursor: goose_wire_decode::Cursor, lease: goose_wire_raw::InputLease&, owner: RetainedTextOwner&,
               ws: goose_wire_workspace::DecodeWorkspace&, base_offset: u64 = 0) -> BorrowedText, bool {
    let token, available = goose_wire_decode::peek(cursor, ws);
    if !available {
        return BorrowedText { Span.Input { lease, lease.identity, lease.epoch, 0, 0 } }, false;
    }
    let span, ok = retain(cursor.value, goose_wire_model::TEXT, lease, owner, ws, base_offset);
    if !ok { return BorrowedText { span }, false; }
    return BorrowedText { span }, goose_wire_decode::consume(cursor, ws);
}
fn decode_bytes(cursor: goose_wire_decode::Cursor, lease: goose_wire_raw::InputLease&, owner: RetainedTextOwner&,
                ws: goose_wire_workspace::DecodeWorkspace&, base_offset: u64 = 0) -> BorrowedBytes, bool {
    let token, available = goose_wire_decode::peek(cursor, ws);
    if !available {
        return BorrowedBytes { Span.Input { lease, lease.identity, lease.epoch, 0, 0 } }, false;
    }
    let span, ok = retain(cursor.value, goose_wire_model::BYTES, lease, owner, ws, base_offset);
    if !ok { return BorrowedBytes { span }, false; }
    return BorrowedBytes { span }, goose_wire_decode::consume(cursor, ws);
}
