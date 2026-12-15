namespace goose_wire_xml;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace t = goose_wire_tape;

// https://www.w3.org/TR/2008/REC-xml-20081126/#sec-common-syn [2], [4], [4a].
fn xml_char(c: u32) -> bool {
    return c == 9 || c == 10 || c == 13 || (c >= 32 && c <= 0xD7FF) ||
        (c >= 0xE000 && c <= 0xFFFD) || (c >= 65536 && c <= 0x10FFFF);
}
fn initial(c: u32) -> bool {
    return c == '_' || (c >= 'A' && c <= 'Z') || (c >= 'a' && c <= 'z') ||
        (c >= 0xC0 && c <= 0xD6) || (c >= 0xD8 && c <= 0xF6) || (c >= 0xF8 && c <= 0x2FF) ||
        (c >= 0x370 && c <= 0x37D) || (c >= 0x37F && c <= 0x1FFF) || (c >= 0x200C && c <= 0x200D) ||
        (c >= 0x2070 && c <= 0x218F) || (c >= 0x2C00 && c <= 0x2FEF) || (c >= 0x3001 && c <= 0xD7FF) ||
        (c >= 0xF900 && c <= 0xFDCF) || (c >= 0xFDF0 && c <= 0xFFFD) || (c >= 65536 && c <= 0xEFFFF);
}
fn name_char(c: u32) -> bool {
    return initial(c) || c == '-' || c == '.' || (c >= '0' && c <= '9') || c == 0xB7 ||
        (c >= 0x300 && c <= 0x36F) || (c >= 0x203F && c <= 0x2040);
}
fn space(c: u8) -> bool { c == 9 || c == 10 || c == 13 || c == 32 }
fn insensitive(s: const u8[:], lower: const u8[:]) -> bool {
    if s.len != lower.len { return false; }
    for c, i in s { if (if c >= 'A' && c <= 'Z' { c + 32 } else { c }) != lower[i] { return false; } }
    return true;
}
fn same(a: const u8[:], b: const u8[:], x: Context) -> bool {
    if !w::key_work(x.ws, 1, x.start) || a.len != b.len { return false; }
    var i: i64 = 0;
    while i < a.len {
        let end = i + min(a.len - i, 128);
        if !w::key_work(x.ws, (end - i) as u64, x.start) || a[i..end] != b[i..end] { return false; }
        i = end;
    }
    return true;
}
struct Cursor { i: i64 = 0 }
fn peek(s: const u8[:], c: const Cursor&) -> u8 { return if c.i < s.len { s[c.i] } else { 0 }; }
fn eat(s: const u8[:], c: Cursor&, b: u8) -> bool {
    if c.i == s.len || s[c.i] != b { return false; }
    c.i++; return true;
}
fn take(s: const u8[:], c: Cursor&, word: const u8[:]) -> bool {
    if word.len > s.len - c.i || s[c.i..(c.i + word.len)] != word { return false; }
    c.i += word.len; return true;
}
fn advance(c: Cursor&, x: Context) -> bool {
    c.i++;
    return c.i % 128 != 0 || w::cancellation_probe(x.ws, 128, x.start);
}
fn spaces(s: const u8[:], c: Cursor&, x: Context) -> bool {
    let begin = c.i;
    while space(peek(s, c)) { if !advance(c, x) { return false; } }
    return c.i > begin;
}
struct Range { at: i64 = 0, end: i64 = 0 }
fn slice(s: const u8[:], r: Range) -> const u8[:] { s[r.at..r.end] }
fn ncname(s: const u8[:], c: Cursor&, x: Context, token: bool = false) -> bool {
    let start = c.i;
    var probe = c.i;
    while c.i < s.len {
        let cp, next, ok = goose_wire_unicode::scan_scalar(s, c.i);
        if !ok || !name_char(cp) && !(token && cp == ':') { break; }
        if c.i == start && !token && !initial(cp) { return false; }
        c.i = next;
        if c.i - probe >= 128 {
            if !w::cancellation_probe(x.ws, (c.i - probe) as u64, x.start) { return false; }
            probe = c.i;
        }
    }
    return c.i > start && w::admit_extent(x.ws, 0, (c.i - start) as u64, x.ws.limits.string_bytes, x.start, "XML name too long");
}
fn qname(s: const u8[:], c: Cursor&, x: Context) -> bool {
    return ncname(s, c, x) && (!eat(s, c, ':') || ncname(s, c, x));
}
fn quoted(s: const u8[:], c: Cursor&, x: Context) -> Range, bool {
    let quote = peek(s, c);
    if quote != '\'' && quote != '"' { return Range {}, false; }
    c.i++; let at = c.i;
    while c.i < s.len && peek(s, c) != quote { if !advance(c, x) { return Range {}, false; } }
    let end = c.i;
    return Range { at, end }, eat(s, c, quote);
}
fn equal_quoted(s: const u8[:], c: Cursor&, x: Context) -> Range, bool {
    spaces(s, c, x);
    if !eat(s, c, '=') { return Range {}, false; }
    spaces(s, c, x); return quoted(s, c, x);
}
fn comment(s: const u8[:], c: Cursor&, x: Context) -> bool {
    while c.i < s.len {
        if take(s, c, "--") { return eat(s, c, '>'); }
        if !advance(c, x) { return false; }
    }
    return false;
}
fn declaration(s: const u8[:], c: Cursor&, x: Context, p: Parser&, doc: Doc&) -> bool {
    if x.start != p.bom || doc.tokens.len != 1 || !spaces(s, c, x) || !take(s, c, "version") { return false; }
    let version, present = equal_quoted(s, c, x);
    if !present { return false; }
    let v = slice(s, version);
    if v.len < 3 || v[..2] != "1." { return false; }
    for digit, i in v[2..] {
        if digit < '0' || digit > '9' || (i % 128 == 0 && !w::work(x.ws, 1, x.start)) { return false; }
    }
    var encoding = Range {}; var standalone = Range {};
    var gap = spaces(s, c, x);
    if gap && take(s, c, "encoding") {
        let label, valid = equal_quoted(s, c, x);
        if !valid { return false; }
        encoding = label;
        let name = slice(s, label);
        if name.len == 0 || !(name[0] >= 'A' && name[0] <= 'Z' || name[0] >= 'a' && name[0] <= 'z') { return false; }
        for b, i in name {
            if b >= 128 || !name_char(b) || b == 0xB7 || (i % 128 == 0 && !w::work(x.ws, 1, x.start)) { return false; }
        }
        let utf8 = insensitive(name, "utf-8"); let utf16 = insensitive(name, "utf-16");
        if !utf8 && !utf16 { return w::fail(x.ws, goose_wire_error::Category.UnsupportedCapability, x.start, "XML encoding must be UTF-8 or BOM-marked UTF-16"); }
        if utf8 != (p.encoding == Encoding.UTF8) { return w::fail(x.ws, goose_wire_error::Category.InvalidText, x.start, "XML declaration and byte encoding disagree"); }
        gap = spaces(s, c, x);
    }
    if gap && take(s, c, "standalone") {
        let label, valid = equal_quoted(s, c, x);
        if !valid || (slice(s, label) != "yes" && slice(s, label) != "no") { return false; }
        standalone = label; spaces(s, c, x);
    }
    return take(s, c, "?>") && node(x, doc, DECLARATION, 3) && field(x, doc, v) && field(x, doc, slice(s, encoding)) && field(x, doc, slice(s, standalone));
}
fn instruction(s: const u8[:], c: Cursor&, x: Context, p: Parser&, doc: Doc&, dtd: bool) -> bool {
    let start = c.i;
    if !ncname(s, c, x) { return false; }
    let target = s[start..c.i];
    if insensitive(target, "xml") { return !dtd && target == "xml" && declaration(s, c, x, p, doc); }
    let gap = spaces(s, c, x); let at = c.i;
    while c.i < s.len {
        let end = c.i;
        if take(s, c, "?>") { return dtd || node(x, doc, PI, 2) && field(x, doc, target) && field(x, doc, s[at..end]); }
        if !gap || !advance(c, x) { return false; }
    }
    return false;
}
// References return either a scalar or a nonempty NCName. Numeric references
// are checked before multiplying, including arbitrarily many leading zeroes.
fn reference(s: const u8[:], c: Cursor&, x: Context, literal: bool = false) -> u32, Range, bool {
    if eat(s, c, '#') {
        let base: u32 = if eat(s, c, 'x') { 16 } else { 10 };
        let at = c.i; var value: u32 = 0;
        while c.i < s.len && peek(s, c) != ';' {
            let b = peek(s, c);
            let d: u32 = if b >= '0' && b <= '9' { b - '0' } else if b >= 'a' && b <= 'f' { b - 'a' + 10 }
                else if b >= 'A' && b <= 'F' { b - 'A' + 10 } else { 16 };
            if d >= base || value > (0x10FFFF - d) / base || !advance(c, x) { return 0, Range {}, false; }
            value = value * base + d;
        }
        return value, Range {}, c.i != at && eat(s, c, ';') && xml_char(value);
    }
    let at = c.i;
    if !ncname(s, c, x) || !eat(s, c, ';') { return 0, Range {}, false; }
    let name = s[at..(c.i - 1)];
    if !literal {
        if name == "lt" { return 60, Range {}, true; }
        if name == "gt" { return 62, Range {}, true; }
        if name == "amp" { return 38, Range {}, true; }
        if name == "quot" { return 34, Range {}, true; }
        if name == "apos" { return 39, Range {}, true; }
    }
    return 0, Range { at, c.i - 1 }, true;
}
fn piece(x: Context, p: Parser&, doc: Doc&, mode: Mode, s: const u8[:]) -> bool {
    if !w::work(x.ws, s.len as u64, x.start) { return false; }
    var c = Cursor {};
    var ok = false;
    if mode == Mode.Text {
        if x.ws.frames.len == 0 {
            if !spaces(s, c, x) || c.i != s.len { return syntax(x, "character data outside document element"); }
        } else {
            while c.i < s.len {
                if take(s, c, "]]>") { return syntax(x, "CDATA terminator in character data"); }
                if !advance(c, x) { return false; }
            }
        }
        return text(x, doc, s);
    } else if mode == Mode.Comment {
        c.i = 4; ok = comment(s, c, x) && leaf(x, doc, COMMENT, s[4..(s.len - 3)]);
    } else if mode == Mode.CDATA {
        return x.ws.frames.len != 0 && leaf(x, doc, CDATA, s[9..(s.len - 3)]) || syntax(x, "CDATA outside document element");
    } else if mode == Mode.PI {
        c.i = 2; ok = instruction(s, c, x, p, doc, false);
    } else if mode == Mode.Doctype {
        c.i = 9; ok = doctype(s, c, x, p, doc);
    } else if mode == Mode.Reference {
        if x.ws.frames.len == 0 { return syntax(x, "reference outside document element"); }
        c.i = 1;
        let cp, name, valid = reference(s, c, x);
        if valid && c.i == s.len {
            if cp != 0 { var bytes: u8[..4] = []; goose_wire_unicode::append_scalar(bytes, cp); return text(x, doc, bytes); }
            return content_entity(x, p, doc, slice(s, name));
        }
    } else if take(s, c, "</") { ok = close_element(s, c, x, doc); }
    else if eat(s, c, '<') { ok = open_element(s, c, x, p, doc); }
    if !ok || c.i != s.len { return syntax(x, "malformed XML markup or reference"); }
    return x.ws.error.category == goose_wire_error::Category.None;
}
