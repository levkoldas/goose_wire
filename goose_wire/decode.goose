namespace goose_wire_decode;
import std;
import binary;
import model;
import error;
import workspace;
import tape;
import integer;
import number;
import unicode;
import borrowed;
import cbor;

struct Cursor {
    value: goose_wire_tape::ValueRef, slot: u32, generation: u64, identity: u64,
    workspace_id: u64, readable: bool = false,
    borrowing: goose_wire_borrowed::Context = goose_wire_borrowed::Context.None
}
// Called only after a typed decoder fails. Paths own bounded key excerpts, so
// neither document reset nor parser scratch release can invalidate an error.
fn decorate_error(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if ws.error.category == goose_wire_error::Category.None || ws.error.has_token || !goose_wire_tape::valid(value) { return false; }
    ws.error.has_token = true;
    ws.error.token = value.index;
    ws.error.format = value.owner.format;
    let source, located = goose_wire_tape::span(value, ws);
    if located {
        let relative = if ws.error.category == goose_wire_error::Category.MissingField { source.end } else { source.start };
        ws.error.offset = value.owner.source_base + relative;
    }
    if ws.error.path.len != 0 { return false; }
    if ws.path.len != 0 {
        for segment in ws.path[..min(ws.path.len, 128)] { ws.error.path.push(segment); }
        return false;
    }
    var parent: u32 = 0;
    while parent < value.index && ws.error.path.len < 128 {
        let token = value.owner.tokens[parent];
        if !goose_wire_model::compound(token.kind) || value.index >= token.next { break; }
        if token.kind == goose_wire_model::VARIANT_NEWTYPE || token.kind == goose_wire_model::VARIANT_TUPLE ||
           token.kind == goose_wire_model::VARIANT_STRUCT {
            ws.error.path.push(goose_wire_error::Segment { goose_wire_error::SegmentKind.Variant, token.a });
            if ws.error.path.len == 128 { break; }
        }
        var child = parent + 1;
        var ordinal: u64 = 0;
        var selected = false;
        while child < token.next {
            let key = value.owner.tokens[child];
            if goose_wire_model::associative(token.kind) {
                let item = key.next;
                let end = value.owner.tokens[item].next;
                if value.index < end {
                    var segment = goose_wire_error::Segment { goose_wire_error::SegmentKind.Key, ordinal };
                    if value.index >= item && key.kind == goose_wire_model::TEXT {
                        segment.kind = goose_wire_error::SegmentKind.Field;
                        goose_wire_error::set_excerpt(segment, value.owner.bytes[(key.a as i64)..((key.a + key.b) as i64)]);
                    }
                    else {
                        goose_wire_error::describe_key(segment, key);
                    }
                    ws.error.path.push(segment);
                    parent = if value.index < item { child } else { item };
                    selected = true;
                    break;
                }
                child = end;
            } else {
                if value.index < key.next {
                    if token.kind == goose_wire_model::SEQUENCE || token.kind == goose_wire_model::TUPLE ||
                       token.kind == goose_wire_model::TUPLE_STRUCT || token.kind == goose_wire_model::VARIANT_TUPLE {
                        ws.error.path.push(goose_wire_error::Segment { goose_wire_error::SegmentKind.Index, ordinal });
                    }
                    parent = child;
                    selected = true;
                    break;
                }
                child = key.next;
            }
            ordinal++;
        }
        if !selected { break; }
    }
    return false;
}
fn fail_value(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&,
              category: goose_wire_error::Category, detail: const u8[:]) -> bool {
    goose_wire_workspace::fail(ws, category, 0, detail);
    return decorate_error(cursor.value, ws);
}
fn mismatch_value(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&, expected: u8, observed: u8) -> bool {
    mismatch(ws, expected, observed);
    return decorate_error(cursor.value, ws);
}
fn check(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if cursor.workspace_id != ws.identity || cursor.generation != ws.generation || cursor.slot >= ws.cursors.len ||
       ws.cursors[cursor.slot].identity != cursor.identity ||
       !goose_wire_tape::valid(cursor.value) || ws.error.category != goose_wire_error::Category.None {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "stale decoder cursor");
    }
    if !goose_wire_borrowed::context_valid(cursor.borrowing, ws) { return false; }
    var slot = cursor.slot;
    var depth: u32 = 0;
    loop {
        let record = ws.cursors[slot];
        if record.parent == 0xFFFFFFFF { break; }
        if record.parent >= slot || record.parent >= ws.cursors.len ||
           ws.cursors[record.parent].version != record.parent_version {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "parent cursor has advanced");
        }
        slot = record.parent;
        depth++;
        if depth > ws.limits.depth {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "decoder cursor depth exceeded");
        }
    }
    return true;
}
fn make(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&,
        borrowing: goose_wire_borrowed::Context = goose_wire_borrowed::Context.None) -> Cursor, bool {
    let readable = if value.owner.domain == goose_wire_model::Domain.Model { value.owner.model_human_readable }
        else { goose_wire_model::capabilities(value.owner.format).human_readable };
    let result = Cursor { value, ws.cursors.len as u32, ws.generation, ws.cursor_identity, ws.identity, readable, borrowing };
    let token, ok = goose_wire_tape::read(value, ws);
    if !ok { return result, false; }
    if !goose_wire_borrowed::context_valid(borrowing, ws) { return result, false; }
    if ws.cursor_identity == 0xFFFFFFFFFFFFFFFF || ws.cursors.len as u64 >= 0xFFFFFFFF {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "cursor identity exhausted");
        return result, false;
    }
    if !goose_wire_workspace::reserve(ws, 46, 0) { return result, false; }
    ws.cursors.push(goose_wire_workspace::CursorRecord { identity: ws.cursor_identity, position: value.index, end: token.next });
    ws.cursor_identity++;
    return result, true;
}
// This is the retained structural edge advance, not a subtree validation or
// metadata read. Generated slot preparation and array iteration use it at the
// actual token.next load. Disabled observation adds one predictable bound-zero
// branch per advance, no allocation/copy or extra retained-token access.
fn structural_next(parent: const Cursor&, index: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> u32, bool {
    let next = parent.value.owner.tokens[index].next;
    if ws.test_failure_plan.traversal_limit != 0 &&
       !goose_wire_workspace::test_traversal_edge(ws, parent.value.owner.identity,
           parent.value.epoch, parent.value.index, index, next) { return next, false; }
    return next, true;
}
// Atomic root arrays save completed subtree ranges in the independent codec
// workspace. The first still-open child bounds the prefix: some binary parsers
// initialize next to index+1 before a compound has received any of its children.
// No public ValueRef or callback is issued against an unfinished document.
fn stage_sequence(doc: goose_wire_tape::DocumentOwner&, parser: goose_wire_workspace::DecodeWorkspace&,
                  ws: goose_wire_workspace::DecodeWorkspace&, maximum: u64) -> bool {
    if doc.tokens.len == 0 { return true; }
    if doc.tokens[0].kind != goose_wire_model::SEQUENCE && doc.tokens[0].kind != goose_wire_model::TUPLE { return true; }
    let stop = if parser.frames.len > 1 { parser.frames[1].token } else { doc.tokens.len as u32 };
    var at: u32 = if ws.slots.len == 0 { 1 } else { ws.slots[ws.slots.len - 1].end };
    while at < stop {
        let offset = doc.spans[at].start;
        if ws.slots.len as u64 >= maximum {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, offset, "array extent exceeded");
        }
        let end = doc.tokens[at].next;
        if end <= at || end > stop {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, offset, "invalid completed sequence range");
        }
        let slot = goose_wire_workspace::Slot { ws.slots.len as u32, at, end, true };
        if !goose_wire_workspace::reserve(ws, storage_size(slot) as u64, offset) { return false; }
        ws.slots.push(slot);
        at = end;
    }
    return true;
}
fn sequence_next(parent: const Cursor&, index: u32, ordinal: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> u32, bool {
    if parent.value.index != 0 || ws.slots.len == 0 { return structural_next(parent, index, ws); }
    if ordinal >= ws.slots.len as u64 || ws.slots[ordinal as i64].start != index {
        return index, goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "array construction slots changed");
    }
    return ws.slots[ordinal as i64].end, true;
}
fn peek(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Token, bool {
    if !check(cursor, ws) { return goose_wire_model::Token { 0 }, false; }
    let record = ws.cursors[cursor.slot];
    if record.phase != 0 || record.position >= record.end {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "value cursor has already been opened or consumed");
        return goose_wire_model::Token { 0 }, false;
    }
    // Constant cursor metadata peeks are reported separately, never mistaken
    // for iteration over retained descendants.
    if ws.test_failure_plan.traversal_limit != 0 &&
       !goose_wire_workspace::test_traversal_metadata_peek(ws) { return goose_wire_model::Token { 0 }, false; }
    return cursor.value.owner.tokens[record.position], true;
}
fn consume(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !check(cursor, ws) { return false; }
    let record .= ws.cursors[cursor.slot];
    if record.phase != 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "cannot consume an open child cursor");
    }
    record.position = record.end;
    record.phase = 3;
    return true;
}
fn mismatch(ws: goose_wire_workspace::DecodeWorkspace&, expected: u8, observed: u8) -> bool {
    if ws.error.category == goose_wire_error::Category.None {
        ws.error.expected = expected;
        ws.error.observed = observed;
    }
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "unexpected model kind");
}
// Project only at the typed read. Dynamic access, text targets and map
// iteration keep the original spelling and never pay for type inference.
fn text_scalar(cursor: Cursor, kind: u8) -> bool {
    if kind != goose_wire_model::TEXT || (cursor.value.owner.profile & goose_wire_model::TEXT_RECORD) == 0 { return false; }
    let format = cursor.value.owner.format;
    return format == goose_wire_model::Format.URLEncoded || format == goose_wire_model::Format.CSV || format == goose_wire_model::Format.TSV;
}
fn boolean(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> bool, bool {
    let token, ok = peek(cursor, ws);
    if !ok { return false, false; }
    if text_scalar(cursor, token.kind) {
        let bytes, valid = goose_wire_tape::bytes(cursor.value, ws);
        if !valid || !goose_wire_workspace::work(ws, min(5, token.b), 0) { return false, false; }
        if bytes == "true" { return true, consume(cursor, ws); }
        if bytes == "false" { return false, consume(cursor, ws); }
    }
    if token.kind != goose_wire_model::BOOL {
        mismatch_value(cursor, ws, goose_wire_model::BOOL, token.kind);
        return false, false;
    }
    if token.a > 1 {
        fail_value(cursor, ws, goose_wire_error::Category.Range, "invalid Boolean payload");
        return false, false;
    }
    return token.a != 0, consume(cursor, ws);
}
fn integer_decimal(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> const u8[:], bool {
    let text, valid = goose_wire_tape::bytes(value, ws);
    if !valid { return text, false; }
    if !goose_wire_number::admit_bytes(0, text.len as u64, ws, 0) ||
       !goose_wire_workspace::work(ws, text.len as u64, 0) {
        return text, decorate_error(value, ws);
    }
    return text, true;
}
fn unsigned128(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_integer::UInt128, bool {
    let token, ok = peek(cursor, ws);
    if !ok { return goose_wire_integer::UInt128 { 0, 0 }, false; }
    var value = goose_wire_integer::UInt128 { 0, 0 };
    var fits = true;
    if token.kind == goose_wire_model::TAG && cursor.value.owner.format == goose_wire_model::Format.CBOR {
        let converted, accepted = goose_wire_cbor::as_u128(cursor.value, ws);
        if !accepted { return converted, false; }
        return converted, consume(cursor, ws);
    }
    if token.kind >= goose_wire_model::U8 && token.kind <= goose_wire_model::U128 {
        value = goose_wire_integer::UInt128 { token.a, token.b };
    } else if token.kind >= goose_wire_model::I8 && token.kind <= goose_wire_model::I128 {
        let converted, valid = goose_wire_integer::to_unsigned(goose_wire_integer::Int128 { token.a, token.b });
        value = converted;
        fits = valid;
    } else if token.kind == goose_wire_model::DECIMAL || text_scalar(cursor, token.kind) {
        let text, valid = integer_decimal(cursor.value, ws);
        if !valid { return value, false; }
        let converted, accepted = goose_wire_integer::parse_decimal(text);
        value = converted;
        fits = accepted;
    } else {
        mismatch_value(cursor, ws, goose_wire_model::U128, token.kind);
        return value, false;
    }
    if !fits {
        fail_value(cursor, ws, goose_wire_error::Category.Range, "integer does not fit UInt128");
        return value, false;
    }
    return value, consume(cursor, ws);
}
fn signed128(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_integer::Int128, bool {
    let token, ok = peek(cursor, ws);
    if !ok { return goose_wire_integer::Int128 { 0, 0 }, false; }
    var value = goose_wire_integer::Int128 { 0, 0 };
    var fits = true;
    if token.kind == goose_wire_model::TAG && cursor.value.owner.format == goose_wire_model::Format.CBOR {
        let converted, accepted = goose_wire_cbor::as_i128(cursor.value, ws);
        if !accepted { return converted, false; }
        return converted, consume(cursor, ws);
    }
    if token.kind >= goose_wire_model::I8 && token.kind <= goose_wire_model::I128 {
        value = goose_wire_integer::Int128 { token.a, token.b };
    } else if token.kind >= goose_wire_model::U8 && token.kind <= goose_wire_model::U128 {
        let converted, valid = goose_wire_integer::to_signed(goose_wire_integer::UInt128 { token.a, token.b });
        value = converted;
        fits = valid;
    } else if token.kind == goose_wire_model::DECIMAL || text_scalar(cursor, token.kind) {
        let text, valid = integer_decimal(cursor.value, ws);
        if !valid { return value, false; }
        let converted, accepted = goose_wire_integer::parse_signed_decimal(text);
        value = converted;
        fits = accepted;
    } else {
        mismatch_value(cursor, ws, goose_wire_model::I128, token.kind);
        return value, false;
    }
    if !fits {
        fail_value(cursor, ws, goose_wire_error::Category.Range, "integer does not fit Int128");
        return value, false;
    }
    return value, consume(cursor, ws);
}
fn unsigned(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&, bits: u32) -> u64, bool {
    if bits != 8 && bits != 16 && bits != 32 && bits != 64 {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "invalid native unsigned width");
        return 0, false;
    }
    let value, ok = unsigned128(cursor, ws);
    if !ok { return 0, false; }
    if value.hi != 0 || (bits < 64 && value.lo >> bits != 0) {
        fail_value(cursor, ws, goose_wire_error::Category.Range, "integer narrowing overflow");
        return 0, false;
    }
    return value.lo, true;
}
fn signed(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&, bits: u32) -> i64, bool {
    if bits != 8 && bits != 16 && bits != 32 && bits != 64 {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "invalid native signed width");
        return 0, false;
    }
    let wide, ok = signed128(cursor, ws);
    if !ok { return 0, false; }
    let value, fits = goose_wire_integer::to_i64(wide);
    if !fits || (bits < 64 && (value < -(1 as i64 << (bits - 1)) || value > (1 as i64 << (bits - 1)) - 1)) {
        fail_value(cursor, ws, goose_wire_error::Category.Range, "integer narrowing overflow");
        return 0, false;
    }
    return value, true;
}
fn span(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&, expected: u8) -> const u8[:], bool {
    let token, ok = peek(cursor, ws);
    if !ok { return cursor.value.owner.bytes[..0], false; }
    if token.kind != expected || (expected != goose_wire_model::TEXT && expected != goose_wire_model::BYTES) {
        mismatch_value(cursor, ws, expected, token.kind);
        return cursor.value.owner.bytes[..0], false;
    }
    let value, accepted = goose_wire_tape::bytes(cursor.value, ws);
    if !accepted { return value, false; }
    return value, consume(cursor, ws);
}
fn text(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> const u8[:], bool {
    return span(cursor, ws, goose_wire_model::TEXT);
}
fn bytes(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> const u8[:], bool {
    return span(cursor, ws, goose_wire_model::BYTES);
}
fn unit(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let token, ok = peek(cursor, ws);
    if !ok { return false; }
    if token.kind != goose_wire_model::UNIT && token.kind != goose_wire_model::UNIT_STRUCT && token.kind != goose_wire_model::NULL {
        return mismatch_value(cursor, ws, goose_wire_model::UNIT, token.kind);
    }
    return consume(cursor, ws);
}
fn open(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&, associative: bool) -> bool {
    let token, ok = peek(cursor, ws);
    if !ok { return false; }
    if !goose_wire_model::compound(token.kind) || goose_wire_model::associative(token.kind) != associative {
        return mismatch_value(cursor, ws, if associative { goose_wire_model::MAP } else { goose_wire_model::SEQUENCE }, token.kind);
    }
    let record .= ws.cursors[cursor.slot];
    record.position++;
    record.remaining = token.c * (if associative { 2 } else { 1 });
    record.kind = token.kind;
    record.phase = 1;
    return true;
}
fn child(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&, phase: u8) -> Cursor, bool {
    if !check(cursor, ws) { return cursor, false; }
    let parent = ws.cursors[cursor.slot];
    if parent.phase != 1 {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "compound has an unfinished child");
        return cursor, false;
    }
    let is_map = goose_wire_model::associative(parent.kind);
    if (phase == 0 && is_map) || (phase != 0 && !is_map) ||
       (phase == 1 && parent.remaining % 2 != 0) || (phase == 2 && parent.remaining % 2 == 0) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "map key/value access is out of order");
        return cursor, false;
    }
    if parent.remaining == 0 { return cursor, false; }
    let value = goose_wire_tape::ValueRef { cursor.value.owner, cursor.value.epoch, parent.position };
    let result, ok = make(value, ws, cursor.borrowing);
    if !ok { return result, false; }
    ws.cursors[result.slot].parent = cursor.slot;
    ws.cursors[result.slot].parent_version = parent.version;
    ws.cursors[cursor.slot].phase = 2;
    return result, true;
}
fn next_element(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> Cursor, bool { return child(cursor, ws, 0); }
fn next_key(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> Cursor, bool { return child(cursor, ws, 1); }
fn next_value(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> Cursor, bool { return child(cursor, ws, 2); }
fn finish_child(parent: Cursor, child: Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !check(parent, ws) || !check(child, ws) { return false; }
    let record = ws.cursors[child.slot];
    if record.parent != parent.slot || record.phase != 3 || record.position != record.end ||
       ws.cursors[parent.slot].phase != 2 || ws.cursors[parent.slot].remaining == 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "child was not completely consumed");
    }
    if ws.cursors[parent.slot].version == 0xFFFFFFFFFFFFFFFF {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "cursor generation exhausted");
    }
    ws.cursors[parent.slot].version++;
    ws.cursors[parent.slot].position = record.end;
    ws.cursors[parent.slot].remaining--;
    ws.cursors[parent.slot].phase = 1;
    return true;
}
fn close(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !check(cursor, ws) { return false; }
    let record .= ws.cursors[cursor.slot];
    if record.phase != 1 || record.remaining != 0 || record.position != record.end {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "compound returned with unread children");
    }
    record.phase = 3;
    return true;
}
fn ignored_any(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !check(cursor, ws) { return false; }
    if !goose_wire_model::capabilities(cursor.value.owner.format).self_describing &&
       cursor.value.owner.domain != goose_wire_model::Domain.Model {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "source cannot discover an arbitrary value boundary");
    }
    return consume(cursor, ws);
}
fn skip_remaining(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !check(cursor, ws) { return false; }
    let record .= ws.cursors[cursor.slot];
    if record.phase != 1 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "cannot skip a pending child");
    }
    record.position = record.end;
    record.remaining = 0;
    return close(cursor, ws);
}
// A seed intentionally updates caller state; on failure its accepted prefix is
// retained. Transactional seeds implement begin/commit/rollback in their callback.
fn with_seed<S, F>(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&, state: S&) -> bool {
    if !check(cursor, ws) { return false; }
    if ws.cursors[cursor.slot].phase != 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "seed requires an unread value");
    }
    if !goose_wire_workspace::test_failure(ws, goose_wire_model::TestFailurePoint.Conversion, 0) { return false; }
    if !F(cursor, ws, state) {
        if ws.error.category == goose_wire_error::Category.None {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "seed rejected its value");
        }
        return false;
    }
    return value_complete(cursor, ws);
}
fn value_complete(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !check(cursor, ws) { return false; }
    let record = ws.cursors[cursor.slot];
    if record.phase != 3 || record.position != record.end {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "decoder returned before consuming its value");
    }
    return true;
}
fn complete(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !value_complete(cursor, ws) { return false; }
    if ws.cursors[cursor.slot].parent != 0xFFFFFFFF {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "root decoder has unread content");
    }
    ws.state = goose_wire_model::State.Complete;
    return true;
}

