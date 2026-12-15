namespace goose_wire_cbor;
import std;
import binary;
import model;
import error;
import workspace;
import tape;
import integer;
import unicode;
import cbor_keys;
import decode;
import piece_graph;

// Profiles preserve generic tags: tag 2/3 are interpreted only by the
// explicit integer accessors, not by parsing or semantic key equality.
struct Options { deterministic: bool = false, indefinite: bool = false }
struct Cursor { position: i64 = 0, child_admitted: bool = false }
fn take(input: const u8[:], cursor: Cursor&, size: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let offset = cursor.position as u64;
    if size > (input.len - cursor.position) as u64 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnexpectedEnd, input.len as u64, "truncated CBOR item");
    }
    if !goose_wire_workspace::work(ws, size, offset) || !goose_wire_workspace::admit_input(ws, size, offset) { return false; }
    cursor.position += size as i64;
    return true;
}
fn argument(input: const u8[:], cursor: Cursor&, info: u8, ws: goose_wire_workspace::DecodeWorkspace&) -> u64, bool {
    if info < 24 { return info as u64, true; }
    if info >= 28 {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, (cursor.position - 1) as u64, "reserved CBOR additional information");
        return 0, false;
    }
    let count: u64 = 1 << (info - 24);
    let at = cursor.position;
    if !take(input, cursor, count, ws) { return 0, false; }
    if count == 1 { return input[at] as u64, true; }
    if count == 2 { return binary::u16be(input, at) as u64, true; }
    if count == 4 { return binary::u32be(input, at) as u64, true; }
    return binary::u64be(input, at), true;
}
fn string_chunk(input: const u8[:], cursor: Cursor&, owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
                major: u8, length: u64, total: u64) -> bool {
    let at = cursor.position;
    if !goose_wire_model::within(total, length, ws.limits.string_bytes) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, at as u64, "CBOR string byte limit exceeded");
    }
    if !take(input, cursor, length, ws) { return false; }
    let bytes = input[at..cursor.position];
    if major == 3 && !goose_wire_unicode::validate_text(bytes, ws, at as u64) { return false; }
    return goose_wire_tape::append_bytes(owner, ws, bytes, at as u64, major == 3);
}
fn parse_string(input: const u8[:], cursor: Cursor&, owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
                major: u8, info: u8, length: u64, offset: u64) -> bool {
    let start = owner.bytes.len as u64;
    if info != 31 {
        if !string_chunk(input, cursor, owner, ws, major, length, 0) { return false; }
    } else {
        while true {
            let at = cursor.position;
            if !take(input, cursor, 1, ws) { return false; }
            let head = input[at];
            if head == 255 { break; }
            if head >> 5 != major || head & 31 >= 28 {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, at as u64, "indefinite string requires definite same-type chunks");
            }
            let size, ok = argument(input, cursor, head & 31, ws);
            if !ok || !string_chunk(input, cursor, owner, ws, major, size, owner.bytes.len as u64 - start) { return false; }
        }
    }
    return goose_wire_tape::append_span(owner, ws, goose_wire_model::Token {
        kind: if major == 2 { goose_wire_model::BYTES } else { goose_wire_model::TEXT },
        next: owner.tokens.len as u32 + 1, a: start, b: owner.bytes.len as u64 - start }, offset, cursor.position as u64);
}
fn parse_raw(input: const u8[:], cursor: Cursor&, owner: goose_wire_tape::DocumentOwner&,
             ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let base = ws.frames.len;
    loop {
        cursor.child_admitted = false;
        // Close completed containers before accepting another child.
        if ws.frames.len > base {
            let last = ws.frames.len - 1;
            let frame = ws.frames[last];
            var close = frame.state == 0 && frame.count == frame.mark;
            if frame.state == 1 && cursor.position < input.len && input[cursor.position] == 255 {
                if frame.kind == 5 && frame.count % 2 != 0 {
                    return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, cursor.position as u64, "CBOR map ends without a value");
                }
                if !take(input, cursor, 1, ws) { return false; }
                close = true;
            }
            if close {
                owner.tokens[frame.token as i64].next = owner.tokens.len as u32;
                owner.tokens[frame.token as i64].c = if frame.kind == 5 { frame.count / 2 } else { frame.count };
                if !goose_wire_tape::close_span(owner, ws, frame.token, cursor.position as u64) { return false; }
                ws.frames.pop();
                ws.accounting.scratch_bytes -= 30;
                continue;
            }
            let limit = if frame.kind == 5 { ws.limits.members } else if frame.kind == 6 { 1 } else { ws.limits.elements };
            if (if frame.kind == 5 { frame.count / 2 } else { frame.count }) >= limit &&
               (frame.kind != 5 || frame.count % 2 == 0) {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, cursor.position as u64, "CBOR container count limit exceeded");
            }
        } else if owner.tokens.len != 0 { return true; }
        let at = cursor.position;
        if !take(input, cursor, 1, ws) { return false; }
        let head = input[at];
        let major = head >> 5;
        let info = head & 31;
        if info >= 28 && info <= 30 || info == 31 && (major < 2 || major > 5) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, at as u64, "illegal CBOR break or reserved additional information");
        }
        var value: u64 = 0;
        if info != 31 {
            let decoded, ok = argument(input, cursor, info, ws);
            if !ok { return false; }
            value = decoded;
        }
        if ws.frames.len > base {
            let parent = ws.frames.len - 1;
            if ws.frames[parent].kind == 5 && ws.frames[parent].count % 2 == 0 {
                ws.frames[parent].position = owner.tokens.len as u64;
            }
            ws.frames[parent].count++;
        }
        cursor.child_admitted = true;
        if major == 2 || major == 3 {
            if !parse_string(input, cursor, owner, ws, major, info, value, at as u64) { return false; }
            continue;
        }
        var token = goose_wire_model::Token { kind: goose_wire_model::U64, next: owner.tokens.len as u32 + 1, a: value };
        if major == 1 {
            token.kind = if value <= 0x7FFFFFFFFFFFFFFF { goose_wire_model::I64 } else { goose_wire_model::I128 };
            token.a = ~value;
            token.b = 0xFFFFFFFFFFFFFFFF;
        } else if major == 4 || major == 5 || major == 6 {
            token.kind = if major == 4 { goose_wire_model::SEQUENCE } else if major == 5 { goose_wire_model::MAP } else { goose_wire_model::TAG };
            token.a = if major == 6 { value } else { 0 };
            let limit = if major == 5 { ws.limits.members } else { ws.limits.elements };
            if major != 6 && info != 31 && value > limit {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, at as u64, "CBOR declared container count exceeds limit");
            }
            if major == 5 && info != 31 && value > 0x7FFFFFFFFFFFFFFF {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, at as u64, "CBOR map count overflows child count");
            }
            let expected = if major == 6 { 1 } else if major == 5 { value * 2 } else { value };
            let index = owner.tokens.len as u32;
            if !goose_wire_tape::append_span(owner, ws, token, at as u64, cursor.position as u64) ||
               !goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame {
                   kind: major, state: if info == 31 { 1 } else { 0 }, token: index, mark: expected, position: at as u64 }, at as u64) { return false; }
            continue;
        } else if major == 7 {
            if info == 24 && value < 32 {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, (cursor.position - 1) as u64, "two-byte CBOR simple value below 32 is reserved");
            }
            token.kind = goose_wire_model::SIMPLE;
            if info == 25 { token.kind = goose_wire_model::F16; }
            else if info == 26 { token.kind = goose_wire_model::F32; }
            else if info == 27 { token.kind = goose_wire_model::F64; }
            else if value == 20 || value == 21 { token.kind = goose_wire_model::BOOL; token.a = value - 20; }
            else if value == 22 { token.kind = goose_wire_model::NULL; token.a = 0; }
        }
        if !goose_wire_tape::append_span(owner, ws, token, at as u64, cursor.position as u64) { return false; }
    }
}
// The active child may still be reading its header, before the frame's
// count advances. Copy the path while its frames and key spans are live.
fn error_path(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, base: i64, child_admitted: bool) {
    if ws.error.category == goose_wire_error::Category.None || ws.error.path.len != 0 { return; }
    for frame, index in ws.frames {
        if index < base { continue; }
        if ws.error.path.len == 128 { break; }
        let admitted = index != ws.frames.len - 1 || child_admitted;
        let child = if admitted && frame.count != 0 { frame.count - 1 } else { frame.count };
        if frame.kind == 4 {
            ws.error.path.push(goose_wire_error::Segment { goose_wire_error::SegmentKind.Index, child });
        } else if frame.kind == 5 {
            var segment = goose_wire_error::Segment { goose_wire_error::SegmentKind.Key, child / 2 };
            if child % 2 != 0 && frame.position < doc.tokens.len as u64 {
                let key = doc.tokens[frame.position as i64];
                if key.kind == goose_wire_model::TEXT {
                    segment.kind = goose_wire_error::SegmentKind.Field;
                    goose_wire_error::set_excerpt(segment, doc.bytes[(key.a as i64)..((key.a + key.b) as i64)]);
                } else { goose_wire_error::describe_key(segment, key); }
            }
            ws.error.path.push(segment);
        }
    }
}
fn decode(input: const u8[:], owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
          limits: goose_wire_model::Limits, exact: bool) -> u64, bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.CBOR, limits, 0) { return 0, false; }
    if !goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Wire, 1) { return 0, false; }
    let saved = goose_wire_workspace::mark(ws);
    var cursor = Cursor {};
    var ok = parse_raw(input, cursor, owner, ws);
    if !ok { error_path(owner, ws, saved.frames, cursor.child_admitted); }
    if ok && exact && cursor.position != input.len {
        ok = goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, cursor.position as u64, "trailing CBOR input");
    }
    if ok {
        var keys = goose_wire_cbor_keys::SemanticKeyView {};
        ok = goose_wire_cbor_keys::build(keys, owner, ws);
    }
    if !ok && ws.error.has_token && ws.error.token as u64 < owner.spans.len as u64 {
        ws.error.offset = owner.spans[ws.error.token].start;
    }
    if !goose_wire_workspace::restore(ws, saved) { return cursor.position as u64, false; }
    owner.source_length = cursor.position as u64;
    if ok {
        ok = goose_wire_tape::finalize(owner, ws);
        if !ok && !goose_wire_workspace::restore(ws, saved) { return cursor.position as u64, false; }
    }
    if ok { ws.state = goose_wire_model::State.Complete; owner.validation_flags = goose_wire_tape::VALID_SYNTAX | goose_wire_tape::VALID_UTF8 | goose_wire_tape::VALID_DUPLICATE_KEYS; }
    return cursor.position as u64, ok;
}
fn parse_document(input: const u8[:], owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
                  limits: goose_wire_model::Limits) -> bool {
    let consumed, ok = decode(input, owner, ws, limits, true);
    return ok;
}
fn decode_next(input: const u8[:], owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
               limits: goose_wire_model::Limits) -> u64, bool { return decode(input, owner, ws, limits, false); }

