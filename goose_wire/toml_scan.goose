namespace goose_wire_toml_scan;
import std;
import model;
import error;
import workspace;
import tape;
import adapters;
import unicode;
import toml_scalar;
namespace t = goose_wire_tape;
namespace w = goose_wire_workspace;
namespace m = goose_wire_model;
namespace e = goose_wire_error;

// https://github.com/toml-lang/toml/blob/1.1.0/toml.abnf
// The containing expression admits the byte scan once. Runs of ordinary
// bytes copy directly into the result arena, never through an escaped copy.
struct Scanner {
    base: u64,
    pos: i64 = 0
}
fn offset(s: Scanner&) -> u64 { s.base + s.pos as u64 }
fn invalid(s: Scanner&, ws: w::DecodeWorkspace&, input: const u8[:], detail: const u8[:]) -> bool {
    return w::fail(ws, if s.pos == input.len { e::Category.UnexpectedEnd }
        else { e::Category.Syntax }, offset(s), detail);
}
fn peek(s: Scanner&, input: const u8[:]) -> u8 { if s.pos < input.len { input[s.pos] } else { 0 } }
fn take(s: Scanner&, input: const u8[:], c: u8) -> bool {
    if s.pos == input.len || input[s.pos] != c { return false; }
    s.pos++;
    return true;
}
fn progress(s: Scanner&, ws: w::DecodeWorkspace&) -> bool {
    return s.pos % 256 != 0 || w::cancellation_probe(ws, 256, offset(s));
}
fn space(c: u8) -> bool { c == ' ' || c == '\t' }
fn newline(c: u8) -> bool { c == '\n' || c == '\r' }
fn control(c: u8) -> bool { (c < 32 && c != '\t') || c == 127 }
fn bare(c: u8) -> bool {
    return (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') || ascii::is_digit(c) || c == '-' || c == '_';
}
fn skip_space(s: Scanner&, ws: w::DecodeWorkspace&, input: const u8[:]) -> bool {
    while space(peek(s, input)) { s.pos++; if !progress(s, ws) { return false; } }
    return true;
}
fn line_break(s: Scanner&, ws: w::DecodeWorkspace&, input: const u8[:]) -> bool {
    take(s, input, '\r');
    if !take(s, input, '\n') { return invalid(s, ws, input, "expected LF or CRLF"); }
    return w::cancellation_probe(ws, 1, offset(s));
}
fn trivia(s: Scanner&, ws: w::DecodeWorkspace&, input: const u8[:], one_line: bool = false) -> bool {
    loop {
        if !skip_space(s, ws, input) { return false; }
        if take(s, input, '#') {
            while s.pos < input.len && !newline(peek(s, input)) {
                if control(peek(s, input)) { return invalid(s, ws, input, "control character in TOML comment"); }
                s.pos++;
                if !progress(s, ws) { return false; }
            }
        }
        if s.pos == input.len { return true; }
        if !newline(peek(s, input)) { return !one_line || invalid(s, ws, input, "expected newline after TOML statement"); }
        if !line_break(s, ws, input) { return false; }
        if one_line { return true; }
    }
}
fn append_text(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, first: i64, bytes: const u8[:], origin: u64) -> bool {
    return w::admit_extent(ws, (doc.bytes.len - first) as u64, bytes.len as u64,
        ws.limits.string_bytes, origin, "TOML string length exceeded") && t::append_bytes(doc, ws, bytes, origin, true);
}
fn escape(s: Scanner&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, input: const u8[:], first: i64, multi: bool) -> bool {
    let origin = offset(s);
    s.pos++;
    if s.pos == input.len { return invalid(s, ws, input, "unfinished TOML string escape"); }
    let c = peek(s, input);
    if multi && (space(c) || newline(c)) {
        if !skip_space(s, ws, input) || !line_break(s, ws, input) || !skip_space(s, ws, input) { return false; }
        while newline(peek(s, input)) { if !line_break(s, ws, input) || !skip_space(s, ws, input) { return false; } }
        return true;
    }
    s.pos++;
    var buf: u8[..4] = [];
    if c == 'x' || c == 'u' || c == 'U' {
        let count = if c == 'x' { 2 } else if c == 'u' { 4 } else { 8 };
        var scalar: u32 = 0;
        for i in count {
            let digit = goose_wire_adapters::hex_digit(peek(s, input), goose_wire_adapters::HexCase.CaseInsensitive);
            if digit == 255 { return invalid(s, ws, input, "expected hex digit in TOML Unicode escape"); }
            scalar = (scalar << 4) | digit;
            s.pos++;
        }
        if !goose_wire_unicode::append_scalar(buf, scalar) {
            return w::fail(ws, e::Category.InvalidText, origin, "TOML escape is not a Unicode scalar");
        }
    } else if c == 'b' { buf.push(8); }
    else if c == 't' { buf.push(9); }
    else if c == 'n' { buf.push(10); }
    else if c == 'f' { buf.push(12); }
    else if c == 'r' { buf.push(13); }
    else if c == 'e' { buf.push(27); }
    else if c == '"' || c == '\\' { buf.push(c); }
    else { return w::fail(ws, e::Category.Syntax, origin, "unknown TOML escape"); }
    return append_text(doc, ws, first, buf, origin);
}
fn quoted(s: Scanner&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, input: const u8[:], key: bool) -> bool {
    let first = doc.bytes.len;
    let quote = peek(s, input);
    s.pos++;
    let multi = !key && input.len - s.pos >= 2 && input[s.pos] == quote && input[s.pos + 1] == quote;
    if multi {
        s.pos += 2;
        if newline(peek(s, input)) && !line_break(s, ws, input) { return false; }
    }
    var run = s.pos;
    while s.pos < input.len {
        let c = peek(s, input);
        if c == quote {
            s.pos++;
            if multi {
                var count = 1;
                while count < 5 && take(s, input, quote) { count++; }
                if count < 3 {
                    // A run of one or two quotes can cross the block boundary
                    // without landing on it. Account for that scan as well.
                    if s.pos % 256 < count && !w::cancellation_probe(ws, 256, offset(s)) { return false; }
                    continue;
                }
            }
            let end = s.pos - (if multi { 3 } else { 1 });
            return run == end || append_text(doc, ws, first, input[run..end], s.base + run as u64);
        }
        if c == '\\' && quote == '"' || c == '\r' && multi {
            if s.pos > run && !append_text(doc, ws, first, input[run..s.pos], s.base + run as u64) { return false; }
            if c == '\\' {
                if !escape(s, doc, ws, input, first, multi) { return false; }
            } else if !line_break(s, ws, input) || !append_text(doc, ws, first, "\n", offset(s) - 2) { return false; }
            run = s.pos;
            continue;
        }
        if control(c) && !(c == '\n' && multi) { return invalid(s, ws, input, "control character in TOML string"); }
        s.pos++;
        if !progress(s, ws) { return false; }
    }
    return invalid(s, ws, input, "unterminated TOML string");
}
struct Name { start: u64 = 0, end: u64 = 0, at: i64 = 0, size: i64 = 0 }
fn name(s: Scanner&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, input: const u8[:]) -> Name, bool {
    let pos = s.pos;
    var result = Name { start: offset(s), at: doc.bytes.len };
    if peek(s, input) == '"' || peek(s, input) == '\'' {
        if !quoted(s, doc, ws, input, true) { return result, false; }
    } else {
        while bare(peek(s, input)) { s.pos++; if !progress(s, ws) { return result, false; } }
        if s.pos == pos { return result, invalid(s, ws, input, "expected TOML key"); }
        if !append_text(doc, ws, result.at, input[pos..s.pos], result.start) { return result, false; }
    }
    result.size = doc.bytes.len - result.at;
    result.end = offset(s);
    return result, w::key_work(ws, 1 + result.size as u64, result.start);
}
fn scalar(s: Scanner&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, input: const u8[:]) -> m::Token, bool {
    let start = s.pos;
    let origin = offset(s);
    var token = m::Token { kind: m::TEXT, a: doc.bytes.len as u64 };
    if peek(s, input) == '"' || peek(s, input) == '\'' {
        if !quoted(s, doc, ws, input, false) { return token, false; }
        token.b = doc.bytes.len as u64 - token.a;
        return token, true;
    }
    let date = input.len - start > 4 && input[start + 4] == '-' &&
        ascii::is_digit(input[start]) && ascii::is_digit(input[start + 1]) &&
        ascii::is_digit(input[start + 2]) && ascii::is_digit(input[start + 3]);
    while s.pos < input.len {
        let c = peek(s, input);
        if space(c) {
            if !(c == ' ' && date && s.pos - start == 10 && input.len - s.pos > 1 && ascii::is_digit(input[s.pos + 1])) { break; }
        } else if newline(c) || c == '#' || c == ']' || c == '}' || c == ',' { break; }
        s.pos++;
        if !progress(s, ws) { return token, false; }
    }
    if start == s.pos { return token, invalid(s, ws, input, "expected TOML value"); }
    let text = input[start..s.pos];
    if text == "true" || text == "false" {
        return m::Token { kind: m::BOOL, a: if text[0] == 't' { 1 } else { 0 } }, true;
    }
    if date || (text.len >= 3 && text[2] == ':') {
        let value, ok = goose_wire_toml_scalar::temporal(text, ws, origin);
        if !ok { return token, false; }
        token.kind = m::EXTENSION;
        token.flags = goose_wire_toml_scalar::tag(value.kind);
        token.b = text.len as u64;
        return token, t::append_bytes(doc, ws, text, origin);
    }
    return goose_wire_toml_scalar::numeric(text, ws, origin);
}
