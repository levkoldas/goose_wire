namespace goose_wire_number;
import std;
import binary;
import model;
import error;
import workspace;
import numeric_limb;
import numeric_ryu;
import integer;

// Lexical recognition is independent of binary rounding. Exponents saturate
// beyond the token length plus 1024: cancellation with fractional digits can
// no longer put such a value in either binary format's finite nonzero range.
struct Decimal {
    negative: bool = false,
    start: i64 = 0,
    end: i64 = 0,
    exponent: i64 = 0,
    digits: i64 = 0,
    mantissa: u64 = 0
}
// Design v2 section 20's default wire projection preserves exact integers only
// where the destination supports them. Callers validate/admit the decimal first.
// Like integer::parse_magnitude, this takes O(bytes) time and O(1) storage.
fn integer_token(text: const u8[:], target: goose_wire_model::Format) -> goose_wire_model::Token, bool {
    var token = goose_wire_model::Token { 0 };
    for byte in text {
        if byte == '.' || byte == 'e' || byte == 'E' { return token, false; }
    }
    if text.len > 0 && text[0] == '-' {
        let value, fits = goose_wire_integer::parse_signed_decimal(text);
        if fits {
            let narrow, native = goose_wire_integer::to_i64(value);
            if target != goose_wire_model::Format.MessagePack || native {
                token.kind = if native { goose_wire_model::I64 } else { goose_wire_model::I128 };
                token.a = value.lo; token.b = value.hi;
                return token, true;
            }
        }
    } else {
        let value, fits = goose_wire_integer::parse_decimal(text);
        if fits && (target != goose_wire_model::Format.MessagePack || value.hi == 0) {
            token.kind = if value.hi == 0 { goose_wire_model::U64 } else { goose_wire_model::U128 };
            token.a = value.lo; token.b = value.hi;
            return token, true;
        }
    }
    return token, false;
}
fn syntax(ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, offset, "invalid decimal number");
}
// Headroom already required by the exact limb/exponent arithmetic. Share it
// with incremental lexers before any byte-store extension or signed conversion.
let MAX_NUMERIC_BYTES: u64 = 144115188075854848;
fn admit_bytes(current: u64, additional: u64, ws: goose_wire_workspace::DecodeWorkspace&,
               offset: u64) -> bool {
    return goose_wire_workspace::admit_extent(ws, current, additional,
        min(ws.limits.numeric_bytes, MAX_NUMERIC_BYTES), offset, "numeric token budget exceeded");
}
fn scan(text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, offset: u64 = 0) -> Decimal, bool {
    var decimal = Decimal {};
    if !admit_bytes(0, text.len as u64, ws, offset) { return decimal, false; }
    if !goose_wire_workspace::work(ws, text.len as u64 * 2 + 1, offset) { return decimal, false; }
    var pending: u64 = 0;
    if text.len == 0 { return decimal, syntax(ws, offset); }
    var i = 0;
    if text[i] == '-' { decimal.negative = true; i++; }
    decimal.start = i;
    if i == text.len { return decimal, syntax(ws, offset); }
    if text[i] == '0' { i++; }
    else {
        if text[i] < '1' || text[i] > '9' { return decimal, syntax(ws, offset); }
        while i < text.len && ascii::is_digit(text[i]) {
            i++;
            if !goose_wire_numeric_limb::progress(ws, pending, offset) { return decimal, false; }
        }
    }
    var fraction = 0;
    if i < text.len && text[i] == '.' {
        i++;
        let first = i;
        while i < text.len && ascii::is_digit(text[i]) {
            i++;
            if !goose_wire_numeric_limb::progress(ws, pending, offset) { return decimal, false; }
        }
        fraction = i - first;
        if fraction == 0 { return decimal, syntax(ws, offset); }
    }
    decimal.end = i;
    var exponent = 0;
    var negative_exponent = false;
    if i < text.len && (text[i] == 'e' || text[i] == 'E') {
        i++;
        if i < text.len && (text[i] == '+' || text[i] == '-') {
            negative_exponent = text[i] == '-';
            i++;
        }
        let first = i;
        let cap = text.len + 1024;
        while i < text.len && ascii::is_digit(text[i]) {
            let digit: i64 = text[i] - '0';
            if exponent > (cap - digit) / 10 { exponent = cap; }
            else { exponent = exponent * 10 + digit; }
            i++;
            if !goose_wire_numeric_limb::progress(ws, pending, offset) { return decimal, false; }
        }
        if first == i { return decimal, syntax(ws, offset); }
    }
    if i != text.len { return decimal, syntax(ws, offset); }
    decimal.exponent = (if negative_exponent { -exponent } else { exponent }) - fraction;
    // Remove insignificant trailing zeroes before constructing powers or limbs.
    while decimal.end > decimal.start {
        let c = text[decimal.end - 1];
        if c != '0' && c != '.' { break; }
        decimal.end--;
        if c == '0' { decimal.exponent++; }
        if !goose_wire_numeric_limb::progress(ws, pending, offset) { return decimal, false; }
    }
    for c in text[decimal.start..decimal.end] {
        if c != '.' && !(decimal.digits == 0 && c == '0') {
            if decimal.digits < 19 { decimal.mantissa = decimal.mantissa * 10 + (c - '0'); }
            decimal.digits++;
        }
        if !goose_wire_numeric_limb::progress(ws, pending, offset) { return decimal, false; }
    }
    if !goose_wire_numeric_limb::finish(ws, pending, offset) { return decimal, false; }
    return decimal, true;
}

