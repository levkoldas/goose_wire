namespace goose_wire_bson_decimal;
import std;
import integer;
import number;
import error;
import workspace;

// https://github.com/mongodb/specifications/blob/master/source/bson-decimal128/decimal128.md
// Raw BID limbs, not a binary floating-point approximation. Even signaling
// NaNs, payloads and noncanonical finite encodings survive a BSON round trip.
struct Decimal128 { lo: u64 = 0, hi: u64 = 0 }

fn special(text: const u8[:], lower: const u8[:]) -> bool {
    if text.len != lower.len { return false; }
    for ch, i in text { if (ch | 32) != lower[i] { return false; } }
    return true;
}
fn invalid(ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, at, "invalid BSON Decimal128 literal");
}
fn inexact(ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, at, "number is not exactly representable in Decimal128");
}
// Keep at most 34 significant digits. Beyond that only zeroes can be
// discarded, increasing the quantum exponent once per discarded digit.
fn parse(text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, offset: u64 = 0) -> Decimal128, bool {
    let none = Decimal128 {};
    if !goose_wire_number::admit_bytes(0, text.len as u64, ws, offset) ||
       !goose_wire_workspace::admit_extent(ws, offset, text.len as u64, 0xFFFFFFFFFFFFFFFF, offset, "numeric offset overflow") ||
       !goose_wire_workspace::work(ws, text.len as u64 + 1, offset) { return none, false; }
    var at: i64 = 0;
    var sign: u64 = 0;
    if at < text.len && (text[at] == '+' || text[at] == '-') {
        if text[at] == '-' { sign = 0x8000000000000000; }
        at++;
    }
    if special(text[at..], "inf") || special(text[at..], "infinity") {
        return Decimal128 { 0, sign | 0x7800000000000000 }, true;
    }
    if special(text[at..], "nan") { return Decimal128 { 0, sign | 0x7C00000000000000 }, true; }
    var digits: u8[..34] = [];
    var point = false;
    var any = false;
    var exponent: i64 = 0;
    var pending: u64 = 0;
    while at < text.len && text[at] != 'e' && text[at] != 'E' {
        let ch = text[at];
        if ch == '.' && !point { point = true; }
        else if ch >= '0' && ch <= '9' {
            any = true;
            if point { exponent--; }
            if digits.len == 34 {
                if ch != '0' { return none, inexact(ws, offset + at as u64); }
                exponent++;
            } else if digits.len != 0 || ch != '0' { digits.push(ch); }
        } else { return none, invalid(ws, offset + at as u64); }
        at++;
        pending++;
        if pending == 256 {
            if !goose_wire_workspace::cancellation_probe(ws, pending, offset + at as u64) { return none, false; }
            pending = 0;
        }
    }
    if !any { return none, invalid(ws, offset + at as u64); }
    if at < text.len {
        at++;
        let negative = at < text.len && text[at] == '-';
        if negative || (at < text.len && text[at] == '+') { at++; }
        if at == text.len { return none, invalid(ws, offset + at as u64); }
        var power: i64 = 0;
        // Saturation preserves cancellation with even an all-fraction input.
        let bound = text.len + 6177;
        while at < text.len {
            let ch = text[at];
            if ch < '0' || ch > '9' { return none, invalid(ws, offset + at as u64); }
            power = min(bound, power * 10 + (ch - '0'));
            at++;
            pending++;
            if pending == 256 {
                if !goose_wire_workspace::cancellation_probe(ws, pending, offset + at as u64) { return none, false; }
                pending = 0;
            }
        }
        exponent += if negative { -power } else { power };
    }
    if !goose_wire_workspace::cancellation_probe(ws, pending, offset + at as u64) { return none, false; }
    if digits.len == 0 {
        exponent = min(6111, max(-6176, exponent));
        return Decimal128 { 0, sign | ((exponent + 6176) as u64 << 49) }, true;
    }
    while exponent < -6176 {
        if digits[digits.len - 1] != '0' { return none, inexact(ws, offset); }
        digits.pop();
        exponent++;
    }
    if exponent > 6111 {
        if exponent - 6111 > 34 - digits.len { return none, inexact(ws, offset); }
        digits.resize(digits.len + exponent - 6111, '0');
        exponent = 6111;
    }
    let coefficient, ok = goose_wire_integer::parse_decimal(digits);
    if !ok { return none, inexact(ws, offset); }
    return Decimal128 { coefficient.lo, sign | ((exponent + 6176) as u64 << 49) | coefficient.hi }, true;
}

// https://github.com/mongodb/mongo-go-driver/blob/master/bson/decimal.go
// Steering bits 11 select a different exponent position and an out-of-range
// implicit coefficient. All coefficients >= 10^34 mean zero, with scale.
fn string(value: Decimal128) -> u8[..43] {
    var out: u8[..43] = [];
    let combination = (value.hi >> 58) & 31;
    if combination == 31 { out.append("NaN"); return out; }
    if value.hi >> 63 != 0 { out.push('-'); }
    if combination == 30 { out.append("Infinity"); return out; }
    let steering = combination >= 24;
    let shift: u32 = if steering { 47 } else { 49 };
    let exponent = ((value.hi >> shift) & 0x3FFF) as i64 - 6176;
    var coefficient = goose_wire_integer::UInt128 { value.lo, value.hi & 0x1FFFFFFFFFFFF };
    if steering || goose_wire_integer::compare(coefficient,
        goose_wire_integer::UInt128 { 0x378D8E6400000000, 0x1ED09BEAD87C0 }) >= 0 {
        coefficient = goose_wire_integer::UInt128 { 0, 0 };
    }
    var digits: u8[..34] = [];
    goose_wire_integer::append_decimal(digits, coefficient);
    let adjusted = exponent + digits.len - 1;
    if exponent > 0 || adjusted < -6 {
        out.push(digits[0]);
        if digits.len > 1 { out.push('.'); out.append(digits[1..]); }
        out.push('E');
        if adjusted >= 0 { out.push('+'); }
        format(out, adjusted);
    } else if exponent == 0 { out.append(digits); }
    else if adjusted < 0 {
        out.append("0.");
        out.resize(out.len - adjusted - 1, '0');
        out.append(digits);
    } else {
        out.append(digits[..(adjusted + 1)]);
        out.push('.');
        out.append(digits[(adjusted + 1)..]);
    }
    return out;
}
