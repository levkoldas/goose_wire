namespace goose_wire_ini;
import std;
import binary;
import model;
import error;
import workspace;
import tape;
import name_index;
import unicode;
import integer;
import number;
import json_format;
import stream;

// INI is a family of syntaxes, not one standard. All profiles use UTF-8,
// LF/CRLF, exact case-sensitive names, horizontal space around separators,
// ;/# whole-line comments and an optional initial BOM. Global entries precede
// sections. Dots are literal. No interpolation, includes or DEFAULT inheritance.
//
// Strict: key=value; [section]; whitespace before an inline ; or # is
// required (so URLs and colors survive). Double quotes delimit JSON-escaped
// names and values. Bare backslashes are data. Only unquoted true, false,
// null and RFC 8259 numbers are typed; disable infer_types for strings only.
// Extended: also ':', doubled-apostrophe single quotes and multiline quoted
// values (line breaks normalize to LF, indentation stays). A final backslash
// in a double-quoted line joins without LF. Bare keys require allow_no_value.
// RawConfig: ConfigParser-style literal values including quotes, backslashes
// and inline comment markers; '=' or ':', more deeply indented nonempty lines
// continue a value with LF. Blank/comment lines end it. Always string-valued
// except optional valueless keys (null). Names are not case-folded.
// https://docs.python.org/3/library/configparser.html#supported-ini-file-structure
// https://github.com/benhoyt/inih/blob/master/ini.c
// https://www.rfc-editor.org/rfc/rfc8259#section-7
// Preserve retains duplicate entries and repeated sections as ordered MAP
// pairs, never silently merging distinct sections or shadowing earlier data.
enum Dialect { Strict, Extended, RawConfig }
enum Duplicates { Reject, Preserve }
struct Options {
    dialect: Dialect = Dialect.Strict,
    duplicates: Duplicates = Duplicates.Reject,
    infer_types: bool = true,
    allow_no_value: bool = false,
    allow_bom: bool = true,
    emit_bom: bool = false,
    crlf: bool = false
}
fn profile(options: Options) -> u64 {
    var id: u64 = if options.dialect == Dialect.Strict { 1 } else if options.dialect == Dialect.Extended { 2 } else { 3 };
    if options.duplicates == Duplicates.Preserve { id |= 4; }
    if options.infer_types { id |= 8; }
    if options.allow_no_value { id |= 16; }
    if options.allow_bom { id |= 32; }
    if options.emit_bom { id |= 64; }
    if options.crlf { id |= 128; }
    return id;
}
enum Status { NeedInput, ValueComplete, Error }
struct FeedResult { consumed: u64, status: Status }
root struct Parser {
    options: Options = Options {},
    workspace_id: u64 = 0,
    generation: u64 = 0,
    owner_id: u64 = 0,
    epoch: u64 = 0,
    name_profile: goose_wire_model::DynamicNameProfile = goose_wire_model::DynamicNameProfile.HostSecret,
    name_binding: u64 = 0,
    limits: goose_wire_model::Limits = goose_wire_model::Limits {},
    saved: goose_wire_workspace::Mark = goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 },
    offset: u64 = 0,
    section: u32 = 0,
    key: u32 = 0,
    active: bool = false,
    indent: i64 = -1,
    quote: u8 = 0,
    start: u64 = 0,
    text_start: u64 = 0,
    done: bool = false
}
fn syntax(ws: goose_wire_workspace::DecodeWorkspace&, offset: u64, message: const u8[:]) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, offset, message);
}
fn unsupported(ws: goose_wire_workspace::DecodeWorkspace&, message: const u8[:]) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, message);
}
fn space(c: u8) -> bool { c == ' ' || c == '\t' }
fn comment(c: u8) -> bool { c == ';' || c == '#' }
fn bom(text: const u8[:]) -> bool { text.len >= 3 && text[..3] == "\xEF\xBB\xBF" }
fn quoted(c: u8, options: Options) -> bool {
    return options.dialect != Dialect.RawConfig && (c == '"' || (options.dialect == Dialect.Extended && c == 39));
}
fn separator(c: u8, options: Options) -> bool { c == '=' || (c == ':' && options.dialect != Dialect.Strict) }
fn typed(options: Options) -> bool { options.infer_types && options.dialect != Dialect.RawConfig }
fn eol(options: Options) -> const u8[:] { return if options.crlf { "\r\n" } else { "\n" }; }
fn admit_text(ws: goose_wire_workspace::DecodeWorkspace&, current: u64, count: u64, offset: u64) -> bool {
    return goose_wire_workspace::admit_extent(ws, current, count, ws.limits.string_bytes, offset, "INI string budget exceeded");
}
fn admit_map(ws: goose_wire_workspace::DecodeWorkspace&, depth: u32, members: u64, offset: u64) -> bool {
    if !goose_wire_workspace::admit_depth(ws, 0, depth, offset) ||
       !goose_wire_workspace::admit_extent(ws, 0, members, ws.limits.members, offset, "INI member budget exceeded") { return false; }
    ws.accounting.max_depth = max(ws.accounting.max_depth, depth);
    return true;
}
fn map_kind(kind: u8) -> bool { kind == goose_wire_model::MAP || kind == goose_wire_model::STRUCT }
// Check one scope at a time. The keyed index / deterministic sort is released
// before the next section; even an adversarial file needs no global key table.
fn check_map(doc: goose_wire_tape::DocumentOwner&, index: u32, ws: goose_wire_workspace::DecodeWorkspace&,
             options: Options, reading: bool) -> bool {
    let token = doc.tokens[index];
    if !map_kind(token.kind) { return unsupported(ws, "INI requires a text-keyed map or struct"); }
    let count = token.c;
    let unique = count > 1 && options.duplicates == Duplicates.Reject &&
        !(doc.format == goose_wire_model::Format.INI && doc.validation_flags & goose_wire_tape::VALID_DUPLICATE_KEYS != 0);
    if reading && !unique { return true; }
    let saved = goose_wire_workspace::mark(ws);
    if unique && !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, count * 4, 0) { return false; }
    var at = index + 1;
    var ok = true;
    for i in count {
        if !goose_wire_workspace::key_work(ws, 1, 0) { ok = false; break; }
        let key = doc.tokens[at];
        if key.kind != goose_wire_model::TEXT { ok = unsupported(ws, "INI keys must be text"); break; }
        if !admit_text(ws, 0, key.b, 0) { ok = false; break; }
        if unique { ws.indices.push(at); }
        at = doc.tokens[key.next].next;
    }
    if ok && unique {
        ok = goose_wire_name_index::check(doc, ws, saved.indices, ws.indices.len, 0);
        if !ok && reading && ws.error.category == goose_wire_error::Category.DuplicateField && ws.error.has_token {
            ws.error.offset = doc.spans[ws.error.token].start;
        }
    }
    return goose_wire_workspace::restore(ws, saved) && ok;
}
fn start_parser(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
                options: Options, storage: goose_wire_tape::Storage) -> bool {
    if p.active && (p.workspace_id != ws.identity || p.generation == ws.generation) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "cancel active INI parsing before reuse");
    }
    let ready = ws.state == goose_wire_model::State.Ready;
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.INI, ws.limits, profile(options)) {
        if ready { goose_wire_tape::reset(doc, ws); }
        return false;
    }
    if !goose_wire_tape::begin(doc, ws, goose_wire_model::Domain.Wire, ws.options_id, storage) { return false; }
    p.options = options;
    p.workspace_id = ws.identity;
    p.generation = ws.generation;
    p.owner_id = doc.identity;
    p.epoch = doc.epoch;
    p.limits = ws.limits;
    p.saved = goose_wire_workspace::mark(ws);
    p.name_profile = ws.name_profile;
    p.name_binding = ws.name_binding;
    p.offset = 0;
    p.section = 0;
    p.key = 0;
    p.indent = -1;
    p.quote = 0;
    p.done = false;
    p.active = admit_map(ws, 1, 0, 0) && goose_wire_tape::append_span(doc, ws, goose_wire_model::Token { goose_wire_model::MAP }, 0, 0);
    return p.active;
}
fn begin(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
         options: Options = Options {}) -> bool {
    return start_parser(p, doc, ws, options, goose_wire_tape::Storage.Result);
}
fn member(doc: goose_wire_tape::DocumentOwner&, index: u32, ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> bool {
    if !goose_wire_workspace::admit_extent(ws, doc.tokens[index].c, 1, ws.limits.members, offset, "INI member budget exceeded") { return false; }
    doc.tokens[index].c++;
    return true;
}
fn close_map(doc: goose_wire_tape::DocumentOwner&, index: u32, ws: goose_wire_workspace::DecodeWorkspace&, end: u64) -> bool {
    doc.tokens[index].next = doc.tokens.len as u32;
    return goose_wire_tape::close_span(doc, ws, index, end);
}
fn scalar(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
          kind: u8, a: u64, b: u64, start: u64, end: u64) -> bool {
    if !goose_wire_tape::admit_token_count(doc.tokens.len as u64, 1, ws, start) { return false; }
    return goose_wire_tape::append_span(doc, ws, goose_wire_model::Token {
        kind: kind, next: (doc.tokens.len + 1) as u32, a: a, b: b }, start, end);
}
// A failed lexical match is ordinary text, not a failed numeric conversion.
// Never speculate by clearing a workspace error (limits/cancellation are fatal).
fn classify(text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, base: u64) -> u8 {
    if text == "true" || text == "false" { return goose_wire_model::BOOL; }
    if text == "null" { return goose_wire_model::NULL; }
    if text.len == 0 || (!ascii::is_digit(text[0]) && text[0] != '-') { return goose_wire_model::TEXT; }
    if !goose_wire_workspace::work(ws, text.len as u64, base) { return 0; }
    var i = if text[0] == '-' { 1 } else { 0 };
    if i == text.len || !ascii::is_digit(text[i]) { return goose_wire_model::TEXT; }
    if text[i] == '0' { i++; }
    else {
        while i < text.len && ascii::is_digit(text[i]) {
            i++;
            if i % 128 == 0 && !goose_wire_workspace::cancellation_probe(ws, 128, base + i as u64) { return 0; }
        }
    }
    if i < text.len && text[i] == '.' {
        i++;
        let start = i;
        while i < text.len && ascii::is_digit(text[i]) {
            i++;
            if i % 128 == 0 && !goose_wire_workspace::cancellation_probe(ws, 128, base + i as u64) { return 0; }
        }
        if start == i { return goose_wire_model::TEXT; }
    }
    if i < text.len && (text[i] == 'e' || text[i] == 'E') {
        i++;
        if i < text.len && (text[i] == '+' || text[i] == '-') { i++; }
        let start = i;
        while i < text.len && ascii::is_digit(text[i]) {
            i++;
            if i % 128 == 0 && !goose_wire_workspace::cancellation_probe(ws, 128, base + i as u64) { return 0; }
        }
        if start == i { return goose_wire_model::TEXT; }
    }
    return if i == text.len { goose_wire_model::DECIMAL } else { goose_wire_model::TEXT };
}
fn bare(data: const u8[:], start: u64, infer: bool, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let kind = if infer { classify(data, ws, start) } else { goose_wire_model::TEXT };
    if kind == 0 { return false; }
    let count = data.len as u64;
    if kind == goose_wire_model::BOOL || kind == goose_wire_model::NULL {
        return scalar(doc, ws, kind, if data == "true" { 1 } else { 0 }, 0, start, start + count);
    }
    let text = kind == goose_wire_model::TEXT;
    if text && !admit_text(ws, 0, count, start) { return false; }
    if !text && !goose_wire_number::admit_bytes(0, count, ws, start) { return false; }
    let pos = doc.bytes.len as u64;
    return goose_wire_tape::append_bytes(doc, ws, data, start, text) && scalar(doc, ws, kind, pos, count, start, start + count);
}
fn fragment(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, pos: u64,
            data: const u8[:], offset: u64) -> bool {
    return admit_text(ws, doc.bytes.len as u64 - pos, data.len as u64, offset) &&
        goose_wire_tape::append_bytes(doc, ws, data, offset, true);
}
// All lexical walks below are prepaid by parse_line; probe during long runs.
fn probe(ws: goose_wire_workspace::DecodeWorkspace&, at: i64, base: u64) -> bool {
    return at % 128 != 0 || goose_wire_workspace::cancellation_probe(ws, 128, base + at as u64);
}
fn skip(line: const u8[:], at: i64, base: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> i64 {
    var i = at;
    while i < line.len && space(line[i]) {
        i++;
        if !probe(ws, i, base) { return line.len; }
    }
    return i;
}
fn trim(line: const u8[:], at: i64, end: i64, base: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> i64 {
    var i = end;
    while i > at && space(line[i - 1]) {
        i--;
        if !probe(ws, i, base) { return at; }
    }
    return i;
}
fn suffix(line: const u8[:], at: i64, base: u64, options: Options, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let i = skip(line, at, base, ws);
    if ws.error.category != goose_wire_error::Category.None { return false; }
    return i == line.len || (i != at && options.dialect != Dialect.RawConfig && comment(line[i])) ||
        syntax(ws, base + i as u64, "unexpected trailing characters");
}
fn quoted_part(p: Parser&, line: const u8[:], at: i64, base: u64, name: bool,
               doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> i64, bool {
    var i = at;
    let multi = !name && p.options.dialect == Dialect.Extended;
    while i < line.len {
        let start = i;
        while i < line.len && line[i] != p.quote && (p.quote != '"' || line[i] != '\\') {
            i++;
            if !probe(ws, i, base) { return i, false; }
        }
        if start < i && !fragment(doc, ws, p.text_start, line[start..i], base + start as u64) { return i, false; }
        if i == line.len { break; }
        if line[i] == p.quote {
            if p.quote == 39 && i + 1 < line.len && line[i + 1] == 39 {
                if !fragment(doc, ws, p.text_start, "'", base + i as u64) { return i, false; }
                i += 2;
                continue;
            }
            p.quote = 0;
            i++;
            let count = doc.bytes.len as u64 - p.text_start;
            if name && count == 0 { return i, syntax(ws, p.start, "empty INI name"); }
            return i, scalar(doc, ws, goose_wire_model::TEXT, p.text_start, count, p.start, base + i as u64);
        }
        if multi && i + 1 == line.len { return line.len, true; }
        var decoded: u8[..32] = [];
        let used = goose_wire_json::escape_run(line[i..i + min(64, line.len - i)], decoded);
        if used == 0 { return i, syntax(ws, base + i as u64, "invalid INI string escape"); }
        if !fragment(doc, ws, p.text_start, decoded, base + i as u64) { return i, false; }
        i += used;
    }
    if multi { return i, fragment(doc, ws, p.text_start, "\n", base + i as u64); }
    return i, goose_wire_workspace::fail(ws, goose_wire_error::Category.UnexpectedEnd, base + i as u64, "unterminated quoted INI string");
}
fn open_quote(p: Parser&, line: const u8[:], at: i64, base: u64, name: bool,
              doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> i64, bool {
    p.start = base + at as u64;
    p.text_start = doc.bytes.len as u64;
    p.quote = line[at];
    return quoted_part(p, line, at + 1, base, name, doc, ws);
}
fn parse_name(p: Parser&, line: const u8[:], at: i64, base: u64, section: bool,
              doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> i64, bool {
    if at < line.len && quoted(line[at], p.options) {
        let end, ok = open_quote(p, line, at, base, true, doc, ws);
        if !ok { return end, false; }
        let i = skip(line, end, base, ws);
        return i, ws.error.category == goose_wire_error::Category.None;
    }
    var i = at;
    while i < line.len && !(if section { line[i] == ']' } else { separator(line[i], p.options) }) {
        if !section && p.options.dialect != Dialect.RawConfig && i > at && space(line[i - 1]) && comment(line[i]) { break; }
        i++;
        if !probe(ws, i, base) { return i, false; }
    }
    let end = trim(line, at, i, base, ws);
    if end == at { return i, syntax(ws, base + at as u64, "empty INI name"); }
    return i, bare(line[at..end], base + at as u64, false, doc, ws);
}
fn parse_line(p: Parser&, line: const u8[:], base: u64, doc: goose_wire_tape::DocumentOwner&,
              ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if p.quote == 0 { p.key = 0; }
    if !goose_wire_unicode::validate_text(line, ws, base) ||
       !goose_wire_workspace::work(ws, line.len as u64 * 2, base) { return false; }
    for c, j in line {
        if c < 32 && c != '\t' { return syntax(ws, base + j as u64, "invalid control byte in INI line"); }
        if !probe(ws, j + 1, base) { return false; }
    }
    if p.quote != 0 {
        let end, ok = quoted_part(p, line, 0, base, false, doc, ws);
        return ok && (p.quote != 0 || suffix(line, end, base, p.options, ws));
    }
    var first = 0;
    if base == 0 && bom(line) {
        if !p.options.allow_bom || bom(line[3..]) { return syntax(ws, 0, "unexpected INI byte order mark"); }
        first = 3;
    }
    let at = skip(line, first, base, ws);
    if ws.error.category != goose_wire_error::Category.None { return false; }
    if at == line.len || comment(line[at]) { p.indent = -1; return true; }
    let raw = p.options.dialect == Dialect.RawConfig;
    if raw && p.indent >= 0 && at - first > p.indent {
        let prev = (doc.tokens.len - 1) as u32;
        let value = doc.tokens[prev];
        if value.kind != goose_wire_model::TEXT { return syntax(ws, base + at as u64, "cannot continue a valueless key"); }
        let end = trim(line, at, line.len, base, ws);
        if !fragment(doc, ws, value.a, "\n", base) || !fragment(doc, ws, value.a, line[at..end], base + at as u64) { return false; }
        doc.tokens[prev].b = doc.bytes.len as u64 - value.a;
        return goose_wire_tape::close_span(doc, ws, prev, base + end as u64);
    }
    if line[at] == '[' {
        p.indent = -1;
        if p.section != 0 && !close_map(doc, p.section, ws, base) { return false; }
        p.section = 0;
        if !admit_map(ws, 2, 0, base + at as u64) || !member(doc, 0, ws, base + at as u64) { return false; }
        let start = skip(line, at + 1, base, ws);
        let end, ok = parse_name(p, line, start, base, true, doc, ws);
        if !ok { return false; }
        if end == line.len || line[end] != ']' { return syntax(ws, base + end as u64, "expected ']' after section name"); }
        if !suffix(line, end + 1, base, p.options, ws) { return false; }
        p.section = doc.tokens.len as u32;
        return goose_wire_tape::append_span(doc, ws, goose_wire_model::Token { goose_wire_model::MAP }, base + at as u64, base + end as u64 + 1);
    }
    if !member(doc, p.section, ws, base + at as u64) { return false; }
    let delim, named = parse_name(p, line, at, base, false, doc, ws);
    if !named { return false; }
    p.key = (doc.tokens.len - 1) as u32;
    if raw { p.indent = at - first; }
    if delim == line.len || !separator(line[delim], p.options) {
        let pos = doc.spans[doc.spans.len - 1].end;
        if p.options.allow_no_value && suffix(line, (pos - base) as i64, base, p.options, ws) {
            return scalar(doc, ws, goose_wire_model::NULL, 0, 0, pos, pos);
        }
        return syntax(ws, base + delim as u64, "missing INI key/value separator");
    }
    let start = skip(line, delim + 1, base, ws);
    if start < line.len && quoted(line[start], p.options) {
        let end, ok = open_quote(p, line, start, base, false, doc, ws);
        return ok && (p.quote != 0 || suffix(line, end, base, p.options, ws));
    }
    var end = line.len;
    if !raw {
        for j in start..line.len {
            if comment(line[j]) && space(line[j - 1]) { end = j; break; }
            if !probe(ws, j + 1, base) { return false; }
        }
    }
    end = trim(line, start, end, base, ws);
    // For an empty value followed by an inline comment keep the separating
    // whitespace outside its zero-width span (needed by lossless editing).
    let pos = if end == start && start < line.len { delim + 1 } else { start };
    return bare(line[pos..if end == start { pos } else { end }], base + pos as u64, typed(p.options), doc, ws);
}

// Bounded SWAR memchr: no unaligned pointer casts or lookahead outside a
// feed. Completed lines borrow the caller chunk; only a split physical line
// occupies the workspace spool. See https://github.com/BurntSushi/memchr/blob/master/src/arch/all/memchr.rs
fn newline(input: const u8[:], start: i64, base: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> i64 {
    var i = start;
    while i < input.len {
        let end = i + min(256, input.len - i);
        let mark = i;
        while end - i >= 8 && !goose_wire_unicode::zero_byte(binary::u64le(input, i) ^ 0x0A0A0A0A0A0A0A0A) { i += 8; }
        while i < end && input[i] != '\n' { i++; }
        if !goose_wire_workspace::cancellation_probe(ws, (i - mark) as u64, base + i as u64) { return -1; }
        if i < end { break; }
    }
    return i;
}
fn spool(data: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> bool {
    if !goose_wire_workspace::admit_native_bytes(ws, ws.bytes.len as u64, data.len as u64, offset) ||
       !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.ByteSpool, data.len as u64, offset) ||
       !goose_wire_workspace::work(ws, data.len as u64, offset) { return false; }
    var at = 0;
    while at < data.len {
        let end = at + min(256, data.len - at);
        ws.bytes.append(data[at..end]);
        if !goose_wire_workspace::cancellation_probe(ws, (end - at) as u64, offset + at as u64) { return false; }
        at = end;
    }
    return true;
}
fn physical(p: Parser&, data: const u8[:], terminated: bool, base: u64, doc: goose_wire_tape::DocumentOwner&,
            ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let end = if terminated && data.len != 0 && data[data.len - 1] == '\r' { data.len - 1 } else { data.len };
    return parse_line(p, data[..end], base, doc, ws);
}
fn consume(p: Parser&, input: const u8[:], final: bool, doc: goose_wire_tape::DocumentOwner&,
           ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let base = p.offset;
    if !goose_wire_workspace::admit_input(ws, input.len as u64, base) ||
       !goose_wire_workspace::work(ws, input.len as u64, base) { return false; }
    var at = 0;
    while at < input.len || (final && ws.bytes.len > p.saved.bytes) {
        let end = newline(input, at, base, ws);
        if end < 0 { return false; }
        let terminated = end != input.len;
        let split = ws.bytes.len != p.saved.bytes;
        let start = p.offset - (ws.bytes.len - p.saved.bytes) as u64;
        if split || (!terminated && !final) {
            if !spool(input[at..end], ws, p.offset) { return false; }
        }
        p.offset = base + end as u64;
        if !terminated && !final { break; }
        if terminated { p.offset++; }
        if split {
            if !physical(p, ws.bytes[p.saved.bytes..], terminated, start, doc, ws) ||
               !goose_wire_workspace::release_component_scratch(ws, goose_wire_model::MemoryComponent.ByteSpool,
                   (ws.bytes.len - p.saved.bytes) as u64, start) { return false; }
            ws.bytes.resize(p.saved.bytes, 0);
        } else if !physical(p, input[at..end], terminated, start, doc, ws) { return false; }
        if !terminated { break; }
        at = end + 1;
    }
    if !final { ws.state = goose_wire_model::State.Suspended; return true; }
    if p.quote != 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnexpectedEnd, p.offset, "unterminated multiline INI string"); }
    if p.section != 0 && !close_map(doc, p.section, ws, p.offset) { return false; }
    if !close_map(doc, 0, ws, p.offset) { return false; }
    let sections = p.section != 0;
    p.section = 0;
    p.key = 0;
    if p.options.duplicates == Duplicates.Reject {
        if !check_map(doc, 0, ws, p.options, true) { return false; }
        if sections {
            var i: u32 = 1;
            while i < doc.tokens[0].next {
                if !goose_wire_workspace::work(ws, 1, doc.spans[i].start) { return false; }
                let value = doc.tokens[i + 1];
                if value.kind == goose_wire_model::MAP {
                    p.section = i + 1;
                    if !check_map(doc, p.section, ws, p.options, true) { return false; }
                }
                i = value.next;
            }
            p.section = 0;
        }
        doc.validation_flags |= goose_wire_tape::VALID_DUPLICATE_KEYS;
    }
    if !goose_wire_tape::finalize(doc, ws) { return false; }
    doc.validation_flags |= goose_wire_tape::VALID_SYNTAX;
    p.epoch = doc.epoch;
    p.active = false;
    p.done = true;
    ws.state = goose_wire_model::State.Complete;
    return true;
}
fn bound(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return p.workspace_id == ws.identity && p.generation == ws.generation && p.owner_id == doc.identity && p.epoch == doc.epoch;
}
fn error_field(doc: goose_wire_tape::DocumentOwner&, index: u32, ws: goose_wire_workspace::DecodeWorkspace&) {
    var field = goose_wire_error::Segment { goose_wire_error::SegmentKind.Field };
    goose_wire_error::set_excerpt(field, data(doc, doc.tokens[index]));
    ws.error.path.push(field);
}
fn abort_parse(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) {
    if ws.error.path.len == 0 {
        if p.section != 0 && p.section < doc.tokens.len { error_field(doc, p.section - 1, ws); }
        if ws.error.has_token && ws.error.category == goose_wire_error::Category.DuplicateField {
            error_field(doc, ws.error.token, ws);
        } else if p.key != 0 { error_field(doc, p.key, ws); }
    }
    p.active = false;
    goose_wire_tape::reset(doc, ws);
    goose_wire_workspace::restore(ws, p.saved);
}
fn cancel(p: Parser&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !p.active || !bound(p, doc, ws) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "cancel requires the active INI parser");
    }
    goose_wire_workspace::fail(ws, goose_wire_error::Category.Cancelled, p.offset, "INI parsing cancelled");
    abort_parse(p, doc, ws);
    return false;
}
fn feed(p: Parser&, input: const u8[:], final: bool, doc: goose_wire_tape::DocumentOwner&,
        ws: goose_wire_workspace::DecodeWorkspace&) -> FeedResult {
    if !bound(p, doc, ws) ||
       profile(p.options) != ws.options_id || p.limits != ws.limits || p.name_profile != ws.name_profile || p.name_binding != ws.name_binding {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "stale INI continuation");
        if p.active && bound(p, doc, ws) { abort_parse(p, doc, ws); }
        return FeedResult { 0, Status.Error };
    }
    if p.done && input.len == 0 && doc.published && ws.state == goose_wire_model::State.Complete {
        return FeedResult { 0, Status.ValueComplete };
    }
    if !p.active || (ws.state != goose_wire_model::State.Active && ws.state != goose_wire_model::State.Suspended) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, p.offset, "INI parser is not active");
        if p.active { abort_parse(p, doc, ws); }
        return FeedResult { 0, Status.Error };
    }
    ws.state = goose_wire_model::State.Active;
    let start = p.offset;
    if !consume(p, input, final, doc, ws) {
        abort_parse(p, doc, ws);
        return FeedResult { p.offset - start, Status.Error };
    }
    return FeedResult { p.offset - start, if final { Status.ValueComplete } else { Status.NeedInput } };
}
fn parse_document(input: const u8[:], doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
                  options: Options = Options {}) -> bool {
    var p = Parser {};
    if !begin(p, doc, ws, options) { return false; }
    let result = feed(p, input, true, doc, ws);
    return result.status == Status.ValueComplete;
}

