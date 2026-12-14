namespace goose_wire_integer;
import std;
import binary;

struct UInt128 { lo: u64, hi: u64 }
struct Int128 { lo: u64, hi: u64 }

// Conversions are checked before narrowing. as! only reinterprets signed bits.
fn from_u64(value: u64) -> UInt128 { UInt128 { value, 0 } }
fn from_i64(value: i64) -> Int128 {
    Int128 { value as! u64, if value < 0 { 0xFFFFFFFFFFFFFFFF } else { 0 } }
}

fn to_unsigned(value: Int128) -> UInt128, bool {
    if value.hi >> 63 != 0 { return UInt128 { 0, 0 }, false; }
    return UInt128 { value.lo, value.hi }, true;
}

fn to_signed(value: UInt128) -> Int128, bool {
    if value.hi >> 63 != 0 { return Int128 { 0, 0 }, false; }
    return Int128 { value.lo, value.hi }, true;
}

fn to_u64(value: UInt128) -> u64, bool {
    if value.hi != 0 { return 0, false; }
    return value.lo, true;
}

fn to_u64(value: Int128) -> u64, bool {
    if value.hi != 0 { return 0, false; }
    return value.lo, true;
}

fn to_i64(value: UInt128) -> i64, bool {
    if value.hi != 0 || value.lo > 0x7FFFFFFFFFFFFFFF { return 0, false; }
    return value.lo as i64, true;
}

fn to_i64(value: Int128) -> i64, bool {
    if value.hi == 0 && value.lo <= 0x7FFFFFFFFFFFFFFF {
        return value.lo as i64, true;
    }
    if value.hi == 0xFFFFFFFFFFFFFFFF && value.lo >= 0x8000000000000000 {
        return value.lo as! i64, true;
    }
    return 0, false;
}

fn to_u8<T>(value: T) -> u8, bool {
    let wide, ok = to_u64(value);
    if !ok || wide > 255 { return 0, false; }
    return wide as u8, true;
}

fn to_u16<T>(value: T) -> u16, bool {
    let wide, ok = to_u64(value);
    if !ok || wide > 65535 { return 0, false; }
    return wide as u16, true;
}

fn to_u32<T>(value: T) -> u32, bool {
    let wide, ok = to_u64(value);
    if !ok || wide > 4294967295 { return 0, false; }
    return wide as u32, true;
}

fn to_i8<T>(value: T) -> i8, bool {
    let wide, ok = to_i64(value);
    if !ok || wide < -128 || wide > 127 { return 0, false; }
    return wide as i8, true;
}

fn to_i16<T>(value: T) -> i16, bool {
    let wide, ok = to_i64(value);
    if !ok || wide < -32768 || wide > 32767 { return 0, false; }
    return wide as i16, true;
}

fn to_i32<T>(value: T) -> i32, bool {
    let wide, ok = to_i64(value);
    if !ok || wide < -2147483648 || wide > 2147483647 { return 0, false; }
    return wide as i32, true;
}

fn compare(a: UInt128, b: UInt128) -> i32 {
    if a.hi < b.hi { return -1; }
    if a.hi > b.hi { return 1; }
    if a.lo < b.lo { return -1; }
    if a.lo > b.lo { return 1; }
    return 0;
}

fn compare(a: Int128, b: Int128) -> i32 {
    // Bias the sign bit to order the two's-complement high limbs.
    return compare(UInt128 { a.lo, a.hi ^ 0x8000000000000000 },
                   UInt128 { b.lo, b.hi ^ 0x8000000000000000 });
}

fn shift_left(a: UInt128, count: u32) -> UInt128 {
    if count >= 128 { return UInt128 { 0, 0 }; }
    if count == 0 { return a; }
    if count >= 64 { return UInt128 { 0, a.lo << (count - 64) }; }
    return UInt128 { a.lo << count, (a.hi << count) | (a.lo >> (64 - count)) };
}

