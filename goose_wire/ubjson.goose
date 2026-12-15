namespace goose_wire_ubjson;
import std;
import binary;
import model;
import error;
import workspace;
import tape;
import integer;
import number;
import unicode;
import name_index;
import stream;

// Universal Binary JSON, draft 12. Markers, byte order and JSON-number grammar:
// https://ubjson.org/type-reference/value-types/
// https://github.com/Iotic-Labs/py-ubjson/blob/master/UBJSON-Specification.md
// A counted container has NO closing byte. $ also removes the opening marker
// of each nested value, not just markers on fixed-width scalars.
// https://ubjson.org/type-reference/container-types/#optimized-format
// https://ubjson.org/type-reference/binary-data/
enum Containers { Delimited, Counted, Typed }
struct Options {
    // Typed uses counts everywhere and elides uniform value markers. BYTES
    // always uses [$U#; turn off the binary projection to read it as a list.
    containers: Containers = Containers.Typed,
    uint8_arrays_as_bytes: bool = true,
    reject_duplicates: bool = true
}
fn profile(options: Options) -> u64 {
    var id: u64 = if options.containers == Containers.Typed { 3 }
        else if options.containers == Containers.Counted { 2 } else { 1 };
    if options.uint8_arrays_as_bytes { id |= 4; }
    if options.reject_duplicates { id |= 8; }
    return id;
}
fn integer_width(marker: u8) -> u32 {
    if marker == 'i' || marker == 'U' { return 1; }
    if marker == 'I' { return 2; }
    if marker == 'l' { return 4; }
    if marker == 'L' { return 8; }
    return 0;
}
fn width(marker: u8) -> u32 {
    if marker == 'd' { return 4; }
    if marker == 'D' { return 8; }
    if marker == 'C' { return 1; }
    return integer_width(marker);
}
fn valid_type(marker: u8) -> bool {
    marker == 'N' || marker == 'T' || marker == 'F' || marker == 'Z' || marker == 'S' ||
    marker == 'H' || marker == '[' || marker == '{' || width(marker) != 0
}
fn pop_frame(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    ws.frames.pop();
    return goose_wire_workspace::release_scratch(ws, 30, 0);
}
fn check_names(doc: goose_wire_tape::DocumentOwner&, index: u32, ws: goose_wire_workspace::DecodeWorkspace&,
               options: Options, offset: u64) -> bool {
    let map = doc.tokens[index];
    let saved = goose_wire_workspace::mark(ws);
    let unique = options.reject_duplicates && map.c > 1;
    if unique && !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes,
        map.c * 4, offset) { return false; }
    var key = index + 1;
    while key < map.next {
        if !goose_wire_workspace::key_work(ws, 1, offset) { return false; }
        if doc.tokens[key].kind != goose_wire_model::TEXT {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, offset, "UBJSON object name must be text");
        }
        if unique { ws.indices.push(key); }
        key = doc.tokens[key + 1].next;
    }
    if unique && !goose_wire_name_index::check(doc, ws, saved.indices, ws.indices.len, offset) {
        if ws.error.category == goose_wire_error::Category.DuplicateField && ws.error.has_token && doc.spans.len != 0 {
            ws.error.offset = doc.spans[ws.error.token].start;
        }
        return false;
    }
    return goose_wire_workspace::restore(ws, saved);
}