// DOCX section 13: one exact rational division at the target quantum.
// All mutable limbs belong to the caller's DecodeWorkspace root. Logical
// scratch is admitted before use; capacities survive conversion and reset.
fn exact_bits(text: const u8[:], decimal: Decimal, fraction_bits: i64,
              bias: i64, minimum_exponent: i64, infinity: u64,
              ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> u64, bool {
    let power = abs(decimal.exponent);
    // Four bits per decimal digit, three per factor of five, binary
    // alignment through 1076 bits, plus normalization and carry limbs.
    let limbs = (4 * decimal.digits + 4 * power + 1152) / 32 + 4;
    let scratch = limbs as u64 * 12;
    if !goose_wire_workspace::reserve(ws, scratch, offset) { return 0, false; }
    let result, ok = exact_reserved(text, decimal, fraction_bits, bias,
                                   minimum_exponent, infinity, ws, offset);
    ws.numeric_numerator.resize(0, 0);
    ws.numeric_denominator.resize(0, 0);
    ws.numeric_comparison.resize(0, 0);
    ws.accounting.scratch_bytes -= scratch;
    return result, ok;
}
fn exact_reserved(text: const u8[:], decimal: Decimal, fraction_bits: i64,
                  bias: i64, minimum_exponent: i64, infinity: u64,
                  ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> u64, bool {
    ws.numeric_numerator.resize(0, 0);
    ws.numeric_denominator.resize(0, 0);
    ws.numeric_comparison.resize(0, 0);
    for c in text[decimal.start..decimal.end] {
        if c != '.' && !goose_wire_numeric_limb::multiply(ws.numeric_numerator, 10, c - '0', ws, offset) { return 0, false; }
    }
    ws.numeric_denominator.push(1);
    if decimal.exponent >= 0 {
        if !goose_wire_numeric_limb::power5(ws.numeric_numerator, decimal.exponent, ws, offset) { return 0, false; }
    } else {
        if !goose_wire_numeric_limb::power5(ws.numeric_denominator, -decimal.exponent, ws, offset) { return 0, false; }
    }
    var exponent = goose_wire_numeric_limb::bits(ws.numeric_numerator) - goose_wire_numeric_limb::bits(ws.numeric_denominator);
    // The bit-length difference is at most one above floor(log2(N/D)).
    if exponent >= 0 {
        if !goose_wire_numeric_limb::copy(ws.numeric_comparison, ws.numeric_denominator, ws, offset) ||
           !goose_wire_numeric_limb::shift(ws.numeric_comparison, exponent, ws, offset) { return 0, false; }
        let order, ok = goose_wire_numeric_limb::compare(ws.numeric_numerator, ws.numeric_comparison, ws, offset);
        if !ok { return 0, false; }
        if order < 0 { exponent--; }
    } else {
        if !goose_wire_numeric_limb::copy(ws.numeric_comparison, ws.numeric_numerator, ws, offset) ||
           !goose_wire_numeric_limb::shift(ws.numeric_comparison, -exponent, ws, offset) { return 0, false; }
        let order, ok = goose_wire_numeric_limb::compare(ws.numeric_comparison, ws.numeric_denominator, ws, offset);
        if !ok { return 0, false; }
        if order < 0 { exponent--; }
    }
    exponent += decimal.exponent;
    var quantum = max(exponent - fraction_bits, minimum_exponent);
    let shift = decimal.exponent - quantum;
    if shift >= 0 {
        if !goose_wire_numeric_limb::shift(ws.numeric_numerator, shift, ws, offset) { return 0, false; }
    } else {
        if !goose_wire_numeric_limb::shift(ws.numeric_denominator, -shift, ws, offset) { return 0, false; }
    }
    var quotient, divided = goose_wire_numeric_limb::divide(ws.numeric_numerator, ws.numeric_denominator, ws, offset);
    if !divided || !goose_wire_numeric_limb::shift(ws.numeric_numerator, 1, ws, offset) { return 0, false; }
    let remainder, compared = goose_wire_numeric_limb::compare(ws.numeric_numerator, ws.numeric_denominator, ws, offset);
    if !compared { return 0, false; }
    if remainder > 0 || (remainder == 0 && quotient & 1 != 0) { quotient++; }
    let hidden = (1 as u64) << fraction_bits;
    if quotient >= hidden * 2 { quotient >>= 1; quantum++; }
    if quotient < hidden { return quotient, true; }
    let encoded_exponent = quantum + fraction_bits + bias;
    let bits = (encoded_exponent as! u64 << fraction_bits) | (quotient - hidden);
    if bits >= infinity {
        return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, offset, "decimal overflows target float");
    }
    return bits, true;
}
fn parse_f32(text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, offset: u64 = 0) -> f32, bool {
    let decimal, valid = scan(text, ws, offset);
    if !valid { return 0.0, false; }
    let sign: u32 = if decimal.negative { 0x80000000 } else { 0 };
    let order = decimal.digits + decimal.exponent;
    if decimal.digits == 0 || order < -45 { return binary::f32_of_bits(sign), true; }
    if order > 39 {
        return 0.0, goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, offset, "decimal overflows f32");
    }
    // Clinger's one-rounding path, performed in f32 itself. Integer and
    // powers through 10^10 are exactly representable in this precision.
    if decimal.digits <= 19 && decimal.mantissa <= 16777216 && decimal.exponent >= -10 && decimal.exponent <= 10 {
        var value: f32 = decimal.mantissa as! i32;
        let scale = float_text::POW10[abs(decimal.exponent)] as f32;
        if decimal.exponent < 0 { value /= scale; }
        else if decimal.exponent > 0 { value *= scale; }
        return if decimal.negative { -value } else { value }, true;
    }
    if decimal.digits <= 19 {
        if !goose_wire_workspace::work(ws, 64, offset) { return 0.0, false; }
        let bits, settled = goose_wire_numeric_ryu::eisel32(decimal.mantissa, decimal.exponent);
        if settled { return binary::f32_of_bits(bits | sign), true; }
    }
    let bits, ok = exact_bits(text, decimal, 23, 127, -149, 0x7F800000, ws, offset);
    return binary::f32_of_bits((bits as! u32) | sign), ok;
}
fn parse_f64(text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, offset: u64 = 0) -> f64, bool {
    let decimal, valid = scan(text, ws, offset);
    if !valid { return 0.0, false; }
    let sign: u64 = if decimal.negative { 0x8000000000000000 } else { 0 };
    let order = decimal.digits + decimal.exponent;
    if decimal.digits == 0 || order < -324 { return binary::f64_of_bits(sign), true; }
    if order > 309 {
        return 0.0, goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, offset, "decimal overflows f64");
    }
    if decimal.digits <= 19 {
        // Reuse the verified std Eisel-Lemire implementation (Lemire,
        // Number Parsing at a Gigabyte per Second, 2021). Subnormals,
        // overflow, ambiguous products and long inputs take the exact path.
        if !goose_wire_workspace::work(ws, 64, offset) { return 0.0, false; }
        let value, settled = float_text::eisel_lemire(decimal.mantissa, decimal.exponent);
        if settled { return if decimal.negative { -value } else { value }, true; }
    }
    let bits, ok = exact_bits(text, decimal, 52, 1023, -1074, 0x7FF0000000000000, ws, offset);
    return binary::f64_of_bits(bits | sign), ok;
}