fn shift_right(a: UInt128, count: u32) -> UInt128 {
    if count >= 128 { return UInt128 { 0, 0 }; }
    if count == 0 { return a; }
    if count >= 64 { return UInt128 { a.hi >> (count - 64), 0 }; }
    return UInt128 { (a.lo >> count) | (a.hi << (64 - count)), a.hi >> count };
}

// Left shifts discard high bits; signed right shifts extend the sign bit.
fn shift_left(a: Int128, count: u32) -> Int128 {
    let bits = shift_left(UInt128 { a.lo, a.hi }, count);
    return Int128 { bits.lo, bits.hi };
}

fn shift_right(a: Int128, count: u32) -> Int128 {
    if count == 0 { return a; }
    let fill: u64 = if a.hi >> 63 != 0 { 0xFFFFFFFFFFFFFFFF } else { 0 };
    if count >= 128 { return Int128 { fill, fill }; }
    if count == 64 { return Int128 { a.hi, fill }; }
    if count > 64 {
        return Int128 { (a.hi >> (count - 64)) | (fill << (128 - count)), fill };
    }
    return Int128 { (a.lo >> count) | (a.hi << (64 - count)),
                    (a.hi >> count) | (fill << (64 - count)) };
}

// Internal modular sum plus carry; every intermediate fits a native u64.
fn add_carry(a: UInt128, b: UInt128) -> UInt128, bool {
    let low0 = (a.lo & 0xFFFFFFFF) + (b.lo & 0xFFFFFFFF);
    let low1 = (a.lo >> 32) + (b.lo >> 32) + (low0 >> 32);
    let carry = low1 >> 32;
    let high0 = (a.hi & 0xFFFFFFFF) + (b.hi & 0xFFFFFFFF) + carry;
    let high1 = (a.hi >> 32) + (b.hi >> 32) + (high0 >> 32);
    return UInt128 { (low1 << 32) | (low0 & 0xFFFFFFFF),
                     (high1 << 32) | (high0 & 0xFFFFFFFF) }, high1 >> 32 != 0;
}

// Checked arithmetic returns zero and false, never a wrapped result.
fn add(a: UInt128, b: UInt128) -> UInt128, bool {
    let value, overflow = add_carry(a, b);
    if overflow { return UInt128 { 0, 0 }, false; }
    return value, true;
}

fn add(a: Int128, b: Int128) -> Int128, bool {
    let bits, carry = add_carry(UInt128 { a.lo, a.hi }, UInt128 { b.lo, b.hi });
    if ((a.hi ^ bits.hi) & (b.hi ^ bits.hi)) >> 63 != 0 {
        return Int128 { 0, 0 }, false;
    }
    return Int128 { bits.lo, bits.hi }, true;
}

fn subtract(a: UInt128, b: UInt128) -> UInt128, bool {
    if compare(a, b) < 0 { return UInt128 { 0, 0 }, false; }
    if a.lo >= b.lo { return UInt128 { a.lo - b.lo, a.hi - b.hi }, true; }
    return UInt128 { 0xFFFFFFFFFFFFFFFF - (b.lo - a.lo) + 1,
                     a.hi - b.hi - 1 }, true;
}

// Bitwise two's-complement negation is defined even for the signed minimum.
fn negate_bits(value: UInt128) -> UInt128 {
    let bits, carry = add_carry(UInt128 { ~value.lo, ~value.hi }, UInt128 { 1, 0 });
    return bits;
}

fn negate(value: Int128) -> Int128, bool {
    if value.lo == 0 && value.hi == 0x8000000000000000 {
        return Int128 { 0, 0 }, false;
    }
    let bits = negate_bits(UInt128 { value.lo, value.hi });
    return Int128 { bits.lo, bits.hi }, true;
}

fn subtract(a: Int128, b: Int128) -> Int128, bool {
    let bits, carry = add_carry(UInt128 { a.lo, a.hi },
                               negate_bits(UInt128 { b.lo, b.hi }));
    if ((a.hi ^ b.hi) & (a.hi ^ bits.hi)) >> 63 != 0 {
        return Int128 { 0, 0 }, false;
    }
    return Int128 { bits.lo, bits.hi }, true;
}

