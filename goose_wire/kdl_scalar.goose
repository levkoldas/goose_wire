// KDL 2.0 §§3.9–3.19, §4: https://kdl.dev/spec/#section-3.9
namespace goose_wire_kdl;
import std;
import model;
import error;
import workspace;
import tape;
import number;
import unicode;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace t = goose_wire_tape;
namespace u = goose_wire_unicode;
namespace n = goose_wire_number;
namespace e = goose_wire_error;

fn syntax(ws: w::DecodeWorkspace&, offset: u64, message: const u8[:]) -> bool {
    return w::fail(ws, e::Category.Syntax, offset, message);
}
fn forbidden(c: u32) -> bool {
    c < 9 || (c > 13 && c < 32) || c == 127 || c == 0xFEFF ||
    (c >= 0x200E && c <= 0x200F) || (c >= 0x202A && c <= 0x202E) ||
    (c >= 0x2066 && c <= 0x2069)
}
fn newline(c: u32) -> bool {
    (c >= 10 && c <= 13) || c == 0x85 || c == 0x2028 || c == 0x2029
}
fn space(c: u32) -> bool {
    c == 9 || c == 32 || c == 0xA0 || c == 0x1680 || (c >= 0x2000 && c <= 0x200A) ||
    c == 0x202F || c == 0x205F || c == 0x3000
}
fn identifier_char(c: u32) -> bool {
    !space(c) && !newline(c) && c != '\\' && c != '/' && c != '(' && c != ')' &&
    c != '{' && c != '}' && c != ';' && c != '[' && c != ']' && c != '"' && c != '#' && c != '='
}
fn reserved(text: const u8[:]) -> bool {
    text == "true" || text == "false" || text == "null" || text == "inf" || text == "-inf" || text == "nan"
}
fn number_start(text: const u8[:]) -> bool {
    var i: i64 = 0;
    if i < text.len && (text[i] == '+' || text[i] == '-') { i++; }
    if i < text.len && text[i] == '.' { i++; }
    return i < text.len && ascii::is_digit(text[i]);
}
fn digit(c: u8) -> u8 {
    if ascii::is_digit(c) { return c - '0'; }
    if c >= 'a' && c <= 'f' { return c - 'a' + 10; }
    if c >= 'A' && c <= 'F' { return c - 'A' + 10; }
    return 255;
}

