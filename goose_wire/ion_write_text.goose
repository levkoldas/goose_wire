namespace goose_wire_ion;
import std;
import binary;
import base64;
import model;
import workspace;
import tape;
import number;
import unicode;
import integer;
import ion_types;
import ion_numbers;
import ion_output;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace n = goose_wire_number;
namespace u = goose_wire_unicode;
namespace big = goose_wire_integer;

fn quoted_output(x: Writer&, data: const u8[:], quote: u8, clob: bool = false) -> bool {
    if !put(x, quote) { return false; }
    var start = 0;
    for c, i in data {
        if !w::work(x.ws, 1, x.at) { return false; }
        if c == quote || c == '\\' || c < 32 || clob && c >= 127 {
            if !emit(x, data[start..i]) || !put(x, '\\') { return false; }
            if c == quote || c == '\\' { if !put(x, c) { return false; } }
            else {
                let hex = "0123456789abcdef";
                let escape: u8[3] = ['x', hex[c >> 4], hex[c & 15]];
                if !emit(x, escape) { return false; }
            }
            start = i + 1;
        }
    }
    return emit(x, data[start..]) && put(x, quote);
}
fn unsigned_text(x: Writer&, value: u64) -> bool {
    var tmp: u8[..20] = []; format(tmp, value); return emit(x, tmp);
}
fn text_symbol(x: Writer&, i: u32) -> bool {
    let item = x.doc.tokens[i];
    let sid = if x.plan.layout.len == 0 { 0 } else { x.plan.layout[i-x.first].sid };
    if x.native && (item.flags == UNKNOWN || item.flags == IMPORTED) || sid > 9 {
        return put(x, '$') && unsigned_text(x, sid);
    }
    let b, ok = name_binding(x, i);
    return ok && quoted_output(x, bound_name(x, b), 39);
}
fn text_imports(x: Writer&) -> bool {
    if x.plan.shared.len == 0 { return true; }
    if !emit(x, "$ion_symbol_table::{imports:[") { return false; }
    for table, i in x.plan.shared {
        let name = shared_name(x, table);
        if i != 0 && !put(x, ',') { return false; }
        if !emit(x, "{name:") || !quoted_output(x, name, 34) || !emit(x, ",version:") ||
           !unsigned_text(x, table.version) || !emit(x, ",max_id:") || !unsigned_text(x, table.count) || !put(x, '}') { return false; }
    }
    return emit(x, "]}\n");
}
fn float_text_value(x: Writer&, item: m::Token) -> bool {
    // https://amazon-ion.github.io/ion-docs/docs/float.html : round-trip as
    // binary64 even when the binary stream used a short float encoding.
    let value: f64 = if item.kind == m::F64 { binary::f64_of_bits(item.a) }
        else if item.kind == m::F32 { binary::f32_of_bits(item.a as u32) }
        else { n::widen_half(item.a as u16) };
    var tmp: u8[..40] = [];
    if !n::append_f64(tmp, value) {
        tmp.append(if value != value { "nan" } else if value < 0.0 { "-inf" } else { "+inf" });
    } else {
        var exp = false;
        for c in tmp { if c == 'e' { exp = true; } }
        if !exp { tmp.append("e0"); }
    }
    return n::admit_bytes(0, tmp.len as u64, x.ws, x.at) && emit(x, tmp);
}
fn decimal_text(x: Writer&, data: const u8[:]) -> bool {
    var dot = false;
    for c, i in data {
        if !w::work(x.ws, 1, x.at) { return false; }
        if c == '.' { dot = true; }
        if c == 'e' || c == 'E' { return emit(x, data[..i]) && put(x, 'd') && emit(x, data[i+1..]); }
    }
    return (dot || n::admit_bytes(data.len as u64, 2, x.ws, x.at)) && emit(x, data) && (dot || emit(x, "d0"));
}
fn text_scalar(x: Writer&, index: u32, item: m::Token, ion: u8) -> bool {
    if item.kind == m::NULL || ion == 0 {
        return emit(x, "null") && (ion == 0 || put(x, '.') && emit(x, type_name(ion)));
    }
    if ion == 1 { return emit(x, if item.a == 0 { "false" } else { "true" }); }
    if ion == 2 || ion == 3 {
        if item.kind == m::EXTENSION {
            let saved = w::mark(x.ws);
            let ok = (ion == 2 || put(x, '-')) && decimal_digits(span(x.doc, item), 8, false, x.ws, x.at) &&
                n::admit_bytes(if ion == 2 { 0 } else { 1 }, (x.ws.bytes.len - saved.bytes) as u64, x.ws, x.at) &&
                emit(x, x.ws.bytes[saved.bytes..]);
            return w::restore(x.ws, saved) && ok;
        }
        var tmp: u8[..40] = [];
        if item.kind <= m::I128 { big::append_decimal(tmp, big::Int128 { item.a, item.b }); }
        else { big::append_decimal(tmp, big::UInt128 { item.a, item.b }); }
        return n::admit_bytes(0, tmp.len as u64, x.ws, x.at) && emit(x, tmp);
    }
    if ion == 4 { return float_text_value(x, item); }
    if ion == 5 { return decimal_text(x, span(x.doc, item)); }
    if ion == 6 { return emit(x, span(x.doc, item)); }
    if ion == 7 { return text_symbol(x, index); }
    if item.kind == m::CHAR {
        var tmp: u8[..4] = [];
        return u::append_scalar(tmp, item.a as u32) &&
            w::admit_extent(x.ws, 0, tmp.len as u64, x.ws.limits.string_bytes, x.at, "Ion character limit exceeded") &&
            quoted_output(x, tmp, 34);
    }
    let data = span(x.doc, item);
    if ion == 8 { return quoted_output(x, data, 34); }
    if !emit(x, "{{") { return false; }
    if ion == 9 {
        if !quoted_output(x, data, 34, true) { return false; }
    } else {
        var pos = 0;
        while pos < data.len {
            let end = pos + min(192, data.len - pos);
            let count = ((end - pos + 2) / 3 * 4) as u64;
            if !admit(x, count) { return false; }
            while pos < end {
                let remaining = end - pos;
                let a = data[pos];
                let b: u8 = if remaining > 1 { data[pos+1] } else { 0 };
                let c: u8 = if remaining > 2 { data[pos+2] } else { 0 };
                x.out.push(base64::symbol(a >> 2));
                x.out.push(base64::symbol((a & 3) << 4 | b >> 4));
                x.out.push(if remaining > 1 { base64::symbol((b & 15) << 2 | c >> 6) } else { '=' });
                x.out.push(if remaining > 2 { base64::symbol(c & 63) } else { '=' });
                pos += min(3, remaining);
            }
            if !w::cancellation_probe(x.ws, count, x.at) { return false; }
        }
    }
    return emit(x, "}}");
}
fn close_text(x: Writer&, i: u32) -> bool {
    while x.ws.frames.len > 0 && i >= x.ws.frames[x.ws.frames.len-1].token {
        let f = x.ws.frames[x.ws.frames.len-1];
        x.ws.frames.pop();
        if !w::release_scratch(x.ws, 30, x.at) || !w::work(x.ws, 1, x.at) { return false; }
        if f.kind >= 11 && f.kind <= 13 && !put(x, "])}"[f.kind - 11]) { return false; }
    }
    return true;
}
fn write_text(x: Writer&) -> bool {
    if !text_imports(x) { return false; }
    for i in x.first..x.stop {
        x.at = i;
        if !close_text(x, i) || !w::work(x.ws, 1, x.at) { return false; }
        let parent = x.ws.frames.len - 1;
        if parent >= 0 {
            let f = x.ws.frames[parent];
            if f.count != 0 {
                let sep: u8 = if f.kind == 13 && f.count % 2 == 1 { ':' }
                    else if f.kind == 11 || f.kind == 13 { ',' } else if f.kind == DATAGRAM { 10 } else { ' ' };
                if !put(x, sep) { return false; }
            }
            x.ws.frames[parent].count++;
            if f.kind == 13 && f.count % 2 == 0 {
                if !text_symbol(x, i) { return false; }
                continue;
            }
        }
        let item = x.doc.tokens[i];
        if tag(item.kind) && (!text_symbol(x, i) || !emit(x, "::")) { return false; }
        let ion = code(x, item);
        if m::compound(item.kind) {
            let group: u8 = if item.kind == m::TAG { 0 } else { ion };
            if group >= 11 && group <= 13 && !put(x, "[({"[group - 11]) { return false; }
            if !w::push_frame(x.ws, w::Frame { kind: group, token: item.next }, x.at) { return false; }
        } else if !text_scalar(x, i, item, ion) { return false; }
    }
    return close_text(x, x.stop);
}
