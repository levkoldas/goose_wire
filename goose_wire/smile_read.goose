namespace goose_wire_smile;
import std;
import smile_common;
import model;
import tape;
import workspace;
import error;
import number;
import unicode;
namespace m = goose_wire_model;
namespace t = goose_wire_tape;
namespace w = goose_wire_workspace;
namespace e = goose_wire_error;

// A suspended parser retains no slice of the offered chunk. The two tables
// contain tape indices (not strings), interleaved in reusable workspace storage
// when both are enabled. Literals alone advance the two independent windows.
enum Phase { First, Header, Marker, Reference, Text, VInt, Float, Length, Raw, Safe, End, Terminated }
enum Status { NeedInput, ValueComplete, Error }
struct FeedResult { consumed: u64, status: Status }
struct Parser {
    state: m::State = m::State.Ready,
    phase: Phase = Phase.First,
    saved: w::Mark = w::Mark { 0, 0, 0, 0, 0, 0, 0, 0 },
    owner: u64 = 0, epoch: u64 = 0, workspace: u64 = 0, generation: u64 = 0,
    limits: m::Limits = m::Limits {}, options: Options = Options {},
    name_profile: m::DynamicNameProfile = m::DynamicNameProfile.HostSecret,
    name_binding: u64 = 0,
    sequence: bool = false, exact: bool = true,
    offset: u64 = 0, start: u64 = 0, base: u64 = 0,
    mode: u8 = 1, names: i64 = 0, values: i64 = 0,
    key: bool = false, code: u8 = 0,
    left: u64 = 0, bits: u64 = 0, width: u32 = 0, scale: i64 = 0,
    negative: bool = false, group: u64 = 0, shift: u32 = 0, limbs: i64 = 0
}
fn append_token(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, token: m::Token) -> bool {
    if !t::admit_token_count(doc.tokens.len as u64, 1, ws, p.start) { return false; }
    var item = token;
    item.next = doc.tokens.len as u32 + 1;
    if !t::append_span(doc, ws, item, p.start, p.offset) { ws.error.offset = p.start; return false; }
    p.phase = if ws.frames.len == p.saved.frames && !p.sequence { Phase.End } else { Phase.Marker };
    return true;
}
fn close_container(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    let f = ws.frames[ws.frames.len - 1];
    let object = f.kind == m::MAP;
    doc.tokens[f.token].next = doc.tokens.len as u32;
    doc.tokens[f.token].c = if object { f.count / 2 } else { f.count };
    if !t::close_span(doc, ws, f.token, p.offset) ||
       (object && p.options.reject_duplicates && !check_names(doc, f.token, ws, p.start, false)) ||
       !pop_frame(ws, p.start) { return false; }
    if ws.frames.len == p.saved.frames && !p.sequence { p.phase = Phase.End; }
    return true;
}
fn sharing(p: const Parser&) -> bool { return (p.mode & (if p.key { 1 } else { 2 })) != 0; }
fn slot(p: const Parser&, index: i64) -> i64 {
    if (p.mode & 3) != 3 { return p.saved.indices + index; }
    return p.saved.indices + index * 2 + (if p.key { 0 } else { 1 });
}
fn reference(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, index: i64) -> bool {
    if !sharing(p) || index >= (if p.key { p.names } else { p.values }) || (index & 255) >= 254 {
        return w::fail(ws, e::Category.Syntax, p.start, "invalid Smile shared string reference");
    }
    let token = doc.tokens[ws.indices[slot(p, index)]];
    return append_token(p, doc, ws, token);
}
fn finish_text(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    let length = doc.bytes.len as u64 - p.base;
    if !goose_wire_unicode::validate_text(doc.bytes[(p.base as i64)..], ws, p.start + 1) { return false; }
    // Jackson's _addSeenStringValue covers all short markers, including
    // 0xBF (65 UTF-8 bytes); long values never affect the reference table.
    // https://github.com/FasterXML/jackson-dataformats-binary/blob/2.19/smile/src/main/java/com/fasterxml/jackson/dataformat/smile/SmileParser.java
    if length != 0 && sharing(p) && (p.key || p.code <= 0xBF) {
        let index = (if p.key { p.names } else { p.values }) & 1023;
        let dest = slot(p, index);
        if dest >= ws.indices.len {
            if !w::reserve_array(ws, (dest + 1 - ws.indices.len) as u64, 4, p.start) { return false; }
            ws.indices.resize(dest + 1, 0);
        }
        ws.indices[dest] = doc.tokens.len as u32;
        if p.key { p.names = index + 1; } else { p.values = index + 1; }
    }
    return append_token(p, doc, ws, m::Token { kind: m::TEXT, a: p.base, b: length });
}
// BigInteger.toByteArray is *signed*, big-endian two's complement, including
// the coefficient of a BigDecimal. See Jackson 2.19 SmileGenerator.writeNumber:
// https://github.com/FasterXML/jackson-dataformats-binary/blob/2.19/smile/src/main/java/com/fasterxml/jackson/dataformat/smile/SmileGenerator.java
// Fold groups of four bytes into little-endian base 10^9 limbs. For negative
// inputs fold the complement and add one with the last group. At most
// (10^9 - 1) * 2^32 + 2^32 fits u64. Knuth 4.4 E, grouped multiply-add:
// https://gmplib.org/manual/Radix-to-Binary.html . Linear space; charge each
// limb update (quadratic base conversion), including cancellation boundaries.
fn coefficient_byte(p: Parser&, ws: w::DecodeWorkspace&, value: u8) -> bool {
    if p.left == p.base { p.negative = value >= 128; }
    p.group = (p.group << 8) | (if p.negative { 255 - value } else { value });
    p.shift += 8;
    if p.shift < 32 && p.left != 1 { return true; }
    var carry = p.group;
    if p.negative && p.left == 1 { carry++; }
    if !w::work(ws, (ws.indices.len - p.limbs) as u64 + 1, p.start) { return false; }
    var at = p.limbs;
    while at < ws.indices.len {
        let end = at + min(128, ws.indices.len - at);
        for i in at..end {
            let x = (ws.indices[i] as u64 << p.shift) + carry;
            ws.indices[i] = (x % 1000000000) as u32;
            carry = x / 1000000000;
        }
        if !w::cancellation_probe(ws, (end - at) as u64, p.start) { return false; }
        at = end;
    }
    while carry != 0 {
        if !w::reserve(ws, 4, p.start) { return false; }
        ws.indices.push((carry % 1000000000) as u32);
        carry /= 1000000000;
    }
    p.group = 0; p.shift = 0;
    return true;
}
fn finish_big(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    var digits: u8[..32] = [];
    if p.negative { digits.push('-'); }
    var i = ws.indices.len;
    if i == p.limbs { digits.push('0'); }
    else { i--; format(digits, ws.indices[i]); }
    var exponent: u8[..16] = [];
    if p.scale != 0 { exponent.push('e'); format(exponent, -p.scale); }
    let length = (digits.len + exponent.len) as u64 + (i - p.limbs) as u64 * 9;
    let base = doc.bytes.len as u64;
    if !goose_wire_number::admit_bytes(0, length, ws, p.start) || !t::append_bytes(doc, ws, digits, p.start) { return false; }
    while i > p.limbs {
        i--;
        var limb = ws.indices[i];
        digits.resize(9, 0);
        for j in 9 { digits[8 - j] = '0' + (limb % 10) as u8; limb /= 10; }
        if !t::append_bytes(doc, ws, digits, p.start) { return false; }
    }
    if exponent.len != 0 && !t::append_bytes(doc, ws, exponent, p.start) { return false; }
    if !w::release_scratch(ws, (ws.indices.len - p.limbs) as u64 * 4, p.start) { return false; }
    ws.indices.resize(p.limbs, 0);
    return append_token(p, doc, ws, m::Token { kind: m::DECIMAL, flags: p.code, a: base, b: length, c: p.scale as! u64 });
}
fn finish_binary(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    if p.code == BIG_INTEGER || p.code == BIG_DECIMAL { return finish_big(p, doc, ws); }
    return append_token(p, doc, ws, m::Token { kind: m::BYTES, a: p.base, b: doc.bytes.len as u64 - p.base });
}
fn start_binary(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    p.left = p.bits; p.width = 0; p.bits = 0;
    if p.left > 0x7FFFFFFF { return w::fail(ws, e::Category.InvalidLength, p.start, "Smile binary length exceeds signed 32-bit range"); }
    p.phase = if p.code == 0xFD { Phase.Raw } else { Phase.Safe };
    let encoded = if p.phase == Phase.Raw { p.left } else { (p.left * 8 + 6) / 7 };
    if !w::admit_extent(ws, p.offset, encoded, ws.limits.input_bytes, p.start, "Smile payload exceeds input budget") { return false; }
    if p.code == BIG_INTEGER || p.code == BIG_DECIMAL {
        if !goose_wire_number::admit_bytes(0, p.left, ws, p.start) { return false; }
        p.limbs = ws.indices.len; p.base = p.left; p.negative = false; p.shift = 0; p.group = 0;
        // Jackson treats an empty coefficient as BigInteger.ZERO/BigDecimal.ZERO.
        if p.left == 0 { p.scale = 0; }
    } else {
        if p.left > ws.limits.string_bytes { return w::fail(ws, e::Category.LimitExceeded, p.start, "Smile binary length exceeds limit"); }
        p.base = doc.bytes.len as u64;
        if !t::admit_byte_count(p.base, p.left, ws, p.start) ||
           !w::admit_extent(ws, ws.accounting.result_bytes, p.left + 48, ws.limits.result_bytes, p.start, "Smile binary exceeds result budget") { return false; }
    }
    return p.left != 0 || finish_binary(p, doc, ws);
}
fn integer_token(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, bits: u64) -> bool {
    let value = unzig(bits);
    return append_token(p, doc, ws, m::Token { kind: if p.code == 0x25 { m::I64 } else { m::I32 },
        a: value as! u64, b: if value < 0 { 0xFFFFFFFFFFFFFFFF } else { 0 } });
}
fn vint(p: Parser&, byte: u8, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    let wide = p.code == 0x25;
    let end = byte >= 128;
    p.width++;
    if (!end && p.width >= (if wide { 10 } else { 5 })) || (end && wide && p.width < 5) {
        return w::fail(ws, e::Category.InvalidLength, p.offset - 1, "invalid Smile VInt width");
    }
    if !end { p.bits = (p.bits << 7) | byte; return true; }
    if p.bits > (if wide { 0x03FFFFFFFFFFFFFF } else { 0x03FFFFFF }) {
        return w::fail(ws, e::Category.Range, p.offset - 1, "Smile VInt overflows its width");
    }
    // Smile 1.0.7: decoders ignore unused bits, including final-byte padding.
    p.bits = (p.bits << 6) | (byte & 63);
    if p.phase == Phase.Length { return start_binary(p, doc, ws); }
    if p.code == BIG_DECIMAL {
        p.scale = unzig(p.bits); p.phase = Phase.Length; p.width = 0; p.bits = 0;
        return true;
    }
    return integer_token(p, doc, ws, p.bits);
}
fn marker(p: Parser&, byte: u8, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    p.start = p.offset - 1; p.key = false; p.code = byte;
    if ws.frames.len > p.saved.frames {
        let top = ws.frames.len - 1;
        let object = ws.frames[top].kind == m::MAP;
        p.key = object && ws.frames[top].count % 2 == 0;
        if (byte == 0xFB && p.key) || (byte == 0xF9 && !object) { return close_container(p, doc, ws); }
        if (object && ws.frames[top].count / 2 >= ws.limits.members) || (!object && ws.frames[top].count >= ws.limits.elements) {
            return w::fail(ws, e::Category.LimitExceeded, p.start, "Smile container count exceeded");
        }
        ws.frames[top].count++;
    } else {
        if byte == 0x3A && (p.phase == Phase.First || p.sequence) {
            if p.phase != Phase.First && p.options.require_end_marker { return w::fail(ws, e::Category.Syntax, p.start, "missing Smile section terminator"); }
            p.phase = Phase.Header; p.width = 1; return true;
        }
        if p.phase == Phase.First && p.options.require_header { return w::fail(ws, e::Category.Syntax, p.start, "missing Smile header"); }
        if byte == 0xFF && p.sequence {
            p.mode = 1; p.names = 0; p.values = 0; p.phase = Phase.First; return true;
        }
        if p.sequence {
            if doc.tokens[0].c >= ws.limits.elements { return w::fail(ws, e::Category.LimitExceeded, p.start, "Smile root count exceeded"); }
            doc.tokens[0].c++;
        }
    }
    p.base = doc.bytes.len as u64;
    if byte == 0x20 { return append_token(p, doc, ws, m::Token { kind: m::TEXT, a: p.base }); }
    if p.key {
        if byte >= 0x40 && byte < 0x80 { return reference(p, doc, ws, byte - 0x40); }
        if byte >= 0x30 && byte <= 0x33 { p.phase = Phase.Reference; return true; }
        if byte == 0x34 { p.left = 0; }
        else if byte >= 0x80 && byte <= 0xBF { p.left = byte - 0x7F; }
        else if byte >= 0xC0 && byte <= 0xF7 { p.left = byte - 0xBE; }
        else { return w::fail(ws, e::Category.Syntax, p.start, "invalid Smile object key"); }
    } else if byte == 0xF8 || byte == 0xFA {
        let kind = if byte == 0xFA { m::MAP } else { m::SEQUENCE };
        let index = doc.tokens.len as u32;
        if !w::push_frame(ws, w::Frame { kind: kind, token: index }, p.start) { return false; }
        return append_token(p, doc, ws, m::Token { kind: kind });
    } else if byte > 0 && byte < 0x20 { return reference(p, doc, ws, byte - 1); }
    else if byte >= 0xEC && byte <= 0xEF { p.phase = Phase.Reference; return true; }
    else if byte == 0x21 { return append_token(p, doc, ws, m::Token { m::NULL }); }
    else if byte == 0x22 || byte == 0x23 { return append_token(p, doc, ws, m::Token { kind: m::BOOL, a: byte & 1 }); }
    else if byte >= 0xC0 && byte <= 0xDF { return integer_token(p, doc, ws, byte & 31); }
    else if byte == 0x24 || byte == 0x25 || byte == BIG_DECIMAL || byte == BIG_INTEGER || byte == 0xE8 || byte == 0xFD {
        if byte == 0xFD && (p.mode & 4) == 0 { return w::fail(ws, e::Category.Syntax, p.start, "raw Smile binary requires header flag"); }
        p.phase = if byte == 0x24 || byte == 0x25 || byte == BIG_DECIMAL { Phase.VInt } else { Phase.Length };
        p.scale = 0; p.width = 0; p.bits = 0; return true;
    } else if byte == 0x28 || byte == 0x29 {
        p.phase = Phase.Float; p.bits = 0; p.left = if byte == 0x28 { 5 } else { 10 }; return true;
    } else if byte >= 0x40 && byte < 0x80 { p.left = byte - 0x3F; }
    else if byte >= 0x80 && byte <= 0xBF { p.left = byte - 0x7E; }
    else if byte == 0xE0 || byte == 0xE4 { p.left = 0; }
    else { return w::fail(ws, e::Category.Syntax, p.start, "invalid Smile value marker"); }
    if p.left > ws.limits.string_bytes { return w::fail(ws, e::Category.LimitExceeded, p.start, "Smile text length exceeds limit"); }
    // Short literals declare a byte count. Include the token, span and any
    // new text region; long literals are delimited and checked as they arrive.
    if p.left != 0 && (!w::admit_extent(ws, p.offset, p.left, ws.limits.input_bytes, p.start, "Smile text exceeds input budget") ||
        !t::admit_byte_count(p.base, p.left, ws, p.start) ||
        !w::admit_extent(ws, ws.accounting.result_bytes, p.left + t::text_region_growth(doc) + 48,
            ws.limits.result_bytes, p.start, "Smile text exceeds result budget")) { return false; }
    p.phase = Phase.Text;
    return true;
}
fn step(p: Parser&, byte: u8, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    if p.phase == Phase.First || p.phase == Phase.Marker { return marker(p, byte, doc, ws); }
    if p.phase == Phase.Header {
        if (p.width == 1 && byte != 0x29) || (p.width == 2 && byte != 10) { return w::fail(ws, e::Category.Syntax, p.offset - 1, "bad Smile header signature"); }
        if p.width == 3 {
            if byte >= 8 { return w::fail(ws, e::Category.UnsupportedCapability, p.offset - 1, "unknown Smile version or reserved flag"); }
            p.mode = byte; p.names = 0; p.values = 0; p.phase = Phase.Marker;
        }
        p.width++; return true;
    }
    if p.phase == Phase.End && byte == 0xFF { p.phase = Phase.Terminated; return true; }
    if p.phase == Phase.End || p.phase == Phase.Terminated { return w::fail(ws, e::Category.Syntax, p.offset - 1, "trailing Smile data"); }
    if p.phase == Phase.Reference {
        let index = ((p.code & 3) as i64 << 8) | byte;
        if index < (if p.key { 64 } else { 31 }) { return w::fail(ws, e::Category.Syntax, p.start, "reserved long Smile reference"); }
        return reference(p, doc, ws, index);
    }
    if p.phase == Phase.Float {
        p.bits = (p.bits << 7) | (byte & 127); p.left--;
        if p.left != 0 { return true; }
        if p.code == 0x28 { return append_token(p, doc, ws, m::Token { kind: m::F32, a: p.bits & 0xFFFFFFFF }); }
        return append_token(p, doc, ws, m::Token { kind: m::F64, a: p.bits });
    }
    return vint(p, byte, doc, ws);
}
fn consume(p: Parser&, ws: w::DecodeWorkspace&, count: u64) -> bool {
    if !w::work(ws, count, p.offset) || !w::admit_input(ws, count, p.offset) { return false; }
    p.offset += count; return true;
}
// Safe binary: the residual group is right-aligned, not left-aligned as in
// base64. Accumulator and bit count continue across arbitrary chunk splits.
fn safe_chunk(p: Parser&, chunk: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    let count = min(chunk.len as u64, (8 * p.left - p.width + 6) / 7);
    if !consume(p, ws, count) { return false; }
    var raw: u8[..224] = [];
    for byte in chunk[..(count as i64)] {
        let n = if p.left == 1 && p.width > 1 { 8 - p.width } else { 7 as u32 };
        p.bits = (p.bits << n) | (byte & ((1 as u64 << n) - 1)); p.width += n;
        if p.width >= 8 {
            p.width -= 8;
            let value = ((p.bits >> p.width) & 255) as u8;
            if p.code == 0xE8 { raw.push(value); }
            else if !coefficient_byte(p, ws, value) { return false; }
            p.left--;
        }
    }
    if !w::cancellation_probe(ws, count, p.offset) { return false; }
    if raw.len != 0 && !t::append_bytes(doc, ws, raw, p.offset - count) { return false; }
    return p.left != 0 || finish_binary(p, doc, ws);
}
fn chunk_step(p: Parser&, chunk: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    if p.phase == Phase.Safe { return safe_chunk(p, chunk, doc, ws); }
    if p.phase == Phase.Raw {
        let n = min(p.left, chunk.len as u64);
        if !consume(p, ws, n) || !t::append_bytes(doc, ws, chunk[..(n as i64)], p.offset - n) { return false; }
        p.left -= n;
        return p.left != 0 || finish_binary(p, doc, ws);
    }
    if p.phase != Phase.Text {
        return consume(p, ws, 1) && step(p, chunk[0], doc, ws) && w::cancellation_probe(ws, 1, p.offset);
    }
    let long_text = p.left == 0;
    let ascii_only = if p.key { p.code >= 0x80 && p.code < 0xC0 } else { p.code < 0x80 || p.code == 0xE0 };
    let limit = if long_text { chunk.len } else { min(chunk.len, p.left as i64) };
    var n: i64 = 0;
    while n < limit {
        if long_text && chunk[n] == 0xFC { break; }
        if ascii_only && chunk[n] >= 128 {
            if !consume(p, ws, n as u64 + 1) { return false; }
            return w::fail(ws, e::Category.InvalidText, p.offset - 1, "non-ASCII byte in Smile ASCII string");
        }
        n++;
    }
    let done = if long_text { n < limit } else { n as u64 == p.left };
    let start = p.offset;
    if !consume(p, ws, n as u64 + (if long_text && done { 1 } else { 0 })) ||
       !w::admit_extent(ws, doc.bytes.len as u64 - p.base, n as u64, ws.limits.string_bytes, start, "Smile text length exceeds limit") ||
       (n != 0 && !t::append_bytes(doc, ws, chunk[..n], start, true)) { return false; }
    if !long_text { p.left -= n as u64; }
    return !done || finish_text(p, doc, ws);
}
fn attached(p: const Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    return p.owner == doc.identity && p.workspace == ws.identity && p.generation == ws.generation && p.epoch == doc.epoch &&
        !ws.retired && !doc.retired && ws.format == m::Format.Smile && doc.format == m::Format.Smile;
}
fn bound(p: const Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    return attached(p, doc, ws) &&
        p.offset == ws.accounting.input_bytes && p.name_profile == ws.name_profile &&
        p.name_binding == ws.name_binding &&
        p.limits == ws.limits && ws.options_id == profile(p.options, p.sequence, p.exact) && doc.profile == ws.options_id && ws.state == p.state;
}
fn abort_parse(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    p.state = ws.state;
    if !w::restore(ws, p.saved) || !t::reset(doc, ws) { return false; }
    return false;
}
// sequence=true collects a complete Smile stream in a synthetic sequence,
// preserving sharing between roots and resetting both windows per section.
// With exact=false a single root stops before any optional terminator (or
// after a required one); sequence mode stops at the first section terminator.
fn begin(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, exact: bool = true,
         options: Options = Options {}, sequence: bool = false) -> bool {
    if !w::begin(ws, m::Format.Smile, ws.limits, profile(options, sequence, exact)) || !t::begin(doc, ws, m::Domain.Wire, ws.options_id) { return false; }
    p = Parser { state: m::State.Active, saved: w::mark(ws), owner: doc.identity, workspace: ws.identity,
        epoch: doc.epoch, generation: ws.generation, limits: ws.limits, options: options, exact: exact, sequence: sequence,
        name_profile: ws.name_profile, name_binding: ws.name_binding };
    if sequence && !t::append_span(doc, ws, m::Token { m::SEQUENCE }, 0, 0) { return abort_parse(p, doc, ws); }
    return true;
}
fn cancel(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    if !bound(p, doc, ws) || (p.state != m::State.Active && p.state != m::State.Suspended) {
        w::fail(ws, e::Category.APIState, p.offset, "invalid Smile cancellation");
        if attached(p, doc, ws) && !doc.published { abort_parse(p, doc, ws); }
        return false;
    }
    w::fail(ws, e::Category.Cancelled, p.offset, "Smile operation cancelled");
    return abort_parse(p, doc, ws);
}
fn publish(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    if p.sequence {
        if ws.frames.len != p.saved.frames || (p.phase != Phase.First && p.phase != Phase.Marker) ||
           (p.phase == Phase.Marker && p.options.require_end_marker) || (p.offset == 0 && p.options.require_header) {
            return w::fail(ws, e::Category.UnexpectedEnd, p.offset, "incomplete Smile stream");
        }
        doc.tokens[0].next = doc.tokens.len as u32;
        if !t::close_span(doc, ws, 0, p.offset) { return false; }
    } else if p.phase != Phase.Terminated && (p.phase != Phase.End || p.options.require_end_marker) {
        return w::fail(ws, e::Category.UnexpectedEnd, p.offset, "incomplete Smile document");
    }
    doc.source_length = p.offset;
    if !w::restore(ws, p.saved) || !t::finalize(doc, ws) { return false; }
    doc.validation_flags |= t::VALID_SYNTAX;
    if p.options.reject_duplicates { doc.validation_flags |= t::VALID_DUPLICATE_KEYS; }
    p.epoch = doc.epoch; p.state = m::State.Complete; ws.state = p.state;
    return true;
}
fn feed(p: Parser&, input: const u8[:], final: bool, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> FeedResult {
    if p.state == m::State.Cancelled || p.state == m::State.Failed { return FeedResult { 0, Status.Error }; }
    if !bound(p, doc, ws) || p.state == m::State.Ready || (p.state == m::State.Complete && input.len != 0) {
        w::fail(ws, e::Category.APIState, p.offset, "invalid Smile resumption");
        if attached(p, doc, ws) && !doc.published { abort_parse(p, doc, ws); }
        return FeedResult { 0, Status.Error };
    }
    if p.state == m::State.Complete { return FeedResult { 0, Status.ValueComplete }; }
    ws.state = m::State.Active; p.state = ws.state;
    let start = p.offset;
    var ok = w::work(ws, 0, p.offset);
    var ready = false;
    while ok && p.offset - start < input.len as u64 {
        let at = (p.offset - start) as i64;
        ok = chunk_step(p, input[at..(at + min(224, input.len - at))], doc, ws);
        if !p.exact && (p.phase == Phase.Terminated || (p.phase == Phase.End && !p.options.require_end_marker) ||
            (p.sequence && p.phase == Phase.First)) { ready = true; break; }
    }
    let consumed = p.offset - start;
    if ok && !ready && !final {
        p.state = m::State.Suspended; ws.state = p.state;
        return FeedResult { consumed, Status.NeedInput };
    }
    if !ok || !publish(p, doc, ws) {
        abort_parse(p, doc, ws);
        return FeedResult { consumed, Status.Error };
    }
    return FeedResult { consumed, Status.ValueComplete };
}
fn parse_document(input: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    var p = Parser {};
    return begin(p, doc, ws, true, options) && feed(p, input, true, doc, ws).status == Status.ValueComplete;
}
fn parse_stream(input: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    var p = Parser {};
    return begin(p, doc, ws, true, options, true) && feed(p, input, true, doc, ws).status == Status.ValueComplete;
}
