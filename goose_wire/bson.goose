namespace goose_wire_bson;
import std;
import binary;
import model;
import error;
import workspace;
import tape;
import unicode;
import stream;
import integer;
import number;
import bson_decimal;
import encode;
import adapters;

// BSON 1.1: https://bsonspec.org/spec.html . Documents retain order and
// duplicate fields. The tape exposes ordinary MAP, SEQUENCE, TEXT, BYTES,
// BOOL, NULL, I32, I64, F64; BYTES.flags is the unsigned binary subtype.
// EXTENSION.flags is the BSON type. Its bytes are the logical payload (no
// length or terminator), little-endian for fixed scalars. Regex and DBPointer
// concatenate two fields with c = length of the first. Code with scope is a
// SEQUENCE flagged CODE_SCOPE containing exactly TEXT followed by MAP. Thus
// scopes are navigable and subject to the same limits as any nested value.
let DOUBLE: u8 = 1;
let STRING: u8 = 2;
let DOCUMENT: u8 = 3;
let ARRAY: u8 = 4;
let BINARY: u8 = 5;
let UNDEFINED: u8 = 6;
let OBJECT_ID: u8 = 7;
let BOOLEAN: u8 = 8;
let DATETIME: u8 = 9;
let NULL: u8 = 10;
let REGEX: u8 = 11;
let DB_POINTER: u8 = 12;
let JAVASCRIPT: u8 = 13;
let SYMBOL: u8 = 14;
let CODE_SCOPE: u8 = 15;
let INT32: u8 = 16;
let TIMESTAMP: u8 = 17;
let INT64: u8 = 18;
let DECIMAL128: u8 = 19;
let MIN_KEY: u8 = 255;
let MAX_KEY: u8 = 127;

let GENERIC: u8 = 0;
let FUNCTION: u8 = 1;
let OLD_BINARY: u8 = 2;
let OLD_UUID: u8 = 3;
let UUID: u8 = 4;
let MD5: u8 = 5;
let ENCRYPTED: u8 = 6;
let COLUMN: u8 = 7;
let SENSITIVE: u8 = 8;
let VECTOR: u8 = 9;
let USER_DEFINED: u8 = 128;

// The corpus's degenerate forms (bad array indexes and out-of-order
// regex options) are accepted only on request, then written canonically.
// https://github.com/mongodb/specifications/blob/master/source/bson-corpus/bson-corpus.md
struct Options { accept_degenerate: bool = false, allow_reserved_subtypes: bool = false }
fn identity(options: Options, exact: bool = true) -> u64 {
    var id: u64 = 1;
    if options.accept_degenerate { id |= 2; }
    if options.allow_reserved_subtypes { id |= 4; }
    if !exact { id |= 8; }
    return id;
}
fn subtype_ok(value: u8, options: Options, ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> bool {
    return value <= VECTOR || value >= USER_DEFINED || options.allow_reserved_subtypes ||
        goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, offset, "reserved BSON binary subtype");
}
fn invalid_length(ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, offset, "invalid BSON length or enclosing boundary");
}
fn string_limit(ws: goose_wire_workspace::DecodeWorkspace&, size: u64, offset: u64) -> bool {
    return goose_wire_workspace::admit_extent(ws, 0, size, ws.limits.string_bytes, offset, "BSON string or binary limit exceeded");
}
fn count_limit(ws: goose_wire_workspace::DecodeWorkspace&, array: bool, count: u64, offset: u64) -> bool {
    return goose_wire_workspace::admit_extent(ws, 0, count,
        if array { ws.limits.elements } else { ws.limits.members }, offset, "BSON container count exceeded");
}
fn regex_flags(text: const u8[:], options: Options, ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> u8[..5], bool {
    var canonical: u8[..5] = [];
    var bits: u32 = 0;
    for ch, i in text {
        if ch != 'i' && ch != 'm' && ch != 's' && ch != 'u' && ch != 'x' {
            return canonical, goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, offset + i as u64, "invalid BSON regex option");
        }
        let bit: u32 = 1 << (ch - 'a');
        if (bits & bit) != 0 || (!options.accept_degenerate && i != 0 && text[i - 1] >= ch) {
            return canonical, goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, offset + i as u64, "BSON regex options must be unique and sorted");
        }
        bits |= bit;
    }
    for ch in "imsux" { if (bits & (1 as u32 << (ch - 'a'))) != 0 { canonical.push(ch); } }
    return canonical, true;
}
fn fixed_width(tag: u8) -> u64 {
    if tag == OBJECT_ID { return 12; }
    if tag == DECIMAL128 { return 16; }
    if tag == TIMESTAMP || tag == DATETIME || tag == DOUBLE || tag == INT64 { return 8; }
    if tag == INT32 { return 4; }
    if tag == BOOLEAN { return 1; }
    return 0;
}
fn empty_extension(tag: u8) -> bool { return tag == MIN_KEY || tag == MAX_KEY || tag == UNDEFINED; }