// Preserve Goose's ordinary layout policy independently of Ryu digit selection.
fn append_binary<A>(out: A&, magnitude: u64, negative: bool, narrow: bool) -> bool {
    if negative { out.push('-'); }
    if magnitude == 0 { out.append("0.0"); return true; }
    var digits: u8[17] = [0; 17];
    var point = 0;
    let count = goose_wire_numeric_ryu::shortest(magnitude, narrow, digits, point);
    let exponent = point - 1;
    if exponent < -4 || exponent >= max(15, count) {
        out.push(digits[0]);
        if count > 1 { out.push('.'); out.append(digits[1..count]); }
        out.push('e');
        out.push(if exponent < 0 { '-' } else { '+' });
        if abs(exponent) < 10 { out.push('0'); }
        format(out, abs(exponent));
    } else if point <= 0 {
        out.append("0.");
        for i in -point { out.push('0'); }
        out.append(digits[..count]);
    } else {
        out.append(digits[..min(point, count)]);
        if count > point { out.push('.'); out.append(digits[point..count]); }
        else {
            for i in point - count { out.push('0'); }
            out.append(".0");
        }
    }
    return true;
}
fn append_f32<A>(out: A&, value: f32) -> bool {
    let bits = binary::bits_of_f32(value);
    let magnitude = bits & 0x7FFFFFFF;
    if magnitude >= 0x7F800000 { return false; }
    return append_binary(out, magnitude, bits >> 31 != 0, true);
}
fn append_f64<A>(out: A&, value: f64) -> bool {
    let bits = binary::bits_of_f64(value);
    let magnitude = bits & 0x7FFFFFFFFFFFFFFF;
    if magnitude >= 0x7FF0000000000000 { return false; }
    return append_binary(out, magnitude, bits >> 63 != 0, false);
}