// Explicit standard-bignum interpretation. Generic parsing retains the tag,
// including arbitrarily large magnitudes within the ordinary string budget.
fn integer_argument(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_integer::UInt128, bool, bool {
    let token, valid = goose_wire_tape::read(value, ws);
    if !valid { return goose_wire_integer::UInt128 { 0, 0 }, false, false; }
    if token.kind >= goose_wire_model::U8 && token.kind <= goose_wire_model::U128 {
        return goose_wire_integer::UInt128 { token.a, token.b }, false, true;
    }
    if token.kind >= goose_wire_model::I8 && token.kind <= goose_wire_model::I128 {
        let negative = token.b >> 63 != 0;
        return goose_wire_integer::UInt128 { if negative { ~token.a } else { token.a },
                                       if negative { ~token.b } else { token.b } }, negative, true;
    }
    if token.kind != goose_wire_model::TAG || (token.a != 2 && token.a != 3) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "expected CBOR integer or standard bignum");
        goose_wire_decode::decorate_error(value, ws);
        return goose_wire_integer::UInt128 { 0, 0 }, false, false;
    }
    let child = goose_wire_tape::ValueRef { value.owner, value.epoch, value.index + 1 };
    let payload, readable = goose_wire_tape::read(child, ws);
    if !readable { return goose_wire_integer::UInt128 { 0, 0 }, false, false; }
    if payload.kind != goose_wire_model::BYTES {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "CBOR bignum tag requires a byte string");
        goose_wire_decode::decorate_error(child, ws);
        return goose_wire_integer::UInt128 { 0, 0 }, false, false;
    }
    if payload.b > ws.limits.numeric_bytes {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "CBOR bignum numeric byte limit exceeded");
        goose_wire_decode::decorate_error(child, ws);
        return goose_wire_integer::UInt128 { 0, 0 }, false, false;
    }
    var number = goose_wire_integer::UInt128 { 0, 0 };
    for byte in value.owner.bytes[(payload.a as i64)..((payload.a + payload.b) as i64)] {
        if !goose_wire_workspace::work(ws, 1, 0) { goose_wire_decode::decorate_error(child, ws); return number, false, false; }
        if number.hi >> 56 != 0 {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "CBOR bignum exceeds 128 bits");
            goose_wire_decode::decorate_error(child, ws);
            return number, false, false;
        }
        number = goose_wire_integer::shift_left(number, 8);
        number.lo |= byte as u64;
    }
    return number, token.a == 3, true;
}
fn as_u128(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_integer::UInt128, bool {
    let argument, negative, ok = integer_argument(value, ws);
    if !ok { return argument, false; }
    if negative {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "negative CBOR integer does not fit unsigned target");
        goose_wire_decode::decorate_error(value, ws);
        return argument, false;
    }
    return argument, true;
}
fn as_i128(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_integer::Int128, bool {
    let argument, negative, ok = integer_argument(value, ws);
    if !ok { return goose_wire_integer::Int128 { 0, 0 }, false; }
    if argument.hi >> 63 != 0 {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "CBOR integer exceeds signed 128-bit range");
        goose_wire_decode::decorate_error(value, ws);
        return goose_wire_integer::Int128 { 0, 0 }, false;
    }
    return goose_wire_integer::Int128 { if negative { ~argument.lo } else { argument.lo },
                                  if negative { ~argument.hi } else { argument.hi } }, true;
}

