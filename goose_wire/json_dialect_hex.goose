namespace goose_wire_json_dialect;
import std;
import tape;
import workspace;
import number;
import json_format;
namespace j = goose_wire_json;
namespace t = goose_wire_tape;
namespace w = goose_wire_workspace;

// Grouped multiply-add (Knuth 4.4 E; https://gmplib.org/manual/Radix-to-Binary.html).
// The first machine word stays inline. For longer numbers, accumulate up to
// eight hex digits per step into little-endian base-10^9 limbs on the index
// stack, above any open maps. The largest intermediate is 10^9 * 2^32 - 1.
// Quadratic limb work is charged, not hidden in a conversion at publication.
struct Hex {
    base: i64 = 0,
    word: u64 = 0,
    digits: u8 = 0,
    wide: bool = false
}

fn hex_group(h: Hex&, ws: w::DecodeWorkspace&, offset: u64) -> bool {
    var carry = h.word;
    if h.wide {
        for i in h.base..ws.indices.len {
            if !w::work(ws, 1, offset) { return false; }
            let product = ((ws.indices[i] as u64) << (4 * h.digits)) + carry;
            ws.indices[i] = (product % 1000000000) as u32;
            carry = product / 1000000000;
            if !w::cancellation_probe(ws, 1, offset) { return false; }
        }
    }
    while carry != 0 {
        if !w::reserve(ws, 4, offset) { return false; }
        ws.indices.push((carry % 1000000000) as u32);
        carry /= 1000000000;
    }
    h.wide = true;
    h.word = 0;
    h.digits = 0;
    return true;
}

fn hex_digit(h: Hex&, digit: u8, ws: w::DecodeWorkspace&, offset: u64) -> bool {
    // Leading zeros count against the source limit but occupy no word bits.
    // Retain one digit for an all-zero literal so it is distinct from bare 0x.
    if !h.wide && h.word == 0 { h.digits = 0; }
    if h.digits == (if h.wide { 8 } else { 16 }) && !hex_group(h, ws, offset) { return false; }
    h.word = (h.word << 4) | digit;
    h.digits++;
    return true;
}

fn finish_hex(h: Hex&, p: j::Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    if h.wide && !hex_group(h, ws, p.offset) { return false; }
    var index = ws.indices.len;
    var text: u8[..20] = [];
    if index > h.base { index--; format(text, ws.indices[index]); }
    else { format(text, h.word); }
    let length = doc.bytes.len as u64 - p.byte_start + text.len as u64 + 9 * (index - h.base) as u64;
    if !goose_wire_number::admit_bytes(0, length, ws, p.start) || !t::append_bytes(doc, ws, text, p.start) { return false; }
    while index > h.base {
        index--;
        var limb = ws.indices[index];
        var digits: u8[9] = [0; 9];
        for i in 9 { digits[8 - i] = '0' + (limb % 10) as u8; limb /= 10; }
        if !t::append_bytes(doc, ws, digits, p.start) { return false; }
    }
    let reserved = (ws.indices.len - h.base) as u64 * 4;
    ws.indices.resize(h.base, 0);
    return w::release_scratch(ws, reserved, p.offset);
}