// Group the power-of-two digits in machine words (GMP radix conversion:
// https://gmplib.org/manual/Radix-to-Binary.html). Keep the first 64 bits
// inline, then multiply little-endian base-10^9 limbs by up to 2^32. The
// largest intermediate, 10^9 * 2^32 - 1, fits u64. Charge each limb update.
fn radix_integer(text: const u8[:], bits: u8, offset: u64, doc: t::DocumentOwner&,
                 ws: w::DecodeWorkspace&, start: i64) -> bool {
    if text.len == 0 || text[0] == '_' { return syntax(ws, offset, "expected radix digit"); }
    let base = ws.indices.len;
    var word: u64 = 0;
    var width: u8 = 0;
    for c, i in text {
        let at = offset + i as u64;
        if !w::work(ws, 1, at) { return false; }
        if c != '_' {
            let value = digit(c);
            if value >= (1 << bits) { return syntax(ws, at, "invalid digit for radix"); }
            word = (word << bits) | value;
            width += bits;
        }
        let end = i + 1 == text.len;
        if !end && width + bits <= (if ws.indices.len == base { 64 } else { 32 }) { continue; }
        if end && ws.indices.len == base { break; }
        for j in base..ws.indices.len {
            if !w::work(ws, 1, at) { return false; }
            let product = ((ws.indices[j] as u64) << width) + word;
            ws.indices[j] = (product % 1000000000) as u32;
            word = product / 1000000000;
            if !w::cancellation_probe(ws, 1, at) { return false; }
        }
        while word != 0 {
            if !w::reserve(ws, 4, at) { return false; }
            ws.indices.push((word % 1000000000) as u32);
            word /= 1000000000;
        }
        width = 0;
    }
    var j = ws.indices.len;
    var first: u8[..20] = [];
    if j == base { format(first, word); }
    else { j--; format(first, ws.indices[j]); }
    if !n::admit_bytes((doc.bytes.len - start) as u64, first.len as u64 + 9 * (j - base) as u64, ws, offset) ||
       !t::append_bytes(doc, ws, first, offset) { return false; }
    while j > base {
        j--;
        var digits: u8[9] = [0; 9];
        var limb = ws.indices[j];
        for k in 9 { digits[8 - k] = '0' + (limb % 10) as u8; limb /= 10; }
        if !t::append_bytes(doc, ws, digits, offset) { return false; }
    }
    let amount = (ws.indices.len - base) as u64 * 4;
    ws.indices.resize(base, 0);
    return w::release_scratch(ws, amount, offset);
}
// Preserve arbitrary decimal scale and exponents instead of rounding via f64.
// Only remove spelling that cannot occur in a DECIMAL token.
fn numeric(text: const u8[:], offset: u64, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    if !n::admit_bytes(0, text.len as u64, ws, offset) { return false; }
    let start = doc.bytes.len;
    var i: i64 = 0;
    if text[0] == '-' || text[0] == '+' {
        if text[0] == '-' && !t::append_bytes(doc, ws, "-", offset) { return false; }
        i++;
    }
    if text.len - i >= 2 && text[i] == '0' {
        let c = text[i + 1];
        let bits: u8 = if c == 'b' { 1 } else if c == 'o' { 3 } else if c == 'x' { 4 } else { 0 };
        if bits != 0 { return radix_integer(text[i + 2..], bits, offset + i as u64 + 2, doc, ws, start); }
    }
    var group = 0;
    loop {
        if i == text.len || !ascii::is_digit(text[i]) { return syntax(ws, offset + i as u64, "expected decimal digit"); }
        let before = doc.bytes.len;
        var run = i;
        while i < text.len && (text[i] == '_' || ascii::is_digit(text[i])) {
            if !w::work(ws, 1, offset + i as u64) { return false; }
            if text[i] == '_' || (group == 0 && i == run && doc.bytes.len == before && text[i] == '0') {
                if run < i && !t::append_bytes(doc, ws, text[run..i], offset + run as u64) { return false; }
                run = i + 1;
            }
            i++;
        }
        if run < i && !t::append_bytes(doc, ws, text[run..i], offset + run as u64) { return false; }
        if doc.bytes.len == before && !t::append_bytes(doc, ws, "0", offset) { return false; }
        if i == text.len { return true; }
        let marker = i;
        if text[i] == '.' && group == 0 { group = 1; i++; }
        else if (text[i] == 'e' || text[i] == 'E') && group != 2 {
            group = 2; i++;
            if i < text.len && (text[i] == '-' || text[i] == '+') { i++; }
        } else { return syntax(ws, offset + i as u64, "invalid decimal suffix"); }
        if !t::append_bytes(doc, ws, text[marker..i], offset + marker as u64) { return false; }
    }
}
fn append_text(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, start: i64,
               text: const u8[:], at: u64) -> bool {
    return w::admit_extent(ws, (doc.bytes.len - start) as u64, text.len as u64,
        ws.limits.string_bytes, at, "KDL string exceeds limit") && t::append_bytes(doc, ws, text, at, true);
}
// Called only on validated UTF-8. Count CRLF as a single physical newline.
fn character(text: const u8[:], i: i64) -> u32, i64 {
    let c, next, valid = u::scan_scalar(text, i);
    if c == 13 && next < text.len && text[next] == 10 { return c, next + 1; }
    return c, next;
}
fn whitespace_escape(text: const u8[:], i: i64, offset: u64, ws: w::DecodeWorkspace&) -> i64, bool {
    var pos = i + 1;
    while pos < text.len {
        if !w::work(ws, 1, offset + pos as u64) { return pos, false; }
        let c, next = character(text, pos);
        if !space(c) && !newline(c) { break; }
        pos = next;
    }
    return pos, true;
}
fn escape(text: const u8[:], i: i64, offset: u64, ws: w::DecodeWorkspace&) -> u32, i64, bool {
    let at = offset + i as u64;
    if text.len - i < 2 { return 0, i, syntax(ws, at, "incomplete string escape"); }
    let c = text[i + 1];
    let end = i + 2;
    if c == '"' || c == '\\' { return c, end, true; }
    if c == 'b' { return 8, end, true; }
    if c == 'f' { return 12, end, true; }
    if c == 'n' { return 10, end, true; }
    if c == 'r' { return 13, end, true; }
    if c == 't' { return 9, end, true; }
    if c == 's' { return 32, end, true; }
    if c == 'u' && end < text.len && text[end] == '{' {
        var cp: u32 = 0;
        var j = end + 1;
        while j < text.len && j - end <= 6 && digit(text[j]) < 16 {
            cp = (cp << 4) | digit(text[j]);
            j++;
        }
        if j > end + 1 && j < text.len && text[j] == '}' && m::is_scalar(cp) { return cp, j + 1, true; }
    }
    return 0, i, syntax(ws, at, "invalid KDL escape");
}
// §3.12.3: resolve whitespace escapes BEFORE determining indentation. A
// whitespace escape greedily consumes all following whitespace. Consequently
// the surviving indent of any logical line is a contiguous original prefix.
// Locate the closing line first; no line table or full dedented copy needed.
fn closing_line(text: const u8[:], raw: bool, offset: u64, ws: w::DecodeWorkspace&) -> i64, i64, bool {
    var line: i64 = 0;
    var indent: i64 = 0;
    var i: i64 = 0;
    var blank = true;
    while i < text.len {
        if !w::work(ws, 1, offset + i as u64) { return 0, 0, false; }
        let c, next = character(text, i);
        if newline(c) { line = next; indent = next; blank = true; }
        else if !raw && c == '\\' {
            let after, ok = whitespace_escape(text, i, offset, ws);
            if !ok { return 0, 0, false; }
            if after > next { i = after; continue; }
            let cp, end, valid = escape(text, i, offset, ws);
            if !valid { return 0, 0, false; }
            blank = false; i = end; continue;
        } else if !space(c) { blank = false; }
        else if blank { indent = next; }
        i = next;
    }
    if !blank { return 0, 0, syntax(ws, offset + line as u64, "multiline closing delimiter must be on its own line"); }
    return line, indent, true;
}
fn quoted(content: const u8[:], raw: bool, multi: bool, offset: u64,
          doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    let start = doc.bytes.len;
    var i: i64 = 0;
    var stop = content.len;
    var indent: i64 = 0;
    if multi {
        if content.len == 0 { return syntax(ws, offset, "missing multiline opening newline"); }
        let first, after = character(content, 0);
        if !newline(first) { return syntax(ws, offset, "expected newline after triple quote"); }
        let line, end, ok = closing_line(content[after..], raw, offset + after as u64, ws);
        if !ok { return false; }
        stop = after + line; indent = end - line; i = after;
    }
    var run = i;
    var leading = multi;
    var prefix_end: i64 = -1;
    while i < stop {
        if !w::work(ws, 1, offset + i as u64) { return false; }
        let c, next = character(content, i);
        var escaped = false;
        var after = next;
        if !raw && c == '\\' {
            let end, ok = whitespace_escape(content, i, offset, ws);
            if !ok { return false; }
            escaped = end > next; after = end;
        }
        if leading {
            if escaped && prefix_end < 0 { prefix_end = i; }
            if space(c) || escaped { i = after; continue; }
            if newline(c) { run = i; }
            else {
                let prefix = if prefix_end < 0 { i } else { prefix_end };
                if prefix - run < indent { return syntax(ws, offset + run as u64, "short multiline indent"); }
                for j in indent {
                    if j % 128 == 0 && !w::work(ws, min(128, indent - j) as u64, offset + run as u64 + j as u64) { return false; }
                    if content[run + j] != content[stop + j] { return syntax(ws, offset + run as u64 + j as u64, "multiline indent mismatch"); }
                }
                run += indent;
                // A whitespace escape can end the leading run, but is not
                // itself indentation and contributes no bytes to the value.
                if prefix < i {
                    if !append_text(doc, ws, start, content[run..prefix], offset + run as u64) { return false; }
                    run = i;
                }
            }
            leading = false;
        }
        if newline(c) || (!raw && c == '\\') {
            if run < i && !append_text(doc, ws, start, content[run..i], offset + run as u64) { return false; }
            if newline(c) {
                if !multi { return syntax(ws, offset + i as u64, "newline in single-line string"); }
                if next < stop && !append_text(doc, ws, start, "\n", offset + i as u64) { return false; }
                leading = true;
                prefix_end = -1;
            } else if !escaped {
                let cp, end, valid = escape(content, i, offset, ws);
                if !valid { return false; }
                var bytes: u8[..4] = [];
                if !u::append_scalar(bytes, cp) || !append_text(doc, ws, start, bytes, offset + i as u64) { return false; }
                after = end;
            }
            run = after;
        }
        i = after;
    }
    return run == stop || append_text(doc, ws, start, content[run..stop], offset + run as u64);
}