// Container output pieces retain each scalar/header once. Child references
// are indices; canonical sorting never serializes a value a second time.
struct Piece { offset: u64 = 0, length: u64 = 0, start: u64 = 0, count: u64 = 0, size: u64 = 0, stop: bool = false }
struct KeySpan { token: u32 = 0, offset: u64 = 0, length: u64 = 0 }
root struct Output {
    identity: u64 = goose_wire_model::issue_identity(),
    epoch: u64 = 0,
    published: bool = false,
    root: u32 = 0,
    end: u32 = 0,
    workspace_id: u64 = 0,
    workspace_generation: u64 = 0,
    options_id: u64 = 0,
    limits: goose_wire_model::Limits = goose_wire_model::Limits {},
    name_profile: goose_wire_model::DynamicNameProfile = goose_wire_model::DynamicNameProfile.HostSecret,
    name_binding: u64 = 0,
    saved: goose_wire_workspace::Mark = goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 },
    spool: u8[>..<] = [],
    pieces: Piece[>..<] = [],
    children: u32[>..<] = [],
    keybytes: u8[>..<] = [],
    keys: KeySpan[>..<] = [],
    temporary: KeySpan[>..<] = []
}
fn emit<A>(out: A&, ws: goose_wire_workspace::DecodeWorkspace&, bytes: const u8[:]) -> bool {
    if !goose_wire_workspace::admit_native_bytes(ws, out.len as u64, bytes.len as u64, 0) { return false; }
    if !goose_wire_workspace::work(ws, bytes.len as u64, 0) ||
       !goose_wire_workspace::reserve(ws, bytes.len as u64, 0) { return false; }
    var at: i64 = 0;
    var copied = true;
    while at < bytes.len {
        let end = at + min(256, bytes.len - at);
        let count = (end - at) as u64;
        if !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.ByteSpool,
            count, false, 0) { copied = false; break; }
        out.append(bytes[at..end]);
        at = end;
        if !goose_wire_workspace::cancellation_probe(ws, count, 0) { copied = false; break; }
    }
    if !copied {
        goose_wire_workspace::release_scratch(ws, (bytes.len - at) as u64, 0);
        return false;
    }
    return true;
}
fn emit_byte<A>(out: A&, ws: goose_wire_workspace::DecodeWorkspace&, byte: u8) -> bool {
    if !goose_wire_workspace::admit_native_bytes(ws, out.len as u64, 1, 0) { return false; }
    if !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.ByteSpool, 1, 0) { return false; }
    out.push(byte);
    return true;
}
fn append_be<A>(out: A&, value: u64, size: u64) {
    var remaining = size;
    while remaining > 0 {
        remaining--;
        out.push(((value >> (remaining * 8)) & 255) as u8);
    }
}
fn emit_argument<A>(out: A&, ws: goose_wire_workspace::DecodeWorkspace&, major: u8, value: u64) -> bool {
    if value < 24 { return emit_byte(out, ws, (major << 5) | value as u8); }
    let size: u64 = if value <= 255 { 1 } else if value <= 65535 { 2 } else if value <= 0xFFFFFFFF { 4 } else { 8 };
    if !goose_wire_workspace::admit_native_bytes(ws, out.len as u64, size + 1, 0) { return false; }
    if !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.ByteSpool, size + 1, 0) { return false; }
    out.push((major << 5) | (if size == 1 { 24 } else if size == 2 { 25 } else if size == 4 { 26 } else { 27 }));
    append_be(out, value, size);
    return true;
}
fn needs_bignum(token: goose_wire_model::Token) -> bool {
    return (token.kind == goose_wire_model::U128 && token.b != 0) ||
           (token.kind == goose_wire_model::I128 && token.b != 0 && token.b != 0xFFFFFFFFFFFFFFFF);
}
fn bignum_bytes(bytes: u8[..16]&, argument: goose_wire_integer::UInt128) -> i64 {
    goose_wire_integer::write_u128be(bytes, argument);
    var start: i64 = 0;
    while bytes[start] == 0 { start++; }
    return start;
}
fn emit_integer<A>(out: A&, ws: goose_wire_workspace::DecodeWorkspace&, argument: goose_wire_integer::UInt128, negative: bool) -> bool {
    if argument.hi == 0 { return emit_argument(out, ws, if negative { 1 } else { 0 }, argument.lo); }
    var bytes: u8[..16] = [];
    let start = bignum_bytes(bytes, argument);
    if !goose_wire_workspace::admit_extent(ws, 0, (16 - start) as u64, ws.limits.string_bytes, 0,
            "CBOR bignum magnitude exceeds byte string limit") { return false; }
    if !emit_argument(out, ws, 6, if negative { 3 } else { 2 }) { return false; }
    return emit_argument(out, ws, 2, (16 - start) as u64) && emit(out, ws, bytes[start..]);
}
fn half_exact(bits: u64) -> u16, bool {
    let sign = ((bits >> 48) & 0x8000) as u16;
    let magnitude = bits & 0x7FFFFFFFFFFFFFFF;
    if magnitude == 0 { return sign, true; }
    if magnitude == 0x7FF0000000000000 { return sign | 0x7C00, true; }
    let exponent = ((bits >> 52) & 2047) as i64 - 1023;
    let fraction = bits & 0xFFFFFFFFFFFFF;
    if exponent >= -14 && exponent <= 15 && fraction & 0x3FFFFFFFFFF == 0 {
        return sign | ((exponent + 15) as u16 << 10) | (fraction >> 42) as u16, true;
    }
    if exponent >= -24 && exponent < -14 {
        let significand = 0x10000000000000 | fraction;
        let shift = (28 - exponent) as u32;
        if significand & ((1 as u64 << shift) - 1) == 0 {
            return sign | (significand >> shift) as u16, true;
        }
    }
    return 0, false;
}
fn emit_float<A>(out: A&, ws: goose_wire_workspace::DecodeWorkspace&, token: goose_wire_model::Token, deterministic: bool) -> bool {
    var kind = token.kind;
    var payload = token.a;
    if deterministic {
        let normalized = goose_wire_cbor_keys::float_node(token);
        if normalized.group == 4 { kind = goose_wire_model::F16; payload = 0x7E00; }
        else {
            let bits = goose_wire_cbor_keys::float_bits(token);
            let half, exact = half_exact(bits);
            if exact { kind = goose_wire_model::F16; payload = half as u64; }
            else {
                let value = binary::f64_of_bits(bits);
                let narrow = value as f32;
                if binary::bits_of_f64(narrow as f64) == bits {
                    kind = goose_wire_model::F32; payload = binary::bits_of_f32(narrow) as u64;
                } else { kind = goose_wire_model::F64; payload = bits; }
            }
        }
    }
    let size: u64 = if kind == goose_wire_model::F16 { 2 } else if kind == goose_wire_model::F32 { 4 } else { 8 };
    if !goose_wire_workspace::admit_native_bytes(ws, out.len as u64, size + 1, 0) { return false; }
    if !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.ByteSpool, size + 1, 0) { return false; }
    out.push(if size == 2 { 0xF9 } else if size == 4 { 0xFA } else { 0xFB });
    append_be(out, payload, size);
    return true;
}
// Drain has one extra transient scalar frame beyond the already-validated
// container depth. Do not charge that implementation detail as wire nesting.
fn push_drain_frame(ws: goose_wire_workspace::DecodeWorkspace&, token: u32) -> bool {
    if !goose_wire_workspace::reserve(ws, 30, 0) { return false; }
    ws.frames.push(goose_wire_workspace::Frame { token: token });
    return true;
}
fn drain<A>(output: Output&, root: u32, destination: A&, ws: goose_wire_workspace::DecodeWorkspace&, scratch: bool) -> bool {
    var saved = goose_wire_workspace::mark(ws);
    let original = destination.len;
    if !push_drain_frame(ws, root) { return false; }
    var ok = true;
    while ws.frames.len > saved.frames {
        let last = ws.frames.len - 1;
        let frame = ws.frames[last];
        let piece = output.pieces[frame.token as i64];
        if frame.state == 0 {
            if !goose_wire_workspace::admit_native_bytes(ws, destination.len as u64, piece.length, 0) { ok = false; break; }
            let bytes = output.spool[(piece.offset as i64)..((piece.offset + piece.length) as i64)];
            if scratch {
                // Probe each bounded copy block, not only at the end of a key.
                var at: i64 = 0;
                while at < bytes.len {
                    let end = at + min(256, bytes.len - at);
                    ok = goose_wire_workspace::key_work(ws, (end - at) as u64, 0);
                    if ok { ok = emit(destination, ws, bytes[at..end]); }
                    if !ok { break; }
                    at = end;
                }
            }
            else {
                var at: i64 = 0;
                while at < bytes.len {
                    let end = at + min(256, bytes.len - at);
                    let count = (end - at) as u64;
                    ok = goose_wire_workspace::admit_output(ws, count, 0);
                    if !ok { break; }
                    destination.append(bytes[at..end]);
                    at = end;
                    if !goose_wire_workspace::cancellation_probe(ws, count, 0) { ok = false; break; }
                }
            }
            if !ok { break; }
            ws.frames[last].state = 1;
        }
        if frame.position < piece.count {
            ws.frames[last].position++;
            let child = output.children[(piece.start + frame.position) as i64];
            if !push_drain_frame(ws, child) { ok = false; break; }
        } else {
            if piece.stop {
                if scratch {
                    ok = goose_wire_workspace::key_work(ws, 1, 0);
                    if ok { ok = emit_byte(destination, ws, 255); }
                }
                else {
                    ok = goose_wire_workspace::work(ws, 1, 0);
                    if ok { destination.push(255); ws.accounting.output_bytes++; }
                }
                if !ok { break; }
            }
            ws.frames.pop();
            ws.accounting.scratch_bytes -= 30;
        }
    }
    if scratch {
        saved.scratch_bytes += (destination.len - original) as u64;
        saved.components.byte_spool += (destination.len - original) as u64;
    }
    if !goose_wire_workspace::restore(ws, saved) { return false; }
    return ok;
}
fn key_compare(output: Output&, a: KeySpan, b: KeySpan, ws: goose_wire_workspace::DecodeWorkspace&) -> i32, bool {
    return goose_wire_cbor_keys::bytes_compare(output.keybytes[(a.offset as i64)..((a.offset + a.length) as i64)],
                                         output.keybytes[(b.offset as i64)..((b.offset + b.length) as i64)], ws);
}
fn map_children(output: Output&, owner: goose_wire_tape::DocumentOwner&, index: i64, piece: Piece&,
                ws: goose_wire_workspace::DecodeWorkspace&, deterministic: bool) -> bool {
    let token = owner.tokens[index];
    var child = index + 1;
    piece.start = output.children.len as u64;
    piece.count = token.c * 2;
    if !deterministic {
        for member in 0..token.c as i64 {
            if !goose_wire_workspace::work(ws, 1, 0) { return false; }
            if !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata, 8, false, 0) { return false; }
            output.children.push(child as u32);
            let value = owner.tokens[child].next;
            output.children.push(value);
            child = owner.tokens[value as i64].next as i64;
        }
        return true;
    }
    let first = output.keys.len;
    for member in 0..token.c as i64 {
        if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
        let offset = output.keybytes.len as u64;
        if !drain(output, child as u32, output.keybytes, ws, true) { return false; }
        if !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata, storage_size(KeySpan {}), false, 0) { return false; }
        output.keys.push(KeySpan { child as u32, offset, output.keybytes.len as u64 - offset });
        let value = owner.tokens[child].next;
        child = owner.tokens[value as i64].next as i64;
    }
    if !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata,
        (output.keys.len - output.temporary.len) as u64 * storage_size(KeySpan {}), false, 0) { return false; }
    output.temporary.resize(output.keys.len, KeySpan {});
    var width: u64 = 1;
    while width < token.c {
        var start: u64 = 0;
        while start < token.c {
            let middle = min(start + width, token.c);
            let end = min(middle + width, token.c);
            var a = start;
            var b = middle;
            var dest = start;
            while dest < end {
                if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
                var take_left = b == end;
                if a < middle && b < end {
                    let order, ok = key_compare(output, output.keys[first + a as i64], output.keys[first + b as i64], ws);
                    if !ok { return false; }
                    take_left = order <= 0;
                }
                if a == middle { take_left = false; }
                output.temporary[first + dest as i64] = if take_left { output.keys[first + a as i64] } else { output.keys[first + b as i64] };
                if take_left { a++; } else { b++; }
                dest++;
            }
            start = end;
        }
        for member in 0..token.c as i64 {
            if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
            output.keys[first + member] = output.temporary[first + member];
        }
        width *= 2;
    }
    for member in 0..token.c as i64 {
        if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
        let key = output.keys[first + member];
        if member != 0 {
            let order, ok = key_compare(output, output.keys[first + member - 1], key, ws);
            if !ok { return false; }
            if order == 0 {
                return goose_wire_workspace::normalization_collision(ws, 0, "normalization-stage collision in deterministic CBOR keys");
            }
        }
        if !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata, 8, false, 0) { return false; }
        output.children.push(key.token);
        output.children.push(owner.tokens[key.token as i64].next);
    }
    return true;
}
fn build_output(output: Output&, owner: goose_wire_tape::DocumentOwner&, root: u32,
                ws: goose_wire_workspace::DecodeWorkspace&, options: Options) -> bool {
    let count = owner.tokens.len as u64;
    if count > ws.limits.pieces {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "CBOR output piece limit exceeded");
    }
    // Piece, child, and key-sort metadata: bounded before any array growth.
    if count > ws.limits.scratch_bytes / 112 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "CBOR output metadata exceeds scratch budget");
    }
    if !goose_wire_workspace::reserve(ws, count * 112, 0) ||
       !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata,
           count * storage_size(Piece {}), false, 0) { return false; }
    output.pieces.resize(owner.tokens.len, Piece {});
    var i = owner.tokens[root as i64].next as i64;
    while i > root as i64 {
        i--;
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        let token = owner.tokens[i];
        var piece = Piece { offset: output.spool.len as u64 };
        var ok = true;
        if token.kind >= goose_wire_model::U8 && token.kind <= goose_wire_model::U128 {
            ok = emit_integer(output.spool, ws, goose_wire_integer::UInt128 { token.a, token.b }, false);
        } else if token.kind >= goose_wire_model::I8 && token.kind <= goose_wire_model::I128 {
            let negative = token.b >> 63 != 0;
            ok = emit_integer(output.spool, ws, goose_wire_integer::UInt128 {
                if negative { ~token.a } else { token.a }, if negative { ~token.b } else { token.b } }, negative);
        } else if token.kind == goose_wire_model::F16 || token.kind == goose_wire_model::F32 || token.kind == goose_wire_model::F64 {
            ok = emit_float(output.spool, ws, token, options.deterministic);
        } else if token.kind == goose_wire_model::TEXT || token.kind == goose_wire_model::BYTES {
            if token.b > ws.limits.string_bytes {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "CBOR string byte limit exceeded");
            }
            let bytes = owner.bytes[(token.a as i64)..((token.a + token.b) as i64)];
            if token.kind == goose_wire_model::TEXT && !goose_wire_unicode::validate_text(bytes, ws) { return false; }
            let major: u8 = if token.kind == goose_wire_model::TEXT { 3 } else { 2 };
            let indefinite = options.indefinite && !options.deterministic;
            if indefinite && !emit_byte(output.spool, ws, (major << 5) | 31) { return false; }
            ok = emit_argument(output.spool, ws, major, token.b) && emit(output.spool, ws, bytes);
            if ok && indefinite { ok = emit_byte(output.spool, ws, 255); }
        } else if token.kind == goose_wire_model::BOOL {
            if token.a > 1 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "invalid Boolean value"); }
            ok = emit_byte(output.spool, ws, if token.a == 0 { 0xF4 } else { 0xF5 });
        } else if token.kind == goose_wire_model::NULL { ok = emit_byte(output.spool, ws, 0xF6); }
        else if token.kind == goose_wire_model::SIMPLE {
            if token.a > 255 || token.a >= 24 && token.a < 32 {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, 0, "reserved CBOR simple value");
            }
            ok = emit_argument(output.spool, ws, 7, token.a);
        } else if token.kind == goose_wire_model::SEQUENCE || token.kind == goose_wire_model::MAP || token.kind == goose_wire_model::TAG {
            let major: u8 = if token.kind == goose_wire_model::SEQUENCE { 4 } else if token.kind == goose_wire_model::MAP { 5 } else { 6 };
            if major != 6 && token.c > (if major == 5 { ws.limits.members } else { ws.limits.elements }) {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "CBOR container count limit exceeded");
            }
            piece.stop = options.indefinite && !options.deterministic && major != 6;
            if major == 6 && token.c != 1 {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "CBOR tag requires exactly one child");
            }
            ok = if piece.stop { emit_byte(output.spool, ws, (major << 5) | 31) }
                 else { emit_argument(output.spool, ws, major, if major == 6 { token.a } else { token.c }) };
            if !ok { return false; }
            // Capture the header before key materialization touches other buffers.
            piece.length = output.spool.len as u64 - piece.offset;
            if major == 5 { ok = map_children(output, owner, i, piece, ws, options.deterministic); }
            else {
                piece.start = output.children.len as u64;
                piece.count = token.c;
                var child = i + 1;
                for n in 0..token.c as i64 {
                    if !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata, 4, false, 0) { return false; }
                    output.children.push(child as u32);
                    child = owner.tokens[child].next as i64;
                }
            }
        } else { return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "value has no CBOR wire mapping"); }
        if !ok { return false; }
        if piece.length == 0 { piece.length = output.spool.len as u64 - piece.offset; }
        piece.size = piece.length + (if piece.stop { 1 } else { 0 });
        for n in 0..piece.count as i64 {
            let child_size = output.pieces[output.children[piece.start as i64 + n] as i64].size;
            if !goose_wire_model::within(piece.size, child_size, ws.limits.output_bytes) {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "CBOR output byte limit exceeded");
            }
            piece.size += child_size;
        }
        if piece.size > ws.limits.output_bytes {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "CBOR output byte limit exceeded");
        }
        output.pieces[i] = piece;
    }
    return true;
}
// Explicit debug proof boundary; normal encode has no validation-pass cost.
fn debug_validate_output(output: Output&, root: u32, end: u32,
                         ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let saved = goose_wire_workspace::mark(ws);
    let base, admitted = goose_wire_piece_graph::prepare(ws, root, end, output.pieces.len as u64);
    if !admitted { return false; }
    var ok = true;
    for index in (root as i64)..(end as i64) {
        let piece .= output.pieces[index];
        if !goose_wire_workspace::work(ws, 1, 0) ||
           !goose_wire_piece_graph::span(ws, piece.offset, piece.length, output.spool.len as u64) { ok = false; break; }
        if !goose_wire_model::within(piece.start, piece.count, output.children.len as u64) {
            ok = goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, "output piece child range exceeds its table");
            break;
        }
        var size = piece.length;
        if piece.stop {
            if size == 0xFFFFFFFFFFFFFFFF {
                ok = goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, "output piece size overflows");
                break;
            }
            size++;
        }
        for position in (piece.start as i64)..((piece.start + piece.count) as i64) {
            let child = output.children[position];
            if !goose_wire_piece_graph::edge(ws, base, root, end, index as u32, child) { ok = false; break; }
            let child_size = output.pieces[child].size;
            if !goose_wire_model::within(size, child_size, 0xFFFFFFFFFFFFFFFF) {
                ok = goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, "output subtree size overflows");
                break;
            }
            size += child_size;
        }
        if !ok { break; }
        if size != piece.size {
            ok = goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, "output piece cached size is inconsistent");
            break;
        }
    }
    if ok { ok = goose_wire_piece_graph::complete(ws, base, root, end); }
    if !goose_wire_workspace::restore(ws, saved) { return false; }
    return ok;
}
fn check_depth(owner: goose_wire_tape::DocumentOwner&, root: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let saved = goose_wire_workspace::mark(ws);
    let end = owner.tokens[root as i64].next as i64;
    var ok = true;
    for index in (root as i64)..end {
        if !goose_wire_workspace::work(ws, 1, 0) { ok = false; break; }
        while ws.frames.len > saved.frames && ws.frames[ws.frames.len - 1].token <= index as u32 {
            ws.frames.pop();
            ws.accounting.scratch_bytes -= 30;
        }
        let token = owner.tokens[index];
        if needs_bignum(token) && !goose_wire_workspace::output_depth(ws, (ws.frames.len - saved.frames) as u64, 1) {
            ok = false;
            break;
        }
        if goose_wire_model::compound(token.kind) &&
           !goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame { token: token.next }, 0) { ok = false; break; }
    }
    if !goose_wire_workspace::restore(ws, saved) { return false; }
    return ok;
}
fn validate_output(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&, options: Options) -> bool {
    if !check_depth(value.owner, value.index, ws) { return false; }
    let saved = goose_wire_workspace::mark(ws);
    var keys = goose_wire_cbor_keys::SemanticKeyView {};
    let ok = goose_wire_cbor_keys::build(keys, value.owner, ws, value.index, options.deterministic);
    if !ok && ws.error.category == goose_wire_error::Category.DuplicateField {
        ws.error.stage = goose_wire_error::Stage.Normalization;
    }
    return goose_wire_workspace::restore(ws, saved) && ok;
}
fn encode_wire(value: goose_wire_tape::ValueRef, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
               options: Options) -> bool {
    if !validate_output(value, ws, options) { return false; }
    var output = Output {};
    if !build_output(output, value.owner, value.index, ws, options) { return false; }
    let size = output.pieces[value.index as i64].size;
    if !goose_wire_model::within(ws.accounting.output_bytes, size, ws.limits.output_bytes) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "CBOR output byte limit exceeded");
    }
    return drain(output, value.index, out, ws, false);
}
fn projected_text(owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, bytes: const u8[:]) -> bool {
    let start = owner.bytes.len as u64;
    return goose_wire_tape::append_bytes(owner, ws, bytes, 0, true) &&
           goose_wire_tape::append(owner, ws, goose_wire_model::Token {
               kind: goose_wire_model::TEXT, next: owner.tokens.len as u32 + 1, a: start, b: bytes.len as u64 });
}
fn projected_container(owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
                       kind: u8, count: u64, source_end: u32) -> bool {
    let index = owner.tokens.len as u32;
    return goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: kind, c: count }) &&
           goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame { token: index, position: source_end as u64 }, 0);
}
// The explicit model-to-wire projection is also the key-codec boundary:
// duplicate checks see nullable, transparent, character, and enum mappings.
// Its bounded owner is temporary, never exposed as the caller's ModelTape.
fn project_model(value: goose_wire_tape::ValueRef, projected: goose_wire_tape::DocumentOwner&,
                 ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_tape::begin(projected, ws, goose_wire_model::Domain.Wire, 1, goose_wire_tape::Storage.Scratch) { return false; }
    let saved = goose_wire_workspace::mark(ws);
    let end = value.owner.tokens[value.index as i64].next;
    var index = value.index;
    while true {
        while ws.frames.len > saved.frames && ws.frames[ws.frames.len - 1].position <= index as u64 {
            let frame = ws.frames.pop();
            ws.accounting.scratch_bytes -= 30;
            projected.tokens[frame.token as i64].next = projected.tokens.len as u32;
        }
        if index == end { break; }
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        let token = value.owner.tokens[index as i64];
        if token.kind == goose_wire_model::SOME || token.kind == goose_wire_model::NEWTYPE {
            if token.c != 1 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "transparent CBOR model value needs one child"); }
        } else if token.kind == goose_wire_model::VARIANT_UNIT || token.kind == goose_wire_model::VARIANT_NEWTYPE ||
                  token.kind == goose_wire_model::VARIANT_TUPLE || token.kind == goose_wire_model::VARIANT_STRUCT {
            let identity, found = goose_wire_tape::annotation(goose_wire_tape::ValueRef { value.owner, value.epoch, index }, ws);
            if !found { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "CBOR variant requires its declared name annotation"); }
            let name = value.owner.bytes[(identity.variant_offset as i64)..((identity.variant_offset + identity.variant_length) as i64)];
            if token.kind != goose_wire_model::VARIANT_UNIT &&
               !projected_container(projected, ws, goose_wire_model::MAP, 1, token.next) { return false; }
            if !projected_text(projected, ws, name) { return false; }
            if token.kind == goose_wire_model::VARIANT_NEWTYPE {
                if token.c != 1 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "newtype variant needs one child"); }
            } else if token.kind == goose_wire_model::VARIANT_TUPLE || token.kind == goose_wire_model::VARIANT_STRUCT {
                if !projected_container(projected, ws,
                    if token.kind == goose_wire_model::VARIANT_TUPLE { goose_wire_model::SEQUENCE } else { goose_wire_model::MAP },
                    token.c, token.next) { return false; }
            }
        } else if token.kind == goose_wire_model::SEQUENCE || token.kind == goose_wire_model::TUPLE ||
                  token.kind == goose_wire_model::TUPLE_STRUCT || token.kind == goose_wire_model::MAP || token.kind == goose_wire_model::STRUCT {
            if !projected_container(projected, ws,
                if token.kind == goose_wire_model::MAP || token.kind == goose_wire_model::STRUCT { goose_wire_model::MAP } else { goose_wire_model::SEQUENCE },
                token.c, token.next) { return false; }
        } else if token.kind == goose_wire_model::CHAR {
            var bytes: u8[..4] = [];
            if token.a > 0x10FFFF || !goose_wire_unicode::append_scalar(bytes, token.a as u32) {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, 0, "CBOR character must be a Unicode scalar");
            }
            if !projected_text(projected, ws, bytes) { return false; }
        } else if needs_bignum(token) {
            // Compare the exact tag and minimal magnitude emitted on the
            // wire, including inside compound keys mixed with explicit tags.
            let negative = token.kind == goose_wire_model::I128 && token.b >> 63 != 0;
            let target = projected.tokens.len as u32;
            if !projected_container(projected, ws, goose_wire_model::TAG, 1, token.next) { return false; }
            projected.tokens[target].a = if negative { 3 } else { 2 };
            var bytes: u8[..16] = [];
            let start = bignum_bytes(bytes, goose_wire_integer::UInt128 {
                if negative { ~token.a } else { token.a }, if negative { ~token.b } else { token.b } });
            let offset = projected.bytes.len as u64;
            if !goose_wire_tape::append_bytes(projected, ws, bytes[start..], 0) ||
               !goose_wire_tape::append(projected, ws, goose_wire_model::Token {
                   kind: goose_wire_model::BYTES, next: projected.tokens.len as u32 + 1, a: offset, b: (16 - start) as u64 }) { return false; }
        } else if token.kind == goose_wire_model::TAG {
            let target = projected.tokens.len as u32;
            if token.c != 1 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "CBOR tag needs one child"); }
            if !projected_container(projected, ws, goose_wire_model::TAG, 1, token.next) { return false; }
            projected.tokens[target as i64].a = token.a;
        } else {
            var output = token;
            output.next = projected.tokens.len as u32 + 1;
            if token.kind == goose_wire_model::NONE || token.kind == goose_wire_model::UNIT || token.kind == goose_wire_model::UNIT_STRUCT {
                output = goose_wire_model::Token { kind: goose_wire_model::NULL, next: output.next };
            } else if token.kind == goose_wire_model::TEXT || token.kind == goose_wire_model::BYTES {
                output.a = projected.bytes.len as u64;
                if !goose_wire_tape::append_bytes(projected, ws, value.owner.bytes[(token.a as i64)..((token.a + token.b) as i64)], 0, token.kind == goose_wire_model::TEXT) { return false; }
            }
            if !goose_wire_tape::append(projected, ws, output) { return false; }
        }
        index++;
    }
    // Ancestor frames were popped above; retain the projected owner's scratch
    // reservation through encoding, then reset that owner at the call boundary.
    return goose_wire_tape::finalize(projected, ws);
}
// Prepare the same graph used by atomic encoding, but retain it for a native
// piece cursor. No encoded root array is manufactured for a streaming sink.
fn prepare_output(value: goose_wire_tape::ValueRef, output: Output&, ws: goose_wire_workspace::DecodeWorkspace&,
                  options: Options, limits: goose_wire_model::Limits) -> bool {
    if output.published || output.pieces.len != 0 || output.spool.len != 0 || output.identity == 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "CBOR graph requires a fresh output owner");
    }
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.CBOR, limits, 0) { return false; }
    output.saved = goose_wire_workspace::mark(ws);
    output.workspace_id = ws.identity;
    output.workspace_generation = ws.generation;
    output.options_id = ws.options_id;
    output.limits = ws.limits;
    output.name_profile = ws.name_profile;
    output.name_binding = ws.name_binding;
    if !goose_wire_tape::valid(value) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "stale or unpublished CBOR input");
    }
    var projected = goose_wire_tape::DocumentOwner {};
    var wire = value;
    var ok = true;
    if value.owner.domain == goose_wire_model::Domain.Model {
        ok = project_model(value, projected, ws);
        if ok { wire = goose_wire_tape::root(projected); }
    }
    if ok { ok = validate_output(wire, ws, options); }
    if ok { ok = build_output(output, wire.owner, wire.index, ws, options); }
    if ok {
        output.root = wire.index;
        output.end = wire.owner.tokens[wire.index].next;
        output.published = true;
    }
    if value.owner.domain == goose_wire_model::Domain.Model && !goose_wire_tape::reset(projected, ws) { ok = false; }
    if !ok {
        output.published = false;
        if !goose_wire_workspace::restore(ws, output.saved) { return false; }
    }
    return ok;
}
fn reset_output(output: Output&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if ws.identity != output.workspace_id || ws.generation != output.workspace_generation ||
       ws.state == goose_wire_model::State.Active || ws.state == goose_wire_model::State.Suspended || output.epoch == 0xFFFFFFFFFFFFFFFF {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "complete or cancel CBOR output before reset");
    }
    if !goose_wire_workspace::restore(ws, output.saved) { return false; }
    output.spool.resize(0, 0);
    output.pieces.resize(0, Piece {});
    output.children.resize(0, 0);
    output.keybytes.resize(0, 0);
    output.keys.resize(0, KeySpan {});
    output.temporary.resize(0, KeySpan {});
    output.epoch++;
    output.published = false;
    return true;
}
fn encode_append(value: goose_wire_tape::ValueRef, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
                 options: Options, limits: goose_wire_model::Limits) -> bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.CBOR, limits, 0) { return false; }
    if !goose_wire_tape::valid(value) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "stale or unpublished CBOR input"); }
    let saved = goose_wire_workspace::mark(ws);
    let destination = out.len;
    var ok = false;
    if value.owner.domain == goose_wire_model::Domain.Model {
        var projected = goose_wire_tape::DocumentOwner {};
        ok = project_model(value, projected, ws);
        if ok { ok = encode_wire(goose_wire_tape::root(projected), out, ws, options); }
        if !goose_wire_tape::reset(projected, ws) { ok = false; }
    } else { ok = encode_wire(value, out, ws, options); }
    if !goose_wire_workspace::restore(ws, saved) { out.resize(destination, 0); return false; }
    if !ok { out.resize(destination, 0); return false; }
    ws.state = goose_wire_model::State.Complete;
    return true;
}