// The contiguous writer appends directly to the caller's transaction. The
// sink writer uses the same traversal, spooling only one logical record.
fn allocate_output(out: u8[>..<]&, count: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::admit_native_bytes(ws, out.len as u64, count, 0) ||
       !goose_wire_workspace::admit_output(ws, count, 0) { return false; }
    if ws.output_is_scratch {
        return goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.ByteSpool, count, 0);
    }
    return goose_wire_workspace::reserve_result(ws, count, 0);
}
fn emit(out: u8[>..<]&, text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !allocate_output(out, text.len as u64, ws) { return false; }
    var at = 0;
    while at < text.len {
        let end = at + min(256, text.len - at);
        out.append(text[at..end]);
        if !goose_wire_workspace::cancellation_probe(ws, (end - at) as u64, 0) { return false; }
        at = end;
    }
    return true;
}
fn emit_quote(out: u8[>..<]&, text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let count, fits = goose_wire_unicode::json_string_size_checked(text, ws);
    return fits && allocate_output(out, count, ws) && goose_wire_unicode::append_json_string_cancellable(out, text, ws);
}
fn emit_name(out: u8[>..<]&, text: const u8[:], section: bool, ws: goose_wire_workspace::DecodeWorkspace&,
             options: Options) -> bool {
    if text.len == 0 { return unsupported(ws, "INI names cannot be empty"); }
    if !admit_text(ws, 0, text.len as u64, 0) || !goose_wire_unicode::validate_text(text, ws) ||
       !goose_wire_workspace::key_work(ws, text.len as u64, 0) { return false; }
    let raw = options.dialect == Dialect.RawConfig;
    var escape = space(text[0]) || space(text[text.len - 1]) || quoted(text[0], options) ||
        (!section && (comment(text[0]) || text[0] == '[' || (!raw && bom(text))));
    for c, i in text {
        if !probe(ws, i + 1, 0) { return false; }
        if (c < 32 && c != '\t') || (section && c == ']') ||
           (!section && (separator(c, options) || (!raw && i > 0 && comment(c) && space(text[i - 1])))) {
            escape = true;
            break;
        }
    }
    // RawConfig has no quoted names. Keep a literal leading U+FEFF
    // separate from the optional file signature without indenting the key.
    if raw && !section && bom(text) && ws.accounting.output_bytes == (if options.emit_bom { 3 } else { 0 }) &&
       !emit(out, eol(options), ws) { return false; }
    if !escape { return emit(out, text, ws); }
    if raw { return unsupported(ws, "name is not representable in RawConfig"); }
    return emit_quote(out, text, ws);
}
fn raw_text(out: u8[>..<]&, text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, options: Options,
            indent: const u8[:]) -> bool {
    var i = 0;
    var start = 0;
    loop {
        if i == text.len || text[i] == '\n' {
            if (i > start && (space(text[start]) || space(text[i - 1]))) ||
               (start != 0 && (i == start || comment(text[start]))) {
                return unsupported(ws, "RawConfig would discard value whitespace or continuation");
            }
            if !emit(out, text[start..i], ws) { return false; }
            if i == text.len { return true; }
            if !emit(out, eol(options), ws) || !emit(out, indent, ws) || !emit(out, "\t", ws) { return false; }
            start = i + 1;
        } else if text[i] < 32 && text[i] != '\t' {
            return unsupported(ws, "control byte cannot be represented in RawConfig");
        }
        i++;
        if !probe(ws, i, 0) { return false; }
    }
}
fn emit_text(out: u8[>..<]&, text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, options: Options,
             indent: const u8[:] = "", force_quote: bool = false) -> bool {
    if !admit_text(ws, 0, text.len as u64, 0) || !goose_wire_unicode::validate_text(text, ws) ||
       !goose_wire_workspace::work(ws, text.len as u64, 0) { return false; }
    if options.dialect == Dialect.RawConfig { return raw_text(out, text, ws, options, indent); }
    var escape = force_quote || (text.len > 0 && (quoted(text[0], options) || space(text[0]) ||
        space(text[text.len - 1]) || comment(text[0])));
    if !escape && typed(options) {
        let kind = classify(text, ws, 0);
        if kind == 0 { return false; }
        escape = kind != goose_wire_model::TEXT;
    }
    if !escape {
        for c, i in text {
            if !probe(ws, i + 1, 0) { return false; }
            if c < 32 || (comment(c) && i > 0 && space(text[i - 1])) { escape = true; break; }
        }
    }
    return if escape { emit_quote(out, text, ws) } else { emit(out, text, ws) };
}
fn data(doc: goose_wire_tape::DocumentOwner&, token: goose_wire_model::Token) -> const u8[:] {
    return doc.bytes[(token.a as i64)..((token.a + token.b) as i64)];
}
fn null_kind(kind: u8) -> bool {
    kind == goose_wire_model::NULL || kind == goose_wire_model::NONE || kind == goose_wire_model::UNIT || kind == goose_wire_model::UNIT_STRUCT
}
fn emit_atom(out: u8[>..<]&, text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, options: Options) -> bool {
    // Without inference the reader stores even booleans and numbers as TEXT.
    return (typed(options) || admit_text(ws, 0, text.len as u64, 0)) && emit(out, text, ws);
}
fn emit_scalar(out: u8[>..<]&, doc: goose_wire_tape::DocumentOwner&, index: u32,
               ws: goose_wire_workspace::DecodeWorkspace&, options: Options) -> bool {
    let token = doc.tokens[index];
    let kind = token.kind;
    if kind == goose_wire_model::TEXT { return emit_text(out, data(doc, token), ws, options); }
    if kind == goose_wire_model::CHAR {
        var text: u8[..4] = [];
        if !goose_wire_unicode::append_scalar(text, token.a as u32) { return unsupported(ws, "invalid INI character"); }
        return emit_text(out, text, ws, options);
    }
    if null_kind(kind) {
        if !typed(options) { return unsupported(ws, "null requires type inference or valueless keys"); }
        return emit(out, "null", ws);
    }
    if kind == goose_wire_model::BOOL { return emit_atom(out, if token.a != 0 { "true" } else { "false" }, ws, options); }
    if kind == goose_wire_model::DECIMAL {
        return goose_wire_number::admit_bytes(0, token.b, ws, 0) && emit_atom(out, data(doc, token), ws, options);
    }
    var text: u8[..64] = [];
    var finite = true;
    if kind >= goose_wire_model::I8 && kind <= goose_wire_model::I128 {
        goose_wire_integer::append_decimal(text, goose_wire_integer::Int128 { token.a, token.b });
    } else if kind >= goose_wire_model::U8 && kind <= goose_wire_model::U128 {
        goose_wire_integer::append_decimal(text, goose_wire_integer::UInt128 { token.a, token.b });
    } else if kind == goose_wire_model::F64 {
        finite = goose_wire_number::append_f64(text, binary::f64_of_bits(token.a));
    } else if kind == goose_wire_model::F32 {
        finite = goose_wire_number::append_f32(text, binary::f32_of_bits(token.a as u32));
    } else if kind == goose_wire_model::F16 {
        finite = goose_wire_number::append_f32(text, goose_wire_number::widen_half(token.a as u16));
    } else { return unsupported(ws, "INI supports only scalar entries and one level of sections"); }
    if !finite { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "INI requires finite floats"); }
    return goose_wire_number::admit_bytes(0, text.len as u64, ws, 0) && emit_atom(out, text, ws, options);
}
fn unwrap(doc: goose_wire_tape::DocumentOwner&, index: u32, depth: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> u32, bool {
    var i = index;
    while doc.tokens[i].kind == goose_wire_model::SOME || doc.tokens[i].kind == goose_wire_model::NEWTYPE {
        if !goose_wire_workspace::work(ws, 1, 0) ||
           !goose_wire_workspace::admit_depth(ws, depth, (i - index) as u64 + 1, 0) { return i, false; }
        i++;
        ws.accounting.max_depth = max(ws.accounting.max_depth, depth + (i - index));
    }
    return i, true;
}
struct Rows {
    options: Options = Options {},
    root: u32 = 0,
    cursor: u32 = 0,
    section_end: u32 = 0,
    section_depth: u32 = 0,
    sections: bool = false,
    done: bool = false
}
fn prepare(rows: Rows&, root: goose_wire_tape::ValueRef, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
           options: Options) -> bool {
    let token, ok = goose_wire_tape::read(root, ws);
    if !ok || !admit_map(ws, 1, token.c, 0) || !check_map(root.owner, root.index, ws, options, false) { return false; }
    rows = Rows { options: options, root: root.index, cursor: root.index + 1 };
    if options.emit_bom {
        if !options.allow_bom { return unsupported(ws, "cannot emit a disabled INI BOM"); }
        return emit(out, "\xEF\xBB\xBF", ws);
    }
    return true;
}
// INI has no way to return to global scope. Partition the root stably in
// two linear passes without sorting or allocating an array of members.
fn row(rows: Rows&, doc: goose_wire_tape::DocumentOwner&, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let end = doc.tokens[rows.root].next;
    let options = rows.options;
    loop {
        if rows.cursor == end {
            if rows.sections { rows.done = true; return true; }
            rows.sections = true;
            rows.cursor = rows.root + 1;
            continue;
        }
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        let nested = rows.cursor < rows.section_end;
        let key = doc.tokens[rows.cursor];
        let index, ok = unwrap(doc, key.next, if nested { rows.section_depth } else { 1 }, ws);
        if !ok { return false; }
        let token = doc.tokens[index];
        rows.cursor = token.next;
        if map_kind(token.kind) {
            if !rows.sections { continue; }
            if nested { return unsupported(ws, "nested INI sections are not representable"); }
            let wrappers = index - key.next;
            if !goose_wire_workspace::admit_depth(ws, 1, wrappers as u64 + 1, 0) { return false; }
            rows.section_depth = 2 + wrappers;
            if !admit_map(ws, rows.section_depth, token.c, 0) || !check_map(doc, index, ws, options, false) { return false; }
            rows.section_end = token.next;
            rows.cursor = index + 1;
            return emit(out, "[", ws) && emit_name(out, data(doc, key), true, ws, options) &&
                emit(out, "]", ws) && emit(out, eol(options), ws);
        }
        if rows.sections && !nested { continue; }
        if !emit_name(out, data(doc, key), false, ws, options) { return false; }
        if !null_kind(token.kind) || !options.allow_no_value {
            if !emit(out, "=", ws) || !emit_scalar(out, doc, index, ws, options) { return false; }
        }
        return emit(out, eol(options), ws);
    }
}
fn commit_output(out: u8[>..<]&, start: i64, before: u64, ws: goose_wire_workspace::DecodeWorkspace&, ok: bool) -> bool {
    if !ok {
        out.resize(start, 0);
        if !goose_wire_workspace::release_result(ws, ws.accounting.result_bytes - before, 0) { return false; }
        return false;
    }
    ws.state = goose_wire_model::State.Complete;
    return true;
}
fn write_value(root: goose_wire_tape::ValueRef, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
               options: Options = Options {}) -> bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.INI, ws.limits, profile(options)) { return false; }
    let start = out.len;
    let before = ws.accounting.result_bytes;
    var rows = Rows {};
    var ok = prepare(rows, root, out, ws, options);
    while ok && !rows.done { ok = row(rows, root.owner, out, ws); }
    return commit_output(out, start, before, ws, ok);
}