// RFC 8785 / ECMAScript NumberToString layout over the same Ryu binary64
// digits. JCS deliberately collapses signed zero.
fn append_jcs_f64<A>(out: A&, value: f64) -> bool {
    if value != value || value - value != 0.0 { return false; }
    if value == 0.0 { out.push('0'); return true; }
    var digits: u8[17] = [0; 17];
    var point = 0;
    let count = goose_wire_numeric_ryu::shortest(binary::bits_of_f64(value) & 0x7FFFFFFFFFFFFFFF, false, digits, point);
    if value < 0.0 { out.push('-'); }
    if point > 0 && point <= 21 {
        let whole = min(point, count);
        out.append(digits[..whole]);
        if point < count { out.push('.'); out.append(digits[point..count]); }
        else { for i in point - count { out.push('0'); } }
    } else if point > -6 && point <= 0 {
        out.append("0.");
        for i in -point { out.push('0'); }
        out.append(digits[..count]);
    } else {
        out.push(digits[0]);
        if count > 1 { out.push('.'); out.append(digits[1..count]); }
        out.push('e');
        if point - 1 >= 0 { out.push('+'); }
        format(out, point - 1);
    }
    return true;
}

// Exact binary16 widening, preserving sign and payload bits. No floating
// arithmetic is used before constructing the binary32 result.
fn widen_half(bits: u16) -> f32 {
    let sign = ((bits as u32) & 0x8000) << 16;
    let exponent = (bits >> 10) & 31;
    var fraction: u32 = bits & 1023;
    if exponent == 31 { return binary::f32_of_bits(sign | 0x7F800000 | (fraction << 13)); }
    if exponent != 0 { return binary::f32_of_bits(sign | (((exponent as u32) + 112) << 23) | (fraction << 13)); }
    if fraction == 0 { return binary::f32_of_bits(sign); }
    var shift: u32 = 0;
    while fraction < 1024 { fraction <<= 1; shift++; }
    return binary::f32_of_bits(sign | ((113 - shift) << 23) | ((fraction & 1023) << 13));
}