// Incremental, nonrecursive parser. Absolute end offsets, never unchecked
// lengths, delimit nested reads. Only incomplete little-endian headers/scalars
// live here; variable-length bodies go directly to the owned tape arena.
enum Status { NeedInput, ValueComplete, Error }
struct FeedResult { consumed: u64, status: Status }
enum Phase { Length, Marker, Name, Scalar, Body, Text, Nul, Subtype, OldLength, Pattern, Flags, Done }
struct Parser {
    state: goose_wire_model::State = goose_wire_model::State.Ready,
    workspace_id: u64 = 0,
    generation: u64 = 0,
    owner_id: u64 = 0,
    epoch: u64 = 0,
    limits: goose_wire_model::Limits = goose_wire_model::Limits {},
    name_profile: goose_wire_model::DynamicNameProfile = goose_wire_model::DynamicNameProfile.HostSecret,
    name_binding: u64 = 0,
    saved: goose_wire_workspace::Mark = goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 },
    options: Options = Options {},
    exact: bool = true,
    phase: Phase = Phase.Length,
    tag: u8 = DOCUMENT,
    subtype: u8 = 0,
    offset: u64 = 0,
    start: u64 = 0,
    value: u64 = 0,
    arena: u64 = 0,
    split: u64 = 0,
    bits: u64 = 0,
    buffered: u32 = 0,
    remaining: u64 = 0,
    index_text: u8[..20] = []
}
fn begin(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
         exact: bool = true, options: Options = Options {}) -> bool {
    let id = identity(options, exact);
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.BSON, ws.limits, id) ||
       !goose_wire_tape::begin(doc, ws, goose_wire_model::Domain.Wire, id) { return false; }
    p = Parser { state: goose_wire_model::State.Active, workspace_id: ws.identity, generation: ws.generation,
        owner_id: doc.identity, epoch: doc.epoch, limits: ws.limits, saved: goose_wire_workspace::mark(ws),
        name_profile: ws.name_profile, name_binding: ws.name_binding,
        exact: exact, options: options };
    return true;
}
fn ceiling(p: Parser&, ws: goose_wire_workspace::DecodeWorkspace&) -> u64 {
    return if ws.frames.len == p.saved.frames { 0x7FFFFFFF } else { ws.frames[ws.frames.len - 1].mark };
}
fn in_scope(p: Parser&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return ws.frames.len > p.saved.frames && ws.frames[ws.frames.len - 1].kind == CODE_SCOPE;
}
fn append_token(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
                token: goose_wire_model::Token, start: u64, end: u64) -> bool {
    if !goose_wire_tape::admit_token_count(doc.tokens.len as u64, 1, ws, start) { return false; }
    var item = token;
    item.next = doc.tokens.len as u32 + 1;
    return goose_wire_tape::append_span(doc, ws, item, start, end);
}
fn scalar(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
          token: goose_wire_model::Token) -> bool {
    if !append_token(doc, ws, token, p.start, p.offset) { return false; }
    p.phase = Phase.Marker;
    if in_scope(p, ws) {
        p.tag = DOCUMENT;
        p.start = p.offset;
        p.value = p.offset;
        p.phase = Phase.Length;
    }
    return true;
}
fn payload(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var token = goose_wire_model::Token { kind: goose_wire_model::EXTENSION, flags: p.tag,
        a: p.arena, b: doc.bytes.len as u64 - p.arena, c: p.split };
    if p.tag == STRING { token.kind = goose_wire_model::TEXT; token.flags = 0; }
    if p.tag == BINARY { token.kind = goose_wire_model::BYTES; token.flags = p.subtype; }
    return scalar(p, doc, ws, token);
}
fn open_frame(p: Parser&, size: u64, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let scope = p.tag == CODE_SCOPE;
    let limit = ceiling(p, ws);
    if size < (if scope { 14 as u64 } else { 5 as u64 }) || !goose_wire_model::within(p.value, size, limit) ||
       (in_scope(p, ws) && size != limit - p.value) { return invalid_length(ws, p.value); }
    if ws.frames.len == p.saved.frames && !goose_wire_workspace::admit_extent(ws, 0, size, ws.limits.input_bytes,
        0, "BSON document exceeds input budget") { return false; }
    let end = p.value + size;
    let token = goose_wire_model::Token { kind: if p.tag == DOCUMENT { goose_wire_model::MAP } else { goose_wire_model::SEQUENCE },
        flags: if scope { CODE_SCOPE } else { 0 } };
    if !append_token(doc, ws, token, p.start, p.offset) ||
       !goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame { kind: p.tag, token: (doc.tokens.len - 1) as u32,
        mark: if scope { end } else { end - 1 } }, p.value) { return false; }
    if scope {
        p.tag = STRING;
        p.start = p.offset;
        p.value = p.offset;
        p.phase = Phase.Length;
    } else { p.phase = Phase.Marker; }
    return true;
}
fn close_frame(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    loop {
        let frame = ws.frames[ws.frames.len - 1];
        if !goose_wire_tape::close_span(doc, ws, frame.token, p.offset) { return false; }
        doc.tokens[frame.token].next = doc.tokens.len as u32;
        doc.tokens[frame.token].c = if frame.kind == CODE_SCOPE { 2 } else { frame.count };
        ws.frames.pop();
        if !goose_wire_workspace::release_scratch(ws, 30, p.offset) { return false; }
        if !in_scope(p, ws) { break; }
    }
    if ws.frames.len == p.saved.frames { p.phase = Phase.Done; }
    return true;
}
fn marker(p: Parser&, byte: u8, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    p.start = p.offset - 1;
    let top = ws.frames.len - 1;
    if p.start == ws.frames[top].mark {
        if byte != 0 { return invalid_length(ws, p.start); }
        return close_frame(p, doc, ws);
    }
    if byte == 0 || (byte > DECIMAL128 && byte != MIN_KEY && byte != MAX_KEY) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, p.start, "invalid BSON element marker or early terminator");
    }
    let array = ws.frames[top].kind == ARRAY;
    let ordinal = ws.frames[top].count;
    ws.frames[top].count++;
    ws.frames[top].position = doc.tokens.len as u64;
    if !count_limit(ws, array, ordinal + 1, p.start) { return false; }
    if array && !p.options.accept_degenerate {
        p.index_text.resize(0, 0);
        format_uint(p.index_text, ordinal);
    }
    p.phase = Phase.Name;
    p.arena = doc.bytes.len as u64;
    p.tag = byte;
    p.split = 0;
    return true;
}
fn after_name(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let array = ws.frames[ws.frames.len - 1].kind == ARRAY;
    let length = p.offset - p.start - 2;
    if array && !p.options.accept_degenerate {
        if length != p.index_text.len as u64 {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, p.start + 1, "non-sequential BSON array key");
        }
    } else {
        if !goose_wire_unicode::validate_text(doc.bytes[(p.arena as i64)..], ws, p.start + 1) { return false; }
        if array {
            if !goose_wire_tape::truncate(doc, ws, doc.tokens.len, p.arena as i64, doc.annotations.len) { return false; }
        } else if !append_token(doc, ws, goose_wire_model::Token { kind: goose_wire_model::TEXT, a: p.arena, b: length },
            p.start + 1, p.offset) { return false; }
    }
    p.arena = doc.bytes.len as u64;
    p.value = p.offset;
    if p.tag == NULL { return scalar(p, doc, ws, goose_wire_model::Token { goose_wire_model::NULL }); }
    if empty_extension(p.tag) { return payload(p, doc, ws); }
    if p.tag == REGEX { p.phase = Phase.Pattern; return true; }
    p.remaining = fixed_width(p.tag);
    if p.remaining == 0 { p.phase = Phase.Length; return true; }
    if !goose_wire_model::within(p.offset, p.remaining, ceiling(p, ws)) { return invalid_length(ws, p.offset); }
    p.phase = if p.tag == INT32 || p.tag == INT64 || p.tag == DOUBLE || p.tag == BOOLEAN { Phase.Scalar } else { Phase.Body };
    return true;
}
fn body(p: Parser&, size: u64, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    // The NUL and the old binary length are framing, not retained data.
    // A DBPointer keeps its ObjectId in the same token as the namespace.
    let stored = size + (if p.tag == DB_POINTER { 12 as u64 } else { 0 });
    let metadata = if p.tag != BINARY && size != 0 { goose_wire_tape::text_region_growth(doc) } else { 0 };
    if !string_limit(ws, size, p.value) ||
       !goose_wire_tape::admit_byte_count(doc.bytes.len as u64, stored, ws, p.value) ||
       !goose_wire_workspace::admit_extent(ws, ws.accounting.result_bytes, stored + metadata + 48,
           ws.limits.result_bytes, p.value, "BSON payload exceeds result budget") { return false; }
    p.remaining = size;
    p.phase = if p.tag == BINARY { Phase.Body } else { Phase.Text };
    if size == 0 {
        if p.tag == BINARY { return payload(p, doc, ws); }
        p.phase = Phase.Nul;
    }
    return true;
}
fn word(p: Parser&, value: u64, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if p.phase == Phase.Scalar {
        var token = goose_wire_model::Token { kind: goose_wire_model::F64, a: value };
        if p.tag == BOOLEAN {
            if value > 1 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, p.value, "BSON boolean must be zero or one"); }
            token.kind = goose_wire_model::BOOL;
        } else if p.tag == INT32 || p.tag == INT64 {
            token.kind = if p.tag == INT32 { goose_wire_model::I32 } else { goose_wire_model::I64 };
            if p.tag == INT32 && value >> 31 != 0 { token.a |= 0xFFFFFFFF00000000; }
            if token.a >> 63 != 0 { token.b = 0xFFFFFFFFFFFFFFFF; }
        }
        return scalar(p, doc, ws, token);
    }
    if value > 0x7FFFFFFF { return invalid_length(ws, p.offset - 4); }
    if p.tag == DOCUMENT || p.tag == ARRAY || p.tag == CODE_SCOPE { return open_frame(p, value, doc, ws); }
    if p.phase == Phase.OldLength {
        if value != p.remaining - 4 { return invalid_length(ws, p.offset - 4); }
        return body(p, value, doc, ws);
    }
    if p.tag == BINARY {
        if !goose_wire_model::within(p.offset, 1 + value, ceiling(p, ws)) { return invalid_length(ws, p.value); }
        p.phase = Phase.Subtype;
        p.remaining = value;
        return true;
    }
    let tail: u64 = if p.tag == DB_POINTER { 12 } else if in_scope(p, ws) { 5 } else { 0 };
    if value == 0 || !goose_wire_model::within(p.offset, value + tail, ceiling(p, ws)) { return invalid_length(ws, p.value); }
    return body(p, value - 1, doc, ws);
}
fn single(p: Parser&, byte: u8, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if p.phase == Phase.Marker { return marker(p, byte, doc, ws); }
    if p.phase == Phase.Subtype {
        if !subtype_ok(byte, p.options, ws, p.offset - 1) { return false; }
        p.subtype = byte;
        if byte == OLD_BINARY {
            if p.remaining < 4 { return invalid_length(ws, p.value); }
            p.phase = Phase.OldLength;
            return true;
        }
        return body(p, p.remaining, doc, ws);
    }
    if byte != 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, p.offset - 1, "BSON string missing final NUL"); }
    if !goose_wire_unicode::validate_text(doc.bytes[(p.arena as i64)..], ws, p.value + 4) { return false; }
    if p.tag == DB_POINTER {
        p.split = doc.bytes.len as u64 - p.arena;
        p.remaining = 12;
        p.phase = Phase.Body;
        return true;
    }
    return payload(p, doc, ws);
}
// Bounded SWAR scan; no loads past a chunk, frame or cancellation block.
fn nul_index(bytes: const u8[:]) -> i64 {
    var at: i64 = 0;
    while bytes.len - at >= 8 && !goose_wire_unicode::zero_byte(binary::u64le(bytes, at)) { at += 8; }
    while at < bytes.len && bytes[at] != 0 { at++; }
    return at;
}
fn consume(p: Parser&, ws: goose_wire_workspace::DecodeWorkspace&, count: u64, at: i64&) -> bool {
    if !goose_wire_workspace::work(ws, count, p.offset) || !goose_wire_workspace::admit_input(ws, count, p.offset) { return false; }
    p.offset += count;
    at += count as i64;
    return true;
}
fn cstring(p: Parser&, chunk: const u8[:], at: i64&, doc: goose_wire_tape::DocumentOwner&,
           ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let offset = p.offset;
    let name = p.phase == Phase.Name;
    let base = if name { p.start + 1 } else if p.phase == Phase.Pattern { p.value } else { p.value + p.split + 1 };
    let previous = offset - base;
    let window = min(min(256, (chunk.len - at) as u64), ceiling(p, ws) - offset) as i64;
    let offered = chunk[at..(at + window)];
    let length = nul_index(offered);
    let ended = length != window;
    let count = length as u64 + (if ended { 1 as u64 } else { 0 as u64 });
    if !consume(p, ws, count, at) || !goose_wire_workspace::cancellation_probe(ws, count, offset) ||
       !string_limit(ws, previous + length as u64, base) { return false; }
    if name && ws.frames[ws.frames.len - 1].kind == ARRAY && !p.options.accept_degenerate {
        if previous + length as u64 > p.index_text.len as u64 ||
           p.index_text[(previous as i64)..(previous as i64 + length)] != offered[..length] {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, base, "non-sequential BSON array key");
        }
    } else {
        if p.phase == Phase.Flags && previous + length as u64 > 5 {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, base, "too many BSON regex options");
        }
        if length != 0 && !goose_wire_tape::append_bytes(doc, ws, offered[..length], offset, true) { return false; }
    }
    if !ended { return true; }
    if name { return after_name(p, doc, ws); }
    if p.phase == Phase.Pattern {
        if !goose_wire_unicode::validate_text(doc.bytes[(p.arena as i64)..], ws, base) { return false; }
        p.split = doc.bytes.len as u64 - p.arena;
        p.phase = Phase.Flags;
        return true;
    }
    let start = (p.arena + p.split) as i64;
    let flags, valid = regex_flags(doc.bytes[start..], p.options, ws, base);
    if !valid { return false; }
    if p.options.accept_degenerate { for ch, i in flags { doc.bytes[start + i] = ch; } }
    return payload(p, doc, ws);
}
fn step(p: Parser&, chunk: const u8[:], at: i64&, doc: goose_wire_tape::DocumentOwner&,
        ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let offset = p.offset;
    if p.phase != Phase.Marker && offset >= ceiling(p, ws) { return invalid_length(ws, offset); }
    if p.phase == Phase.Name || p.phase == Phase.Pattern || p.phase == Phase.Flags {
        return cstring(p, chunk, at, doc, ws);
    }
    let start = at;
    if p.phase == Phase.Body || p.phase == Phase.Text {
        let amount = min(p.remaining, (chunk.len - at) as u64);
        let text = p.phase == Phase.Text;
        if !consume(p, ws, amount, at) || !goose_wire_tape::append_bytes(doc, ws, chunk[start..at], offset, text) { return false; }
        p.remaining -= amount;
        if p.remaining != 0 { return true; }
        if text { p.phase = Phase.Nul; return true; }
        return payload(p, doc, ws);
    }
    if p.phase == Phase.Scalar || p.phase == Phase.Length || p.phase == Phase.OldLength {
        let width: u64 = if p.phase == Phase.Scalar { p.remaining } else { 4 };
        let need = width - p.buffered;
        if !goose_wire_model::within(offset, need, ceiling(p, ws)) { return invalid_length(ws, offset); }
        let count = min(need, (chunk.len - at) as u64);
        if !consume(p, ws, count, at) { return false; }
        if count == width && width == 4 { return word(p, binary::u32le(chunk, start), doc, ws); }
        if count == width && width == 8 { return word(p, binary::u64le(chunk, start), doc, ws); }
        for byte in chunk[start..at] {
            p.bits |= byte as u64 << (8 * p.buffered);
            p.buffered++;
        }
        if count == need {
            let bits = p.bits;
            p.bits = 0;
            p.buffered = 0;
            return word(p, bits, doc, ws);
        }
        return true;
    }
    if !consume(p, ws, 1, at) { return false; }
    return single(p, chunk[start], doc, ws);
}
fn attach_path(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) {
    if ws.error.path.len != 0 { return; }
    for frame in ws.frames[p.saved.frames..] {
        if ws.error.path.len == 128 { break; }
        if frame.kind == CODE_SCOPE || frame.count == 0 { continue; }
        var segment = goose_wire_error::Segment { if frame.kind == ARRAY { goose_wire_error::SegmentKind.Index } else { goose_wire_error::SegmentKind.Key }, frame.count - 1 };
        if frame.kind == DOCUMENT && frame.position < doc.tokens.len as u64 {
            let key = doc.tokens[frame.position as i64];
            segment.kind = goose_wire_error::SegmentKind.Field;
            goose_wire_error::set_excerpt(segment, doc.bytes[(key.a as i64)..((key.a + key.b) as i64)]);
        }
        ws.error.path.push(segment);
    }
}
fn abort(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    attach_path(p, doc, ws);
    p.state = ws.state;
    let restored = goose_wire_workspace::restore(ws, p.saved);
    return goose_wire_tape::reset(doc, ws) && restored;
}
fn same_owner(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return p.workspace_id == ws.identity && p.generation == ws.generation && p.owner_id == doc.identity &&
        p.epoch == doc.epoch;
}
fn bound(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return (p.state == goose_wire_model::State.Active || p.state == goose_wire_model::State.Suspended) &&
        same_owner(p, doc, ws) && !doc.published;
}
fn cancel(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !bound(p, doc, ws) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "unrelated BSON cancellation"); }
    if p.offset != ws.accounting.input_bytes {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "stale BSON cancellation");
        abort(p, doc, ws);
        return false;
    }
    goose_wire_workspace::fail(ws, goose_wire_error::Category.Cancelled, p.offset, "BSON parse cancelled");
    abort(p, doc, ws);
    return false;
}
// With exact=false stop at the root terminator and leave the following frame
// unconsumed. With exact=true publication also requires explicit end-of-input.
fn feed(p: Parser&, input: const u8[:], final: bool, doc: goose_wire_tape::DocumentOwner&,
        ws: goose_wire_workspace::DecodeWorkspace&) -> FeedResult {
    if input.len == 0 && p.state == goose_wire_model::State.Complete && p.state == ws.state &&
       same_owner(p, doc, ws) && p.offset == ws.accounting.input_bytes && doc.published &&
       p.name_profile == ws.name_profile && p.name_binding == ws.name_binding &&
       p.limits == ws.limits && identity(p.options, p.exact) == ws.options_id {
        return FeedResult { 0, Status.ValueComplete };
    }
    if !bound(p, doc, ws) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "stale BSON continuation");
        return FeedResult { 0, Status.Error };
    }
    if p.state != ws.state || p.offset != ws.accounting.input_bytes || ws.limits != p.limits ||
       p.name_profile != ws.name_profile || p.name_binding != ws.name_binding ||
       ws.options_id != identity(p.options, p.exact) || doc.profile != ws.options_id ||
       doc.format != goose_wire_model::Format.BSON || ws.format != goose_wire_model::Format.BSON || ws.retired || doc.retired {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "BSON parser binding changed");
        abort(p, doc, ws);
        return FeedResult { 0, Status.Error };
    }
    ws.state = goose_wire_model::State.Active;
    var at: i64 = 0;
    var ok = goose_wire_workspace::work(ws, 0, p.offset);
    while ok && at < input.len && p.phase != Phase.Done { ok = step(p, input, at, doc, ws); }
    if ok && at != input.len && p.exact {
        ok = goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, p.offset, "trailing BSON input");
    }
    if ok && final && p.phase != Phase.Done {
        ok = goose_wire_workspace::fail(ws, goose_wire_error::Category.UnexpectedEnd, p.offset, "truncated BSON document");
    }
    if ok && p.phase == Phase.Done && (!p.exact || final) {
        ok = goose_wire_workspace::restore(ws, p.saved) && goose_wire_tape::finalize(doc, ws);
        if ok {
            doc.validation_flags |= goose_wire_tape::VALID_SYNTAX;
            p.epoch = doc.epoch;
            ws.state = goose_wire_model::State.Complete;
            p.state = ws.state;
            return FeedResult { at as u64, Status.ValueComplete };
        }
    }
    if !ok {
        abort(p, doc, ws);
        return FeedResult { at as u64, Status.Error };
    }
    ws.state = goose_wire_model::State.Suspended;
    p.state = ws.state;
    return FeedResult { at as u64, Status.NeedInput };
}
fn parse_document(input: const u8[:], doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
                  options: Options = Options {}) -> bool {
    var p = Parser {};
    if !begin(p, doc, ws, true, options) { return false; }
    let result = feed(p, input, true, doc, ws);
    return result.status == Status.ValueComplete;
}
fn parse_next(input: const u8[:], cursor: u64&, doc: goose_wire_tape::DocumentOwner&,
              ws: goose_wire_workspace::DecodeWorkspace&, options: Options = Options {}) -> bool {
    var p = Parser {};
    if !begin(p, doc, ws, false, options) { return false; }
    if cursor > input.len as u64 {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, cursor, "BSON cursor exceeds input");
        abort(p, doc, ws);
        return false;
    }
    doc.source_base = cursor;
    let result = feed(p, input[(cursor as i64)..], true, doc, ws);
    if result.status != Status.ValueComplete { return false; }
    cursor += result.consumed;
    return true;
}

