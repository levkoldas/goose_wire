// https://yaml.org/spec/1.2.2/#65-line-folding, §§7.3 and 8.1.
namespace goose_wire_yaml;
import std;
import yaml_lex;
import model;
import unicode;
import workspace;
import error;

fn escape(p: Parser&, s: const u8[:], start: i64) -> bool {
    let c = peek(p, s);
    if c == 0 { return syntax(p, "missing escape code"); }
    p.pos++;
    if c == 'x' || c == 'u' || c == 'U' {
        var v: u32 = 0;
        let n = if c == 'x' { 2 } else if c == 'u' { 4 } else { 8 };
        for i in n {
            let digit = hex_digit(peek(p, s));
            if digit == 255 { return syntax(p, "invalid hexadecimal escape"); }
            v = (v << 4) | digit;
            p.pos++;
        }
        if c == 'u' && v >= 0xD800 && v <= 0xDBFF {
            if s.len - p.pos < 6 || s[p.pos] != '\\' || s[p.pos+1] != 'u' { return syntax(p, "missing low surrogate"); }
            p.pos += 2;
            var low: u32 = 0;
            for i in 4 {
                let digit = hex_digit(peek(p, s));
                if digit == 255 { return syntax(p, "invalid low surrogate escape"); }
                low = (low << 4) | digit;
                p.pos++;
            }
            if low < 0xDC00 || low > 0xDFFF { return syntax(p, "invalid low surrogate"); }
            v = 0x10000 + ((v - 0xD800) << 10) + (low - 0xDC00);
        }
        var b: u8[..4] = [];
        if !goose_wire_unicode::append_scalar(b, v) { return syntax(p, "invalid Unicode escape"); }
        return store(p, start, b);
    }
    if c == 'N' { return store(p, start, "\xC2\x85"); }
    if c == '_' { return store(p, start, "\xC2\xA0"); }
    if c == 'L' { return store(p, start, "\xE2\x80\xA8"); }
    if c == 'P' { return store(p, start, "\xE2\x80\xA9"); }
    if c == ' ' || c == '\t' || c == '/' || c == '"' || c == '\\' { return put(p, start, c); }
    let codes: u8[9] = [0, 7, 8, 9, 10, 11, 12, 13, 27];
    for letter, i in "0abtnvfre" { if c == letter { return put(p, start, codes[i]); } }
    return syntax(p, "unknown double-quoted escape");
}
fn breaks(p: Parser&, start: i64, n: i64, fold: bool) -> bool {
    if fold && n == 1 { return put(p, start, ' '); }
    var remaining = if fold { n - 1 } else { n };
    while remaining > 0 {
        if !put(p, start, '\n') { return false; }
        remaining--;
    }
    return true;
}
fn skip_lines(p: Parser&, s: const u8[:]) -> i64 {
    var n = 0;
    while eol(peek(p, s)) {
        if !check(p) { return -1; }
        newline(p, s);
        if !spaces(p, s) { return -1; }
        n++;
    }
    return n;
}
fn quoted(p: Parser&, s: const u8[:], start: i64, minimum: i64) -> bool {
    let quote = peek(p, s);
    p.pos++;
    loop {
        if !check(p) { return false; }
        let from = p.pos;
        var last = from;
        while p.pos < s.len && peek(p, s) != quote && !eol(peek(p, s)) && !(quote == '"' && peek(p, s) == '\\') {
            if !check(p) { return false; }
            if !space(peek(p, s)) { last = p.pos + 1; }
            p.pos++;
        }
        if p.pos == s.len { return goose_wire_workspace::fail(p.ws, goose_wire_error::Category.UnexpectedEnd, p.pos as u64, "unterminated quoted scalar"); }
        let stop = if eol(peek(p, s)) { last } else { p.pos };
        if stop > from && !store(p, start, s[from..stop]) { return false; }
        if peek(p, s) == quote {
            p.pos++;
            if quote == '"' || peek(p, s) != quote { return true; }
            p.pos++;
            if !put(p, start, quote) { return false; }
            continue;
        }
        let escaped = peek(p, s) == '\\';
        if escaped {
            p.pos++;
            if !eol(peek(p, s)) { if !escape(p, s, start) { return false; } continue; }
        }
        let n = skip_lines(p, s);
        if n < 0 { return false; }
        // §5.2 permits a literal U+FEFF in a quoted scalar, including
        // immediately after a folded or escaped line break.
        if p.pos == s.len || marker(p, s, '-') || marker(p, s, '.') { return syntax(p, "document boundary in quoted scalar"); }
        if !indent(p, s, minimum) { return false; }
        if escaped { if !breaks(p, start, n - 1, false) { return false; } }
        else if !breaks(p, start, n, true) { return false; }
    }
}
fn colon(p: Parser&, s: const u8[:], flow: bool) -> bool {
    if peek(p, s) != ':' { return false; }
    let c = at(p, s, p.pos + 1);
    return boundary(c) || flow && flow_sign(c);
}
fn plain_start(p: Parser&, s: const u8[:], flow: bool) -> bool {
    let c = peek(p, s);
    if c == '-' || c == ':' || c == '?' {
        let next = at(p, s, p.pos + 1);
        return !boundary(next) && !(flow && flow_sign(next));
    }
    for x in ",[]{}#&*!|>'\"%@`" { if c == x { return false; } }
    return !boundary(c);
}
fn plain(p: Parser&, s: const u8[:], start: i64, minimum: i64, flow: bool, key: bool) -> bool {
    if !plain_start(p, s, flow) { return syntax(p, "invalid plain scalar indicator"); }
    loop {
        let from = p.pos;
        var last = from;
        while p.pos < s.len && !eol(peek(p, s)) && !(flow && flow_sign(peek(p, s))) && !colon(p, s, flow) {
            if !check(p) { return false; }
            if peek(p, s) == '#' && last < p.pos { break; }
            if !space(peek(p, s)) { last = p.pos + 1; }
            p.pos++;
        }
        if last == from { return syntax(p, "empty plain scalar line"); }
        if !store(p, start, s[from..last]) { return false; }
        if key || !eol(peek(p, s)) { p.pos = last; return true; }
        let line = p.line;
        let n = skip_lines(p, s);
        if n < 0 { return false; }
        if finished(p, s) || p.pos - p.line < minimum || peek(p, s) == '#' || colon(p, s, flow) || flow && flow_sign(peek(p, s)) {
            p.pos = last; p.line = line;
            return true;
        }
        if !indent(p, s, minimum) || !breaks(p, start, n, true) { return false; }
    }
}
// Hold only the count of pending newlines: strip/clip never materialize a
// potentially large run of trailing empty lines. A more-indented line on
// either side of a run suppresses folding.
fn block_text(p: Parser&, s: const u8[:], start: i64, parent: i64) -> bool {
    let folded = peek(p, s) == '>';
    p.pos++;
    var chomp: u8 = 0;
    var width = -1;
    for i in 2 {
        let c = peek(p, s);
        if (c == '+' || c == '-') && chomp == 0 { chomp = c; p.pos++; }
        else if c >= '1' && c <= '9' && width < 0 { width = max(parent, 0) + (c - '1') + 1; p.pos++; }
        else { break; }
    }
    if !spaces(p, s) || !comment(p, s) { return false; }
    if p.pos == s.len { return true; }
    if !eol(peek(p, s)) { return syntax(p, "invalid block scalar header"); }
    newline(p, s);
    var pending = 0;
    var leading = 0;
    var content = false;
    var more = false;
    while !finished(p, s) {
        if !check(p) { return false; }
        while peek(p, s) == ' ' { if !check(p) { return false; } p.pos++; }
        let spaces = p.pos - p.line;
        let empty = eol(peek(p, s)) || p.pos == s.len;
        // A dedented sibling ends an all-empty scalar. It cannot determine
        // the scalar's indentation or constrain the preceding empty lines.
        if width < 0 && !empty && spaces > parent {
            width = spaces;
            if leading > width { return syntax(p, "over-indented leading empty line"); }
        }
        if empty && (width < 0 || spaces <= width) {
            leading = max(leading, spaces);
            pending++;
            if p.pos == s.len { break; }
            newline(p, s); continue;
        }
        if spaces < width || spaces <= parent {
            if peek(p, s) == '\t' { return syntax(p, "tab in block scalar indentation"); }
            p.pos = p.line;
            break;
        }
        let from = p.line + width;
        let current_more = space(s[from]);
        if !breaks(p, start, pending, folded && content && !more && !current_more) { return false; }
        while p.pos < s.len && !eol(peek(p, s)) { if !check(p) { return false; } p.pos++; }
        if !store(p, start, s[from..p.pos]) { return false; }
        content = true; more = current_more;
        // A final indentation-only line counts as an empty line even when
        // its extra indentation is content (YAML test suite JEF9, L24T).
        pending = if empty { 1 } else { 0 };
        if p.pos < s.len { newline(p, s); pending = 1; }
    }
    if chomp == '+' { return breaks(p, start, pending, false); }
    return chomp == '-' || !content || pending == 0 || put(p, start, '\n');
}
