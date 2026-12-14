// RFC 3629 scalar reference plus bounded eight-byte ASCII classification.
// Validation O(bytes), one scalar O(1), UTF-16 comparison O(common prefix),
// all using constant auxiliary storage and no padded input reads.
namespace goose_wire_unicode;
import std;
import binary;
import model;
import error;
import workspace;

fn scan_scalar(input: const u8[:], offset: i64) -> u32, i64, bool {
    if offset < 0 || offset >= input.len { return 0, offset, false; }
    let first = input[offset];
    if first < 0x80 { return first, offset + 1, true; }
    var count: i64 = 0;
    var scalar: u32 = 0;
    var minimum: u32 = 0;
    if first >= 0xC2 && first <= 0xDF { count = 2; scalar = first & 31; minimum = 0x80; }
    else if first >= 0xE0 && first <= 0xEF { count = 3; scalar = first & 15; minimum = 0x800; }
    else if first >= 0xF0 && first <= 0xF4 { count = 4; scalar = first & 7; minimum = 0x10000; }
    else { return 0, offset, false; }
    if count > input.len - offset { return 0, offset, false; }
    for i in 1..count {
        let byte = input[offset + i];
        if byte < 0x80 || byte > 0xBF { return 0, offset, false; }
        scalar = (scalar << 6) | (byte & 63);
    }
    if scalar < minimum || !goose_wire_model::is_scalar(scalar) { return 0, offset, false; }
    return scalar, offset + count, true;
}
// SWAR has-zero/has-less classification: Anderson, Bit Twiddling Hacks,
// https://graphics.stanford.edu/~seander/bithacks.html#ZeroInWord .
// Eight independent unsigned bytes; subtraction borrows can only reject a
// block already containing a disallowed byte. No SIMD instruction claim.
fn zero_byte(word: u64) -> bool {
    return ((word - 0x0101010101010101) & ~word & 0x8080808080808080) != 0;
}
fn json_ascii_block(input: const u8[:], at: i64) -> bool {
    if !binary::range_ok(input, at, 8) { return false; }
    let word = binary::u64le(input, at);
    return (word & 0x8080808080808080) == 0 &&
        ((word - 0x2020202020202020) & ~word & 0x8080808080808080) == 0 &&
        !zero_byte(word ^ 0x2222222222222222) && !zero_byte(word ^ 0x5C5C5C5C5C5C5C5C);
}
fn validate(input: const u8[:]) -> bool {
    var position: i64 = 0;
    while position < input.len {
        if input.len - position >= 8 && (binary::u64le(input, position) & 0x8080808080808080) == 0 {
            position += 8;
            continue;
        }
        let scalar, next, ok = scan_scalar(input, position);
        if !ok { return false; }
        position = next;
    }
    return true;
}
// RFC 3629 validation with package-owned work/cancellation boundaries. The
// largest completed block is eight bytes (ASCII) or four bytes (one scalar).
fn validate_text(input: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, offset: u64 = 0) -> bool {
    if !goose_wire_model::within(offset, input.len as u64, 0xFFFFFFFFFFFFFFFF) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, offset, "text source offset range overflows u64");
    }
    if input.len == 0 { return goose_wire_workspace::work(ws, 0, offset); }
    var at: i64 = 0;
    while at < input.len {
        if input.len - at >= 8 && (binary::u64le(input, at) & 0x8080808080808080) == 0 {
            if !goose_wire_workspace::work(ws, 8, offset + at as u64) { return false; }
            at += 8;
            if !goose_wire_workspace::cancellation_probe(ws, 8, offset + at as u64) { return false; }
            continue;
        }
        let first = input[at];
        let count: u64 = if first >= 0xC2 && first <= 0xDF { 2 }
            else if first >= 0xE0 && first <= 0xEF { 3 }
            else if first >= 0xF0 && first <= 0xF4 { 4 } else { 1 };
        if !goose_wire_workspace::work(ws, count, offset + at as u64) { return false; }
        let scalar, next, valid = scan_scalar(input, at);
        if !valid {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, offset + at as u64, "text is not scalar UTF-8");
        }
        at = next;
        if !goose_wire_workspace::cancellation_probe(ws, count, offset + at as u64) { return false; }
    }
    return true;
}
fn json_string_size_checked(text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&,
                            offset: u64 = 0) -> u64, bool {
    if text.len == 0 { return 2, goose_wire_workspace::work(ws, 0, offset); }
    var length: u64 = 2;
    var at: i64 = 0;
    while at < text.len {
        let end = at + min(128, text.len - at);
        let count = (end - at) as u64;
        if !goose_wire_workspace::work(ws, count, offset) { return 0, false; }
        let escaped_size, fits = json_string_size(text[at..end]);
        if !fits || !goose_wire_model::within(length, escaped_size - 2, 0xFFFFFFFFFFFFFFFF) {
            return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, offset, "escaped string length overflows u64");
        }
        length += escaped_size - 2;
        at = end;
        if !goose_wire_workspace::cancellation_probe(ws, count, offset) { return 0, false; }
    }
    return length, true;
}
// Caller admits the complete escaped output first. Copy only bounded runs;
// cancellation can leave an uncommitted prefix, which the enclosing owner drops.
fn append_json_string_cancellable<A>(out: A&, text: const u8[:],
                                    ws: goose_wire_workspace::DecodeWorkspace&, offset: u64 = 0) -> bool {
    if !goose_wire_workspace::cancellation_probe(ws, 0, offset) { return false; }
    out.push('"');
    if !goose_wire_workspace::cancellation_probe(ws, 1, offset) { return false; }
    var at: i64 = 0;
    while at < text.len {
        let start = at;
        let end = at + min(128, text.len - at);
        while at < end && text[at] >= 0x20 && text[at] != '"' && text[at] != '\\' { at++; }
        if at != start {
            out.append(text[start..at]);
            if !goose_wire_workspace::cancellation_probe(ws, (at - start) as u64, offset) { return false; }
            continue;
        }
        let c = text[at];
        at++;
        var amount: u64 = 2;
        if c == '"' || c == '\\' { out.push('\\'); out.push(c); }
        else if c == 8 { out.append("\\b"); }
        else if c == 9 { out.append("\\t"); }
        else if c == 10 { out.append("\\n"); }
        else if c == 12 { out.append("\\f"); }
        else if c == 13 { out.append("\\r"); }
        else {
            out.append("\\u00");
            out.push("0123456789abcdef"[c >> 4]);
            out.push("0123456789abcdef"[c & 15]);
            amount = 6;
        }
        if !goose_wire_workspace::cancellation_probe(ws, amount, offset) { return false; }
    }
    out.push('"');
    return goose_wire_workspace::cancellation_probe(ws, 1, offset);
}
fn append_scalar<A>(out: A&, scalar: u32) -> bool {
    if !goose_wire_model::is_scalar(scalar) { return false; }
    if scalar < 0x80 { out.push(scalar as u8); }
    else if scalar < 0x800 {
        out.push((0xC0 | (scalar >> 6)) as u8);
        out.push((0x80 | (scalar & 63)) as u8);
    } else if scalar < 0x10000 {
        out.push((0xE0 | (scalar >> 12)) as u8);
        out.push((0x80 | ((scalar >> 6) & 63)) as u8);
        out.push((0x80 | (scalar & 63)) as u8);
    } else {
        out.push((0xF0 | (scalar >> 18)) as u8);
        out.push((0x80 | ((scalar >> 12) & 63)) as u8);
        out.push((0x80 | ((scalar >> 6) & 63)) as u8);
        out.push((0x80 | (scalar & 63)) as u8);
    }
    return true;
}
struct UTF16Cursor { position: i64 = 0, pending: u32 = 0 }
fn next_unit(input: const u8[:], cursor: UTF16Cursor&) -> u32, bool {
    if cursor.pending != 0 {
        let result = cursor.pending;
        cursor.pending = 0;
        return result, true;
    }
    if cursor.position == input.len { return 0, false; }
    let scalar, position, ok = scan_scalar(input, cursor.position);
    if !ok { return 0, false; }
    cursor.position = position;
    if scalar < 0x10000 { return scalar, true; }
    let pair = scalar - 0x10000;
    cursor.pending = 0xDC00 | (pair & 1023);
    return 0xD800 | (pair >> 10), true;
}
// Inputs must already be validated Text. This compares code units, not
// scalar values, UTF-8 bytes, locale order, or normalized Unicode strings.
fn compare_utf16(a: const u8[:], b: const u8[:]) -> i32 {
    var left = UTF16Cursor {};
    var right = UTF16Cursor {};
    loop {
        let x, has_x = next_unit(a, left);
        let y, has_y = next_unit(b, right);
        if !has_x { return if has_y { -1 } else { 0 }; }
        if !has_y { return 1; }
        if x < y { return -1; }
        if x > y { return 1; }
    }
}