fn magnitude(value: Int128) -> UInt128 {
    let bits = UInt128 { value.lo, value.hi };
    if value.hi >> 63 != 0 { return negate_bits(bits); }
    return bits;
}

fn signed_magnitude(value: UInt128, negative: bool) -> Int128, bool {
    let limit = UInt128 { if negative { 0 } else { 0xFFFFFFFFFFFFFFFF },
                         if negative { 0x8000000000000000 } else { 0x7FFFFFFFFFFFFFFF } };
    if compare(value, limit) > 0 { return Int128 { 0, 0 }, false; }
    let bits = if negative { negate_bits(value) } else { value };
    return Int128 { bits.lo, bits.hi }, true;
}

fn multiply_ten(a: UInt128) -> UInt128, bool {
    let carry, lo = float_text::mul_wide(a.lo, 10);
    let overflow, hi = float_text::mul_wide(a.hi, 10);
    if overflow != 0 || hi > 0xFFFFFFFFFFFFFFFF - carry {
        return UInt128 { 0, 0 }, false;
    }
    return UInt128 { lo, hi + carry }, true;
}

fn multiply_ten(a: Int128) -> Int128, bool {
    let product, ok = multiply_ten(magnitude(a));
    if !ok { return Int128 { 0, 0 }, false; }
    return signed_magnitude(product, a.hi >> 63 != 0);
}

// Four base-2^32 division steps keep every numerator within u64.
fn divide_ten(a: UInt128) -> UInt128, u32 {
    let n3 = a.hi >> 32;
    let q3 = n3 / 10;
    let n2 = ((n3 % 10) << 32) | (a.hi & 0xFFFFFFFF);
    let q2 = n2 / 10;
    let n1 = ((n2 % 10) << 32) | (a.lo >> 32);
    let q1 = n1 / 10;
    let n0 = ((n1 % 10) << 32) | (a.lo & 0xFFFFFFFF);
    return UInt128 { (q1 << 32) | (n0 / 10), (q3 << 32) | q2 }, (n0 % 10) as u32;
}

// Signed quotient truncates toward zero; remainder has the dividend's sign.
fn divide_ten(a: Int128) -> Int128, i32 {
    let quotient, remainder = divide_ten(magnitude(a));
    let negative = a.hi >> 63 != 0;
    let bits = if negative { negate_bits(quotient) } else { quotient };
    let digit = remainder as i32;
    return Int128 { bits.lo, bits.hi }, if negative { -digit } else { digit };
}

// Numeric grammar is digits only; a format scanner enforces leading-zero policy.
fn parse_magnitude(text: const u8[:], limit: UInt128) -> UInt128, bool {
    var value = UInt128 { 0, 0 };
    if text.len == 0 { return value, false; }
    let threshold, last_digit = divide_ten(limit);
    for ch in text {
        if ch < '0' || ch > '9' { return UInt128 { 0, 0 }, false; }
        let order = compare(value, threshold);
        if order > 0 || (order == 0 && ch - '0' > last_digit) {
            return UInt128 { 0, 0 }, false;
        }
        let scaled, fits = multiply_ten(value);
        if !fits { return UInt128 { 0, 0 }, false; }
        let next, valid = add(scaled, UInt128 { ch - '0', 0 });
        if !valid { return UInt128 { 0, 0 }, false; }
        value = next;
    }
    return value, true;
}

fn parse_decimal(text: const u8[:]) -> UInt128, bool {
    return parse_magnitude(text, UInt128 { 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF });
}

