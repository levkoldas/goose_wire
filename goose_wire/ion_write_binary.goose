namespace goose_wire_ion;
import std;
import binary;
import model;
import workspace;
import number;
import integer;
import unicode;
import ion_types;
import ion_numbers;
import ion_time;
import ion_output;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace n = goose_wire_number;
namespace big = goose_wire_integer;
namespace u = goose_wire_unicode;

// Walk preorder backwards: the size of a subtree is already known when its
// header is needed. Reverse the admitted output suffix once, never insert or
// shift nested payloads. https://amazon-ion.github.io/ion-docs/docs/binary.html
fn rev_var(x: Writer&, value: u64) -> bool {
    var v = value;
    if !put(x, 128 | (v & 127) as u8) { return false; }
    v >>= 7;
    while v != 0 { if !put(x, (v & 127) as u8) { return false; } v >>= 7; }
    return true;
}
fn rev_header(x: Writer&, kind: u8, size: i64) -> bool {
    if size < 14 { return put(x, (kind << 4) | size as u8); }
    return rev_var(x, size as u64) && put(x, (kind << 4) | 14);
}
fn rev_uint(x: Writer&, kind: u8, value: u64) -> bool {
    var v = value;
    let start = x.out.len;
    while v != 0 { if !put(x, v as! u8) { return false; } v >>= 8; }
    if (kind == 2 || kind == 3) && !n::admit_bytes(0, (x.out.len - start) as u64, x.ws, x.at) { return false; }
    return rev_header(x, kind, x.out.len - start);
}
fn rev_binary(x: Writer&, kind: u8, data: const u8[:]) -> bool {
    return emit(x, data) && rev_header(x, kind, data.len);
}
fn rev_table(x: Writer&) -> bool {
    if x.plan.shared.len == 0 && x.plan.names.len == 0 { return true; }
    let start = x.out.len;
    if x.plan.names.len > 0 {
        var i = x.plan.names.len;
        while i > 0 {
            i--;
            if !rev_binary(x, 8, bound_name(x, x.plan.names[i])) { return false; }
        }
        if !rev_header(x, 11, x.out.len - start) || !rev_var(x, 7) { return false; }
    }
    if x.plan.shared.len > 0 {
        let before = x.out.len;
        var i = x.plan.shared.len;
        while i > 0 {
            i--;
            let table = x.plan.shared[i];
            let name = shared_name(x, table);
            let end = x.out.len;
            if !rev_uint(x, 2, table.count) || !rev_var(x, 8) || !rev_uint(x, 2, table.version) || !rev_var(x, 5) ||
               !rev_binary(x, 8, name) || !rev_var(x, 4) || !rev_header(x, 13, x.out.len - end) { return false; }
        }
        if !rev_header(x, 11, x.out.len - before) || !rev_var(x, 6) { return false; }
    }
    return rev_header(x, 13, x.out.len - start) && rev_var(x, 3) && rev_var(x, 1) && rev_header(x, 14, x.out.len - start);
}
fn rev_scalar(x: Writer&, item: m::Token, ion: u8, sid: u64) -> bool {
    if item.kind == m::NULL || ion == 0 { return put(x, (ion << 4) | 15); }
    if ion == 1 { return put(x, 16 | item.a as u8); }
    if ion == 2 || ion == 3 {
        if item.kind == m::EXTENSION { return rev_binary(x, ion, span(x.doc, item)); }
        var v = big::UInt128 { item.a, item.b };
        if ion == 3 { v = big::negate_bits(v); }
        if v.hi == 0 { return rev_uint(x, ion, v.lo); }
        let start = x.out.len;
        while v.hi != 0 || v.lo != 0 {
            if !put(x, v.lo as! u8) { return false; }
            v = big::shift_right(v, 8);
        }
        return n::admit_bytes(0, (x.out.len - start) as u64, x.ws, x.at) && rev_header(x, ion, x.out.len - start);
    }
    if ion == 4 {
        var bits = item.a;
        if item.kind == m::F16 { bits = binary::bits_of_f32(n::widen_half(item.a as u16)); }
        if bits == 0 && item.kind == m::F64 { return put(x, 64); }
        let size = if item.kind == m::F64 { 8 } else { 4 };
        if !n::admit_bytes(0, size as u64, x.ws, x.at) { return false; }
        for j in size { if !put(x, (bits >> (8*j)) as! u8) { return false; } }
        return rev_header(x, 4, size);
    }
    if ion == 5 || ion == 6 {
        let saved = w::mark(x.ws);
        let text = span(x.doc, item);
        let packed = if ion == 5 { pack_decimal(text, x.ws, x.at) } else { pack_time(text, x.ws, x.at) };
        let ok = packed && rev_binary(x, ion, x.ws.bytes[saved.bytes..]);
        return w::restore(x.ws, saved) && ok;
    }
    if ion == 7 { return rev_uint(x, 7, sid); }
    if item.kind == m::CHAR {
        var tmp: u8[..4] = [];
        return u::append_scalar(tmp, item.a as u32) &&
            w::admit_extent(x.ws, 0, tmp.len as u64, x.ws.limits.string_bytes, x.at, "Ion character limit exceeded") &&
            rev_binary(x, 8, tmp);
    }
    return rev_binary(x, ion, span(x.doc, item));
}
fn write_binary(x: Writer&, marker: bool) -> bool {
    let start = x.out.len;
    var i = x.stop;
    while i > x.first {
        i--; x.at = i;
        if !w::work(x.ws, 1, x.at) { return false; }
        let item = x.doc.tokens[i];
        let slot = x.plan.layout[i-x.first];
        let after = if item.next == x.stop { start } else { x.plan.layout[item.next - x.first].after };
        if slot.field {
            if !rev_var(x, slot.sid) { return false; }
        } else {
            let ion = code(x, item);
            if m::compound(item.kind) {
                if ion >= 11 && ion <= 13 && !rev_header(x, ion, x.out.len - after) { return false; }
            } else if !rev_scalar(x, item, ion, slot.sid) { return false; }
            if tag(item.kind) {
                let annotations = x.out.len;
                if !rev_var(x, slot.sid) { return false; }
                // Ion forbids annotation(annotation(value)). Coalesce an
                // entire chain, including variant names across transparent
                // model wrappers, into one ordered annotation-ID sequence.
                while i > x.first && wraps_value(x.doc.tokens[i-1].kind) {
                    if !w::work(x.ws, 1, x.at) { return false; }
                    i--;
                    if tag(x.doc.tokens[i].kind) && !rev_var(x, x.plan.layout[i-x.first].sid) { return false; }
                }
                if !rev_var(x, (x.out.len - annotations) as u64) || !rev_header(x, 14, x.out.len - after) { return false; }
            }
        }
        x.plan.layout[i-x.first].after = x.out.len;
    }
    if !rev_table(x) || marker && !emit(x, BVM) { return false; }
    var left = start;
    var right = x.out.len - 1;
    while left < right {
        let count = min(128, (right - left + 1) / 2);
        if !w::work(x.ws, count as u64 * 2, x.at) { return false; }
        for j in count {
            let tmp = x.out[left]; x.out[left] = x.out[right]; x.out[right] = tmp;
            left++; right--;
        }
        if !w::cancellation_probe(x.ws, count as u64 * 2, x.at) { return false; }
    }
    return true;
}