enum Status { NeedInput, ValueComplete, Error }
struct FeedResult { consumed: u64, status: Status }
enum Phase { Next, Header, Type, RequireCount, LengthMarker, Length, Scalar, Payload, RootEnd }
let UNCOUNTED: u64 = 0xFFFFFFFFFFFFFFFF;
// Frames: mark = promised count or UNCOUNTED, count = entries started,
// state = implied type or zero, position = whether an object key is complete.
// No retained slice or input spool: the only partial scalar is an accumulator.
struct Parser {
    state: goose_wire_model::State = goose_wire_model::State.Ready,
    workspace_id: u64 = 0, generation: u64 = 0, owner_id: u64 = 0, epoch: u64 = 0,
    limits: goose_wire_model::Limits = goose_wire_model::Limits {},
    name_profile: goose_wire_model::DynamicNameProfile = goose_wire_model::DynamicNameProfile.HostSecret,
    name_binding: u64 = 0,
    saved: goose_wire_workspace::Mark = goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 },
    options: Options = Options {}, exact: bool = true,
    phase: Phase = Phase.Next,
    offset: u64 = 0, start: u64 = 0, payload_start: u64 = 0,
    marker: u8 = 0, size_marker: u8 = 0,
    bits: u64 = 0, remaining: u64 = 0, arena_start: u64 = 0
}
fn begin(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
         exact: bool = true, options: Options = Options {}) -> bool {
    let id = profile(options) | (if exact { 16 } else { 0 });
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.UBJSON, ws.limits, id) ||
       !goose_wire_tape::begin(doc, ws, goose_wire_model::Domain.Wire, id) { return false; }
    p = Parser { state: ws.state, workspace_id: ws.identity, generation: ws.generation,
        owner_id: doc.identity, epoch: doc.epoch, limits: ws.limits, saved: goose_wire_workspace::mark(ws),
        options: options, exact: exact, name_profile: ws.name_profile, name_binding: ws.name_binding };
    return true;
}
fn owns_input(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    p.workspace_id == ws.identity && p.generation == ws.generation && p.owner_id == doc.identity &&
    p.epoch == doc.epoch && !doc.retired && !ws.retired
}
fn bound(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    owns_input(p, doc, ws) && p.offset == ws.accounting.input_bytes && p.name_profile == ws.name_profile &&
    p.name_binding == ws.name_binding && p.limits == ws.limits && doc.profile == ws.options_id &&
    (profile(p.options) | (if p.exact { 16 } else { 0 })) == ws.options_id &&
    doc.format == goose_wire_model::Format.UBJSON && ws.format == doc.format && ws.state == p.state
}
fn abort(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    p.state = ws.state;
    if !goose_wire_tape::reset(doc, ws) || !goose_wire_workspace::restore(ws, p.saved) { return false; }
    return false;
}
fn cancel(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !bound(p, doc, ws) || doc.published {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "invalid UBJSON cancellation");
        if !doc.published && owns_input(p, doc, ws) { abort(p, doc, ws); }
        return false;
    }
    goose_wire_workspace::fail(ws, goose_wire_error::Category.Cancelled, p.offset, "UBJSON input cancelled");
    return abort(p, doc, ws);
}
fn finish_scalar(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
                 token: goose_wire_model::Token) -> bool {
    if !goose_wire_tape::admit_token_count(doc.tokens.len as u64, 1, ws, p.start) { return false; }
    var value = token;
    value.next = doc.tokens.len as u32 + 1;
    p.phase = if ws.frames.len == p.saved.frames { Phase.RootEnd } else { Phase.Next };
    return goose_wire_tape::append_span(doc, ws, value, p.start, p.offset);
}
fn finish_container(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let frame = ws.frames[ws.frames.len - 1];
    doc.tokens[frame.token].next = doc.tokens.len as u32;
    doc.tokens[frame.token].c = if frame.state == 'N' { 0 } else { frame.count };
    if !goose_wire_tape::close_span(doc, ws, frame.token, p.offset) ||
       (frame.kind == goose_wire_model::MAP && !check_names(doc, frame.token, ws, p.options, doc.spans[frame.token].start)) ||
       !pop_frame(ws) { return false; }
    p.phase = if ws.frames.len == p.saved.frames { Phase.RootEnd } else { Phase.Next };
    return true;
}
fn start_value(p: Parser&, marker: u8, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if ws.frames.len > p.saved.frames {
        let top = ws.frames.len - 1;
        let limit = if ws.frames[top].kind == goose_wire_model::MAP { ws.limits.members } else { ws.limits.elements };
        if !goose_wire_workspace::admit_extent(ws, ws.frames[top].count, 1, limit, p.start, "UBJSON container limit exceeded") { return false; }
        ws.frames[top].count++;
        ws.frames[top].position = 0;
    }
    p.marker = marker;
    if marker == 'Z' { return finish_scalar(p, doc, ws, goose_wire_model::Token { goose_wire_model::NULL }); }
    if marker == 'T' || marker == 'F' {
        return finish_scalar(p, doc, ws, goose_wire_model::Token { kind: goose_wire_model::BOOL, a: if marker == 'T' { 1 } else { 0 } });
    }
    if marker == 'S' || marker == 'H' { p.phase = Phase.LengthMarker; return true; }
    if marker == '[' || marker == '{' {
        let kind = if marker == '[' { goose_wire_model::SEQUENCE } else { goose_wire_model::MAP };
        if !goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame {
                kind: kind, token: doc.tokens.len as u32, mark: UNCOUNTED }, p.start) ||
           !goose_wire_tape::append_span(doc, ws, goose_wire_model::Token { kind }, p.start, p.offset) { return false; }
        p.phase = Phase.Header;
        return true;
    }
    p.remaining = width(marker);
    if p.remaining == 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, p.start, "invalid UBJSON value marker"); }
    p.bits = 0;
    p.phase = Phase.Scalar;
    return true;
}
fn finish_fixed(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let marker = p.marker;
    var token = goose_wire_model::Token { kind: goose_wire_model::U8, a: p.bits };
    if marker == 'C' {
        if p.bits > 127 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, p.offset - 1, "UBJSON char must be ASCII"); }
        if !goose_wire_workspace::admit_extent(ws, 0, 1, ws.limits.string_bytes, p.start, "UBJSON char limit exceeded") { return false; }
        token.kind = goose_wire_model::CHAR;
    } else if marker == 'd' || marker == 'D' {
        token.kind = if marker == 'd' { goose_wire_model::F32 } else { goose_wire_model::F64 };
        if nonfinite(token) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, p.start, "nonfinite UBJSON number must use null"); }
    } else if marker != 'U' {
        token.kind = if marker == 'i' { goose_wire_model::I8 } else if marker == 'I' { goose_wire_model::I16 }
            else if marker == 'l' { goose_wire_model::I32 } else { goose_wire_model::I64 };
        let bits = integer_width(marker) * 8;
        if p.bits >> (bits - 1) != 0 {
            if bits < 64 { token.a |= 0xFFFFFFFFFFFFFFFF << bits; }
            token.b = 0xFFFFFFFFFFFFFFFF;
        }
    }
    return finish_scalar(p, doc, ws, token);
}
fn start_length(p: Parser&, marker: u8, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    p.remaining = integer_width(marker);
    if p.remaining == 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, p.offset - 1, "UBJSON length requires an integer marker");
    }
    p.size_marker = marker;
    p.bits = 0;
    p.phase = Phase.Length;
    return true;
}
fn finish_length(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let length = p.bits;
    if p.size_marker != 'U' && length >> (integer_width(p.size_marker) * 8 - 1) != 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, p.offset - integer_width(p.size_marker),
            "negative UBJSON length or count");
    }
    if p.marker == '#' {
        let top = ws.frames.len - 1;
        let frame = ws.frames[top];
        let array = frame.kind == goose_wire_model::SEQUENCE;
        if !goose_wire_workspace::admit_extent(ws, 0, length, if array { ws.limits.elements } else { ws.limits.members },
            p.start, "UBJSON container limit exceeded") { return false; }
        ws.frames[top].mark = length;
        if !array || frame.state != 'U' || !p.options.uint8_arrays_as_bytes {
            // Valueless runs can expand a six-byte header to millions of tokens.
            // Bound them before any loop, including total live storage across runs.
            // https://json.nlohmann.me/api/macros/json_ubjson_valueless_elements_per_byte/
            if array && frame.state == 'N' { ws.frames[top].count = length; }
            else if frame.state != 'N' {
                let children = if array { length } else { length * 2 };
                if !goose_wire_tape::admit_token_count(doc.tokens.len as u64, children, ws, p.start) ||
                   !goose_wire_workspace::admit_extent(ws, ws.accounting.work, children, ws.limits.work,
                       p.start, "UBJSON child records exceed work budget") ||
                   !goose_wire_workspace::admit_extent(ws, ws.accounting.result_bytes, children * 48, ws.limits.result_bytes,
                       p.start, "UBJSON child records exceed result budget") { return false; }
            }
            // Even marker-only object values require a length-prefixed key.
            // A typed nested container can be empty (one closing byte).
            let implied = frame.state;
            var minimum: u64 = if implied == 0 || implied == '[' || implied == '{' { 1 }
                else if implied == 'S' { 2 } else if implied == 'H' { 3 } else { width(implied) };
            if !array { minimum += 2; }
            // No-op counts need no tape records, so need not fit a u32.
            if minimum != 0 && length > (ws.limits.input_bytes - p.offset) / minimum {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, p.start,
                    "UBJSON container exceeds input budget");
            }
            p.phase = Phase.Next;
            return true;
        }
        // The array token already owns its source span. Fill its payload in
        // place instead of constructing a temporary array of integer tokens.
        p.marker = 'U';
    }
    let metadata = if length != 0 && (p.marker == 'S' || p.marker == 0) { goose_wire_tape::text_region_growth(doc) } else { 0 };
    // Binary arrays reuse the array token; discarded no-op names have none.
    let record: u64 = if p.marker == 'U' || p.marker == 0 && ws.frames[ws.frames.len - 1].state == 'N' { 0 } else { 48 };
    if !goose_wire_workspace::admit_extent(ws, 0, length, ws.limits.string_bytes, p.start, "UBJSON payload limit exceeded") ||
       (p.marker == 'H' && !goose_wire_number::admit_bytes(0, length, ws, p.start)) ||
       !goose_wire_workspace::admit_extent(ws, ws.accounting.result_bytes, length + metadata + record, ws.limits.result_bytes, p.start, "UBJSON payload exceeds result budget") ||
       !goose_wire_workspace::admit_extent(ws, p.offset, length, ws.limits.input_bytes, p.start, "UBJSON payload exceeds input budget") ||
       !goose_wire_tape::admit_byte_count(doc.bytes.len as u64, length, ws, p.start) { return false; }
    p.arena_start = doc.bytes.len as u64;
    p.payload_start = p.offset;
    p.remaining = length;
    p.phase = Phase.Payload;
    return true;
}
fn finish_payload(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let data = doc.bytes[(p.arena_start as i64)..];
    var token = goose_wire_model::Token { kind: goose_wire_model::TEXT, a: p.arena_start, b: data.len as u64 };
    if p.marker == 'U' {
        let index = ws.frames[ws.frames.len - 1].token;
        token.kind = goose_wire_model::BYTES;
        token.next = index + 1;
        doc.tokens[index] = token;
        if !goose_wire_tape::close_span(doc, ws, index, p.offset) || !pop_frame(ws) { return false; }
        p.phase = if ws.frames.len == p.saved.frames { Phase.RootEnd } else { Phase.Next };
        return true;
    }
    if p.marker == 'H' {
        let decimal, valid = goose_wire_number::scan(data, ws, p.payload_start);
        if !valid { return false; }
        token.kind = goose_wire_model::DECIMAL;
    } else if !goose_wire_unicode::validate_text(data, ws, p.payload_start) { return false; }
    if p.marker == 0 {
        let top = ws.frames.len - 1;
        if ws.frames[top].state == 'N' {
            // A typed no-op object still has names, but contributes no pairs.
            ws.frames[top].count++;
            p.phase = Phase.Next;
            return goose_wire_tape::truncate(doc, ws, doc.tokens.len, p.arena_start as i64, doc.annotations.len);
        }
        ws.frames[top].position = 1;
    }
    return finish_scalar(p, doc, ws, token);
}
fn consume(p: Parser&, count: u64, at: i64&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::work(ws, count, p.offset) || !goose_wire_workspace::admit_input(ws, count, p.offset) { return false; }
    p.offset += count;
    at += count as i64;
    return true;
}
fn advance(p: Parser&, input: const u8[:], at: i64&, doc: goose_wire_tape::DocumentOwner&,
           ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    loop {
        if p.phase == Phase.RootEnd {
            if !p.exact || at == input.len { return true; }
            if input[at] != 'N' { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, p.offset, "trailing UBJSON value"); }
            if !consume(p, 1, at, ws) { return false; }
            continue;
        }
        if p.phase == Phase.Next && ws.frames.len > p.saved.frames {
            let frame = ws.frames[ws.frames.len - 1];
            if frame.count == frame.mark {
                if !goose_wire_workspace::work(ws, 1, p.offset) || !finish_container(p, doc, ws) { return false; }
                continue;
            }
            if frame.state != 0 && (frame.kind == goose_wire_model::SEQUENCE || frame.position == 1) {
                p.start = p.offset;
                if !goose_wire_workspace::work(ws, 1, p.offset) || !start_value(p, frame.state, doc, ws) { return false; }
                continue;
            }
        }
        if p.phase == Phase.Payload && p.remaining == 0 {
            if !finish_payload(p, doc, ws) { return false; }
            continue;
        }
        if at == input.len { return true; }
        let byte = input[at];
        if p.phase == Phase.Header && byte != '$' && byte != '#' && byte != 'N' { p.phase = Phase.Next; continue; }
        if p.phase == Phase.Payload || p.phase == Phase.Scalar || p.phase == Phase.Length {
            let start = at;
            let offset = p.offset;
            let count = min(p.remaining, (input.len - at) as u64);
            if !consume(p, count, at, ws) { return false; }
            p.remaining -= count;
            if p.phase == Phase.Payload {
                if !goose_wire_tape::append_bytes(doc, ws, input[start..at], offset, p.marker == 'S' || p.marker == 0) { return false; }
            } else {
                // Accumulate at most eight bytes, including across unaligned
                // chunk boundaries. Never shift a signed value or by 64.
                for part in input[start..at] { p.bits = (p.bits << 8) | part; }
                if p.remaining == 0 {
                    if p.phase == Phase.Length { if !finish_length(p, doc, ws) { return false; } }
                    else if !finish_fixed(p, doc, ws) { return false; }
                }
            }
            continue;
        }
        if !consume(p, 1, at, ws) { return false; }
        if p.phase == Phase.LengthMarker {
            if !start_length(p, byte, ws) { return false; }
        } else if p.phase == Phase.Type {
            if !valid_type(byte) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, p.offset - 1, "invalid UBJSON optimized type"); }
            ws.frames[ws.frames.len - 1].state = byte;
            p.phase = Phase.RequireCount;
        } else if p.phase == Phase.Header || p.phase == Phase.RequireCount {
            if p.phase == Phase.Header && byte == 'N' { continue; }
            if byte == '$' && p.phase == Phase.Header { p.phase = Phase.Type; }
            else if byte == '#' { p.marker = '#'; p.phase = Phase.LengthMarker; }
            else { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, p.offset - 1, "UBJSON type must precede a count"); }
        } else {
            // Keep-alives are skipped only at marker boundaries. An N in a
            // typed byte array, numeric body, name, or string is literal data.
            if byte == 'N' { continue; }
            p.start = p.offset - 1;
            if ws.frames.len > p.saved.frames {
                let frame = ws.frames[ws.frames.len - 1];
                let object = frame.kind == goose_wire_model::MAP;
                if frame.mark == UNCOUNTED && frame.position == 0 && ((object && byte == '}') || (!object && byte == ']')) {
                    if !finish_container(p, doc, ws) { return false; }
                    continue;
                }
                if object && frame.position == 0 {
                    if !goose_wire_workspace::admit_extent(ws, frame.count, 1, ws.limits.members, p.start, "UBJSON member limit exceeded") { return false; }
                    p.marker = 0;
                    if !start_length(p, byte, ws) { return false; }
                    continue;
                }
            }
            if !start_value(p, byte, doc, ws) { return false; }
        }
    }
}
fn feed(p: Parser&, input: const u8[:], final: bool, doc: goose_wire_tape::DocumentOwner&,
        ws: goose_wire_workspace::DecodeWorkspace&) -> FeedResult {
    if p.state == goose_wire_model::State.Failed || p.state == goose_wire_model::State.Cancelled { return FeedResult { 0, Status.Error }; }
    if !bound(p, doc, ws) || doc.published {
        if p.state == goose_wire_model::State.Complete && input.len == 0 && doc.published && bound(p, doc, ws) {
            return FeedResult { 0, Status.ValueComplete };
        }
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "invalid UBJSON continuation");
        if !doc.published && owns_input(p, doc, ws) { abort(p, doc, ws); }
        return FeedResult { 0, Status.Error };
    }
    ws.state = goose_wire_model::State.Active;
    var at: i64 = 0;
    if goose_wire_workspace::work(ws, 0, p.offset) && advance(p, input, at, doc, ws) {
        if p.phase == Phase.RootEnd && (final || !p.exact) {
            doc.source_length = p.offset;
            if goose_wire_workspace::restore(ws, p.saved) && goose_wire_tape::finalize(doc, ws) {
                doc.validation_flags |= goose_wire_tape::VALID_SYNTAX;
                if p.options.reject_duplicates { doc.validation_flags |= goose_wire_tape::VALID_DUPLICATE_KEYS; }
                p.epoch = doc.epoch;
                p.state = goose_wire_model::State.Complete;
                ws.state = p.state;
                return FeedResult { at as u64, Status.ValueComplete };
            }
        } else if !final {
            p.state = goose_wire_model::State.Suspended;
            ws.state = p.state;
            return FeedResult { at as u64, Status.NeedInput };
        } else { goose_wire_workspace::fail(ws, goose_wire_error::Category.UnexpectedEnd, p.offset, "truncated UBJSON value"); }
    }
    abort(p, doc, ws);
    return FeedResult { at as u64, Status.Error };
}
fn parse_document(input: const u8[:], doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
                  options: Options = Options {}) -> bool {
    var p = Parser {};
    return begin(p, doc, ws, true, options) && feed(p, input, true, doc, ws).status == Status.ValueComplete;
}
fn parse_next(input: const u8[:], doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
              options: Options = Options {}) -> u64, bool {
    var p = Parser {};
    if !begin(p, doc, ws, false, options) { return 0, false; }
    let result = feed(p, input, true, doc, ws);
    return result.consumed, result.status == Status.ValueComplete;
}