// A leading minus is accepted, not plus or whitespace. -0 becomes integer zero.
fn parse_signed_decimal(text: const u8[:]) -> Int128, bool {
    if text.len == 0 { return Int128 { 0, 0 }, false; }
    let negative = text[0] == '-';
    let digits = if negative { text[1..] } else { text };
    let limit = UInt128 { if negative { 0 } else { 0xFFFFFFFFFFFFFFFF },
                         if negative { 0x8000000000000000 } else { 0x7FFFFFFFFFFFFFFF } };
    let value, ok = parse_magnitude(digits, limit);
    if !ok { return Int128 { 0, 0 }, false; }
    let bits = if negative { negate_bits(value) } else { value };
    return Int128 { bits.lo, bits.hi }, true;
}

fn append_decimal<A>(out: A&, value: UInt128) {
    var digits: u8[..39] = [];
    var remaining = value;
    while true {
        let quotient, remainder = divide_ten(remaining);
        digits.push(('0' + remainder) as u8);
        remaining = quotient;
        if remaining.lo == 0 && remaining.hi == 0 { break; }
    }
    var i = digits.len;
    while i > 0 { i--; out.push(digits[i]); }
}

fn append_decimal<A>(out: A&, value: Int128) {
    if value.hi >> 63 != 0 { out.push('-'); }
    append_decimal(out, magnitude(value));
}

fn zigzag_encode(value: Int128) -> UInt128 {
    let bits = shift_left(UInt128 { value.lo, value.hi }, 1);
    if value.hi >> 63 != 0 { return UInt128 { ~bits.lo, ~bits.hi }; }
    return bits;
}

fn zigzag_decode(value: UInt128) -> Int128 {
    let bits = shift_right(value, 1);
    if value.lo & 1 != 0 { return Int128 { ~bits.lo, ~bits.hi }; }
    return Int128 { bits.lo, bits.hi };
}

// Entire 16-byte fields are checked before reading either limb.
fn read_u128le(data: const u8[:], at: i64) -> UInt128, bool {
    if !binary::range_ok(data, at, 16) { return UInt128 { 0, 0 }, false; }
    return UInt128 { binary::u64le(data, at), binary::u64le(data, at + 8) }, true;
}

fn read_u128be(data: const u8[:], at: i64) -> UInt128, bool {
    if !binary::range_ok(data, at, 16) { return UInt128 { 0, 0 }, false; }
    return UInt128 { binary::u64be(data, at + 8), binary::u64be(data, at) }, true;
}

fn read_i128le(data: const u8[:], at: i64) -> Int128, bool {
    let bits, ok = read_u128le(data, at);
    return Int128 { bits.lo, bits.hi }, ok;
}

fn read_i128be(data: const u8[:], at: i64) -> Int128, bool {
    let bits, ok = read_u128be(data, at);
    return Int128 { bits.lo, bits.hi }, ok;
}

fn read_u128le(reader: binary::Reader&) -> UInt128, bool {
    let value, ok = read_u128le(reader.data, reader.pos);
    return value, binary::advance(reader, ok, 16);
}

fn read_u128be(reader: binary::Reader&) -> UInt128, bool {
    let value, ok = read_u128be(reader.data, reader.pos);
    return value, binary::advance(reader, ok, 16);
}

fn read_i128le(reader: binary::Reader&) -> Int128, bool {
    let value, ok = read_i128le(reader.data, reader.pos);
    return value, binary::advance(reader, ok, 16);
}

fn read_i128be(reader: binary::Reader&) -> Int128, bool {
    let value, ok = read_i128be(reader.data, reader.pos);
    return value, binary::advance(reader, ok, 16);
}

fn write_u128le(out: u8[>..]&, value: UInt128) {
    binary::write_u64le(out, value.lo);
    binary::write_u64le(out, value.hi);
}

fn write_u128be<A>(out: A&, value: UInt128) {
    for i in 16 {
        let limb = if i < 8 { value.hi } else { value.lo };
        out.push(((limb >> ((7 - (i % 8)) * 8)) & 255) as u8);
    }
}

fn write_i128le(out: u8[>..]&, value: Int128) {
    write_u128le(out, UInt128 { value.lo, value.hi });
}

fn write_i128be(out: u8[>..]&, value: Int128) {
    write_u128be(out, UInt128 { value.lo, value.hi });
}
