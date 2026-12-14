namespace goose_wire_derive_source_map;
import std;
import .input;
import goose_wire.tape;

// Markers are standalone generated comments, never fragments of a source line.
fn marker(out: u8[>..]&, record: u32) {
    if out.len != 0 && out[out.len - 1] != '\n' { out.push('\n'); }
    format(out, "// goose_wire-source:", record, "\n");
}
fn clear(out: u8[>..]&) {
    if out.len != 0 && out[out.len - 1] != '\n' { out.push('\n'); }
    out.append("// goose_wire-source:end\n");
}

// input.literal emits Goose-only \x escapes, so it cannot quote JSON here.
// Keep this byte quote independent of manifest to avoid an import cycle.
fn quote(out: u8[>..]&, value: const u8[:]) {
    let digits = "0123456789abcdef";
    out.push('"');
    for c in value {
        if c == '"' { out.append("\\\""); }
        else if c == '\\' { out.append("\\\\"); }
        else if c < 32 { out.append("\\u00"); out.push(digits[c >> 4]); out.push(digits[c & 15]); }
        else { out.push(c); }
    }
    out.push('"');
}

struct LexicalState {
    block_depth: u32 = 0,
    quote: u8 = 0,
    raw: bool = false,
    escaped: bool = false
}
// Only lexical state is needed: names, expressions and types are not parsed.
// Raw multiline strings and nested block comments can contain column-0 text
// identical to a marker; those bytes must never change the active origin.
fn scan(line: const u8[:], state: LexicalState&) {
    var at: i64 = 0;
    while at < line.len {
        let c = line[at];
        let pair = at + 1 < line.len;
        let triple = at + 2 < line.len && c == '"' && line[at + 1] == '"' && line[at + 2] == '"';
        if state.raw {
            if triple { state.raw = false; at += 3; } else { at++; }
        } else if state.quote != 0 {
            if state.escaped { state.escaped = false; }
            else if c == '\\' { state.escaped = true; }
            else if c == state.quote { state.quote = 0; }
            at++;
        } else if state.block_depth != 0 {
            if pair && c == '/' && line[at + 1] == '*' { state.block_depth++; at += 2; }
            else if pair && c == '*' && line[at + 1] == '/' { state.block_depth--; at += 2; }
            else { at++; }
        } else if pair && c == '/' && line[at + 1] == '/' {
            return;
        } else if pair && c == '/' && line[at + 1] == '*' {
            state.block_depth = 1; at += 2;
        } else if triple {
            state.raw = true; at += 3;
        } else if c == '"' || c == '\'' {
            state.quote = c; at++;
        } else { at++; }
    }
    // A backslash before a physical newline consumes that newline, not the
    // first byte on the next line. Ordinary generated literals use escapes.
    state.escaped = false;
}
fn directive(line: const u8[:]) -> u32, bool {
    // The selected compiler formatter indents standalone body comments.
    var start: i64 = 0;
    while start < line.len && (line[start] == ' ' || line[start] == '\t') { start++; }
    let prefix = "// goose_wire-source:";
    if line.len - start < prefix.len || line[start..start + prefix.len] != prefix { return 0, false; }
    let value = line[start + prefix.len..];
    if value == "end" { return goose_wire_derive_input::ABSENT, true; }
    if value.len == 0 { return 0, false; }
    var record: u32 = 0;
    for c in value {
        if c < '0' || c > '9' { return 0, false; }
        let digit = (c - '0') as u32;
        if record > (0xFFFFFFFF as u32 - digit) / 10 { return 0, false; }
        record = record * 10 + digit;
    }
    return record, true;
}
fn native_record(meta: goose_wire_tape::DocumentOwner&, record: u32) -> u32 {
    if record == goose_wire_derive_input::ABSENT || record as i64 >= meta.tokens.len { return goose_wire_derive_input::ABSENT; }
    let source = goose_wire_derive_input::member(meta, record, "source");
    let line, line_ok = goose_wire_derive_input::integer(meta, source, "line");
    let column, column_ok = goose_wire_derive_input::integer(meta, source, "column");
    if goose_wire_derive_input::string(meta, source, "file").len == 0 || !line_ok || !column_ok || line <= 0 || column <= 0 {
        return goose_wire_derive_input::ABSENT;
    }
    return record;
}
fn range(out: u8[>..]&, meta: goose_wire_tape::DocumentOwner&, record: u32, start: i64, end: i64, first: bool&) {
    if !first { out.push(','); } first = false;
    format(out, "{\"generated_start\":", start, ",\"generated_end\":", end, ",\"origin\":");
    if record == goose_wire_derive_input::ABSENT { out.append("\"generated-runtime\"}"); return; }
    let source = goose_wire_derive_input::member(meta, record, "source");
    format(out, "\"native\",\"record\":", record, ",\"source\":{\"file\":");
    quote(out, goose_wire_derive_input::string(meta, source, "file"));
    let line, line_ok = goose_wire_derive_input::integer(meta, source, "line");
    let column, column_ok = goose_wire_derive_input::integer(meta, source, "column");
    assert(line_ok && column_ok);
    format(out, ",\"line\":", line, ",\"column\":", column, "}}");
}

// Inclusive, one-based physical lines. Marker lines themselves are runtime
// scaffolding; a marker selects subsequent lines until the next marker/clear.
// There is no synthetic empty line after a terminal newline. Every actual
// line, including an unterminated final line, belongs to exactly one range.
fn manifest(out: u8[>..]&, generated: const u8[:], meta: goose_wire_tape::DocumentOwner&) {
    out.push('[');
    var state = LexicalState {};
    var active = goose_wire_derive_input::ABSENT;
    var previous = goose_wire_derive_input::ABSENT;
    var start: i64 = 1;
    var number: i64 = 1;
    var at: i64 = 0;
    var first = true;
    while at < generated.len {
        var end = at;
        while end < generated.len && generated[end] != '\n' { end++; }
        let content_end = if end > at && generated[end - 1] == '\r' { end - 1 } else { end };
        let line = generated[at..content_end];
        var record = active;
        var marked = false;
        if state.block_depth == 0 && state.quote == 0 && !state.raw {
            let selected, valid = directive(line);
            if valid {
                active = native_record(meta, selected);
                record = goose_wire_derive_input::ABSENT;
                marked = true;
            }
        }
        if !marked { scan(line, state); }
        if number != 1 && record != previous {
            range(out, meta, previous, start, number - 1, first);
            start = number;
        }
        previous = record;
        number++;
        at = if end < generated.len { end + 1 } else { end };
    }
    if number != 1 { range(out, meta, previous, start, number - 1, first); }
    out.push(']');
}