fn float32(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> f32, bool {
    let token, ok = peek(cursor, ws);
    if !ok { return 0.0, false; }
    var value: f32 = 0.0;
    if token.kind == goose_wire_model::F16 { value = goose_wire_number::widen_half(token.a as u16); }
    else if token.kind == goose_wire_model::F32 { value = binary::f32_of_bits(token.a as u32); }
    else if token.kind == goose_wire_model::F64 { value = binary::f64_of_bits(token.a) as f32; }
    else if token.kind == goose_wire_model::DECIMAL || text_scalar(cursor, token.kind) {
        let text, text_ok = goose_wire_tape::bytes(cursor.value, ws);
        if !text_ok { return 0.0, false; }
        let parsed, valid = goose_wire_number::parse_f32(text, ws);
        if !valid { decorate_error(cursor.value, ws); return 0.0, false; }
        value = parsed;
    } else {
        mismatch_value(cursor, ws, goose_wire_model::F32, token.kind);
        return 0.0, false;
    }
    return value, consume(cursor, ws);
}
fn float64(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> f64, bool {
    let token, ok = peek(cursor, ws);
    if !ok { return 0.0, false; }
    var value: f64 = 0.0;
    if token.kind == goose_wire_model::F16 { value = goose_wire_number::widen_half(token.a as u16); }
    else if token.kind == goose_wire_model::F32 { value = binary::f32_of_bits(token.a as u32); }
    else if token.kind == goose_wire_model::F64 { value = binary::f64_of_bits(token.a); }
    else if token.kind == goose_wire_model::DECIMAL || text_scalar(cursor, token.kind) {
        let text, text_ok = goose_wire_tape::bytes(cursor.value, ws);
        if !text_ok { return 0.0, false; }
        let parsed, valid = goose_wire_number::parse_f64(text, ws);
        if !valid { decorate_error(cursor.value, ws); return 0.0, false; }
        value = parsed;
    } else {
        mismatch_value(cursor, ws, goose_wire_model::F64, token.kind);
        return 0.0, false;
    }
    return value, consume(cursor, ws);
}
fn character(cursor: Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Char, bool {
    let token, ok = peek(cursor, ws);
    if !ok { return goose_wire_model::Char { 0 }, false; }
    var scalar: u32 = 0;
    if token.kind == goose_wire_model::CHAR {
        if token.a > 0x10FFFF || !goose_wire_model::is_scalar(token.a as u32) {
            fail_value(cursor, ws, goose_wire_error::Category.InvalidText, "invalid Char scalar");
            return goose_wire_model::Char { 0 }, false;
        }
        scalar = token.a as u32;
    } else if token.kind == goose_wire_model::TEXT {
        let text, text_ok = goose_wire_tape::bytes(cursor.value, ws);
        if !text_ok { return goose_wire_model::Char { 0 }, false; }
        let parsed, end, valid = goose_wire_unicode::scan_scalar(text, 0);
        if !valid || end != text.len {
            fail_value(cursor, ws, goose_wire_error::Category.InvalidText, "Char text must contain one scalar");
            return goose_wire_model::Char { 0 }, false;
        }
        scalar = parsed;
    } else {
        mismatch_value(cursor, ws, goose_wire_model::CHAR, token.kind);
        return goose_wire_model::Char { 0 }, false;
    }
    return goose_wire_model::Char { scalar }, consume(cursor, ws);
}

fn is_human_readable(cursor: Cursor) -> bool { return cursor.readable; }
