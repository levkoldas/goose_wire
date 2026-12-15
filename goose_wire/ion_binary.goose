namespace goose_wire_ion;
import std;
import binary;
import model;
import workspace;
import tape;
namespace t = goose_wire_tape;
import number;
import unicode;
import ion_types;
import ion_numbers;
import ion_symbols;
import ion_time;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace n = goose_wire_number;
namespace u = goose_wire_unicode;

// https://amazon-ion.github.io/ion-docs/docs/binary.html#typed-value-formats
// Every child is bounded by its parent, including every VarUInt subfield.
struct Header { start: i64 = 0, end: i64 = 0, code: u8 = 0, low: u8 = 0 }
fn illegal_descriptor(tag: u8) -> bool {
    let code = tag >> 4;
    let low = tag & 15;
    return code == 15 || code == 14 && (low < 3 || low == 15) ||
        code == 1 && low > 1 && low != 15 || code == 4 && low != 0 && low != 4 && low != 8 && low != 15 ||
        code == 6 && low < 2 || tag == 0x30;
}
fn admit_binary_payload(code: u8, size: u64, ws: w::DecodeWorkspace&, at: u64) -> bool {
    if code >= 2 && code <= 6 { return n::admit_bytes(0, size, ws, at); }
    if code < 8 || code > 10 { return true; }
    return w::admit_extent(ws, 0, size, ws.limits.string_bytes, at, "Ion string or lob limit exceeded") &&
        w::admit_extent(ws, ws.accounting.result_bytes, size + 48, ws.limits.result_bytes, at, "Ion payload exceeds result budget");
}
fn header(input: const u8[:], ws: w::DecodeWorkspace&, r: Reader&, stop: i64, h: Header&) -> bool {
    if r.pos >= stop { return short_input(ws, r); }
    h.start = r.pos;
    let tag = input[r.pos]; r.pos++;
    let code = tag >> 4;
    let low = tag & 15;
    h.code = code; h.low = low;
    if illegal_descriptor(tag) { return syntax(ws, r, "illegal Ion type descriptor"); }
    var len: u64 = if low == 15 || code == 1 { 0 } else { low };
    if low == 14 || tag == 0xd1 {
        let length, ok = get_var(input[..stop], r.pos, ws, 0);
        if !ok { return false; }
        len = length;
    }
    if len > (stop - r.pos) as u64 { return short_input(ws, r); }
    h.end = r.pos + len as i64;
    return true;
}
fn binary_scalar(input: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, symbols: Parser&, r: Reader&, h: Header) -> bool {
    let data = input[r.pos..h.end];
    let at = r.pos as u64;
    r.pos = h.end;
    if h.low == 15 { return add(doc, ws, r, m::Token { kind: m::NULL, flags: if h.code == 3 { 2 } else { h.code } }, h.start); }
    if h.code == 1 { return add(doc, ws, r, m::Token { kind: m::BOOL, flags: 1, a: h.low }, h.start); }
    if !admit_binary_payload(h.code, data.len as u64, ws, at) { return false; }
    if h.code == 2 || h.code == 3 { return integer_value(doc, ws, r, h.start, data, h.code == 3, true); }
    if h.code == 4 {
        if data.len == 4 { return add(doc, ws, r, m::Token { kind: m::F32, flags: 4, a: binary::u32be(data, 0) }, h.start); }
        return add(doc, ws, r, m::Token { kind: m::F64, flags: 4, a: if data.len == 0 { 0 } else { binary::u64be(data, 0) } }, h.start);
    }
    if h.code == 5 { return decimal_value(doc, ws, r, h.start, data); }
    if h.code == 6 { return binary_time(doc, ws, r, h.start, data); }
    if h.code == 7 {
        var id: u64 = 0;
        for c in data {
            if !w::work(ws, 1, at) { return false; }
            if id > 0xffffffffffffff { return syntax(ws, r, "Ion symbol ID exceeds u64"); }
            id = (id << 8) | c;
        }
        return symbol(doc, ws, symbols, r, h.start, id);
    }
    if h.code == 8 && !u::validate_text(data, ws, at) { return false; }
    return bytes_token(doc, ws, r, h.start, if h.code == 8 { m::TEXT } else { m::BYTES }, h.code, data);
}
fn binary_value(input: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, symbols: Parser&, r: Reader&) -> bool {
    loop {
        if !w::work(ws, 1, r.pos as u64) { return false; }
        let parent = ws.frames.len - 1;
        var stop = input.len;
        let field = parent >= 0 && ws.frames[parent].kind == 13;
        let field_start = r.pos;
        var sid: u64 = 0;
        if parent >= 0 {
            stop = ws.frames[parent].position as i64;
            if r.pos == stop {
                if ws.frames[parent].state == 1 && ws.frames[parent].count == 0 { return syntax(ws, r, "empty ordered Ion struct"); }
                if !close_frame(doc, ws, r) || !finish_tags(doc, ws, r) { return false; }
                if ws.frames.len == 0 { return true; }
                continue;
            }
            if field {
                let id, valid = get_var(input[..stop], r.pos, ws, 0);
                if !valid { return false; }
                sid = id;
            }
        }
        let field_end = r.pos;
        var h = Header {};
        if !header(input, ws, r, stop, h) { return false; }
        if h.code == 0 && h.low != 15 {
            r.pos = h.end;
            if parent < 0 { return true; }
            continue;
        }
        if parent >= 0 && !increment(ws, r) { return false; }
        if field {
            if ws.frames[parent].state == 1 && sid < ws.frames[parent].mark { return syntax(ws, r, "unsorted ordered Ion struct"); }
            ws.frames[parent].mark = sid;
            if !symbol(doc, ws, symbols, r, field_start, sid) { return false; }
            doc.spans[doc.spans.len-1].end = field_end as u64;
        }
        if h.code == 14 {
            let end = h.end;
            let count, ok = get_var(input[..end], r.pos, ws, 0);
            if !ok || count == 0 || count >= (end - r.pos) as u64 { return syntax(ws, r, "invalid Ion annotation length"); }
            let last = r.pos + count as i64;
            var begin = h.start;
            while r.pos < last {
                let id, valid = get_var(input[..last], r.pos, ws, 0);
                if !valid || !symbol(doc, ws, symbols, r, begin, id) || !annotate(doc, ws, r, end) { return false; }
                begin = r.pos;
            }
            if !header(input, ws, r, end, h) || h.end != end || h.code == 14 || h.code == 0 && h.low != 15 {
                return syntax(ws, r, "annotation must contain exactly one non-padding Ion value");
            }
        }
        if h.code >= 11 && h.low != 15 {
            let index = doc.tokens.len;
            if !add(doc, ws, r, m::Token { kind: if h.code == 13 { m::MAP } else { m::SEQUENCE }, flags: h.code }, h.start) ||
               !frame(ws, r, h.code, index as u32, h.end, h.code == 13 && h.low == 1) { return false; }
        } else {
            if h.code == 5 || h.code == 6 {
                let saved = w::mark(ws);
                let ok = binary_scalar(input, doc, ws, symbols, r, h);
                if !w::restore(ws, saved) || !ok { return false; }
            } else if !binary_scalar(input, doc, ws, symbols, r, h) { return false; }
            if !finish_tags(doc, ws, r) { return false; }
            if ws.frames.len == 0 { return true; }
        }
    }
}