fn json_string_size(text: const u8[:]) -> u64, bool {
    var length: u64 = 2;
    for c in text {
        let amount: u64 = if c == '"' || c == '\\' || c == 8 || c == 9 || c == 10 || c == 12 || c == 13 { 2 }
            else if c < 0x20 { 6 } else { 1 };
        if !goose_wire_model::within(length, amount, 0xFFFFFFFFFFFFFFFF) { return 0, false; }
        length += amount;
    }
    return length, true;
}
// Caller validates Text and admits the escaped content size first; no quotes.
fn append_json_string_content_validated<A>(out: A&, text: const u8[:]) {
    var start: i64 = 0;
    for c, i in text {
        if c >= 0x20 && c != '"' && c != '\\' { continue; }
        out.append(text[start..i]); start = i + 1;
        if c == '"' || c == '\\' { out.push('\\'); out.push(c); }
        else if c == 8 { out.append("\\b"); }
        else if c == 9 { out.append("\\t"); }
        else if c == 10 { out.append("\\n"); }
        else if c == 12 { out.append("\\f"); }
        else if c == 13 { out.append("\\r"); }
        else {
            out.append("\\u00");
            out.push("0123456789abcdef"[c >> 4]);
            out.push("0123456789abcdef"[c & 15]);
        }
    }
    out.append(text[start..]);
}
// Caller validates Text and admits the complete escaped size first.
fn append_json_string_validated<A>(out: A&, text: const u8[:]) {
    out.push('"');
    append_json_string_content_validated(out, text);
    out.push('"');
}