// One preorder traversal; frame offsets, not pointers into a growing array,
// support backpatching both document lengths and code-with-scope lengths.
// https://github.com/mongodb/mongo-go-driver/blob/master/x/bsonx/bsoncore/bsoncore.go
fn reserve_output(out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, size: u64) -> bool {
    let at = ws.accounting.output_bytes;
    if !goose_wire_model::within(at, size, 0x7FFFFFFF) { return invalid_length(ws, at); }
    if !goose_wire_workspace::admit_native_bytes(ws, out.len as u64, size, at) ||
       !goose_wire_workspace::admit_output(ws, size, at) { return false; }
    if ws.output_is_scratch {
        return goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.ByteSpool, size, at);
    }
    return goose_wire_workspace::reserve_result(ws, size, at);
}
fn emit_byte(out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, byte: u8) -> bool {
    if !reserve_output(out, ws, 1) { return false; }
    out.push(byte);
    return true;
}
fn emit_bytes(out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, bytes: const u8[:], cstr: bool = false) -> bool {
    let start = ws.accounting.output_bytes;
    if !reserve_output(out, ws, bytes.len as u64) { return false; }
    var at: i64 = 0;
    while at < bytes.len {
        let end = at + min(256, bytes.len - at);
        let chunk = bytes[at..end];
        if cstr {
            let nul = nul_index(chunk);
            if nul != chunk.len {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText,
                    start + (at + nul) as u64, "embedded NUL in BSON cstring");
            }
        }
        out.append(chunk);
        if !goose_wire_workspace::cancellation_probe(ws, chunk.len as u64, start + at as u64) { return false; }
        at = end;
    }
    return true;
}
// The stdlib's binary writers require append-only buffers, while the BSON
// writer needs rollback and random access. Share these stores with builders.
fn put32<A>(out: A&, bits: u32) {
    out.push(bits as! u8);
    out.push((bits >> 8) as! u8);
    out.push((bits >> 16) as! u8);
    out.push((bits >> 24) as u8);
}
fn put64<A>(out: A&, bits: u64) {
    put32(out, bits as! u32);
    put32(out, (bits >> 32) as u32);
}
fn emit_text(out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, bytes: const u8[:], cstr: bool) -> bool {
    let at = ws.accounting.output_bytes;
    if !string_limit(ws, bytes.len as u64, at) || !goose_wire_unicode::validate_text(bytes, ws, at) { return false; }
    if !cstr {
        if bytes.len >= 0x7FFFFFFF { return invalid_length(ws, at); }
        if !reserve_output(out, ws, 4) { return false; }
        put32(out, bytes.len as u32 + 1);
    }
    return emit_bytes(out, ws, bytes, cstr) && emit_byte(out, ws, 0);
}
fn emit_binary(out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, bytes: const u8[:],
               subtype: u8, options: Options) -> bool {
    let at = ws.accounting.output_bytes;
    let old = subtype == OLD_BINARY;
    let length = bytes.len as u64 + (if old { 4 as u64 } else { 0 as u64 });
    if length > 0x7FFFFFFF { return invalid_length(ws, at); }
    if !subtype_ok(subtype, options, ws, at) || !string_limit(ws, bytes.len as u64, at) ||
       !reserve_output(out, ws, if old { 9 } else { 5 }) { return false; }
    put32(out, length as u32);
    out.push(subtype);
    if old { put32(out, bytes.len as u32); }
    return emit_bytes(out, ws, bytes);
}
fn emit_extension(out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, bytes: const u8[:],
                  tag: u8, split: u64, options: Options) -> bool {
    let at = ws.accounting.output_bytes;
    if tag == DB_POINTER || tag == REGEX {
        if split > bytes.len as u64 { return invalid_length(ws, at); }
        let first = bytes[..(split as i64)];
        let second = bytes[(split as i64)..];
        if tag == DB_POINTER {
            if second.len != 12 { return invalid_length(ws, at); }
            return emit_text(out, ws, first, false) && emit_bytes(out, ws, second);
        }
        if !emit_text(out, ws, first, true) { return false; }
        let flags, ok = regex_flags(second, options, ws, ws.accounting.output_bytes);
        return ok && emit_text(out, ws, flags, true);
    }
    if tag == JAVASCRIPT || tag == SYMBOL { return emit_text(out, ws, bytes, false); }
    if bytes.len as u64 != fixed_width(tag) { return invalid_length(ws, at); }
    return bytes.len == 0 || emit_bytes(out, ws, bytes);
}
fn extension_tag(tag: u8) -> bool {
    return empty_extension(tag) || tag == OBJECT_ID || tag == DATETIME || tag == TIMESTAMP ||
        tag == DECIMAL128 || tag == REGEX || tag == DB_POINTER || tag == JAVASCRIPT || tag == SYMBOL;
}
fn tag_for(token: goose_wire_model::Token, bson: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> u8 {
    let kind = token.kind;
    if kind == goose_wire_model::TEXT || kind == goose_wire_model::CHAR || kind == goose_wire_model::VARIANT_UNIT { return STRING; }
    if kind == goose_wire_model::BYTES { return BINARY; }
    if kind == goose_wire_model::BOOL { return BOOLEAN; }
    if kind == goose_wire_model::NULL || kind == goose_wire_model::UNIT || kind == goose_wire_model::NONE ||
       kind == goose_wire_model::UNIT_STRUCT { return NULL; }
    if kind == goose_wire_model::MAP || kind == goose_wire_model::STRUCT ||
       (kind >= goose_wire_model::VARIANT_NEWTYPE && kind <= goose_wire_model::VARIANT_STRUCT) { return DOCUMENT; }
    if kind == goose_wire_model::SEQUENCE || kind == goose_wire_model::TUPLE || kind == goose_wire_model::TUPLE_STRUCT {
        return if bson && kind == goose_wire_model::SEQUENCE && token.flags == CODE_SCOPE { CODE_SCOPE } else { ARRAY };
    }
    if kind == goose_wire_model::F64 || kind == goose_wire_model::F32 || kind == goose_wire_model::F16 { return DOUBLE; }
    if kind >= goose_wire_model::I8 && kind <= goose_wire_model::U128 {
        if kind <= goose_wire_model::I32 { return INT32; }
        if kind == goose_wire_model::I64 { return INT64; }
        if kind == goose_wire_model::I128 {
            let number, fits = goose_wire_integer::to_i64(goose_wire_integer::Int128 { token.a, token.b });
            if fits { return INT64; }
        } else if token.b == 0 && token.a <= 0x7FFFFFFFFFFFFFFF {
            return if token.a <= 0x7FFFFFFF { INT32 } else { INT64 };
        }
        goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, ws.accounting.output_bytes, "integer outside signed BSON int64");
        return 0;
    }
    if kind == goose_wire_model::DECIMAL { return DECIMAL128; }
    if bson && kind == goose_wire_model::EXTENSION && extension_tag(token.flags) { return token.flags; }
    goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, ws.accounting.output_bytes, "value has no BSON representation");
    return 0;
}
// Wire flags are format-local: e.g. Ion clob and blob use 9 and 10,
// neither of which identifies a BSON vector or reserved binary subtype.
fn binary_subtype(doc: goose_wire_tape::DocumentOwner&, token: goose_wire_model::Token) -> u8 {
    return if doc.format == goose_wire_model::Format.BSON || doc.domain == goose_wire_model::Domain.Model {
        token.flags
    } else { GENERIC };
}
fn emit_scalar(out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, doc: goose_wire_tape::DocumentOwner&,
               token: goose_wire_model::Token, tag: u8, options: Options) -> bool {
    let kind = token.kind;
    if !goose_wire_model::scalar_payload_valid(token) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, ws.accounting.output_bytes, "invalid scalar payload");
    }
    if tag == NULL { return true; }
    if tag == BOOLEAN { return emit_byte(out, ws, token.a as u8); }
    if tag == INT32 {
        if !reserve_output(out, ws, 4) { return false; }
        put32(out, token.a as! u32);
        return true;
    }
    if tag == INT64 || tag == DOUBLE {
        if !reserve_output(out, ws, 8) { return false; }
        if kind == goose_wire_model::F32 || kind == goose_wire_model::F16 {
            let value = if kind == goose_wire_model::F32 { binary::f32_of_bits(token.a as u32) }
                else { goose_wire_number::widen_half(token.a as u16) };
            put64(out, binary::bits_of_f64(value));
        } else { put64(out, token.a); }
        return true;
    }
    if kind == goose_wire_model::CHAR {
        var bytes: u8[..4] = [];
        if !goose_wire_unicode::append_scalar(bytes, token.a as u32) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, ws.accounting.output_bytes, "invalid Unicode scalar");
        }
        return emit_text(out, ws, bytes, false);
    }
    let bytes = doc.bytes[(token.a as i64)..((token.a + token.b) as i64)];
    if kind == goose_wire_model::TEXT { return emit_text(out, ws, bytes, false); }
    if kind == goose_wire_model::BYTES { return emit_binary(out, ws, bytes, binary_subtype(doc, token), options); }
    if kind == goose_wire_model::DECIMAL {
        let decimal, valid = goose_wire_bson_decimal::parse(bytes, ws, ws.accounting.output_bytes);
        if !valid || !reserve_output(out, ws, 16) { return false; }
        put64(out, decimal.lo);
        put64(out, decimal.hi);
        return true;
    }
    return emit_extension(out, ws, bytes, tag, token.c, options);
}
fn start_output(out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, tag: u8,
                end: u32, count: u64, named: bool = false) -> bool {
    let at = ws.accounting.output_bytes;
    if tag != CODE_SCOPE && !count_limit(ws, tag == ARRAY, count, at) { return false; }
    if !goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame { kind: tag, token: end,
        state: if named { 1 } else { 0 }, mark: out.len as u64 }, at) || !reserve_output(out, ws, 4) { return false; }
    put32(out, 0);
    return true;
}
fn finish_output(out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let frame = ws.frames[ws.frames.len - 1];
    if frame.kind != 0 {
        if frame.kind != CODE_SCOPE && !emit_byte(out, ws, 0) { return false; }
        if !goose_wire_workspace::work(ws, 4, ws.accounting.output_bytes) { return false; }
        let size = (out.len as u64 - frame.mark) as u32;
        let at = frame.mark as i64;
        out[at] = size as! u8;
        out[at + 1] = (size >> 8) as! u8;
        out[at + 2] = (size >> 16) as! u8;
        out[at + 3] = (size >> 24) as u8;
    }
    ws.frames.pop();
    return goose_wire_workspace::release_scratch(ws, 30, ws.accounting.output_bytes);
}
fn emit_key(out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, doc: goose_wire_tape::DocumentOwner&,
            key: u32, parent: i64, tag: u8) -> bool {
    if !emit_byte(out, ws, tag) { return false; }
    if ws.frames[parent].kind == ARRAY {
        var name: u8[..20] = [];
        format_uint(name, ws.frames[parent].count);
        ws.frames[parent].count++;
        return string_limit(ws, name.len as u64, ws.accounting.output_bytes) &&
            emit_bytes(out, ws, name) && emit_byte(out, ws, 0);
    }
    let token = doc.tokens[key];
    return emit_text(out, ws, doc.bytes[(token.a as i64)..((token.a + token.b) as i64)], true);
}
fn encode(root: goose_wire_tape::ValueRef, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, options: Options) -> bool {
    if !goose_wire_tape::valid(root) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "stale or unpublished BSON source");
    }
    let doc .= root.owner;
    let bson = doc.format == goose_wire_model::Format.BSON || doc.domain == goose_wire_model::Domain.Model;
    let base = ws.frames.len;
    var index = root.index;
    let end = doc.tokens[index].next;
    while index < end {
        while ws.frames.len > base && ws.frames[ws.frames.len - 1].token == index {
            if !finish_output(out, ws) { return false; }
        }
        let parent = ws.frames.len - 1;
        let element = parent >= base && ws.frames[parent].state == 0;
        let key = index;
        ws.error.has_token = true;
        ws.error.token = index;
        if element && ws.frames[parent].kind == DOCUMENT {
            if doc.tokens[index].kind != goose_wire_model::TEXT {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, ws.accounting.output_bytes, "BSON keys must be text");
            }
            index++;
        }
        while doc.tokens[index].kind == goose_wire_model::SOME || doc.tokens[index].kind == goose_wire_model::NEWTYPE {
            if !goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame { token: doc.tokens[index].next },
                ws.accounting.output_bytes) { return false; }
            index++;
        }
        ws.error.token = index;
        if !goose_wire_workspace::work(ws, 1, ws.accounting.output_bytes) { return false; }
        let token = doc.tokens[index];
        let kind = token.kind;
        let tag = tag_for(token, bson, ws);
        if tag == 0 { return false; }
        if parent < base && tag != DOCUMENT {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "BSON root must be a document");
        }
        if element && !emit_key(out, ws, doc, key, parent, tag) { return false; }
        if kind >= goose_wire_model::VARIANT_UNIT && kind <= goose_wire_model::VARIANT_STRUCT {
            let metadata, found = goose_wire_tape::annotation(goose_wire_tape::ValueRef { doc, root.epoch, index }, ws);
            if !found { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "variant name required"); }
            let name = doc.bytes[(metadata.variant_offset as i64)..((metadata.variant_offset + metadata.variant_length) as i64)];
            if kind == goose_wire_model::VARIANT_UNIT {
                if !emit_text(out, ws, name, false) { return false; }
            } else {
                if !start_output(out, ws, DOCUMENT, token.next, 1, true) { return false; }
                var inner: u8 = if kind == goose_wire_model::VARIANT_STRUCT { DOCUMENT } else { ARRAY };
                if kind == goose_wire_model::VARIANT_NEWTYPE {
                    var child = index + 1;
                    while doc.tokens[child].kind == goose_wire_model::NEWTYPE || doc.tokens[child].kind == goose_wire_model::SOME {
                        if !goose_wire_workspace::work(ws, 1, ws.accounting.output_bytes) { return false; }
                        child++;
                    }
                    inner = tag_for(doc.tokens[child], bson, ws);
                }
                if inner == 0 || !emit_byte(out, ws, inner) || !emit_text(out, ws, name, true) { return false; }
                if kind != goose_wire_model::VARIANT_NEWTYPE && !start_output(out, ws, inner, token.next, token.c) { return false; }
            }
        } else if tag == DOCUMENT || tag == ARRAY {
            if !start_output(out, ws, tag, token.next, token.c) { return false; }
        } else if tag == CODE_SCOPE {
            if token.c != 2 || doc.tokens[index + 1].kind != goose_wire_model::TEXT ||
               (doc.tokens[index + 2].kind != goose_wire_model::MAP && doc.tokens[index + 2].kind != goose_wire_model::STRUCT) {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, ws.accounting.output_bytes, "BSON scope requires [code, document]");
            }
            let code = doc.tokens[index + 1];
            let scope = doc.tokens[index + 2];
            if !start_output(out, ws, CODE_SCOPE, token.next, 2) ||
               !emit_scalar(out, ws, doc, code, STRING, options) || !start_output(out, ws, DOCUMENT, scope.next, scope.c) { return false; }
            index += 2;
        } else if !emit_scalar(out, ws, doc, token, tag, options) { return false; }
        index++;
    }
    while ws.frames.len > base { if !finish_output(out, ws) { return false; } }
    ws.error.has_token = false;
    return true;
}
fn write_value(root: goose_wire_tape::ValueRef, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
               options: Options = Options {}) -> bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.BSON, ws.limits, identity(options)) { return false; }
    let start = out.len;
    let saved = goose_wire_workspace::mark(ws);
    let result = ws.accounting.result_bytes;
    let ok = encode(root, out, ws, options);
    if !goose_wire_workspace::restore(ws, saved) || !ok {
        out.resize(start, 0);
        goose_wire_workspace::release_result(ws, ws.accounting.result_bytes - result, 0);
        return false;
    }
    ws.state = goose_wire_model::State.Complete;
    return true;
}
// A non-seekable sink cannot receive an unpatched length. Encode directly
// into the shared byte spool once, then use goose_wire_stream::drain/reset
// for leased short writes, WouldBlock continuations and explicit cancellation.
fn capture(root: goose_wire_tape::ValueRef, writer: goose_wire_stream::CapturedWriter&,
           ws: goose_wire_workspace::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.BSON, ws.limits, identity(options)) ||
       !goose_wire_stream::bind(writer.progress, ws) { return false; }
    let saved = goose_wire_workspace::mark(ws);
    ws.output_is_scratch = true;
    let ok = encode(root, writer.pending, ws, options);
    ws.output_is_scratch = false;
    if !ok {
        writer.pending.resize(0, 0);
        goose_wire_workspace::restore(ws, saved);
        writer.progress.state = ws.state;
        return false;
    }
    writer.progress.length = writer.pending.len;
    writer.progress.state = goose_wire_model::State.Suspended;
    ws.state = writer.progress.state;
    return true;
}