root struct Writer {
    progress: goose_wire_stream::DrainState = goose_wire_stream::DrainState {},
    rows: Rows = Rows {},
    owner_id: u64 = 0,
    epoch: u64 = 0,
    pending: u8[>..<] = [],
    saved: goose_wire_workspace::Mark = goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 }
}
fn discard(writer: Writer&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    writer.pending.resize(0, 0);
    writer.progress.position = 0;
    writer.progress.length = 0;
    return goose_wire_workspace::restore(ws, writer.saved);
}
fn begin_write(writer: Writer&, root: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&,
               options: Options = Options {}) -> bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.INI, ws.limits, profile(options)) { return false; }
    if !goose_wire_stream::reset(writer.progress, ws) || !goose_wire_stream::bind(writer.progress, ws) { return false; }
    writer.saved = goose_wire_workspace::mark(ws);
    writer.owner_id = root.owner.identity;
    writer.epoch = root.epoch;
    ws.output_is_scratch = true;
    let ok = prepare(writer.rows, root, writer.pending, ws, options);
    ws.output_is_scratch = false;
    if !ok { writer.progress.state = ws.state; discard(writer, ws); }
    return ok;
}
fn drain<S, F>(writer: Writer&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
               sink: goose_wire_stream::SinkLease<S>&) -> goose_wire_stream::DrainStatus {
    if writer.progress.workspace_id != ws.identity || writer.progress.workspace_generation != ws.generation ||
       writer.owner_id != doc.identity || writer.epoch != doc.epoch || !doc.published ||
       profile(writer.rows.options) != ws.options_id || !goose_wire_stream::matches(writer.progress, ws, sink) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, writer.progress.bytes_written, "stale INI output continuation");
        if !ws.output_polling && writer.progress.workspace_id == ws.identity && writer.progress.workspace_generation == ws.generation {
            writer.progress.state = ws.state;
            discard(writer, ws);
        }
        return goose_wire_stream::DrainStatus.Error;
    }
    loop {
        if writer.pending.len == 0 && !writer.rows.done {
            ws.output_is_scratch = true;
            let ok = row(writer.rows, doc, writer.pending, ws);
            ws.output_is_scratch = false;
            if !ok { writer.progress.state = ws.state; discard(writer, ws); return goose_wire_stream::DrainStatus.Error; }
        }
        let status = goose_wire_stream::poll(writer.progress, writer.pending[..], writer.rows.done, ws, sink, F);
        if status == goose_wire_stream::DrainStatus.NeedOutput { return status; }
        if !discard(writer, ws) { return goose_wire_stream::DrainStatus.Error; }
        if status == goose_wire_stream::DrainStatus.Error || writer.rows.done { return status; }
        if writer.epoch != doc.epoch || !doc.published {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, writer.progress.bytes_written, "INI owner changed during sink poll");
            writer.progress.state = ws.state;
            return goose_wire_stream::DrainStatus.Error;
        }
    }
}
fn cancel(writer: Writer&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if ws.output_polling {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, writer.progress.bytes_written, "cannot cancel INI output inside a sink callback");
    }
    goose_wire_stream::cancel(writer.progress, ws);
    if writer.progress.workspace_id == ws.identity && writer.progress.workspace_generation == ws.generation { discard(writer, ws); }
    return false;
}
