// YAML 1.2.2 §§5.7, 7, 8. Emit an unambiguous representation even for
// implicit keys longer than 1024 characters or keys that are collections.
namespace goose_wire_yaml;
import std;
import binary;
import base64;
import model;
import error;
import tape;
import workspace;
import unicode;
import number;
import integer;
import name_index;
import json_format;
import yaml_lex;
import yaml_input;
import yaml_project;
import yaml_resolve;

struct Writer {
    out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, options: Options,
    verify_keys: bool = false
}
fn emit(w: Writer&, text: const u8[:]) -> bool {
    return goose_wire_workspace::reserve_result(w.ws, text.len as u64, w.ws.accounting.output_bytes) &&
        goose_wire_json::emit(w.out, text, w.ws);
}
fn emit_byte(w: Writer&, c: u8) -> bool {
    let b: u8[1] = [c];
    return emit(w, b);
}
fn invalid_output(w: Writer&, message: const u8[:]) -> bool {
    return goose_wire_workspace::fail(w.ws, goose_wire_error::Category.UnsupportedCapability, w.ws.accounting.output_bytes, message);
}
fn line(w: Writer&, column: i64) -> bool {
    if (w.out.len == 0 || w.out[w.out.len-1] != '\n') && !emit(w, "\n") { return false; }
    var left = column;
    while left > 0 {
        let count = min(32, left);
        if !emit(w, "                                "[..count]) { return false; }
        left -= count;
    }
    return true;
}
fn escape_required(cp: u32) -> bool {
    !printable(cp) || cp == 0x85 || cp == 0x2028 || cp == 0x2029 || cp == 0xFEFF || cp == 13
}
fn quoted_output(w: Writer&, text: const u8[:], single: bool) -> bool {
    let quote: u8 = if single { '\'' } else { '"' };
    if !emit_byte(w, quote) { return false; }
    var i = 0;
    var start = 0;
    while i < text.len {
        let cp, next, valid = goose_wire_unicode::scan_scalar(text, i);
        if !valid { return goose_wire_workspace::fail(w.ws, goose_wire_error::Category.InvalidText, i as u64, "invalid YAML string"); }
        if !goose_wire_workspace::work(w.ws, 1, i as u64) { return false; }
        if cp == quote || !single && (cp == '\\' || cp < 32 || escape_required(cp)) {
            if !emit(w, text[start..i]) { return false; }
            if single { if !emit(w, "''") { return false; } }
            else if cp == '"' { if !emit(w, "\\\"") { return false; } }
            else if cp == '\\' { if !emit(w, "\\\\") { return false; } }
            else if cp == 10 { if !emit(w, "\\n") { return false; } }
            else if cp == 9 { if !emit(w, "\\t") { return false; } }
            else if cp == 13 { if !emit(w, "\\r") { return false; } }
            else {
                let digits = "0123456789ABCDEF";
                let buf: u8[6] = ['\\', 'u', digits[(cp>>12)&15], digits[(cp>>8)&15], digits[(cp>>4)&15], digits[cp&15]];
                if !emit(w, buf) { return false; }
            }
            start = next;
        }
        i = next;
    }
    return emit(w, text[start..]) && emit_byte(w, quote);
}
fn multiline(w: Writer&, text: const u8[:], column: i64, folded: bool) -> bool {
    if folded { if !emit(w, ">2") { return false; } }
    else if !emit(w, "|2") { return false; }
    if text.len != 0 && text[text.len-1] == '\n' { if !emit(w, "+\n") { return false; } }
    else if !emit(w, "-\n") { return false; }
    var start = 0;
    var previous = false;
    while start < text.len {
        var end = start;
        while end < text.len && text[end] != '\n' {
            if !goose_wire_workspace::work(w.ws, 1, end as u64) { return false; }
            end++;
        }
        if end > start {
            let normal = !space(text[start]);
            if folded && normal && previous && !emit(w, "\n") { return false; }
            if !line(w, column) || !emit(w, text[start..end]) { return false; }
            previous = normal;
        }
        if !emit(w, "\n") { return false; }
        if end == text.len { break; }
        start = end + 1;
    }
    return true;
}
fn write_string(w: Writer&, text: const u8[:], column: i64, flow: bool, key: bool) -> bool {
    if !goose_wire_workspace::admit_extent(w.ws, 0, text.len as u64, w.ws.limits.string_bytes, 0, "YAML string too long") { return false; }
    let style = w.options.strings;
    if style == StringStyle.Double { return quoted_output(w, text, false); }
    var plain_ok = text.len > 0 && word(text[0]) && text[0] != '-' && !space(text[text.len-1]) && w.options.schema != Schema.JSON;
    var i = 0;
    let multiline_ok = !flow && !key && (style == StringStyle.Literal || style == StringStyle.Folded);
    var spaces_only_tail = false;
    while i < text.len {
        if !goose_wire_workspace::work(w.ws, 1, i as u64) { return false; }
        let cp, next, ok = goose_wire_unicode::scan_scalar(text, i);
        if !ok || escape_required(cp) || cp == '\n' && !multiline_ok { return quoted_output(w, text, false); }
        // A final line of spaces can be mistaken for trailing indentation
        // during chomping, even with an explicit block indentation width.
        if multiline_ok && cp != '\n' {
            spaces_only_tail = cp == ' ' && (spaces_only_tail || i == 0 || text[i-1] == '\n');
        }
        if cp == ':' || cp == '#' || cp < 32 || flow && flow_sign(text[i]) { plain_ok = false; }
        i = next;
    }
    if multiline_ok && !spaces_only_tail { return multiline(w, text, max(column, 2), style == StringStyle.Folded); }
    if style == StringStyle.Plain && plain_ok && infer_type(text, false, w.ws, 0) == Type.String { return emit(w, text); }
    return quoted_output(w, text, style == StringStyle.Single);
}
fn write_binary(w: Writer&, text: const u8[:]) -> bool {
    if !goose_wire_workspace::admit_extent(w.ws, 0, ((text.len as u64 + 2) / 3) * 4, w.ws.limits.string_bytes, 0, "YAML base64 exceeds string budget") || !emit(w, "!!binary \"") { return false; }
    var i = 0;
    while i < text.len {
        let end = i + min(192, text.len - i);
        let amount = ((end-i+2)/3) as u64 * 4;
        if !goose_wire_workspace::admit_native_bytes(w.ws, w.out.len as u64, amount, 0) ||
           !goose_wire_workspace::reserve_result(w.ws, amount, 0) || !goose_wire_workspace::admit_output(w.ws, amount, 0) { return false; }
        while i < end {
            let n = min(3, end-i);
            let b: u8 = if n >= 2 { text[i+1] } else { 0 };
            let c: u8 = if n >= 3 { text[i+2] } else { 0 };
            w.out.push(base64::symbol(text[i] >> 2));
            w.out.push(base64::symbol((text[i] & 3) << 4 | b >> 4));
            w.out.push(if n >= 2 { base64::symbol((b & 15) << 2 | c >> 6) } else { '=' });
            w.out.push(if n >= 3 { base64::symbol(c & 63) } else { '=' });
            i += n;
        }
        if !goose_wire_workspace::cancellation_probe(w.ws, amount, 0) { return false; }
    }
    return emit(w, "\"");
}
fn write_tag(w: Writer&, value: goose_wire_tape::ValueRef, token: goose_wire_model::Token) -> bool {
    if value.owner.format != goose_wire_model::Format.YAML || token.a > value.owner.bytes.len as u64 ||
       token.b == 0 || token.b > value.owner.bytes.len as u64 - token.a { return invalid_output(w, "expected YAML tag URI"); }
    if !goose_wire_workspace::admit_extent(w.ws, 0, token.b, w.ws.limits.string_bytes, w.ws.accounting.output_bytes, "YAML tag too long") { return false; }
    let tag = value.owner.bytes[(token.a as i64)..((token.a + token.b) as i64)];
    if !goose_wire_unicode::validate_text(tag, w.ws) || !emit(w, "!<") { return false; }
    let hex = "0123456789ABCDEF";
    for c in tag {
        if uri_char(c) && c != '%' {
            if !emit_byte(w, c) { return false; }
        } else {
            let escape: u8[3] = ['%', hex[c >> 4], hex[c & 15]];
            if !emit(w, escape) { return false; }
        }
    }
    return emit(w, "> ");
}
// Also understood by readers that require both a decimal point and a
// signed exponent. Do not round arbitrary-precision YAML/JSON decimals.
fn finite(w: Writer&, text: const u8[:]) -> bool {
    var dot = false;
    var e = text.len;
    for c, i in text {
        if !goose_wire_workspace::work(w.ws, 1, 0) { return false; }
        if c == '.' { dot = true; }
        if c == 'e' || c == 'E' { e = i; break; }
    }
    if w.options.schema == Schema.Failsafe {
        if dot || e < text.len { if !emit(w, "!!float ") { return false; } }
        else if !emit(w, "!!int ") { return false; }
    }
    if e == text.len { return goose_wire_number::admit_bytes(0, text.len as u64, w.ws, 0) && emit(w, text); }
    let exp = text[e+1..];
    if !dot && exp == "0" {
        return goose_wire_number::admit_bytes(0, e as u64 + 2, w.ws, 0) && emit(w, text[..e]) && emit(w, ".0");
    }
    let sign = exp[0] == '-' || exp[0] == '+';
    let extra: u64 = (if dot { 0 } else { 2 }) + (if sign { 0 } else { 1 });
    if !goose_wire_number::admit_bytes(text.len as u64, extra, w.ws, 0) || !emit(w, text[..e]) { return false; }
    if !dot && !emit(w, ".0") { return false; }
    return emit(w, "e") && (sign || emit(w, "+")) && emit(w, exp);
}
fn write_number(w: Writer&, value: goose_wire_tape::ValueRef, t: goose_wire_model::Token) -> bool {
    let failsafe = w.options.schema == Schema.Failsafe;
    if t.kind >= goose_wire_model::I8 && t.kind <= goose_wire_model::U128 {
        if failsafe && !emit(w, "!!int ") { return false; }
        var digits: u8[..40] = [];
        if t.kind <= goose_wire_model::I128 { goose_wire_integer::append_decimal(digits, goose_wire_integer::Int128 { t.a, t.b }); }
        else { goose_wire_integer::append_decimal(digits, goose_wire_integer::UInt128 { t.a, t.b }); }
        return goose_wire_number::admit_bytes(0, digits.len as u64, w.ws, 0) && emit(w, digits);
    }
    if t.kind == goose_wire_model::DECIMAL {
        let text, valid = goose_wire_tape::bytes(value, w.ws);
        return valid && finite(w, text);
    }
    var buf: u8[..48] = [];
    var negative = false;
    var nan = false;
    if t.kind == goose_wire_model::F64 {
        let number = binary::f64_of_bits(t.a);
        negative = t.a >> 63 != 0; nan = number != number;
        goose_wire_number::append_f64(buf, number);
    } else {
        let number = if t.kind == goose_wire_model::F16 { goose_wire_number::widen_half(t.a as u16) } else { binary::f32_of_bits(t.a as u32) };
        negative = number < 0.0; nan = number != number;
        goose_wire_number::append_f32(buf, number);
    }
    if buf.len != 0 { return finite(w, buf); }
    if !goose_wire_number::admit_bytes(0, if negative && !nan { 5 } else { 4 }, w.ws, 0) { return false; }
    if w.options.schema != Schema.Core && !emit(w, "!!float ") { return false; }
    if nan { return emit(w, ".nan"); }
    if negative { return emit(w, "-.inf"); }
    return emit(w, ".inf");
}
fn check_output_keys(w: Writer&, value: goose_wire_tape::ValueRef, t: goose_wire_model::Token) -> bool {
    if t.c < 2 { return true; }
    let saved = goose_wire_workspace::mark(w.ws);
    if !goose_wire_workspace::reserve_component(w.ws, goose_wire_model::MemoryComponent.DuplicateIndexes, t.c * 4, 0) { return false; }
    var child = value.index + 1;
    for i in t.c as i64 {
        if !goose_wire_workspace::key_work(w.ws, 1, 0) { return false; }
        if value.owner.tokens[child].kind != goose_wire_model::TEXT {
            // Distinct source model keys can project to the same YAML key
            // (e.g. Char and Text). Validate such projections in YAML space.
            w.verify_keys = true;
            return goose_wire_workspace::restore(w.ws, saved);
        }
        w.ws.indices.push(child);
        child = value.owner.tokens[value.owner.tokens[child].next].next;
    }
    let unique = goose_wire_name_index::check(value.owner, w.ws, saved.indices, w.ws.indices.len, 0);
    return goose_wire_workspace::restore(w.ws, saved) && unique;
}
recursive fn emit_node(w: Writer&, value: goose_wire_tape::ValueRef, depth: u64, column: i64, flow: bool, key: bool) -> bool {
    let t, valid = goose_wire_tape::read(value, w.ws);
    if !valid || !goose_wire_workspace::work(w.ws, 1, 0) { return false; }
    let k = t.kind;
    if k == goose_wire_model::TEXT || k == goose_wire_model::BYTES {
        let text, found = goose_wire_tape::bytes(value, w.ws);
        if !found { return false; }
        if k == goose_wire_model::BYTES { return write_binary(w, text); }
        return write_string(w, text, column, flow, key);
    }
    if k == goose_wire_model::CHAR {
        var b: u8[..4] = [];
        return goose_wire_unicode::append_scalar(b, t.a as u32) && write_string(w, b, column, flow, key);
    }
    if k == goose_wire_model::NULL || k == goose_wire_model::NONE || k == goose_wire_model::UNIT || k == goose_wire_model::UNIT_STRUCT {
        if w.options.schema == Schema.Failsafe && !emit(w, "!!null ") { return false; }
        return emit(w, "null");
    }
    if k == goose_wire_model::BOOL {
        if w.options.schema == Schema.Failsafe && !emit(w, "!!bool ") { return false; }
        if t.a != 0 { return emit(w, "true"); }
        return emit(w, "false");
    }
    if k >= goose_wire_model::I8 && k <= goose_wire_model::F64 || k == goose_wire_model::F16 || k == goose_wire_model::DECIMAL { return write_number(w, value, t); }
    let variant = goose_wire_json::variant_kind(k);
    if variant {
        let ann, found = goose_wire_tape::annotation(value, w.ws);
        if !found { return invalid_output(w, "missing declared variant name"); }
        let name = value.owner.bytes[(ann.variant_offset as i64)..((ann.variant_offset + ann.variant_length) as i64)];
        if k == goose_wire_model::VARIANT_UNIT { return write_string(w, name, column, flow, key); }
        if !goose_wire_workspace::admit_extent(w.ws, 0, 1, w.ws.limits.members, 0, "variant exceeds member budget") ||
           !emit(w, "{? ") || !write_string(w, name, column, true, true) || !emit(w, " : ") { return false; }
    }
    if !goose_wire_model::compound(k) { return invalid_output(w, "value has no YAML representation"); }
    let extra: u64 = if k == goose_wire_model::VARIANT_TUPLE || k == goose_wire_model::VARIANT_STRUCT { 2 } else { 1 };
    if !goose_wire_workspace::admit_extent(w.ws, depth, extra, min(256, w.ws.limits.depth), 0, "YAML writer depth exceeded") { return false; }
    w.ws.accounting.max_depth = max(w.ws.accounting.max_depth, (depth + extra) as u32);
    var child = value;
    child.index++;
    if k == goose_wire_model::TAG || k == goose_wire_model::SOME || k == goose_wire_model::NEWTYPE || k == goose_wire_model::VARIANT_NEWTYPE {
        if k == goose_wire_model::TAG && !write_tag(w, value, t) { return false; }
        if !emit_node(w, child, depth + 1, column, true, key) { return false; }
        return !variant || emit(w, "}");
    }
    let map = goose_wire_model::associative(k);
    if !goose_wire_workspace::admit_extent(w.ws, 0, t.c, if map { w.ws.limits.members } else { w.ws.limits.elements }, 0, "YAML collection exceeds size limit") { return false; }
    if map && !check_output_keys(w, value, t) { return false; }
    let inline = flow || variant || t.c == 0;
    if inline {
        if map { if !emit(w, "{") { return false; } }
        else if !emit(w, "[") { return false; }
    }
    for i in t.c as i64 {
        if inline { if i > 0 && !emit(w, ", ") { return false; } }
        else if (i > 0 || column > 0) && !line(w, column) { return false; }
        if map {
            let key_token = value.owner.tokens[child.index];
            let explicit = key_token.kind != goose_wire_model::TEXT || key_token.b > 160;
            if explicit && !emit(w, "? ") { return false; }
            if !emit_node(w, child, depth + extra, column, true, true) { return false; }
            child.index = key_token.next;
            if explicit {
                if inline { if !emit(w, " ") { return false; } }
                else if !line(w, column) { return false; }
            }
            if !emit(w, ":") { return false; }
        } else if !inline && !emit(w, "-") { return false; }
        let item = value.owner.tokens[child.index];
        let nested = !inline && item.c != 0 && !goose_wire_json::variant_kind(item.kind) &&
            (goose_wire_json::map_kind(item.kind) || goose_wire_json::sequence_kind(item.kind));
        if !nested && (map || !inline) && !emit(w, " ") { return false; }
        if !emit_node(w, child, depth + extra, column + 2, inline, false) { return false; }
        child.index = item.next;
    }
    if inline {
        if map { if !emit(w, "}") { return false; } }
        else if !emit(w, "]") { return false; }
    }
    return !variant || emit(w, "}");
}
fn render(w: Writer&, root: goose_wire_tape::ValueRef, base: i64) -> bool {
    if w.options.explicit_start && !emit(w, "---\n") { return false; }
    if !emit_node(w, root, 0, 0, w.options.layout == Layout.Flow, false) || !line(w, 0) { return false; }
    if w.options.explicit_end && !emit(w, "...\n") { return false; }
    if !w.verify_keys { return true; }
    var doc = goose_wire_tape::DocumentOwner {};
    if !goose_wire_tape::begin(doc, w.ws, goose_wire_model::Domain.Wire, 1, goose_wire_tape::Storage.Scratch) { return false; }
    let ok = parse_one(w.out[base..], doc, w.ws, w.options, false);
    return goose_wire_tape::reset(doc, w.ws) && ok;
}
fn write_value(root: goose_wire_tape::ValueRef, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if !start_yaml(ws) { return false; }
    let saved = goose_wire_workspace::mark(ws);
    let base = out.len;
    let charged = ws.accounting.result_bytes;
    var w = Writer { out, ws, options };
    let ok = render(w, root, base);
    if !goose_wire_workspace::restore(ws, saved) || !ok {
        out.resize(base, 0);
        goose_wire_workspace::release_result(ws, ws.accounting.result_bytes - charged, 0);
        return false;
    }
    ws.state = goose_wire_model::State.Complete;
    return true;
}
fn write_syntax(tree: Syntax&, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !start_yaml(ws) { return false; }
    if !tree.published { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "unpublished YAML syntax"); }
    let base = out.len;
    if !goose_wire_workspace::reserve_result(ws, tree.source.len as u64, 0) { return false; }
    if !goose_wire_json::emit(out, tree.source, ws) {
        out.resize(base, 0);
        goose_wire_workspace::release_result(ws, tree.source.len as u64, 0);
        return false;
    }
    ws.state = goose_wire_model::State.Complete;
    return true;
}
