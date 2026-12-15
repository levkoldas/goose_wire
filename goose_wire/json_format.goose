namespace goose_wire_json;
import std;
import binary;
import model;
import error;
import workspace;
import tape;
import integer;
import unicode;
import number;
import piece_graph;
import name_index;

// RFC 8259 grammar; RFC 8785 governs the separately selected JCS writer.
// Decoded names use the host-keyed index or an explicit bounded-sort profile.
enum Status { NeedInput, ValueComplete, Error }
struct FeedResult { consumed: u64, status: Status }
// Validation is a grammar result, never a published partial document.
struct Validation {
    valid: bool = false,
    max_depth: u32 = 0,
    nodes: u64 = 0,
    source_length: u64 = 0
}
enum Style { Compact, Pretty, JCS }
struct WriteOptions {
    style: Style = Style.Compact,
    indent: u32 = 2,
    // Explicit permission to interpret Wire DECIMAL tokens as binary64 for JCS.
    decimal_binary64: bool = false
}
enum Scanner { Scalar, Block, Indexed }
// A feed-local stage-one index cannot retain a caller's chunk. A full window
// can contain 64 punctuation marks. Positions are relative to its first byte.
struct StructuralIndex {
    start: i64 = 0,
    end: i64 = 0,
    positions: u8[..64] = [],
    cursor: i64 = 0
}
struct Parser {
    scanner: Scanner = Scanner.Block,
    selected_scanner: Scanner = Scanner.Block,
    ascii_blocks: u64 = 0,
    started: bool = false,
    exact: bool = true,
    validation_only: bool = false,
    // A bound transcode consumer reclaims completed builder tails. The grammar
    // still checks names at close; a partial tape must never be published.
    event_source: u64 = 0,
    embedding_depth: u32 = 0,
    validation: Validation = Validation {},
    saved: goose_wire_workspace::Mark = goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 },
    done: bool = false,
    root_complete: bool = false,
    generation: u64 = 0,
    epoch: u64 = 0,
    workspace_id: u64 = 0,
    owner_id: u64 = 0,
    options_id: u64 = 0,
    limits: goose_wire_model::Limits = goose_wire_model::Limits {},
    name_profile: goose_wire_model::DynamicNameProfile = goose_wire_model::DynamicNameProfile.HostSecret,
    name_binding: u64 = 0,
    offset: u64 = 0,
    root_end: u64 = 0,
    mode: u8 = 0,
    number_state: u8 = 0,
    literal: u8 = 0,
    literal_position: u8 = 0,
    start: u64 = 0,
    byte_start: u64 = 0,
    string_bytes: u64 = 0,
    key: bool = false,
    escape: u8 = 0,
    hex_digits: u8 = 0,
    scalar: u32 = 0,
    high: u32 = 0,
    utf_left: u8 = 0,
    utf_low: u8 = 0x80,
    utf_high: u8 = 0xBF
}
fn whitespace(c: u8) -> bool { c == ' ' || c == '\t' || c == '\n' || c == '\r' }
fn digit(c: u8) -> bool { c >= '0' && c <= '9' }
fn delimiter(c: u8) -> bool { whitespace(c) || c == ',' || c == ']' || c == '}' }
fn fail(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
        category: goose_wire_error::Category, detail: const u8[:]) -> bool {
    ws.path.resize(0, goose_wire_error::Segment { goose_wire_error::SegmentKind.Field });
    for frame in ws.frames {
        if ws.path.len == 128 { break; }
        if frame.kind == goose_wire_model::SEQUENCE {
            ws.path.push(goose_wire_error::Segment { goose_wire_error::SegmentKind.Index, frame.count });
        } else if frame.position < doc.tokens.len as u64 && frame.state >= 4 {
            let key = doc.tokens[frame.position as i64];
            var segment = goose_wire_error::Segment { goose_wire_error::SegmentKind.Field };
            goose_wire_error::set_excerpt(segment, doc.bytes[(key.a as i64)..((key.a + key.b) as i64)]);
            ws.path.push(segment);
        }
    }
    doc.published = false;
    return goose_wire_workspace::fail(ws, category, p.offset, detail);
}
fn begin(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
         exact: bool = true, scratch_document: bool = false, validation_only: bool = false) -> bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.JSON, ws.limits, 1) { return false; }
    if !goose_wire_name_index::bind(ws) { return false; }
    let storage = if scratch_document || validation_only { goose_wire_tape::Storage.Scratch } else { goose_wire_tape::Storage.Result };
    if !goose_wire_tape::begin(doc, ws, goose_wire_model::Domain.Wire, 1, storage) { return false; }
    let scanner = p.scanner;
    p = Parser { started: true, saved: goose_wire_workspace::mark(ws), exact: exact, generation: ws.generation, epoch: doc.epoch,
        workspace_id: ws.identity, owner_id: doc.identity, options_id: ws.options_id, limits: ws.limits,
        name_profile: ws.name_profile, name_binding: ws.name_binding,
        validation_only: validation_only, scanner: scanner, selected_scanner: scanner };
    return true;
}
// RFC 8259 §§2–8 remains the sole grammar. Validation reclaims completed
// values but shares the same object-wide decoded-name check as full parsing.
fn begin_validation(p: Parser&, scratch: goose_wire_tape::DocumentOwner&,
                    ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return begin(p, scratch, ws, true, true, true);
}
fn parser_token(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
                token: goose_wire_model::Token, start: u64, end: u64) -> bool {
    if p.validation.nodes == 0xFFFFFFFFFFFFFFFF {
        return fail(p, doc, ws, goose_wire_error::Category.LimitExceeded, "JSON validation token count exceeded");
    }
    if !goose_wire_tape::append_span(doc, ws, token, start, end) { return false; }
    p.validation.nodes++;
    return true;
}
fn scalar_bytes(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
                bytes: const u8[:]) -> bool {
    if !goose_wire_workspace::admit_extent(ws, p.string_bytes,
        bytes.len as u64, ws.limits.string_bytes, p.offset, "decoded string budget exceeded") { return false; }
    p.string_bytes += bytes.len as u64;
    // Validation needs the decoded names of open objects, not value payloads.
    // Charge decoded bytes even when no arena copy is needed.
    if p.validation_only && !p.key { return goose_wire_workspace::work(ws, bytes.len as u64, p.offset); }
    return goose_wire_tape::append_bytes(doc, ws, bytes, p.offset, true);
}
fn scalar_utf8(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, cp: u32) -> bool {
    var bytes: u8[..4] = [];
    if !goose_wire_unicode::append_scalar(bytes, cp) { return fail(p, doc, ws, goose_wire_error::Category.InvalidText, "invalid Unicode scalar"); }
    return scalar_bytes(p, doc, ws, bytes);
}
fn compare_names(doc: goose_wire_tape::DocumentOwner&, a: u32, b: u32,
                 ws: goose_wire_workspace::DecodeWorkspace&, utf16: bool) -> i32, bool {
    let x = doc.tokens[a];
    let y = doc.tokens[b];
    let left = doc.bytes[(x.a as i64)..((x.a + x.b) as i64)];
    let right = doc.bytes[(y.a as i64)..((y.a + y.b) as i64)];
    if utf16 {
        // Only the output/JCS path requests UTF-16. Charge each bounded unit
        // comparison so a single long name cannot delay cancellation.
        var l = goose_wire_unicode::UTF16Cursor {};
        var r = goose_wire_unicode::UTF16Cursor {};
        loop {
            if !goose_wire_workspace::key_work(ws, 1, 0) { return 0, false; }
            let x, has_x = goose_wire_unicode::next_unit(left, l);
            let y, has_y = goose_wire_unicode::next_unit(right, r);
            if !has_x { return if has_y { -1 } else { 0 }, true; }
            if !has_y { return 1, true; }
            if x < y { return -1, true; }
            if x > y { return 1, true; }
        }
    } else {
        for i in min(left.len, right.len) {
            if !goose_wire_workspace::work(ws, 1, 0) { return 0, false; }
            if left[i] < right[i] { return -1, true; }
            if left[i] > right[i] { return 1, true; }
        }
        if left.len < right.len { return -1, true; }
        if left.len > right.len { return 1, true; }
    }
    return 0, true;
}
// Sort ws.indices[start..end] with one charged temporary index vector.
fn sort_names(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
              start: i64, end: i64, utf16: bool) -> bool {
    let count = end - start;
    if count < 2 { return true; }
    if !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, count as u64 * 4, 0) { return false; }
    ws.indices.resize(end + count, 0);
    var width = 1;
    while width < count {
        var base = 0;
        while base < count {
            var l = base;
            let middle = min(base + width, count);
            var r = middle;
            let stop = min(middle + width, count);
            var dest = base;
            while l < middle || r < stop {
                var take_left = r == stop;
                if l < middle && r < stop {
                    let order, ok = compare_names(doc, ws.indices[start + l], ws.indices[start + r], ws, utf16);
                    if !ok { return false; }
                    take_left = order <= 0;
                }
                if take_left { ws.indices[end + dest] = ws.indices[start + l]; l++; }
                else { ws.indices[end + dest] = ws.indices[start + r]; r++; }
                dest++;
            }
            base = stop;
        }
        for i in count {
            if utf16 {
                if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
            } else if !goose_wire_workspace::work(ws, 1, 0) { return false; }
            ws.indices[start + i] = ws.indices[end + i];
        }
        width *= 2;
    }
    ws.indices.resize(end, 0);
    if !goose_wire_workspace::release_component_scratch(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, count as u64 * 4, 0) { return false; }
    return true;
}
fn complete_value(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if ws.frames.len == 0 { p.root_complete = true; p.root_end = p.offset; return true; }
    let at = ws.frames.len - 1;
    if ws.frames[at].kind == goose_wire_model::MAP && p.key {
        if !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, 4, p.offset) { return false; }
        ws.indices.push((doc.tokens.len - 1) as u32);
        ws.frames[at].position = (doc.tokens.len - 1) as u64;
        ws.frames[at].state = 4;
    } else {
        ws.frames[at].count++;
        ws.frames[at].state = if ws.frames[at].kind == goose_wire_model::MAP { 6 } else { 2 };
    }
    p.key = false;
    return true;
}
fn append_scalar(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
                 kind: u8, a: u64, b: u64) -> bool {
    let end = p.offset + (if p.mode == 1 { 1 } else { 0 });
    let index = doc.tokens.len;
    let key = p.key;
    if !parser_token(p, doc, ws, goose_wire_model::Token { kind: kind, next: (index + 1) as u32, a: a, b: b }, p.start, end) { return false; }
    p.mode = 0;
    if !complete_value(p, doc, ws) { return false; }
    if p.validation_only && !key { return goose_wire_tape::truncate(doc, ws, index, p.byte_start as i64, 0); }
    return true;
}
fn close_container(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let frame = ws.frames[ws.frames.len - 1];
    if frame.kind == goose_wire_model::MAP {
        let start = frame.mark as i64;
        let end = ws.indices.len;
        if !goose_wire_name_index::check(doc, ws, start, end, p.offset) { return false; }
        ws.indices.resize(start, 0);
        if !goose_wire_workspace::release_component_scratch(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, (end - start) as u64 * 4, p.offset) { return false; }
    }
    doc.tokens[frame.token].next = doc.tokens.len as u32;
    doc.tokens[frame.token].c = frame.count;
    if !p.validation_only && !goose_wire_tape::close_span(doc, ws, frame.token, p.offset + 1) { return false; }
    ws.frames.resize(ws.frames.len - 1, goose_wire_workspace::Frame {});
    ws.accounting.scratch_bytes -= 30;
    p.key = false;
    if !complete_value(p, doc, ws) { return false; }
    if p.validation_only { return goose_wire_tape::truncate(doc, ws, frame.token as i64, doc.tokens[frame.token].a as i64, 0); }
    return true;
}
fn simple_escape(c: u8) -> u8, bool {
    if c == 'b' { return 8, true; }
    if c == 'f' { return 12, true; }
    if c == 'n' { return '\n', true; }
    if c == 'r' { return '\r', true; }
    if c == 't' { return '\t', true; }
    return c, c == '"' || c == '\\' || c == '/';
}
// RFC 8259 §7: complete, unescaped UTF-8 can be copied verbatim. Stop
// before an invalid or split scalar so the byte DFA owns its diagnostic.
fn string_run(input: const u8[:]) -> i64, u64 {
    var at: i64 = 0;
    var blocks: u64 = 0;
    while at < input.len {
        let c = input[at];
        if c < 0x20 || c == '"' || c == '\\' { break; }
        if c >= 0x80 {
            let scalar, next, valid = goose_wire_unicode::scan_scalar(input, at);
            if !valid { break; }
            at = next;
        } else if input.len - at >= 8 && goose_wire_unicode::json_ascii_block(input, at) {
            at += 8;
            blocks++;
        } else { at++; }
    }
    return at, blocks;
}
// Two-stage scanning (Langdale & Lemire, https://arxiv.org/abs/1902.08318).
// Index non-space bytes outside strings and exceptions inside strings. Skip
// escaped quotes, but leave escape syntax and malformed UTF-8 to the DFA.
fn index_window(index: StructuralIndex&, input: const u8[:], start: i64, in_string: bool) -> u64 {
    index.start = start;
    index.end = start + min(input.len - start, 64);
    index.positions.resize(0, 0);
    index.cursor = 0;
    var quoted = in_string;
    var i = start;
    var blocks: u64 = 0;
    while i < index.end {
        if quoted {
            let n, classified = string_run(input[i..index.end]);
            i += n;
            blocks += classified;
            if i == index.end { break; }
        }
        let byte = input[i];
        if quoted || !whitespace(byte) { index.positions.push((i - start) as u8); }
        if byte == '"' { quoted = !quoted; }
        else if quoted && byte == '\\' && i + 1 < index.end { i++; }
        i++;
    }
    return blocks;
}
fn hex_quad(input: const u8[:]) -> u32, bool {
    if input.len < 4 { return 0, false; }
    var value: u32 = 0;
    for c in input[..4] {
        let digit = ascii::hex_value(c);
        if digit < 0 { return 0, false; }
        value = (value << 4) | digit as u32;
    }
    return value, true;
}
// Each complete escape produces at most half its input length in UTF-8.
// Do not consume a high surrogate until its pair has been validated.
fn escape_run(input: const u8[:], out: u8[..32]&) -> i64 {
    var at: i64 = 0;
    while input.len - at >= 2 && input[at] == '\\' {
        let marker = input[at + 1];
        if marker != 'u' {
            let decoded, valid = simple_escape(marker);
            if !valid { break; }
            out.push(decoded);
            at += 2;
            continue;
        }
        let first, ok = hex_quad(input[at + 2..]);
        if !ok { break; }
        if first >= 0xD800 && first <= 0xDBFF {
            if input.len - at < 12 || input[at + 6] != '\\' || input[at + 7] != 'u' { break; }
            let low, valid = hex_quad(input[at + 8..]);
            if !valid || low < 0xDC00 || low > 0xDFFF { break; }
            if !goose_wire_unicode::append_scalar(out, 0x10000 + ((first - 0xD800) << 10) + low - 0xDC00) { break; }
            at += 12;
        } else {
            if !goose_wire_unicode::append_scalar(out, first) { break; }
            at += 6;
        }
    }
    return at;
}
fn string_byte(p: Parser&, c: u8, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if p.utf_left != 0 {
        if c < p.utf_low || c > p.utf_high { return fail(p, doc, ws, goose_wire_error::Category.InvalidText, "invalid UTF-8 continuation"); }
        p.scalar = (p.scalar << 6) | (c & 63);
        p.utf_low = 0x80; p.utf_high = 0xBF; p.utf_left--;
        if p.utf_left == 0 { return scalar_utf8(p, doc, ws, p.scalar); }
        return true;
    }
    if p.escape == 3 {
        if c != '\\' { return fail(p, doc, ws, goose_wire_error::Category.InvalidText, "high surrogate requires low surrogate escape"); }
        p.escape = 4; return true;
    }
    if p.escape == 4 {
        if c != 'u' { return fail(p, doc, ws, goose_wire_error::Category.InvalidText, "high surrogate requires low surrogate escape"); }
        p.escape = 2; p.scalar = 0; p.hex_digits = 0; return true;
    }
    if p.escape == 2 {
        let d = ascii::hex_value(c);
        if d < 0 { return fail(p, doc, ws, goose_wire_error::Category.Syntax, "invalid Unicode escape digit"); }
        p.scalar = p.scalar * 16 + d as u32; p.hex_digits++;
        if p.hex_digits < 4 { return true; }
        p.escape = 0;
        var cp = p.scalar;
        if p.high != 0 {
            if cp < 0xDC00 || cp > 0xDFFF { return fail(p, doc, ws, goose_wire_error::Category.InvalidText, "invalid low surrogate"); }
            cp = 0x10000 + ((p.high - 0xD800) << 10) + cp - 0xDC00;
            p.high = 0;
        } else if cp >= 0xD800 && cp <= 0xDBFF {
            p.high = cp; p.escape = 3; return true;
        } else if cp >= 0xDC00 && cp <= 0xDFFF {
            return fail(p, doc, ws, goose_wire_error::Category.InvalidText, "isolated low surrogate");
        }
        return scalar_utf8(p, doc, ws, cp);
    }
    if p.escape == 1 {
        p.escape = 0;
        if c == 'u' { p.escape = 2; p.scalar = 0; p.hex_digits = 0; return true; }
        let decoded, valid = simple_escape(c);
        if !valid { return fail(p, doc, ws, goose_wire_error::Category.Syntax, "invalid JSON escape"); }
        let bytes: u8[1] = [decoded];
        return scalar_bytes(p, doc, ws, bytes);
    }
    if c == '"' { return append_scalar(p, doc, ws, goose_wire_model::TEXT, p.byte_start, doc.bytes.len as u64 - p.byte_start); }
    if c == '\\' { p.escape = 1; return true; }
    if c < 0x20 { return fail(p, doc, ws, goose_wire_error::Category.Syntax, "unescaped control byte"); }
    if c < 0x80 { let bytes: u8[1] = [c]; return scalar_bytes(p, doc, ws, bytes); }
    p.utf_low = 0x80; p.utf_high = 0xBF;
    if c >= 0xC2 && c <= 0xDF { p.scalar = c & 31; p.utf_left = 1; }
    else if c >= 0xE0 && c <= 0xEF {
        p.scalar = c & 15; p.utf_left = 2;
        if c == 0xE0 { p.utf_low = 0xA0; }
        if c == 0xED { p.utf_high = 0x9F; }
    } else if c >= 0xF0 && c <= 0xF4 {
        p.scalar = c & 7; p.utf_left = 3;
        if c == 0xF0 { p.utf_low = 0x90; }
        if c == 0xF4 { p.utf_high = 0x8F; }
    } else { return fail(p, doc, ws, goose_wire_error::Category.InvalidText, "invalid UTF-8 leading byte"); }
    return true;
}
fn number_complete(state: u8) -> bool { state == 2 || state == 3 || state == 5 || state == 8 }
fn number_byte(p: Parser&, c: u8, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var next: u8 = 0;
    let state = p.number_state;
    if state == 0 && c == '-' { next = 1; }
    else if (state == 0 || state == 1) && c == '0' { next = 2; }
    else if (state == 0 || state == 1) && c >= '1' && c <= '9' { next = 3; }
    else if state == 3 && digit(c) { next = 3; }
    else if (state == 2 || state == 3) && c == '.' { next = 4; }
    else if (state == 4 || state == 5) && digit(c) { next = 5; }
    else if (state == 2 || state == 3 || state == 5) && (c == 'e' || c == 'E') { next = 6; }
    else if state == 6 && (c == '+' || c == '-') { next = 7; }
    else if (state == 6 || state == 7 || state == 8) && digit(c) { next = 8; }
    if next == 0 { return fail(p, doc, ws, goose_wire_error::Category.Syntax, "invalid JSON number"); }
    if !goose_wire_number::admit_bytes(p.offset - p.start, 1, ws, p.offset) { return false; }
    p.number_state = next;
    if p.validation_only { return goose_wire_workspace::work(ws, 1, p.offset); }
    let bytes: u8[1] = [c];
    return goose_wire_tape::append_bytes(doc, ws, bytes, p.offset);
}
fn literal_text(kind: u8) -> const u8[:] {
    if kind == 1 { return "true"; }
    if kind == 2 { return "false"; }
    return "null";
}
fn finish_token(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if p.mode == 2 {
        if !number_complete(p.number_state) { return fail(p, doc, ws, goose_wire_error::Category.UnexpectedEnd, "unfinished JSON number"); }
        return append_scalar(p, doc, ws, goose_wire_model::DECIMAL, p.byte_start, doc.bytes.len as u64 - p.byte_start);
    }
    if p.mode == 3 {
        if p.literal_position as i64 != literal_text(p.literal).len { return fail(p, doc, ws, goose_wire_error::Category.UnexpectedEnd, "unfinished JSON literal"); }
        return append_scalar(p, doc, ws, if p.literal == 3 { goose_wire_model::NULL } else { goose_wire_model::BOOL }, if p.literal == 1 { 1 } else { 0 }, 0);
    }
    return fail(p, doc, ws, goose_wire_error::Category.UnexpectedEnd, "unfinished JSON string");
}
fn publish(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if p.validation_only {
        p.validation.valid = true;
        p.validation.source_length = p.offset;
    } else if p.event_source == 0 {
        doc.source_length = p.offset;
        if !goose_wire_tape::finalize(doc, ws) { return false; }
        p.epoch = doc.epoch;
        doc.validation_flags = 7;
    } else if p.event_source != doc.source_identity {
        return fail(p, doc, ws, goose_wire_error::Category.APIState, "JSON event source changed");
    }
    p.done = true;
    ws.state = goose_wire_model::State.Complete;
    return true;
}
fn feed_active(p: Parser&, input: const u8[:], final: bool, doc: goose_wire_tape::DocumentOwner&,
               ws: goose_wire_workspace::DecodeWorkspace&) -> FeedResult {
    if p.started && (p.generation != ws.generation || p.epoch != doc.epoch ||
        p.workspace_id != ws.identity || p.owner_id != doc.identity || p.options_id != ws.options_id ||
        p.name_profile != ws.name_profile || p.name_binding != ws.name_binding ||
        p.limits != ws.limits || p.scanner != p.selected_scanner) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "stale JSON parser continuation");
        return FeedResult { 0, Status.Error };
    }
    if p.validation_only && (ws.state == goose_wire_model::State.Failed || ws.state == goose_wire_model::State.Cancelled) {
        return FeedResult { 0, Status.Error };
    }
    if p.done {
        if p.validation_only && input.len != 0 {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "JSON validation already finalized");
            return FeedResult { 0, Status.Error };
        }
        return FeedResult { 0, Status.ValueComplete };
    }
    if ws.state == goose_wire_model::State.Failed || ws.state == goose_wire_model::State.Cancelled { return FeedResult { 0, Status.Error }; }
    if !p.started || p.generation != ws.generation || p.epoch != doc.epoch || doc.published ||
       (ws.state != goose_wire_model::State.Active && ws.state != goose_wire_model::State.Suspended) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "invalid JSON parser continuation");
        return FeedResult { 0, Status.Error };
    }
    ws.state = goose_wire_model::State.Active;
    var at = 0;
    var index = StructuralIndex {};
    let indexed = p.scanner == Scanner.Indexed || (p.scanner == Scanner.Block && input.len >= 64);
    while at < input.len {
        let c = input[at];
        var boundary = at;
        if indexed {
            if at >= index.end && p.escape == 0 && p.utf_left == 0 {
                p.ascii_blocks += index_window(index, input, at, p.mode == 1);
            }
            while index.cursor < index.positions.len && index.start + index.positions[index.cursor] < at { index.cursor++; }
            boundary = if index.cursor == index.positions.len { index.end }
                else { index.start + index.positions[index.cursor] };
            if p.mode == 0 && (!p.root_complete || p.exact) && boundary > at + 1 {
                let length = (boundary - at) as u64;
                if goose_wire_model::within(ws.accounting.work, length, ws.limits.work) &&
                   goose_wire_model::within(ws.accounting.input_bytes, length, ws.limits.input_bytes) {
                    if !goose_wire_workspace::work(ws, length, p.offset) || !goose_wire_workspace::admit_input(ws, length, p.offset) {
                        return FeedResult { at as u64, Status.Error };
                    }
                    at = boundary; p.offset += length;
                    if !goose_wire_workspace::cancellation_probe(ws, length, p.offset) { return FeedResult { at as u64, Status.Error }; }
                    continue;
                }
            }
        }
        // Only batch complete runs. Preflight both input and decoded storage;
        // at any limit the byte path still determines the exact failing prefix.
        if p.scanner != Scanner.Scalar && p.mode == 1 && p.escape == 0 && p.utf_left == 0 &&
            p.high == 0 && c != '"' && c >= 0x20 && input.len - at >= 2 {
            let chunk = input[at..at + min(64, input.len - at)];
            var escapes: u8[..32] = [];
            var consumed: i64 = 0;
            var blocks: u64 = 0;
            if c == '\\' {
                consumed = escape_run(chunk, escapes);
            } else if indexed {
                consumed = boundary - at;
            } else {
                let length, classified = string_run(chunk);
                consumed = length;
                blocks = classified;
            }
            let count = consumed as u64;
            let decoded = if c == '\\' { escapes.len as u64 } else { count };
            let discard = p.validation_only && !p.key;
            let storage_needed = if discard { 0 as u64 } else { decoded + goose_wire_tape::text_region_growth(doc) };
            let storage_room = if doc.storage == goose_wire_tape::Storage.Scratch {
                goose_wire_model::within(ws.accounting.scratch_bytes, storage_needed, ws.limits.scratch_bytes)
            } else { goose_wire_model::within(ws.accounting.result_bytes, storage_needed, ws.limits.result_bytes) };
            if count >= 2 && storage_room && goose_wire_model::within(ws.accounting.work, count + decoded, ws.limits.work) &&
                goose_wire_model::within(ws.accounting.input_bytes, count, ws.limits.input_bytes) &&
                goose_wire_model::within(p.string_bytes, decoded, ws.limits.string_bytes) {
                if !goose_wire_workspace::work(ws, count, p.offset) || !goose_wire_workspace::admit_input(ws, count, p.offset) {
                    return FeedResult { at as u64, Status.Error };
                }
                let copied = if c == '\\' { scalar_bytes(p, doc, ws, escapes) }
                    else { scalar_bytes(p, doc, ws, chunk[..consumed]) };
                at += consumed; p.offset += count;
                if !copied { return FeedResult { at as u64, Status.Error }; }
                if !goose_wire_workspace::cancellation_probe(ws, count, p.offset) { return FeedResult { at as u64, Status.Error }; }
                p.ascii_blocks += blocks;
                continue;
            }
        }
        if !goose_wire_workspace::work(ws, 1, p.offset) { return FeedResult { at as u64, Status.Error }; }
        if p.mode == 2 && delimiter(c) {
            if !number_complete(p.number_state) { fail(p, doc, ws, goose_wire_error::Category.Syntax, "incomplete number before delimiter"); return FeedResult { at as u64, Status.Error }; }
            if !finish_token(p, doc, ws) { return FeedResult { at as u64, Status.Error }; }
            continue;
        }
        if p.mode == 3 && p.literal_position as i64 == literal_text(p.literal).len {
            if !delimiter(c) { fail(p, doc, ws, goose_wire_error::Category.Syntax, "invalid literal boundary"); return FeedResult { at as u64, Status.Error }; }
            if !finish_token(p, doc, ws) { return FeedResult { at as u64, Status.Error }; }
            continue;
        }
        if p.root_complete && !p.exact {
            if !publish(p, doc, ws) { return FeedResult { at as u64, Status.Error }; }
            return FeedResult { at as u64, Status.ValueComplete };
        }
        if !goose_wire_workspace::admit_input(ws, 1, p.offset) { return FeedResult { at as u64, Status.Error }; }
        let had_root = p.root_complete;
        var ok = true;
        if p.mode == 1 { ok = string_byte(p, c, doc, ws); }
        else if p.mode == 2 { ok = number_byte(p, c, doc, ws); }
        else if p.mode == 3 {
            let text = literal_text(p.literal);
            if c != text[p.literal_position] { ok = fail(p, doc, ws, goose_wire_error::Category.Syntax, "invalid JSON literal"); }
            else { p.literal_position++; }
        } else if p.root_complete {
            if !whitespace(c) { ok = fail(p, doc, ws, goose_wire_error::Category.Syntax, "trailing input after JSON root"); }
        } else if !whitespace(c) {
            var state: u8 = 0;
            var kind: u8 = 0;
            if ws.frames.len > 0 { state = ws.frames[ws.frames.len - 1].state; kind = ws.frames[ws.frames.len - 1].kind; }
            let close = (kind == goose_wire_model::SEQUENCE && c == ']' && (state == 0 || state == 2)) ||
                          (kind == goose_wire_model::MAP && c == '}' && (state == 3 || state == 6));
            if close { ok = close_container(p, doc, ws); }
            else if state == 2 || state == 6 {
                if c != ',' { ok = fail(p, doc, ws, goose_wire_error::Category.Syntax, "expected comma or closing delimiter"); }
                else { ws.frames[ws.frames.len - 1].state = if kind == goose_wire_model::MAP { 7 } else { 1 }; }
            } else if state == 4 {
                if c != ':' { ok = fail(p, doc, ws, goose_wire_error::Category.Syntax, "expected colon"); }
                else { ws.frames[ws.frames.len - 1].state = 5; }
            } else {
                p.key = kind == goose_wire_model::MAP && (state == 3 || state == 7);
                if p.key && c != '"' { ok = fail(p, doc, ws, goose_wire_error::Category.Syntax, "object name must be a string"); }
                else {
                    if ws.frames.len > 0 {
                        let frame = ws.frames[ws.frames.len - 1];
                        if (p.key && frame.count >= ws.limits.members) || (!p.key && frame.kind == goose_wire_model::SEQUENCE && frame.count >= ws.limits.elements) {
                            ok = fail(p, doc, ws, goose_wire_error::Category.LimitExceeded, "container count budget exceeded");
                        }
                    }
                    if ok {
                        p.start = p.offset; p.byte_start = doc.bytes.len as u64;
                        if c == '"' { p.mode = 1; p.string_bytes = 0; p.escape = 0; p.high = 0; p.utf_left = 0; }
                        else if c == '[' || c == '{' {
                            let token_kind = if c == '[' { goose_wire_model::SEQUENCE } else { goose_wire_model::MAP };
                            let index = doc.tokens.len as u32;
                            if !goose_wire_workspace::admit_depth(ws, ws.frames.len as u64, p.embedding_depth as u64 + 1, p.offset) {
                                ok = fail(p, doc, ws, goose_wire_error::Category.LimitExceeded, "JSON embedding depth exceeded");
                            } else {
                                ok = goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame { kind: token_kind, state: if c == '[' { 0 } else { 3 }, token: index, mark: ws.indices.len as u64 }, p.offset);
                            }
                            if ok {
                                p.validation.max_depth = max(p.validation.max_depth, ws.frames.len as u32);
                                ws.accounting.max_depth = max(ws.accounting.max_depth, ws.frames.len as u32 + p.embedding_depth);
                                ok = parser_token(p, doc, ws, goose_wire_model::Token { kind: token_kind, a: if p.validation_only { p.byte_start } else { 0 as u64 } }, p.offset, p.offset + 1);
                            }
                        } else if c == '-' || digit(c) { p.mode = 2; p.number_state = 0; ok = number_byte(p, c, doc, ws); }
                        else if c == 't' || c == 'f' || c == 'n' { p.mode = 3; p.literal = if c == 't' { 1 } else if c == 'f' { 2 } else { 3 }; p.literal_position = 1; }
                        else { ok = fail(p, doc, ws, goose_wire_error::Category.Syntax, "expected JSON value"); }
                    }
                }
            }
        }
        // Admission transfers this byte even when interpreting it fails. Keep
        // the diagnostic at its original offset, but report the admitted prefix.
        at++; p.offset++;
        if !ok { return FeedResult { at as u64, Status.Error }; }
        if !goose_wire_workspace::cancellation_probe(ws, 1, p.offset) { return FeedResult { at as u64, Status.Error }; }
        if p.root_complete && !had_root { p.root_end = p.offset; }
    }
    if final {
        if p.mode != 0 && !finish_token(p, doc, ws) { return FeedResult { at as u64, Status.Error }; }
        if !p.root_complete { fail(p, doc, ws, goose_wire_error::Category.UnexpectedEnd, "unfinished JSON document"); return FeedResult { at as u64, Status.Error }; }
        if !publish(p, doc, ws) { return FeedResult { at as u64, Status.Error }; }
        return FeedResult { at as u64, Status.ValueComplete };
    }
    if p.root_complete && !p.exact {
        if !publish(p, doc, ws) { return FeedResult { at as u64, Status.Error }; }
        return FeedResult { at as u64, Status.ValueComplete };
    }
    ws.state = goose_wire_model::State.Suspended;
    return FeedResult { at as u64, Status.NeedInput };
}
fn feed(p: Parser&, input: const u8[:], final: bool, doc: goose_wire_tape::DocumentOwner&,
        ws: goose_wire_workspace::DecodeWorkspace&) -> FeedResult {
    let result = feed_active(p, input, final, doc, ws);
    if result.status == Status.Error { p.validation.valid = false; }
    if result.status == Status.Error && p.started && p.generation == ws.generation && p.epoch == doc.epoch &&
       p.workspace_id == ws.identity && p.owner_id == doc.identity && p.options_id == ws.options_id && p.limits == ws.limits {
        // The diagnostic owns its excerpts before parsing scratch is released.
        if ws.error.path.len == 0 {
            let category = ws.error.category;
            fail(p, doc, ws, category, "");
            for segment in ws.path { if ws.error.path.len < 128 { ws.error.path.push(segment); } }
        }
        if doc.storage == goose_wire_tape::Storage.Scratch &&
           !goose_wire_tape::truncate(doc, ws, 0, 0, 0) { return FeedResult { result.consumed, Status.Error }; }
        if !goose_wire_workspace::restore(ws, p.saved) { return FeedResult { result.consumed, Status.Error }; }
    }
    return result;
}
fn parse_document(input: const u8[:], doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var p = Parser {};
    if !begin(p, doc, ws) { return false; }
    let result = feed(p, input, true, doc, ws);
    return result.status == Status.ValueComplete;
}
fn validate(input: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, scanner: Scanner = Scanner.Block) -> Validation {
    var p = Parser { scanner: scanner };
    var scratch = goose_wire_tape::DocumentOwner {};
    if !begin_validation(p, scratch, ws) { return Validation {}; }
    let result = feed(p, input, true, scratch, ws);
    if result.status != Status.ValueComplete { return Validation {}; }
    return p.validation;
}
fn parse_next(input: const u8[:], doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> u64, bool {
    var p = Parser {};
    if !begin(p, doc, ws, false) { return 0, false; }
    let result = feed(p, input, true, doc, ws);
    return result.consumed, result.status == Status.ValueComplete;
}

fn emit_array<A>(out: A&, bytes: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::admit_native_bytes(ws, out.len as u64, bytes.len as u64, 0) { return false; }
    if !goose_wire_workspace::admit_extent(ws, ws.accounting.output_bytes, bytes.len as u64,
        ws.limits.output_bytes, 0, "JSON output byte budget exceeded") { return false; }
    if bytes.len == 0 { return goose_wire_workspace::work(ws, 0, 0); }
    var at: i64 = 0;
    while at < bytes.len {
        let end = at + min(256, bytes.len - at);
        let count = (end - at) as u64;
        if !goose_wire_workspace::admit_output(ws, count, 0) { return false; }
        out.append(bytes[at..end]);
        at = end;
        if !goose_wire_workspace::cancellation_probe(ws, count, 0) { return false; }
    }
    return true;
}
fn emit(out: u8[>..]&, bytes: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return emit_array(out, bytes, ws);
}
fn emit(out: u8[>..<]&, bytes: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return emit_array(out, bytes, ws);
}
fn emit_byte<A>(out: A&, byte: u8, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let bytes: u8[1] = [byte];
    return emit(out, bytes, ws);
}
// An explicitly selected dialect sink may provide a nonfinite spelling.
// Strict JSON (including JCS) has no such representation.
fn emit_nonfinite<A>(out: A&, token: goose_wire_model::Token, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "JSON cannot encode nonfinite floats");
}
fn checked_string_size(text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> u64, bool {
    if text.len as u64 > ws.limits.string_bytes {
        return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "JSON string budget exceeded");
    }
    if !goose_wire_unicode::validate_text(text, ws) { return 0, false; }
    return goose_wire_unicode::json_string_size_checked(text, ws);
}
fn append_string_validated<A>(text: const u8[:], out: A&, ws: goose_wire_workspace::DecodeWorkspace&, count: u64) -> bool {
    if !goose_wire_workspace::admit_native_bytes(ws, out.len as u64, count, 0) { return false; }
    if !goose_wire_model::within(ws.accounting.output_bytes, count, ws.limits.output_bytes) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "escaped JSON string output budget exceeded");
    }
    if !goose_wire_workspace::work(ws, count, 0) { return false; }
    ws.accounting.output_bytes += count;
    return goose_wire_unicode::append_json_string_cancellable(out, text, ws);
}
fn write_string_array<A>(text: const u8[:], out: A&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let count, fits = checked_string_size(text, ws);
    if !fits { return false; }
    return append_string_validated(text, out, ws, count);
}
fn write_string(text: const u8[:], out: u8[>..]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return write_string_array(text, out, ws);
}
fn write_string(text: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return write_string_array(text, out, ws);
}
fn newline<A>(out: A&, ws: goose_wire_workspace::DecodeWorkspace&, options: WriteOptions, depth: u64) -> bool {
    if options.style != Style.Pretty { return true; }
    if !emit_byte(out, '\n', ws) { return false; }
    if options.indent != 0 && depth > ws.limits.output_bytes / options.indent {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "JSON indentation budget exceeded");
    }
    for i in (depth * options.indent) as i64 { if !emit_byte(out, ' ', ws) { return false; } }
    return true;
}
fn write_decimal<A>(text: const u8[:], out: A&, ws: goose_wire_workspace::DecodeWorkspace&, options: WriteOptions) -> bool {
    let decimal, valid = goose_wire_number::scan(text, ws);
    if !valid { return false; }
    if options.style != Style.JCS { return emit(out, text, ws); }
    if !options.decimal_binary64 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "JCS decimals require explicit binary64 domain selection");
    }
    // RFC 8785 §3.2.2.3: a binary64 number can canonicalize to integer
    // spelling. Only typed integer tokens use write_integer's safe range.
    let value, ok = goose_wire_number::parse_f64(text, ws);
    if !ok { return false; }
    var formatted: u8[..128] = [];
    if !goose_wire_number::append_jcs_f64(formatted, value) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "JCS number must be finite");
    }
    return emit(out, formatted, ws);
}
fn write_integer<A>(token: goose_wire_model::Token, out: A&, ws: goose_wire_workspace::DecodeWorkspace&, canonical: bool) -> bool {
    var text: u8[..40] = [];
    if token.kind >= goose_wire_model::I8 && token.kind <= goose_wire_model::I128 {
        let negative = if token.kind == goose_wire_model::I128 { token.b >> 63 != 0 } else { token.a >> 63 != 0 };
        let high = if token.kind == goose_wire_model::I128 { token.b } else if negative { 0xFFFFFFFFFFFFFFFF } else { 0 as u64 };
        let signed = goose_wire_integer::Int128 { token.a, high };
        let magnitude = goose_wire_integer::magnitude(signed);
        if canonical && (magnitude.hi != 0 || magnitude.lo > 9007199254740991) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "integer exceeds JCS safe integer domain");
        }
        goose_wire_integer::append_decimal(text, signed);
    } else {
        let value = goose_wire_integer::UInt128 { token.a, token.b };
        if canonical && (value.hi != 0 || value.lo > 9007199254740991) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "integer exceeds JCS safe integer domain");
        }
        goose_wire_integer::append_decimal(text, value);
    }
    return emit(out, text, ws);
}
fn variant_name<A>(value: goose_wire_tape::ValueRef, out: A&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let annotation, ok = goose_wire_tape::annotation(value, ws);
    if !ok {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "JSON variants require a declared variant name");
    }
    return write_string(value.owner.bytes[(annotation.variant_offset as i64)..((annotation.variant_offset + annotation.variant_length) as i64)], out, ws);
}
fn map_kind(kind: u8) -> bool {
    kind == goose_wire_model::MAP || kind == goose_wire_model::STRUCT || kind == goose_wire_model::VARIANT_STRUCT
}
fn sequence_kind(kind: u8) -> bool {
    kind == goose_wire_model::SEQUENCE || kind == goose_wire_model::TUPLE || kind == goose_wire_model::TUPLE_STRUCT || kind == goose_wire_model::VARIANT_TUPLE
}
fn variant_kind(kind: u8) -> bool {
    kind == goose_wire_model::VARIANT_UNIT || kind == goose_wire_model::VARIANT_NEWTYPE ||
    kind == goose_wire_model::VARIANT_TUPLE || kind == goose_wire_model::VARIANT_STRUCT
}
fn prepare_map(value: goose_wire_tape::ValueRef, token: goose_wire_model::Token,
               ws: goose_wire_workspace::DecodeWorkspace&, canonical: bool) -> bool {
    if token.c > ws.limits.members {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "JSON member budget exceeded");
    }
    let start = ws.indices.len;
    var child = value.index + 1;
    for i in token.c as i64 {
        let key_ref = goose_wire_tape::ValueRef { value.owner, value.epoch, child };
        let key, ok = goose_wire_tape::read(key_ref, ws);
        if !ok { return false; }
        if key.kind != goose_wire_model::TEXT {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "JSON map keys require an explicit reversible text codec");
        }
        let text, readable = goose_wire_tape::bytes(key_ref, ws);
        if !readable { return false; }
        var at: i64 = 0;
        while at < text.len {
            if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
            let scalar, next, valid = goose_wire_unicode::scan_scalar(text, at);
            if !valid {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, 0, "invalid JSON map key");
            }
            at = next;
        }
        if !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, 4, 0) { return false; }
        ws.indices.push(child);
        let payload, valid = goose_wire_tape::read(goose_wire_tape::ValueRef { value.owner, value.epoch, key.next }, ws);
        if !valid { return false; }
        child = payload.next;
    }
    if child != token.next {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "JSON map child count mismatch");
    }
    if !sort_names(value.owner, ws, start, ws.indices.len, canonical) { return false; }
    var position = start + 1;
    while position < ws.indices.len {
        if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
        let order, ok = compare_names(value.owner, ws.indices[position - 1], ws.indices[position], ws, canonical);
        if !ok { return false; }
        if order == 0 { return goose_wire_workspace::normalization_collision(ws, 0, "duplicate emitted JSON object name"); }
        position++;
    }
    if !canonical {
        child = value.index + 1;
        for i in token.c as i64 {
            ws.indices[start + i] = child;
            let key, key_ok = goose_wire_tape::read(goose_wire_tape::ValueRef { value.owner, value.epoch, child }, ws);
            if !key_ok { return false; }
            let payload, value_ok = goose_wire_tape::read(goose_wire_tape::ValueRef { value.owner, value.epoch, key.next }, ws);
            if !value_ok { return false; }
            child = payload.next;
        }
    }
    return true;
}
// Canonical output owns one append-only spool. Occurrence nodes reference
// completed child pieces; punctuation and scalar fragments are leaf spans.
// Sibling links are construction-only and never exposed to the drain cursor.
struct Piece {
    offset: u64 = 0, length: u64 = 0, start: u64 = 0, count: u64 = 0,
    size: u64 = 0, stop: bool = false, sibling: u32 = 0xFFFFFFFF
}
struct PieceFrame { piece: u32, first: u32 = 0xFFFFFFFF, last: u32 = 0xFFFFFFFF }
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
    open: PieceFrame[>..<] = []
}
fn add_piece(out: Output&, ws: goose_wire_workspace::DecodeWorkspace&, offset: u64, length: u64) -> u32, bool {
    if out.published || !goose_wire_workspace::admit_pieces(ws, out.pieces.len as u64, 1, 0) ||
       !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata, storage_size(Piece {}), 0) {
        if ws.error.category == goose_wire_error::Category.None {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "JSON output piece limit exceeded");
        }
        return 0, false;
    }
    let index = out.pieces.len as u32;
    out.pieces.push(Piece { offset: offset, length: length, size: length });
    if out.open.len != 0 {
        let parent = out.open.len - 1;
        if out.open[parent].last != 0xFFFFFFFF { out.pieces[out.open[parent].last].sibling = index; }
        else { out.open[parent].first = index; }
        out.open[parent].last = index;
    }
    return index, true;
}
fn begin_piece<A>(out: A&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { return true; }
fn end_piece<A>(out: A&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { return true; }
fn begin_piece(out: Output&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let index, ok = add_piece(out, ws, 0, 0);
    if !ok || !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata, storage_size(PieceFrame { 0 }), 0) { return false; }
    out.open.push(PieceFrame { index });
    return true;
}
fn end_piece(out: Output&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if out.open.len == 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, "JSON piece scope is not open");
    }
    let frame = out.open[out.open.len - 1];
    var piece = out.pieces[frame.piece];
    piece.start = out.children.len as u64;
    var child = frame.first;
    while child != 0xFFFFFFFF {
        if child <= frame.piece || child >= out.pieces.len as u32 ||
           !goose_wire_model::within(piece.size, out.pieces[child].size, ws.limits.output_bytes) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, "invalid completed JSON child piece");
        }
        if !goose_wire_workspace::work(ws, 1, 0) || !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata, 4, 0) { return false; }
        out.children.push(child);
        piece.count++;
        piece.size += out.pieces[child].size;
        child = out.pieces[child].sibling;
    }
    out.pieces[frame.piece] = piece;
    out.open.pop();
    return goose_wire_workspace::release_component_scratch(ws, goose_wire_model::MemoryComponent.NormalizationMetadata, storage_size(PieceFrame { 0 }), 0);
}
fn emit(out: Output&, bytes: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let count = bytes.len as u64;
    if !goose_wire_workspace::reserve(ws, count, 0) { return false; }
    let start = out.spool.len as u64;
    let index, made = add_piece(out, ws, start, count);
    var copied = false;
    if made { copied = emit(out.spool, bytes, ws); }
    let produced = out.spool.len as u64 - start;
    let classified = goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.ByteSpool, produced, false, 0);
    let released = goose_wire_workspace::release_scratch(ws, count - produced, 0);
    return copied && classified && released;
}
fn write_string(text: const u8[:], out: Output&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let count, fits = checked_string_size(text, ws);
    if !fits || !goose_wire_workspace::reserve(ws, count, 0) { return false; }
    let start = out.spool.len as u64;
    let index, made = add_piece(out, ws, start, count);
    var copied = false;
    if made { copied = append_string_validated(text, out.spool, ws, count); }
    let produced = out.spool.len as u64 - start;
    let classified = goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.ByteSpool, produced, false, 0);
    let released = goose_wire_workspace::release_scratch(ws, count - produced, 0);
    return copied && classified && released;
}
fn debug_validate_output(out: Output&, root: u32, end: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let saved = goose_wire_workspace::mark(ws);
    let base, admitted = goose_wire_piece_graph::prepare(ws, root, end, out.pieces.len as u64);
    if !admitted { return false; }
    var ok = true;
    for index in (root as i64)..(end as i64) {
        let piece = out.pieces[index];
        if !goose_wire_piece_graph::span(ws, piece.offset, piece.length, out.spool.len as u64) ||
           !goose_wire_model::within(piece.start, piece.count, out.children.len as u64) || piece.stop {
            ok = goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, "invalid JSON piece range");
            break;
        }
        var size = piece.length;
        for position in (piece.start as i64)..((piece.start + piece.count) as i64) {
            let child = out.children[position];
            if !goose_wire_piece_graph::edge(ws, base, root, end, index as u32, child) { ok = false; break; }
            if !goose_wire_model::within(size, out.pieces[child].size, 0xFFFFFFFFFFFFFFFF) {
                ok = goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, "JSON piece size overflows");
                break;
            }
            size += out.pieces[child].size;
        }
        if !ok { break; }
        if size != piece.size {
            ok = goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, "JSON piece size mismatch");
            break;
        }
    }
    if ok { ok = goose_wire_piece_graph::complete(ws, base, root, end); }
    if !goose_wire_workspace::restore(ws, saved) { return false; }
    return ok;
}
// Iterative traversal emits every value occurrence once; sorted object frames
// retain only key indices, never repeated copies of nested value payloads.
fn write_walk<A>(root: goose_wire_tape::ValueRef, out: A&, ws: goose_wire_workspace::DecodeWorkspace&,
                  options: WriteOptions, embedding_depth: u32 = 0) -> bool {
    var current = root.index;
    var depth: u64 = embedding_depth;
    var enter = true;
    loop {
        if enter {
            let value = goose_wire_tape::ValueRef { root.owner, root.epoch, current };
            let token, ok = goose_wire_tape::read(value, ws);
            if !ok { return false; }
            if !begin_piece(out, ws) { return false; }
            if !goose_wire_workspace::work(ws, 1, 0) { return false; }
            let kind = token.kind;
            if kind >= goose_wire_model::I8 && kind <= goose_wire_model::U128 {
                if !write_integer(token, out, ws, options.style == Style.JCS) { return false; }
            } else if kind == goose_wire_model::BOOL {
                if token.a > 1 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "invalid Boolean token"); }
                if !emit(out, if token.a != 0 { "true" } else { "false" }, ws) { return false; }
            } else if kind == goose_wire_model::NULL || kind == goose_wire_model::NONE || kind == goose_wire_model::UNIT || kind == goose_wire_model::UNIT_STRUCT {
                if !emit(out, "null", ws) { return false; }
            } else if kind == goose_wire_model::TEXT || kind == goose_wire_model::DECIMAL || kind == goose_wire_model::BYTES {
                let bytes, readable = goose_wire_tape::bytes(value, ws);
                if !readable { return false; }
                if kind == goose_wire_model::TEXT { if !write_string(bytes, out, ws) { return false; } }
                else if kind == goose_wire_model::DECIMAL { if !write_decimal(bytes, out, ws, options) { return false; } }
                else {
                    if bytes.len as u64 > ws.limits.elements { return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "JSON byte array element budget exceeded"); }
                    if !goose_wire_model::within(depth, 1, ws.limits.depth) {
                        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "JSON byte array depth exceeded");
                    }
                    ws.accounting.max_depth = max(ws.accounting.max_depth, (depth + 1) as u32);
                    if !emit_byte(out, '[', ws) { return false; }
                    for byte, i in bytes {
                        if i != 0 && !emit_byte(out, ',', ws) { return false; }
                        if !newline(out, ws, options, depth + 1) { return false; }
                        var text: u8[..3] = [];
                        format(text, byte);
                        if !emit(out, text, ws) { return false; }
                    }
                    if bytes.len > 0 && !newline(out, ws, options, depth) { return false; }
                    if !emit_byte(out, ']', ws) { return false; }
                }
            } else if kind == goose_wire_model::CHAR {
                if token.a > 0x10FFFF || !goose_wire_model::is_scalar(token.a as u32) {
                    return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, 0, "invalid character scalar");
                }
                var text: u8[..4] = [];
                if !goose_wire_unicode::append_scalar(text, token.a as u32) { return false; }
                if !write_string(text, out, ws) { return false; }
            } else if kind == goose_wire_model::F16 || kind == goose_wire_model::F32 || kind == goose_wire_model::F64 {
                if token.b != 0 || (kind == goose_wire_model::F16 && token.a > 0xFFFF) ||
                   (kind == goose_wire_model::F32 && token.a > 0xFFFFFFFF) {
                    return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "invalid floating-point payload width");
                }
                var text: u8[..128] = [];
                var formatted = false;
                if options.style == Style.JCS {
                    let number = if kind == goose_wire_model::F16 { goose_wire_number::widen_half(token.a as u16) as f64 }
                                 else if kind == goose_wire_model::F32 { binary::f32_of_bits(token.a as u32) as f64 }
                                 else { binary::f64_of_bits(token.a) };
                    formatted = goose_wire_number::append_jcs_f64(text, number);
                } else if kind == goose_wire_model::F16 { formatted = goose_wire_number::append_f32(text, goose_wire_number::widen_half(token.a as u16)); }
                else if kind == goose_wire_model::F32 { formatted = goose_wire_number::append_f32(text, binary::f32_of_bits(token.a as u32)); }
                else { formatted = goose_wire_number::append_f64(text, binary::f64_of_bits(token.a)); }
                if formatted {
                    if !emit(out, text, ws) { return false; }
                } else if !emit_nonfinite(out, token, ws) { return false; }
            } else if kind == goose_wire_model::VARIANT_UNIT {
                if !variant_name(value, out, ws) { return false; }
            } else if map_kind(kind) || sequence_kind(kind) || kind == goose_wire_model::SOME || kind == goose_wire_model::NEWTYPE || kind == goose_wire_model::VARIANT_NEWTYPE {
                if sequence_kind(kind) && token.c > ws.limits.elements {
                    return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "JSON sequence element budget exceeded");
                }
                if (kind == goose_wire_model::SOME || kind == goose_wire_model::NEWTYPE || kind == goose_wire_model::VARIANT_NEWTYPE) && token.c != 1 {
                    return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "JSON wrapper must contain exactly one value");
                }
                if variant_kind(kind) && !goose_wire_workspace::admit_extent(ws, 0, 1, ws.limits.members, 0,
                        "JSON variant wrapper exceeds member budget") { return false; }
                let nesting = goose_wire_model::compound_nesting(kind, goose_wire_model::Format.JSON);
                if !goose_wire_workspace::output_depth(ws, depth, nesting) { return false; }
                let mark = ws.indices.len;
                if !goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame { kind: kind, state: nesting, token: current, mark: mark as u64, position: current as u64 + 1 }, 0) { return false; }
                depth += nesting;
                if variant_kind(kind) {
                    if !emit_byte(out, '{', ws) || !newline(out, ws, options, depth - nesting + 1) ||
                       !variant_name(value, out, ws) || !emit_byte(out, ':', ws) { return false; }
                    if options.style == Style.Pretty && !emit_byte(out, ' ', ws) { return false; }
                }
                if map_kind(kind) {
                    if !prepare_map(value, token, ws, options.style == Style.JCS) || !emit_byte(out, '{', ws) { return false; }
                } else if sequence_kind(kind) { if !emit_byte(out, '[', ws) { return false; } }
                enter = false;
                continue;
            } else {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "wire value has no default JSON representation");
            }
            if !end_piece(out, ws) { return false; }
            enter = false;
        }
        if ws.frames.len == 0 { return true; }
        let at = ws.frames.len - 1;
        let frame = ws.frames[at];
        let parent, parent_ok = goose_wire_tape::read(goose_wire_tape::ValueRef { root.owner, root.epoch, frame.token }, ws);
        if !parent_ok { return false; }
        if frame.count == parent.c {
            if map_kind(frame.kind) || sequence_kind(frame.kind) {
                if frame.count > 0 && !newline(out, ws, options, depth - 1) { return false; }
                if !emit_byte(out, if map_kind(frame.kind) { '}' } else { ']' }, ws) { return false; }
            }
            if variant_kind(frame.kind) {
                if !newline(out, ws, options, depth - frame.state) || !emit_byte(out, '}', ws) { return false; }
            }
            if !end_piece(out, ws) { return false; }
            let removed = ws.indices.len - frame.mark as i64;
            ws.indices.resize(frame.mark as i64, 0);
            if !goose_wire_workspace::release_component_scratch(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, removed as u64 * 4, 0) { return false; }
            ws.accounting.scratch_bytes -= 30;
            depth -= frame.state;
            ws.frames.resize(at, goose_wire_workspace::Frame {});
            continue;
        }
        if map_kind(frame.kind) || sequence_kind(frame.kind) {
            if frame.count != 0 && !emit_byte(out, ',', ws) { return false; }
            if !newline(out, ws, options, depth) { return false; }
        }
        if map_kind(frame.kind) {
            let key_index = ws.indices[frame.mark as i64 + frame.count as i64];
            let key_ref = goose_wire_tape::ValueRef { root.owner, root.epoch, key_index };
            let key, key_ok = goose_wire_tape::read(key_ref, ws);
            if !key_ok { return false; }
            let bytes, bytes_ok = goose_wire_tape::bytes(key_ref, ws);
            if !bytes_ok || !write_string(bytes, out, ws) || !emit_byte(out, ':', ws) { return false; }
            if options.style == Style.Pretty && !emit_byte(out, ' ', ws) { return false; }
            current = key.next;
        } else {
            current = frame.position as u32;
            let child, child_ok = goose_wire_tape::read(goose_wire_tape::ValueRef { root.owner, root.epoch, current }, ws);
            if !child_ok { return false; }
            ws.frames[at].position = child.next;
        }
        ws.frames[at].count++;
        enter = true;
    }
}
fn build_output(doc: goose_wire_tape::DocumentOwner&, out: Output&, ws: goose_wire_workspace::DecodeWorkspace&,
                options: WriteOptions, embedding_depth: u32 = 0) -> bool {
    if out.published || out.pieces.len != 0 || out.spool.len != 0 || out.open.len != 0 ||
       out.identity == 0 || options.style != Style.JCS {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "JCS graph requires a fresh output and the JCS profile");
    }
    out.saved = goose_wire_workspace::mark(ws);
    out.workspace_id = ws.identity;
    out.workspace_generation = ws.generation;
    out.options_id = ws.options_id;
    out.limits = ws.limits;
    out.name_profile = ws.name_profile;
    out.name_binding = ws.name_binding;
    if !write_walk(goose_wire_tape::root(doc), out, ws, options, embedding_depth) { return false; }
    out.root = 0;
    out.end = out.pieces.len as u32;
    out.published = true;
    return true;
}
fn prepare_output(doc: goose_wire_tape::DocumentOwner&, out: Output&, ws: goose_wire_workspace::DecodeWorkspace&,
                  options: WriteOptions = WriteOptions { style: Style.JCS }) -> bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.JSON, ws.limits, 2) { return false; }
    if !build_output(doc, out, ws, options) {
        write_error_path(doc, ws);
        return false;
    }
    return true;
}
fn drain_output<A>(out: Output&, destination: A&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let saved = goose_wire_workspace::mark(ws);
    if !goose_wire_workspace::reserve(ws, 30, 0) { return false; }
    ws.frames.push(goose_wire_workspace::Frame { token: out.root });
    while ws.frames.len > saved.frames {
        let at = ws.frames.len - 1;
        let frame = ws.frames[at];
        let piece = out.pieces[frame.token];
        if frame.state == 0 {
            if !goose_wire_workspace::work(ws, piece.length, 0) { return false; }
            destination.append(out.spool[(piece.offset as i64)..((piece.offset + piece.length) as i64)]);
            ws.frames[at].state = 1;
        }
        if frame.position < piece.count {
            ws.frames[at].position++;
            if !goose_wire_workspace::reserve(ws, 30, 0) { return false; }
            ws.frames.push(goose_wire_workspace::Frame { token: out.children[(piece.start + frame.position) as i64] });
        } else {
            ws.frames.pop();
            ws.accounting.scratch_bytes -= 30;
        }
    }
    return goose_wire_workspace::restore(ws, saved);
}
fn write_value<A>(root: goose_wire_tape::ValueRef, destination: A&, ws: goose_wire_workspace::DecodeWorkspace&,
                  options: WriteOptions, embedding_depth: u32 = 0) -> bool {
    if options.style != Style.JCS { return write_walk(root, destination, ws, options, embedding_depth); }
    // A subtree may be embedded below a raw writer. It has its own occurrence
    // root but shares the enclosing operation's monotonic admission ledger.
    var out = Output {};
    let saved = goose_wire_workspace::mark(ws);
    var ok = write_walk(root, out, ws, options, embedding_depth);
    if ok {
        out.end = out.pieces.len as u32;
        out.published = true;
        ok = drain_output(out, destination, ws);
    }
    if !ok { write_error_path(root.owner, ws); }
    if !goose_wire_workspace::restore(ws, saved) { return false; }
    return ok;
}
fn reset_output(out: Output&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if ws.identity != out.workspace_id || ws.generation != out.workspace_generation ||
       ws.state == goose_wire_model::State.Active || ws.state == goose_wire_model::State.Suspended || out.epoch == 0xFFFFFFFFFFFFFFFF {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "complete or cancel JCS output before reset");
    }
    if !goose_wire_workspace::restore(ws, out.saved) { return false; }
    out.spool.resize(0, 0);
    out.pieces.resize(0, Piece {});
    out.children.resize(0, 0);
    out.open.resize(0, PieceFrame { 0 });
    out.epoch++;
    out.published = false;
    return true;
}
fn write_error_path(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) {
    if ws.error.path.len != 0 { return; }
    for frame in ws.frames {
        if ws.error.path.len == 128 { break; }
        if frame.count == 0 { continue; }
        if sequence_kind(frame.kind) {
            ws.error.path.push(goose_wire_error::Segment { goose_wire_error::SegmentKind.Index, frame.count - 1 });
        } else if map_kind(frame.kind) && frame.mark + frame.count <= ws.indices.len as u64 {
            let index = ws.indices[(frame.mark + frame.count - 1) as i64];
            let key = doc.tokens[index];
            var segment = goose_wire_error::Segment { goose_wire_error::SegmentKind.Field };
            goose_wire_error::set_excerpt(segment, doc.bytes[(key.a as i64)..((key.a + key.b) as i64)]);
            ws.error.path.push(segment);
        }
    }
}
// Append transaction: destination length is restored on every failure.
// Output/work counters intentionally remain monotonic after rollback.
fn write_document<A>(doc: goose_wire_tape::DocumentOwner&, out: A&, ws: goose_wire_workspace::DecodeWorkspace&,
                  options: WriteOptions = WriteOptions {}) -> bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.JSON, ws.limits, 2) { return false; }
    let saved = goose_wire_workspace::mark(ws);
    let start = out.len;
    let ok = write_value(goose_wire_tape::root(doc), out, ws, options);
    if !ok { write_error_path(doc, ws); out.resize(start, 0); }
    if !goose_wire_workspace::restore(ws, saved) { out.resize(start, 0); return false; }
    if ok { ws.state = goose_wire_model::State.Complete; }
    return ok;
}
// Raw bytes are never trusted by a validation stamp. The caller retains an
// immutable input lease throughout this call; the retained tape owns its data.
fn validate_raw(input: const u8[:], doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return parse_document(input, doc, ws);
}
fn write_raw<A>(input: const u8[:], doc: goose_wire_tape::DocumentOwner&, out: A&,
             ws: goose_wire_workspace::DecodeWorkspace&, options: WriteOptions = WriteOptions {}) -> bool {
    if !validate_raw(input, doc, ws) { return false; }
    // Parsing and re-emission share the same accounting operation.
    ws.state = goose_wire_model::State.Active;
    let saved = goose_wire_workspace::mark(ws);
    let start = out.len;
    let ok = write_value(goose_wire_tape::root(doc), out, ws, options);
    if !ok { write_error_path(doc, ws); out.resize(start, 0); }
    if !goose_wire_workspace::restore(ws, saved) { out.resize(start, 0); return false; }
    if ok { ws.state = goose_wire_model::State.Complete; }
    return ok;
}
