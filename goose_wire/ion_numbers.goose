namespace goose_wire_ion;
import std;
import binary;
import model;
import workspace;
import tape;
namespace t = goose_wire_tape;
import error;
import number;
import integer;
import ion_types;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace e = goose_wire_error;
namespace n = goose_wire_number;
namespace big = goose_wire_integer;

// Grouped radix conversion, https://gmplib.org/manual/Radix-to-Binary.html
// and https://gmplib.org/manual/Binary-to-Radix.html. Use 10^9 decimal
// limbs and 2^28 binary limbs (four VarInt digits). Bill each multiply-add,
// including the quadratic cases, and release limbs as soon as packed.
fn mul_add(ws: w::DecodeWorkspace&, base: i64, scale: u64, addend: u64, radix: u64, at: u64) -> bool {
    var carry = addend;
    for i in base..ws.indices.len {
        if !w::work(ws, 1, at) { return false; }
        let full = ws.indices[i] * scale + carry;
        ws.indices[i] = (full % radix) as u32; carry = full / radix;
    }
    while carry != 0 {
        if !w::reserve(ws, 4, at) { return false; }
        ws.indices.push((carry % radix) as u32); carry /= radix;
    }
    return true;
}
fn pop_limbs(ws: w::DecodeWorkspace&, base: i64, at: u64) -> bool {
    let count = ws.indices.len - base;
    ws.indices.resize(base, 0);
    return w::release_scratch(ws, count as u64 * 4, at);
}
fn numeric_space(ws: w::DecodeWorkspace&, count: u64, at: u64) -> bool {
    return w::admit_native_bytes(ws, ws.bytes.len as u64, count, at) && w::reserve(ws, count, at);
}
fn decimal_digits(data: const u8[:], bits: i64, sign: bool, ws: w::DecodeWorkspace&, at: u64) -> bool {
    let base = ws.indices.len;
    var word: u64 = 0;
    var width = 0;
    for c, i in data {
        if !w::work(ws, 1, at) { return false; }
        let mask: u8 = if bits == 7 { 127 } else { 255 };
        let digit = c & (if i == 0 && sign { mask >> 1 } else { mask });
        word = (word << bits) | digit; width += bits;
        if width + bits > 32 || i == data.len - 1 {
            if !mul_add(ws, base, (1 as u64) << width, word, 1000000000, at) { return false; }
            width = 0; word = 0;
        }
    }
    if ws.indices.len == base {
        if !numeric_space(ws, 1, at) { return false; }
        ws.bytes.push('0'); return true;
    }
    var i = ws.indices.len;
    while i > base {
        i--;
        var digits: u8[..9] = [];
        format(digits, ws.indices[i]);
        let size = if i + 1 == ws.indices.len { digits.len } else { 9 };
        if !numeric_space(ws, size as u64, at) { return false; }
        for j in size - digits.len { ws.bytes.push('0'); }
        ws.bytes.append(digits);
    }
    return pop_limbs(ws, base, at);
}
fn digit(c: u8) -> u8 {
    if ascii::is_digit(c) { return c - '0'; }
    if c >= 'a' && c <= 'f' { return c - 'a' + 10; }
    if c >= 'A' && c <= 'F' { return c - 'A' + 10; }
    return 255;
}
fn pack_digits(data: const u8[:], radix: u8, ws: w::DecodeWorkspace&, at: u64) -> bool {
    let base = ws.indices.len;
    // Power-of-two input is bit packing, not a quadratic base conversion.
    if radix == 2 || radix == 16 {
        let bits = if radix == 2 { 1 } else { 4 };
        // Leading zeroes are unrestricted in binary and hexadecimal. Don't
        // allocate limbs for padding only to discard them after packing.
        var first = 0;
        while first < data.len && (data[first] == '0' || data[first] == '_') {
            if !w::work(ws, 1, at) { return false; }
            first++;
        }
        var packed: u32 = 0;
        var shift = 0;
        var i = data.len;
        while i > first {
            if !w::work(ws, 1, at) { return false; }
            i--;
            if data[i] == '_' { continue; }
            packed |= digit(data[i]) as u32 << shift;
            shift += bits;
            if shift == 28 {
                if !w::reserve(ws, 4, at) { return false; }
                ws.indices.push(packed); packed = 0; shift = 0;
            }
        }
        if packed != 0 {
            if !w::reserve(ws, 4, at) { return false; }
            ws.indices.push(packed);
        }
        return true;
    }
    var word: u64 = 0;
    var scale: u64 = 1;
    for c in data {
        if !w::work(ws, 1, at) { return false; }
        if c == '.' || c == '_' { continue; }
        word = word * radix + digit(c); scale *= radix;
        if scale >= 0x10000000 {
            if !mul_add(ws, base, scale, word, 0x10000000, at) { return false; }
            word = 0; scale = 1;
        }
    }
    return scale == 1 || mul_add(ws, base, scale, word, 0x10000000, at);
}
// Coefficients are sign-magnitude, whereas integer signs live in the type.
fn magnitude_bytes(ws: w::DecodeWorkspace&, base: i64, signed: bool, negative: bool, at: u64) -> bool {
    var i = ws.indices.len;
    if i == base {
        if signed && negative {
            if !numeric_space(ws, 1, at) { return false; }
            ws.bytes.push(128);
        }
        return true;
    }
    let high = ws.indices[i - 1];
    let total = (i - base - 1) * 28 + (64 - clz(high));
    let size = (total + (if signed { 8 } else { 7 })) / 8;
    if !numeric_space(ws, size as u64, at) { return false; }
    let dest = ws.bytes.len;
    var buffered = size * 8 - total;
    var word: u64 = 0;
    while i > base {
        i--;
        if !w::work(ws, 4, at) { return false; }
        word = (word << 28) | ws.indices[i];
        buffered += if i == ws.indices.len - 1 { 64 - clz(high) } else { 28 };
        while buffered >= 8 { buffered -= 8; ws.bytes.push((word >> buffered) as! u8); }
    }
    if signed && negative { ws.bytes[dest] |= 128; }
    return pop_limbs(ws, base, at);
}
fn pack_exponent(data: const u8[:], fraction: i64, ws: w::DecodeWorkspace&, at: u64) -> bool {
    let base = ws.indices.len;
    var neg = data.len > 0 && data[0] == '-';
    let skip = if neg || data.len > 0 && data[0] == '+' { 1 } else { 0 };
    if !pack_digits(data[skip..], 10, ws, at) { return false; }
    // Cover every fractional suffix admitted by MAX_NUMERIC_BYTES (2^57)
    // before using unsigned multi-limb subtraction for larger exponents.
    if ws.indices.len - base <= 2 || ws.indices.len - base == 3 && ws.indices[base + 2] <= 1 {
        var v = 0;
        if ws.indices.len > base { v = ws.indices[base]; }
        if ws.indices.len > base + 1 { v += ws.indices[base + 1] as i64 << 28; }
        if ws.indices.len > base + 2 { v += ws.indices[base + 2] as i64 << 56; }
        v = (if neg { -v } else { v }) - fraction;
        var tmp: u8[..10] = [];
        put_var(tmp, abs(v) as u64, true, v < 0);
        if !numeric_space(ws, tmp.len as u64, at) { return false; }
        ws.bytes.append(tmp);
        return pop_limbs(ws, base, at);
    }
    if neg {
        if !mul_add(ws, base, 1, fraction as u64, 0x10000000, at) { return false; }
    } else {
        var borrow = fraction as u64;
        for i in base..ws.indices.len {
            if borrow == 0 { break; }
            if !w::work(ws, 1, at) { return false; }
            let sub = (borrow & 0xFFFFFFF) as u32;
            borrow >>= 28;
            if ws.indices[i] < sub { borrow++; ws.indices[i] += 0x10000000; }
            ws.indices[i] -= sub;
        }
    }
    let first = ws.bytes.len;
    var i = ws.indices.len;
    while i > base {
        i--;
        if !w::work(ws, 4, at) { return false; }
        for j in 4 {
            let part = ((ws.indices[i] >> (21 - 7 * j)) & 127) as u8;
            if ws.bytes.len == first {
                if part == 0 { continue; }
                if part >= 64 { if !numeric_space(ws, 1, at) { return false; } ws.bytes.push(0); }
            }
            if !numeric_space(ws, 1, at) { return false; }
            ws.bytes.push(part);
        }
    }
    if neg { ws.bytes[first] |= 64; }
    ws.bytes[ws.bytes.len - 1] |= 128;
    return pop_limbs(ws, base, at);
}
fn pack_decimal(text: const u8[:], ws: w::DecodeWorkspace&, at: u64) -> bool {
    let negative = text[0] == '-';
    var dot = -1;
    var end = text.len;
    for c, i in text {
        if !w::work(ws, 1, at) { return false; }
        if c == '.' { dot = i; }
        if c == 'e' || c == 'E' { end = i; break; }
    }
    let fraction = if dot < 0 { 0 } else { end - dot - 1 };
    let exp = if end == text.len { end } else { end + 1 };
    let base = ws.indices.len;
    let begin = if negative { 1 } else { 0 };
    return pack_exponent(text[exp..], fraction, ws, at) && pack_digits(text[begin..end], 10, ws, at) &&
        magnitude_bytes(ws, base, true, negative, at);
}
fn decimal_value(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, r: Reader&, start: i64, data: const u8[:]) -> bool {
    if data.len == 0 { return bytes_token(doc, ws, r, start, m::DECIMAL, 5, "0e0"); }
    var i = 0;
    while i < data.len && data[i] < 128 {
        if !w::work(ws, 1, start as u64) { return false; }
        i++;
    }
    if i == data.len { return short_input(ws, r); }
    i++;
    let dest = ws.bytes.len;
    if !numeric_space(ws, 3, start as u64) { return false; }
    if i < data.len && data[i] >= 128 { ws.bytes.push('-'); }
    if !decimal_digits(data[i..], 8, true, ws, start as u64) { return false; }
    ws.bytes.push('e');
    if data[0] & 64 != 0 { ws.bytes.push('-'); }
    if !decimal_digits(data[..i], 7, true, ws, start as u64) { return false; }
    return n::admit_bytes(0, (ws.bytes.len - dest) as u64, ws, start as u64) &&
        bytes_token(doc, ws, r, start, m::DECIMAL, 5, ws.bytes[dest..]);
}
fn integer_value(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, r: Reader&, start: i64, data: const u8[:], negative: bool, binary_input: bool) -> bool {
    var i = 0;
    while i < data.len && data[i] == 0 { if !w::work(ws, 1, start as u64) { return false; } i++; }
    if i == data.len && negative && binary_input { return syntax(ws, r, "negative zero Ion integer"); }
    let bytes = data[i..];
    if bytes.len <= 16 {
        var v = big::UInt128 { 0, 0 };
        for c in bytes { v = big::shift_left(v, 8); v.lo |= c; }
        if !negative || bytes.len == 0 {
            return add(doc, ws, r, m::Token { kind: if v.hi == 0 { m::U64 } else { m::U128 }, flags: 2, a: v.lo, b: v.hi }, start);
        }
        let signed, fits = big::signed_magnitude(v, true);
        if fits {
            let narrow, native = big::to_i64(signed);
            return add(doc, ws, r, m::Token { kind: if native { m::I64 } else { m::I128 }, flags: 2, a: signed.lo, b: signed.hi }, start);
        }
    }
    return bytes_token(doc, ws, r, start, m::EXTENSION, if negative { 3 } else { 2 }, bytes);
}
fn check_digits(text: const u8[:], i: i64&, radix: u8, required: bool, normalize: bool&, ws: w::DecodeWorkspace&, r: Reader&) -> bool {
    let first = i;
    while i < text.len && digit(text[i]) < radix {
        if !w::work(ws, 1, r.pos as u64) { return false; }
        i++;
        if i < text.len && text[i] == '_' {
            normalize = true;
            i++;
            if i == text.len || digit(text[i]) >= radix { return syntax(ws, r, "misplaced numeric separator"); }
        }
    }
    return i > first || !required || syntax(ws, r, "expected numeric digits");
}
fn number_text(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, r: Reader&, start: i64, data: const u8[:]) -> bool {
    let negative = data[0] == '-';
    var i = if negative { 1 } else { 0 };
    let radix: u8 = if data.len - i >= 2 && data[i] == '0' && (data[i+1] | 32) == 'x' { 16 }
        else if data.len - i >= 2 && data[i] == '0' && (data[i+1] | 32) == 'b' { 2 } else { 10 };
    if radix != 10 { i += 2; }
    let digits = i;
    var normalize = false;
    if !check_digits(data, i, radix, true, normalize, ws, r) { return false; }
    if radix == 10 && data[digits] == '0' && i - digits != 1 { return syntax(ws, r, "leading Ion numeric zero"); }
    if i == data.len {
        if radix == 10 && !normalize && data.len <= 40 {
            let value, ok = n::integer_token(data, m::Format.Ion);
            if ok && !(negative && value.a == 0 && value.b == 0) {
                var token = value; token.flags = 2; return add(doc, ws, r, token, start);
            }
        }
        let base = ws.indices.len;
        let dest = ws.bytes.len;
        return pack_digits(data[digits..], radix, ws, start as u64) && magnitude_bytes(ws, base, false, false, start as u64) &&
            integer_value(doc, ws, r, start, ws.bytes[dest..], negative, false);
    }
    if radix != 10 { return syntax(ws, r, "non-radix digit in Ion integer"); }
    var empty_dot = -1;
    if data[i] == '.' {
        i++;
        let next = i;
        if !check_digits(data, i, 10, false, normalize, ws, r) { return false; }
        if i == next { empty_dot = i - 1; normalize = true; }
    }
    var floating = false;
    var possible_overflow = false;
    if i < data.len && ((data[i] | 32) == 'd' || (data[i] | 32) == 'e') {
        floating = (data[i] | 32) == 'e'; i++;
        if !floating { normalize = true; }
        if i < data.len && (data[i] == '+' || data[i] == '-') { i++; }
        let first = i;
        if !check_digits(data, i, 10, true, normalize, ws, r) { return false; }
        // The adjusted exponent cannot exceed mantissa length plus a
        // positive explicit exponent. Only decade 308 and above can overflow.
        possible_overflow = first + 99 >= 309 || i - first > 2 && data[first-1] != '-';
    }
    if i != data.len { return syntax(ws, r, "invalid Ion numeric suffix"); }
    let dest = ws.bytes.len;
    if normalize {
        if !numeric_space(ws, data.len as u64, start as u64) { return false; }
        for c, j in data {
            if !w::work(ws, 1, start as u64) { return false; }
            if c != '_' && j != empty_dot { ws.bytes.push(if (c | 32) == 'd' { 'e' } else { c }); }
        }
    }
    let text = if normalize { ws.bytes[dest..] } else { data };
    if !floating { return bytes_token(doc, ws, r, start, m::DECIMAL, 5, text); }
    if possible_overflow {
        // IEEE round-to-nearest overflow produces signed infinity in Ion.
        // For decade 308 compare at the actual rounding boundary via the
        // shared exact rational kernel, not a truncated decimal threshold.
        let decimal, valid = n::scan(text, ws, start as u64);
        if !valid { return false; }
        let order = decimal.digits + decimal.exponent;
        if decimal.digits != 0 && order >= 309 {
            var bits: u64 = 0x7ff0000000000000;
            if order == 309 {
                let rounded, converted = n::exact_bits(text, decimal, 52, 1023, -1074,
                    0xFFFFFFFFFFFFFFFF, ws, start as u64);
                if !converted { return false; }
                bits = min(bits, rounded);
            }
            if negative { bits |= 0x8000000000000000; }
            return add(doc, ws, r, m::Token { kind: m::F64, flags: 4, a: bits }, start);
        }
    }
    let v, ok = n::parse_f64(text, ws, start as u64);
    return ok && add(doc, ws, r, m::Token { kind: m::F64, flags: 4, a: binary::bits_of_f64(v) }, start);
}
