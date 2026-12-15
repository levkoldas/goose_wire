namespace goose_wire_ion;
import std;
import base64;
import model;
import error;
import workspace;
import unicode;
import tape;
import number;
import ion_types;
import ion_numbers;
import ion_time;
import ion_symbols;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace e = goose_wire_error;
namespace t = goose_wire_tape;
namespace u = goose_wire_unicode;
namespace n = goose_wire_number;

// https://amazon-ion.github.io/ion-docs/docs/spec.html#primitive-types
fn white(c: u8) -> bool { c == 32 || c >= 9 && c <= 13 }
fn ident(c: u8) -> bool { ascii::is_alnum(c) || c == '$' || c == '_' }
fn op_char(c: u8) -> bool {
    for x in "!#%&*+-./;<=>?@^`|~" { if x == c { return true; } }
    return false;
}
fn begins(input: const u8[:], r: Reader&, prefix: const u8[:]) -> bool {
    return input.len - r.pos >= prefix.len && input[r.pos..r.pos + prefix.len] == prefix;
}
fn comment(input: const u8[:], r: Reader&) -> bool { begins(input, r, "//") || begins(input, r, "/*") }
fn gap(input: const u8[:], ws: w::DecodeWorkspace&, r: Reader&, comments: bool = true) -> bool {
    while r.pos < input.len {
        if !w::work(ws, 1, r.pos as u64) { return false; }
        if white(input[r.pos]) { r.pos++; continue; }
        if !comments || !comment(input, r) { break; }
        let multiline = input[r.pos + 1] == '*';
        r.pos += 2;
        while r.pos < input.len {
            if !w::work(ws, 1, r.pos as u64) { return false; }
            if multiline && begins(input, r, "*/") { break; }
            if !multiline && (input[r.pos] == 10 || input[r.pos] == 13) { break; }
            r.pos++;
        }
        if multiline {
            if r.pos == input.len { return short_input(ws, r); }
            r.pos += 2;
        }
    }
    return true;
}
fn string_part(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, r: Reader&, dest: i64, data: const u8[:], text: bool) -> bool {
    return w::admit_extent(ws, (doc.bytes.len - dest) as u64, data.len as u64,
        ws.limits.string_bytes, r.pos as u64, "Ion string or lob limit exceeded") &&
        t::append_bytes(doc, ws, data, r.pos as u64, text);
}
fn hex_escape(input: const u8[:], ws: w::DecodeWorkspace&, r: Reader&, count: i64) -> u32, bool {
    var value: u32 = 0;
    for i in count {
        if r.pos == input.len { return 0, short_input(ws, r); }
        let d = digit(input[r.pos]);
        if d > 15 { return 0, syntax(ws, r, "invalid hexadecimal Ion escape"); }
        value = (value << 4) | d; r.pos++;
    }
    return value, true;
}
fn escape(input: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, r: Reader&, dest: i64, clob: bool) -> bool {
    if r.pos == input.len { return short_input(ws, r); }
    let c = input[r.pos]; r.pos++;
    if c == 10 || c == 13 {
        if c == 13 && begins(input, r, "\n") { r.pos++; }
        return true;
    }
    var scalar: u32 = 0;
    if c == 'x' || !clob && (c == 'u' || c == 'U') {
        let code, ok = hex_escape(input, ws, r, if c == 'x' { 2 } else if c == 'u' { 4 } else { 8 });
        if !ok { return false; }
        scalar = code;
        if scalar >= 0xD800 && scalar <= 0xDBFF && begins(input, r, "\\u") {
            r.pos += 2;
            let second, valid = hex_escape(input, ws, r, 4);
            if !valid || second < 0xDC00 || second > 0xDFFF { return syntax(ws, r, "invalid surrogate pair"); }
            scalar = 0x10000 + ((code - 0xD800) << 10) + second - 0xDC00;
        }
    } else {
        scalar = match c {
            '0' => 0, 'a' => 7, 'b' => 8, 't' => 9, 'n' => 10, 'v' => 11, 'f' => 12, 'r' => 13,
            '"' => 34, 39 => 39, '/' => 47, '?' => 63, '\\' => 92, _ => 0xFFFFFFFF,
        };
    }
    if !m::is_scalar(scalar) { return syntax(ws, r, "invalid Ion escape"); }
    var tmp: u8[..4] = [];
    if clob { tmp.push(scalar as u8); }
    else if !u::append_scalar(tmp, scalar) { return syntax(ws, r, "invalid Ion scalar"); }
    return string_part(doc, ws, r, dest, tmp, !clob);
}
fn quoted(input: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, r: Reader&, start: i64, code: u8) -> bool {
    let clob = code == 9;
    let dest = doc.bytes.len;
    let triple = begins(input, r, "'''");
    let quote = input[r.pos];
    loop {
        r.pos += if triple { 3 } else { 1 };
        var run = r.pos;
        loop {
            if r.pos == input.len { return short_input(ws, r); }
            if !w::work(ws, 1, r.pos as u64) { return false; }
            let c = input[r.pos];
            if c == quote && (!triple || begins(input, r, "'''")) {
                if !string_part(doc, ws, r, dest, input[run..r.pos], !clob) { return false; }
                r.pos += if triple { 3 } else { 1 };
                break;
            }
            if clob && c >= 128 || c < 32 && !white(c) || !triple && (c == 10 || c == 13) {
                return syntax(ws, r, "illegal Ion quoted character");
            }
            if c == '\\' || c == 13 {
                if !string_part(doc, ws, r, dest, input[run..r.pos], !clob) { return false; }
                r.pos++;
                if c == 13 {
                    if begins(input, r, "\n") { r.pos++; }
                    if !string_part(doc, ws, r, dest, "\n", !clob) { return false; }
                } else if !escape(input, doc, ws, r, dest, clob) { return false; }
                run = r.pos;
            } else { r.pos++; }
        }
        if !triple { break; }
        let end = r.pos;
        if !gap(input, ws, r, !clob) { return false; }
        if !begins(input, r, "'''") { r.pos = end; break; }
    }
    if clob {
        if !gap(input, ws, r, false) || !begins(input, r, "}}") { return syntax(ws, r, "missing Ion clob delimiter"); }
        r.pos += 2;
    }
    return add(doc, ws, r, m::Token { kind: if clob { m::BYTES } else { m::TEXT }, flags: code,
        a: dest as u64, b: (doc.bytes.len - dest) as u64 }, start);
}
fn lob(input: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, r: Reader&, start: i64) -> bool {
    r.pos += 2;
    if !gap(input, ws, r, false) { return false; }
    if begins(input, r, "\"") || begins(input, r, "'''") { return quoted(input, doc, ws, r, start, 9); }
    let dest = doc.bytes.len;
    var digits = 0;
    var padding = 0;
    var accumulator: u32 = 0;
    var decoded: u8[..192] = [];
    while r.pos < input.len && input[r.pos] != '}' {
        if !w::work(ws, 1, r.pos as u64) { return false; }
        let c = input[r.pos]; r.pos++;
        if white(c) { continue; }
        if c == '=' { padding++; if padding > 2 { return syntax(ws, r, "excess blob padding"); } continue; }
        let d = base64::value(c, false);
        if d == base64::INVALID || padding != 0 { return syntax(ws, r, "invalid Ion blob"); }
        accumulator = (accumulator << 6) | d; digits++;
        if digits % 4 != 1 {
            decoded.push((accumulator >> ((digits % 4) * 6 % 8)) as! u8);
            if decoded.len == 192 {
                if !string_part(doc, ws, r, dest, decoded, false) { return false; }
                decoded.resize(0, 0);
            }
        }
    }
    if !begins(input, r, "}}") || (digits % 4 + padding) % 4 != 0 { return syntax(ws, r, "invalid blob length or padding"); }
    if decoded.len != 0 && !string_part(doc, ws, r, dest, decoded, false) { return false; }
    r.pos += 2;
    return add(doc, ws, r, m::Token { kind: m::BYTES, flags: 10, a: dest as u64, b: (doc.bytes.len - dest) as u64 }, start);
}
fn keyword(word: const u8[:]) -> bool {
    word == "true" || word == "false" || word == "nan" || word == "null"
}
fn identifier(input: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, symbols: Parser&, r: Reader&, field: bool) -> bool {
    let start = r.pos;
    while r.pos < input.len && ident(input[r.pos]) {
        if !w::work(ws, 1, r.pos as u64) { return false; }
        r.pos++;
    }
    let word = input[start..r.pos];
    if keyword(word) {
        if field { return syntax(ws, r, "reserved Ion field name requires quoting"); }
        if word == "nan" {
            return n::admit_bytes(0, word.len as u64, ws, start as u64) &&
                add(doc, ws, r, m::Token { kind: m::F64, flags: 4, a: 0x7ff8000000000000 }, start);
        }
        if word != "null" { return add(doc, ws, r, m::Token { kind: m::BOOL, flags: 1, a: if word == "true" { 1 } else { 0 } }, start); }
        if !begins(input, r, ".") { return add(doc, ws, r, m::Token { m::NULL }, start); }
        r.pos++;
        let first = r.pos;
        while r.pos < input.len && ident(input[r.pos]) {
            if !w::work(ws, 1, r.pos as u64) { return false; } r.pos++;
        }
        for code in 14 {
            if input[first..r.pos] == type_name(code as u8) { return add(doc, ws, r, m::Token { kind: m::NULL, flags: code as u8 }, start); }
        }
        return syntax(ws, r, "invalid typed null");
    }
    if word.len > 1 && word[0] == '$' {
        var sid: u64 = 0;
        var overflow = false;
        var numeric = true;
        for c in word[1..] {
            if !w::work(ws, 1, start as u64) { return false; }
            if !ascii::is_digit(c) { numeric = false; break; }
            if sid > (0xFFFFFFFFFFFFFFFF - (c - '0') as u64) / 10 { overflow = true; }
            else { sid = sid * 10 + (c - '0'); }
        }
        if numeric {
            if overflow { return syntax(ws, r, "Ion symbol ID exceeds u64"); }
            return symbol(doc, ws, symbols, r, start, sid);
        }
    }
    return bytes_token(doc, ws, r, start, m::TEXT, 7, word);
}
fn field_name(input: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, symbols: Parser&, r: Reader&) -> bool {
    if r.pos == input.len { return short_input(ws, r); }
    let c = input[r.pos];
    if c == 39 || c == 34 { if !quoted(input, doc, ws, r, r.pos, 7) { return false; } }
    else if ident(c) && !ascii::is_digit(c) { if !identifier(input, doc, ws, symbols, r, true) { return false; } }
    else { return syntax(ws, r, "expected Ion struct field name"); }
    if !gap(input, ws, r) || !begins(input, r, ":") { return syntax(ws, r, "missing Ion field colon"); }
    r.pos++;
    return gap(input, ws, r);
}
fn numeric_stop(input: const u8[:], r: Reader&) -> bool {
    if r.pos == input.len { return true; }
    let c = input[r.pos];
    return white(c) || c == '{' || c == '}' || c == '[' || c == ']' || c == '(' || c == ')' ||
        c == ',' || c == 34 || c == 39 || comment(input, r);
}
fn numeric(input: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, r: Reader&) -> bool {
    let start = r.pos;
    while !numeric_stop(input, r) {
        if !w::work(ws, 1, r.pos as u64) { return false; }
        r.pos++;
    }
    let text = input[start..r.pos];
    if !n::admit_bytes(0, text.len as u64, ws, start as u64) { return false; }
    if text.len >= 5 && (text[4] == 'T' || text[4] == '-') && ascii::is_digit(text[0]) &&
       ascii::is_digit(text[1]) && ascii::is_digit(text[2]) && ascii::is_digit(text[3]) {
        var x = Timestamp {};
        if !time_text(text, x, ws, start as u64) { return w::fail(ws, e::Category.Syntax, start as u64, "invalid Ion timestamp"); }
        return bytes_token(doc, ws, r, start, m::EXTENSION, 6, text);
    }
    let saved = w::mark(ws);
    let ok = number_text(doc, ws, r, start, text);
    return w::restore(ws, saved) && ok;
}
fn text_atom(input: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, symbols: Parser&, r: Reader&, sexp: bool) -> bool {
    loop {
        let start = r.pos;
        if start == input.len { return short_input(ws, r); }
        let c = input[start];
        if c == '{' && begins(input, r, "{{") { return lob(input, doc, ws, r, start); }
        if c == '[' || c == '(' || c == '{' {
            let code: u8 = if c == '[' { 11 } else if c == '(' { 12 } else { 13 };
            r.pos++;
            let index = doc.tokens.len;
            return add(doc, ws, r, m::Token { kind: if code == 13 { m::MAP } else { m::SEQUENCE }, flags: code }, start) &&
                frame(ws, r, code, index as u32, 0);
        }
        if c == 34 || begins(input, r, "'''") { return quoted(input, doc, ws, r, start, 8); }
        if ascii::is_digit(c) || c == '-' && input.len - start > 1 && ascii::is_digit(input[start+1]) { return numeric(input, doc, ws, r); }
        if begins(input, r, "-inf") || begins(input, r, "+inf") {
            r.pos += 4;
            if numeric_stop(input, r) {
                if !n::admit_bytes(0, 4, ws, start as u64) { return false; }
                return add(doc, ws, r, m::Token { kind: m::F64, flags: 4, a: if c == '-' { 0xfff0000000000000 } else { 0x7ff0000000000000 } }, start);
            }
            // In (a+information) the sign is an operator, not part of a float.
            if !sexp { return syntax(ws, r, "invalid infinity suffix"); }
            r.pos = start;
        }
        if c == 39 { if !quoted(input, doc, ws, r, start, 7) { return false; } }
        else if ident(c) { if !identifier(input, doc, ws, symbols, r, false) { return false; } }
        else if sexp && op_char(c) {
            while r.pos < input.len && op_char(input[r.pos]) && !comment(input, r) {
                if !w::work(ws, 1, r.pos as u64) { return false; } r.pos++;
            }
            return bytes_token(doc, ws, r, start, m::TEXT, 7, input[start..r.pos]);
        } else { return syntax(ws, r, "expected Ion value"); }
        let token = doc.tokens[doc.tokens.len-1];
        if token.flags != 7 && token.flags != UNKNOWN && token.flags != IMPORTED { return true; }
        if token.kind == m::NULL { return true; }
        if !gap(input, ws, r) { return false; }
        if !begins(input, r, "::") { return true; }
        r.pos += 2;
        if !annotate(doc, ws, r, 0) || !gap(input, ws, r) { return false; }
    }
}
fn text_value(input: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, symbols: Parser&, r: Reader&) -> bool {
    loop {
        if !w::work(ws, 1, r.pos as u64) { return false; }
        var sexp = false;
        if ws.frames.len != 0 {
            let frame = ws.frames[ws.frames.len-1];
            let close = "])}"[frame.kind - 11];
            sexp = frame.kind == 12;
            if !gap(input, ws, r) { return false; }
            if r.pos == input.len { return short_input(ws, r); }
            if !sexp && frame.count > 0 && input[r.pos] != close {
                if input[r.pos] != ',' { return syntax(ws, r, "missing Ion container separator"); }
                r.pos++;
                if !gap(input, ws, r) { return false; }
                if r.pos == input.len { return short_input(ws, r); }
            }
            if input[r.pos] == close {
                r.pos++;
                if !close_frame(doc, ws, r) || !finish_tags(doc, ws, r) { return false; }
                if ws.frames.len == 0 { return true; }
                continue;
            }
            if !increment(ws, r) || frame.kind == 13 && !field_name(input, doc, ws, symbols, r) { return false; }
        }
        if !text_atom(input, doc, ws, symbols, r, sexp) || !finish_tags(doc, ws, r) { return false; }
        if ws.frames.len == 0 { return true; }
    }
}