// Typed projections keep source slices borrowed from the ValueRef owner;
// no second document, index, or host-side BSON object is needed.
struct Timestamp { seconds: u32 = 0, increment: u32 = 0 }
struct ObjectID { bytes: u8[12] = [0; 12] }
fn type_code(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> u8, bool {
    let token, valid = goose_wire_tape::read(value, ws);
    if !valid { return 0, false; }
    let bson = value.owner.format == goose_wire_model::Format.BSON || value.owner.domain == goose_wire_model::Domain.Model;
    let tag = tag_for(token, bson, ws);
    return tag, tag != 0;
}
fn mismatch(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "unexpected BSON type");
}
fn read_binary(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> u8, const u8[:], bool {
    let token, valid = goose_wire_tape::read(value, ws);
    if !valid { return 0, "", false; }
    if token.kind != goose_wire_model::BYTES { return 0, "", mismatch(ws); }
    let bytes, ok = goose_wire_tape::bytes(value, ws);
    return binary_subtype(value.owner, token), bytes, ok;
}
fn read_extension(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&, tag: u8) -> const u8[:], bool {
    let token, valid = goose_wire_tape::read(value, ws);
    if !valid { return "", false; }
    if (value.owner.format != goose_wire_model::Format.BSON && value.owner.domain != goose_wire_model::Domain.Model) ||
       token.kind != goose_wire_model::EXTENSION || token.flags != tag || !extension_tag(tag) { return "", mismatch(ws); }
    if tag == REGEX || tag == DB_POINTER {
        if token.c > token.b || (tag == DB_POINTER && token.b - token.c != 12) { return "", invalid_length(ws, 0); }
    } else if tag != JAVASCRIPT && tag != SYMBOL && token.b != fixed_width(tag) { return "", invalid_length(ws, 0); }
    return goose_wire_tape::bytes(value, ws);
}
fn read_timestamp(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> Timestamp, bool {
    let bytes, ok = read_extension(value, ws, TIMESTAMP);
    if !ok { return Timestamp {}, false; }
    return Timestamp { binary::u32le(bytes, 4), binary::u32le(bytes, 0) }, true;
}
fn read_datetime(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> i64, bool {
    let bytes, ok = read_extension(value, ws, DATETIME);
    if !ok { return 0, false; }
    return binary::u64le(bytes, 0) as! i64, true;
}
fn read_decimal128(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_bson_decimal::Decimal128, bool {
    let bytes, ok = read_extension(value, ws, DECIMAL128);
    if !ok { return goose_wire_bson_decimal::Decimal128 {}, false; }
    return goose_wire_bson_decimal::Decimal128 { binary::u64le(bytes, 0), binary::u64le(bytes, 8) }, true;
}
// https://github.com/mongodb/specifications/blob/master/source/bson-objectid/objectid.md
// Unlike BSON scalar integers the unsigned timestamp prefix is big endian.
fn object_id_seconds(id: const ObjectID&) -> u32 { binary::u32be(id.bytes, 0) }
fn object_id_text(id: const ObjectID&) -> u8[..24] {
    var text: u8[..24] = [];
    for byte in id.bytes {
        text.push(goose_wire_adapters::hex_symbol(byte >> 4));
        text.push(goose_wire_adapters::hex_symbol(byte & 15));
    }
    return text;
}
fn parse_object_id(text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> ObjectID, bool {
    if text.len != 24 { return ObjectID {}, invalid_length(ws, 0); }
    if !goose_wire_adapters::input(ws, text) { return ObjectID {}, false; }
    var id = ObjectID {};
    for i in 0..12 {
        let high = goose_wire_adapters::hex_digit(text[i * 2], goose_wire_adapters::HexCase.CaseInsensitive);
        let low = goose_wire_adapters::hex_digit(text[i * 2 + 1], goose_wire_adapters::HexCase.CaseInsensitive);
        if high > 15 || low > 15 {
            return ObjectID {}, goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, (i * 2) as u64, "invalid ObjectID hex digit");
        }
        id.bytes[i] = high << 4 | low;
    }
    return id, true;
}
fn read_object_id(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> ObjectID, bool {
    let bytes, ok = read_extension(value, ws, OBJECT_ID);
    if !ok { return ObjectID {}, false; }
    var id = ObjectID {};
    for byte, i in bytes { id.bytes[i] = byte; }
    return id, true;
}
fn read_regex(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> const u8[:], const u8[:], bool {
    let bytes, ok = read_extension(value, ws, REGEX);
    if !ok { return "", "", false; }
    let split = value.owner.tokens[value.index].c as i64;
    return bytes[..split], bytes[split..], true;
}
fn read_db_pointer(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> const u8[:], ObjectID, bool {
    let bytes, ok = read_extension(value, ws, DB_POINTER);
    if !ok { return "", ObjectID {}, false; }
    let split = bytes.len - 12;
    var id = ObjectID {};
    for byte, i in bytes[split..] { id.bytes[i] = byte; }
    return bytes[..split], id, true;
}
fn read_code_scope(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> const u8[:], goose_wire_tape::ValueRef, bool {
    let tag, ok = type_code(value, ws);
    if !ok { return "", value, false; }
    let doc .= value.owner;
    if tag != CODE_SCOPE || doc.tokens[value.index].c != 2 || doc.tokens[value.index + 1].kind != goose_wire_model::TEXT ||
       (doc.tokens[value.index + 2].kind != goose_wire_model::MAP && doc.tokens[value.index + 2].kind != goose_wire_model::STRUCT) {
        return "", value, mismatch(ws);
    }
    let code, valid = goose_wire_tape::bytes(goose_wire_tape::ValueRef { doc, value.epoch, value.index + 1 }, ws);
    return code, goose_wire_tape::ValueRef { doc, value.epoch, value.index + 2 }, valid;
}

// Recorder operations compose with goose_wire_encode::begin, begin_compound,
// text, ... end_compound and finish. On failure use the recorder's abort.
fn append_binary(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, subtype: u8, bytes: const u8[:]) -> bool {
    if !goose_wire_encode::bytes(doc, ws, bytes) { return false; }
    doc.tokens[doc.tokens.len - 1].flags = subtype;
    return true;
}
fn append_extension(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, tag: u8,
                    first: const u8[:] = "", second: const u8[:] = "") -> bool {
    if !extension_tag(tag) { return mismatch(ws); }
    let pair = tag == REGEX || tag == DB_POINTER;
    let text = pair || tag == JAVASCRIPT || tag == SYMBOL;
    if (!pair && second.len != 0) || (tag == DB_POINTER && second.len != 12) ||
       (!text && first.len as u64 != fixed_width(tag)) { return invalid_length(ws, 0); }
    if text && (!string_limit(ws, first.len as u64, 0) || !goose_wire_unicode::validate_text(first, ws)) { return false; }
    if tag == REGEX {
        if !string_limit(ws, second.len as u64, 0) { return false; }
        let flags, ok = regex_flags(second, Options {}, ws, 0);
        if !ok { return false; }
    }
    if !goose_wire_encode::accept(doc, ws) || !goose_wire_tape::admit_token_count(doc.tokens.len as u64, 1, ws, 0) { return false; }
    let start = doc.bytes.len as u64;
    if !goose_wire_tape::append_bytes(doc, ws, first, 0, text) ||
       (pair && !goose_wire_tape::append_bytes(doc, ws, second, 0, tag == REGEX)) { return false; }
    return goose_wire_tape::append(doc, ws, goose_wire_model::Token { kind: goose_wire_model::EXTENSION, flags: tag,
        next: doc.tokens.len as u32 + 1, a: start, b: doc.bytes.len as u64 - start, c: if pair { first.len as u64 } else { 0 } });
}
fn append_timestamp(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, time: Timestamp) -> bool {
    var bytes: u8[..8] = [];
    put32(bytes, time.increment);
    put32(bytes, time.seconds);
    return append_extension(doc, ws, TIMESTAMP, bytes);
}
fn append_datetime(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, milliseconds: i64) -> bool {
    var bytes: u8[..8] = [];
    put64(bytes, milliseconds as! u64);
    return append_extension(doc, ws, DATETIME, bytes);
}
fn append_decimal128(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, value: goose_wire_bson_decimal::Decimal128) -> bool {
    var bytes: u8[..16] = [];
    put64(bytes, value.lo);
    put64(bytes, value.hi);
    return append_extension(doc, ws, DECIMAL128, bytes);
}
fn begin_code_scope(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, code: const u8[:]) -> bool {
    if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::SEQUENCE, true, 2, 0) { return false; }
    doc.tokens[doc.tokens.len - 1].flags = CODE_SCOPE;
    return goose_wire_encode::text(doc, ws, code) && goose_wire_encode::begin_compound(doc, ws, goose_wire_model::MAP, false, 0, 0);
}
fn end_code_scope(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_encode::active(doc, ws) { return false; }
    if ws.frames.len < 2 || ws.frames[ws.frames.len - 1].kind != goose_wire_model::MAP ||
       doc.tokens[ws.frames[ws.frames.len - 2].token].flags != CODE_SCOPE {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "no BSON code scope to close");
    }
    return goose_wire_encode::end_compound(doc, ws) && goose_wire_encode::end_compound(doc, ws);
}