// Output uses the same preorder walker for an atomic buffer append and a
// nonblocking sink. Each step yields an inline prefix and at most one range
// in the published arena; a suspended writer never retains a borrowed slice.
struct Writer {
    progress: goose_wire_stream::DrainState = goose_wire_stream::DrainState {},
    saved: goose_wire_workspace::Mark = goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 },
    options: Options = Options {}, owner_id: u64 = 0, epoch: u64 = 0,
    index: u32 = 0, end: u32 = 0, variant_body: bool = false,
    prefix: u8[..64] = [], start: i64 = 0, stop: i64 = 0,
    sending_payload: bool = false
}
fn nonfinite(t: goose_wire_model::Token) -> bool {
    (t.kind == goose_wire_model::F16 && (t.a & 0x7C00) == 0x7C00) ||
    (t.kind == goose_wire_model::F32 && (t.a & 0x7F800000) == 0x7F800000) ||
    (t.kind == goose_wire_model::F64 && (t.a & 0x7FF0000000000000) == 0x7FF0000000000000)
}
fn smallest(value: i64) -> u8 {
    if value >= -128 && value <= 127 { return 'i'; }
    if value >= 0 && value <= 255 { return 'U'; }
    if value >= -32768 && value <= 32767 { return 'I'; }
    if value >= -2147483648 && value <= 2147483647 { return 'l'; }
    return 'L';
}
fn marker_for(t: goose_wire_model::Token, source: goose_wire_model::Format) -> u8 {
    let kind = t.kind;
    if kind == goose_wire_model::BOOL { return if t.a == 0 { 'F' } else { 'T' }; }
    if kind == goose_wire_model::NULL || kind == goose_wire_model::NONE || kind == goose_wire_model::UNIT ||
       kind == goose_wire_model::UNIT_STRUCT || nonfinite(t) { return 'Z'; }
    if kind == goose_wire_model::U8 { return 'U'; }
    // Preserve widths observed on the wire, including uniform integer arrays
    // whose individual elements could be narrowed to different markers.
    if source == goose_wire_model::Format.UBJSON {
        if kind == goose_wire_model::I8 { return 'i'; }
        if kind == goose_wire_model::I16 { return 'I'; }
        if kind == goose_wire_model::I32 { return 'l'; }
        if kind == goose_wire_model::I64 { return 'L'; }
    }
    if kind >= goose_wire_model::I8 && kind <= goose_wire_model::I128 {
        let value, fits = goose_wire_integer::to_i64(goose_wire_integer::Int128 { t.a, t.b });
        return if fits { smallest(value) } else { 'H' };
    }
    if kind >= goose_wire_model::U16 && kind <= goose_wire_model::U128 {
        let value, fits = goose_wire_integer::to_i64(goose_wire_integer::UInt128 { t.a, t.b });
        return if fits { smallest(value) } else { 'H' };
    }
    if kind == goose_wire_model::F16 || kind == goose_wire_model::F32 { return 'd'; }
    if kind == goose_wire_model::F64 { return 'D'; }
    if kind == goose_wire_model::CHAR { return if t.a < 128 { 'C' } else { 'S' }; }
    if kind == goose_wire_model::TEXT || kind == goose_wire_model::VARIANT_UNIT { return 'S'; }
    if kind == goose_wire_model::DECIMAL { return 'H'; }
    if kind == goose_wire_model::SEQUENCE || kind == goose_wire_model::TUPLE || kind == goose_wire_model::TUPLE_STRUCT ||
       kind == goose_wire_model::BYTES { return '['; }
    if goose_wire_model::associative(kind) || kind == goose_wire_model::VARIANT_NEWTYPE || kind == goose_wire_model::VARIANT_TUPLE { return '{'; }
    return 0;
}
fn put_be(w: Writer&, value: u64, count: u32) {
    var remaining = count;
    while remaining != 0 {
        remaining--;
        w.prefix.push(((value >> (remaining * 8)) & 255) as u8);
    }
}
fn put_length(w: Writer&, length: u64) {
    let marker = smallest(length as i64);
    w.prefix.push(marker);
    put_be(w, length, integer_width(marker));
}
fn put_header(w: Writer&, count: u64, implied: u8) {
    if implied != 0 { w.prefix.push('$'); w.prefix.push(implied); }
    if implied != 0 || w.options.containers != Containers.Delimited {
        w.prefix.push('#');
        put_length(w, count);
    }
}
fn admit_payload(length: u64, numeric: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return goose_wire_workspace::admit_extent(ws, 0, length, ws.limits.string_bytes, ws.accounting.output_bytes, "UBJSON payload limit exceeded") &&
        (!numeric || goose_wire_number::admit_bytes(0, length, ws, ws.accounting.output_bytes));
}
fn set_range(w: Writer&, start: u64, length: u64, numeric: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !admit_payload(length, numeric, ws) { return false; }
    put_length(w, length);
    w.start = start as i64;
    w.stop = (start + length) as i64;
    return true;
}
fn uniform_type(w: Writer&, doc: goose_wire_tape::DocumentOwner&, t: goose_wire_model::Token,
                object: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> u8, bool {
    if w.options.containers != Containers.Typed || t.c == 0 { return 0, true; }
    var child = w.index + 1;
    var implied: u8 = 0;
    while child < t.next {
        if !goose_wire_workspace::work(ws, 1, ws.accounting.output_bytes) { return 0, false; }
        if object { child++; }
        let marker = marker_for(doc.tokens[child], doc.format);
        // Preserve list-vs-binary round trips under the binary projection.
        if marker == 0 || (implied != 0 && marker != implied) ||
           (!object && marker == 'U' && w.options.uint8_arrays_as_bytes) { return 0, true; }
        implied = marker;
        child = doc.tokens[child].next;
    }
    return implied, true;
}
fn write_step(w: Writer&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let offset = ws.accounting.output_bytes;
    if !goose_wire_workspace::work(ws, 1, offset) { return false; }
    var key = false;
    var omitted = false;
    if ws.frames.len > w.saved.frames {
        let top = ws.frames.len - 1;
        let frame = ws.frames[top];
        if frame.token == w.index {
            if frame.kind != 0 && w.options.containers == Containers.Delimited { w.prefix.push(frame.kind); }
            return pop_frame(ws);
        }
        if frame.kind == '}' && frame.position != 2 {
            key = frame.position == 0;
            ws.frames[top].position = if key { 1 } else { 0 };
        }
        omitted = key || frame.state != 0;
    }
    let t = doc.tokens[w.index];
    let kind = t.kind;
    if !goose_wire_model::scalar_payload_valid(t) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, offset, "invalid UBJSON source scalar");
    }
    if kind == goose_wire_model::SOME || kind == goose_wire_model::NEWTYPE {
        w.index++;
        return goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame { token: t.next }, offset);
    }
    let body = w.variant_body;
    w.variant_body = false;
    let marker: u8 = if body && kind == goose_wire_model::VARIANT_TUPLE { '[' } else { marker_for(t, doc.format) };
    if marker == 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, offset, "value has no UBJSON representation");
    }
    if !omitted { w.prefix.push(marker); }
    if !body && kind >= goose_wire_model::VARIANT_UNIT && kind <= goose_wire_model::VARIANT_STRUCT {
        let name, found = goose_wire_tape::annotation(goose_wire_tape::ValueRef { doc, w.epoch, w.index }, ws);
        if !found { return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownVariant, offset, "UBJSON variant requires a name"); }
        if kind != goose_wire_model::VARIANT_UNIT {
            if !goose_wire_workspace::admit_extent(ws, 0, 1, ws.limits.members, offset, "UBJSON variant member limit exceeded") ||
               !goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame { kind: '}', token: t.next, position: 2 }, offset) { return false; }
            put_header(w, 1, 0);
            w.variant_body = kind != goose_wire_model::VARIANT_NEWTYPE;
        }
        if !w.variant_body { w.index++; }
        return set_range(w, name.variant_offset, name.variant_length, false, ws);
    }
    if kind == goose_wire_model::BYTES {
        if !goose_wire_workspace::admit_depth(ws, ws.frames.len as u64, 1, offset) ||
           !goose_wire_workspace::admit_extent(ws, 0, t.b, ws.limits.elements, offset, "UBJSON binary element limit exceeded") ||
           !admit_payload(t.b, false, ws) { return false; }
        ws.accounting.max_depth = max(ws.accounting.max_depth, ws.frames.len as u32 + 1);
        put_header(w, t.b, 'U');
        w.start = t.a as i64;
        w.stop = (t.a + t.b) as i64;
    } else if marker == '[' || marker == '{' {
        let object = marker == '{';
        if !goose_wire_workspace::admit_extent(ws, 0, t.c, if object { ws.limits.members } else { ws.limits.elements },
            offset, "UBJSON container limit exceeded") || (object && !check_names(doc, w.index, ws, w.options, offset)) { return false; }
        let implied, ok = uniform_type(w, doc, t, object, ws);
        if !ok || !goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame {
            kind: if object { '}' } else { ']' }, state: implied, token: t.next }, offset) { return false; }
        put_header(w, t.c, implied);
    } else if kind == goose_wire_model::TEXT || kind == goose_wire_model::DECIMAL {
        if !set_range(w, t.a, t.b, marker == 'H', ws) { return false; }
    } else if kind == goose_wire_model::CHAR {
        var text: u8[..4] = [];
        if !goose_wire_unicode::append_scalar(text, t.a as u32) || !admit_payload(text.len as u64, false, ws) { return false; }
        if marker == 'S' { put_length(w, text.len as u64); }
        w.prefix.append(text);
    } else if marker == 'H' {
        var digits: u8[..40] = [];
        if kind <= goose_wire_model::I128 { goose_wire_integer::append_decimal(digits, goose_wire_integer::Int128 { t.a, t.b }); }
        else { goose_wire_integer::append_decimal(digits, goose_wire_integer::UInt128 { t.a, t.b }); }
        if !admit_payload(digits.len as u64, true, ws) { return false; }
        put_length(w, digits.len as u64);
        w.prefix.append(digits);
    } else if marker != 'Z' && marker != 'T' && marker != 'F' {
        let bits = if kind == goose_wire_model::F16 { binary::bits_of_f32(goose_wire_number::widen_half(t.a as u16)) as u64 } else { t.a };
        put_be(w, bits, width(marker));
    }
    w.index++;
    return true;
}
fn begin_write(w: Writer&, root: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&,
               options: Options = Options {}) -> bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.UBJSON, ws.limits, profile(options)) { return false; }
    let t, ok = goose_wire_tape::read(root, ws);
    if !ok { return false; }
    w = Writer { saved: goose_wire_workspace::mark(ws), options: options, owner_id: root.owner.identity,
        epoch: root.epoch, index: root.index, end: t.next };
    return goose_wire_stream::bind(w.progress, ws);
}
fn more(w: Writer&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    w.index < w.end || ws.frames.len > w.saved.frames
}
fn produce(w: Writer&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    w.prefix.resize(0, 0);
    w.start = 0;
    w.stop = 0;
    if !write_step(w, doc, ws) { return false; }
    let count = w.prefix.len as u64 + (w.stop - w.start) as u64;
    return count == 0 || goose_wire_workspace::admit_output(ws, count, ws.accounting.output_bytes);
}
fn append_result(out: u8[>..<]&, data: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if data.len == 0 { return true; }
    if !goose_wire_workspace::admit_native_bytes(ws, out.len as u64, data.len as u64, ws.accounting.output_bytes) ||
       !goose_wire_workspace::reserve_result(ws, data.len as u64, ws.accounting.output_bytes) { return false; }
    var at: i64 = 0;
    while at < data.len {
        let end = at + min(data.len - at, 256);
        out.append(data[at..end]);
        if !goose_wire_workspace::cancellation_probe(ws, (end - at) as u64, ws.accounting.output_bytes) { return false; }
        at = end;
    }
    return true;
}
// A keep-alive has no model value. Append it between independent roots,
// never as a byte inserted into the body of a strongly typed value.
fn write_noop(out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.UBJSON, ws.limits, profile(Options {})) ||
       !goose_wire_workspace::admit_native_bytes(ws, out.len as u64, 1, 0) ||
       !goose_wire_workspace::admit_output(ws, 1, 0) || !goose_wire_workspace::reserve_result(ws, 1, 0) { return false; }
    out.push('N');
    ws.state = goose_wire_model::State.Complete;
    return true;
}
fn write_value(root: goose_wire_tape::ValueRef, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
               options: Options = Options {}) -> bool {
    var w = Writer {};
    if !begin_write(w, root, ws, options) { return false; }
    let start = out.len;
    let result = ws.accounting.result_bytes;
    var ok = true;
    while more(w, ws) {
        if !produce(w, root.owner, ws) || !append_result(out, w.prefix, ws) ||
           !append_result(out, root.owner.bytes[w.start..w.stop], ws) { ok = false; break; }
    }
    if !goose_wire_workspace::restore(ws, w.saved) || !ok {
        out.resize(start, 0);
        goose_wire_workspace::release_result(ws, ws.accounting.result_bytes - result, 0);
        return false;
    }
    ws.state = goose_wire_model::State.Complete;
    return true;
}
fn cancel(w: Writer&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if w.progress.workspace_id != ws.identity || w.progress.workspace_generation != ws.generation ||
       w.progress.version != ws.output_cursor_version || ws.output_polling ||
       (ws.state != goose_wire_model::State.Active && ws.state != goose_wire_model::State.Suspended) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "invalid UBJSON output cancellation");
    }
    goose_wire_workspace::fail(ws, goose_wire_error::Category.Cancelled, w.progress.bytes_written, "UBJSON output cancelled");
    w.progress.state = ws.state;
    goose_wire_workspace::restore(ws, w.saved);
    return false;
}
fn drain<S, F>(w: Writer&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
               sink: goose_wire_stream::SinkLease<S>&) -> goose_wire_stream::DrainStatus {
    if !goose_wire_stream::matches(w.progress, ws, sink) || w.owner_id != doc.identity || w.epoch != doc.epoch ||
       !doc.published || doc.retired || profile(w.options) != ws.options_id || w.progress.version != ws.output_cursor_version ||
       w.progress.state != ws.state || ws.format != goose_wire_model::Format.UBJSON {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, w.progress.bytes_written, "invalid UBJSON output continuation");
        if !ws.output_polling && w.progress.workspace_id == ws.identity && w.progress.workspace_generation == ws.generation &&
           w.progress.version == ws.output_cursor_version && w.progress.state == goose_wire_model::State.Suspended {
            w.progress.state = ws.state;
            goose_wire_workspace::restore(ws, w.saved);
        }
        return goose_wire_stream::DrainStatus.Error;
    }
    if ws.state == goose_wire_model::State.Complete { return goose_wire_stream::DrainStatus.Complete; }
    if ws.state != goose_wire_model::State.Active && ws.state != goose_wire_model::State.Suspended { return goose_wire_stream::DrainStatus.Error; }
    loop {
        if ws.state == goose_wire_model::State.Active && !w.sending_payload {
            if !more(w, ws) {
                if !goose_wire_workspace::restore(ws, w.saved) { return goose_wire_stream::DrainStatus.Error; }
                ws.state = goose_wire_model::State.Complete;
                w.progress.state = ws.state;
                return goose_wire_stream::DrainStatus.Complete;
            }
            if !produce(w, doc, ws) { break; }
            if w.prefix.len == 0 {
                if w.start == w.stop { continue; }
                w.sending_payload = true;
            }
        }
        let result = if w.sending_payload { goose_wire_stream::poll(w.progress, doc.bytes[w.start..w.stop], false, ws, sink, F) }
            else { goose_wire_stream::poll(w.progress, w.prefix, false, ws, sink, F) };
        if result == goose_wire_stream::DrainStatus.Error { break; }
        if w.epoch != doc.epoch || !doc.published {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, w.progress.bytes_written, "UBJSON source changed during output");
            break;
        }
        if result == goose_wire_stream::DrainStatus.NeedOutput { return result; }
        w.progress.position = 0;
        w.sending_payload = !w.sending_payload && w.stop > w.start;
    }
    w.progress.state = ws.state;
    if w.progress.workspace_generation == ws.generation { goose_wire_workspace::restore(ws, w.saved); }
    return goose_wire_stream::DrainStatus.Error;
}
