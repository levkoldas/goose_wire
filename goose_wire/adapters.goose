namespace goose_wire_adapters;
import std;
import base64;
import model;
import error;
import workspace;
import integer;

// Contracts: design section 20; RFC 4648 sections 3–5, RFC 9562 section 4,
// and the restricted RFC3339TextNano profile (RFC 3339 sections 4.2–4.3).
// Decode functions charge input/work and heap byte results; encode functions
// charge output/work. Fixed-size scalar values and decimal limbs stay inline.
// https://www.rfc-editor.org/rfc/rfc4648
// https://www.rfc-editor.org/rfc/rfc9562
// https://www.rfc-editor.org/rfc/rfc3339
// Scalar adapters append only after complete validation and budget admission.
// Errors own their text/path through DecodeWorkspace; no source lease escapes.
fn invalid(ws: goose_wire_workspace::DecodeWorkspace&, category: goose_wire_error::Category,
           offset: u64, detail: const u8[:]) -> bool {
    return goose_wire_workspace::fail(ws, category, offset, detail);
}
fn input(ws: goose_wire_workspace::DecodeWorkspace&, text: const u8[:], numeric: bool = false) -> bool {
    if ws.error.category != goose_wire_error::Category.None { return false; }
    let limit = if numeric { ws.limits.numeric_bytes } else { ws.limits.string_bytes };
    // Numeric scans retain arithmetic headroom for scale and work calculations.
    if text.len as u64 > limit || (numeric && text.len > 0x1FFFFFFFFFFFFFFF) {
        return invalid(ws, goose_wire_error::Category.LimitExceeded, 0, "adapter input length exceeded");
    }
    return goose_wire_workspace::admit_input(ws, text.len as u64, 0) &&
           goose_wire_workspace::work(ws, text.len as u64 + 1, 0);
}
fn output(ws: goose_wire_workspace::DecodeWorkspace&, out: const u8[:], count: u64) -> bool {
    if ws.error.category != goose_wire_error::Category.None { return false; }
    if count > 0x7FFFFFFFFFFFFFFF - out.len as u64 ||
       !goose_wire_model::within(ws.accounting.output_bytes, count, ws.limits.output_bytes) {
        return invalid(ws, goose_wire_error::Category.LimitExceeded, 0, "adapter output length exceeded");
    }
    if !goose_wire_workspace::work(ws, count + 1, 0) { return false; }
    ws.accounting.output_bytes += count;
    return true;
}
fn result(ws: goose_wire_workspace::DecodeWorkspace&, out: const u8[:], count: u64) -> bool {
    if count > 0x7FFFFFFFFFFFFFFF - out.len as u64 ||
       !goose_wire_model::within(ws.accounting.result_bytes, count, ws.limits.result_bytes) {
        return invalid(ws, goose_wire_error::Category.LimitExceeded, 0, "adapter result length exceeded");
    }
    return goose_wire_workspace::reserve_result(ws, count, 0);
}

enum Base64Alphabet { Standard, URLSafe }
struct Base64Profile {
    alphabet: Base64Alphabet = Base64Alphabet.Standard,
    padded: bool = true
}
fn base64_value(c: u8, alphabet: Base64Alphabet) -> u8 {
    if alphabet == Base64Alphabet.URLSafe {
        if c == '-' { return 62; }
        if c == '_' { return 63; }
        if c == '+' || c == '/' { return 255; }
    }
    return base64::value(c);
}
fn base64_symbol(c: u8, alphabet: Base64Alphabet) -> u8 {
    if alphabet == Base64Alphabet.URLSafe {
        if c == 62 { return '-'; }
        if c == 63 { return '_'; }
    }
    return base64::symbol(c);
}
fn base64_encode(out: u8[>..]&, source: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&,
                 profile: Base64Profile = Base64Profile {}) -> bool {
    let groups = source.len as u64 / 3;
    let tail = source.len % 3;
    let extra: u64 = if tail == 0 { 0 } else if profile.padded { 4 } else { tail as u64 + 1 };
    if groups > (0x7FFFFFFFFFFFFFFF - extra) / 4 {
        return invalid(ws, goose_wire_error::Category.LimitExceeded, 0, "base64 length overflow");
    }
    let count = groups * 4 + extra;
    if !output(ws, out, count) { return false; }
    let start = out.len;
    var at: i64 = 0;
    while at < source.len {
        // Whole quanta except for the last block: padding belongs only there.
        let end = at + min(192, source.len - at);
        let before = out.len;
        base64_block(out, source[at..end], profile);
        if !goose_wire_workspace::cancellation_probe(ws, (out.len - before) as u64, end as u64) {
            out.resize(start);
            ws.accounting.output_bytes -= count;
            return false;
        }
        at = end;
    }
    return true;
}
fn base64_block(out: u8[>..]&, source: const u8[:], profile: Base64Profile) {
    if profile.alphabet == Base64Alphabet.Standard && profile.padded {
        base64::encode(out, source);
        return;
    }
    var i: i64 = 0;
    while source.len - i >= 3 {
        out.push(base64_symbol(source[i] >> 2, profile.alphabet));
        out.push(base64_symbol((source[i] & 3) << 4 | source[i + 1] >> 4, profile.alphabet));
        out.push(base64_symbol((source[i + 1] & 15) << 2 | source[i + 2] >> 6, profile.alphabet));
        out.push(base64_symbol(source[i + 2] & 63, profile.alphabet));
        i += 3;
    }
    if i < source.len {
        out.push(base64_symbol(source[i] >> 2, profile.alphabet));
        let b: u8 = if source.len - i == 2 { source[i + 1] } else { 0 };
        out.push(base64_symbol((source[i] & 3) << 4 | b >> 4, profile.alphabet));
        if source.len - i == 2 { out.push(base64_symbol((b & 15) << 2, profile.alphabet)); }
        else if profile.padded { out.push('='); }
        if profile.padded { out.push('='); }
    }
}
fn base64_decode(out: u8[>..]&, text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&,
                 profile: Base64Profile = Base64Profile {},
                 expected_bytes: u64 = 0xFFFFFFFFFFFFFFFF) -> bool {
    if !input(ws, text) { return false; }
    var digits = text.len;
    if profile.padded {
        if text.len % 4 != 0 {
            return invalid(ws, goose_wire_error::Category.InvalidLength, 0, "padded base64 requires groups of four");
        }
        if digits > 0 && text[digits - 1] == '=' { digits--; }
        if digits > 0 && text[digits - 1] == '=' { digits--; }
    }
    let remainder = digits % 4;
    if remainder == 1 || (profile.padded && text.len - digits > 0 && remainder == 0) {
        return invalid(ws, goose_wire_error::Category.InvalidLength, digits as u64, "impossible base64 length");
    }
    var at: i64 = 0;
    while at < digits {
        let end = at + min(256, digits - at);
        for i in at..end {
            if base64_value(text[i], profile.alphabet) == 255 {
                return invalid(ws, goose_wire_error::Category.InvalidText, i as u64, "nonalphabet base64 byte");
            }
        }
        if !goose_wire_workspace::cancellation_probe(ws, (end - at) as u64, end as u64) { return false; }
        at = end;
    }
    if remainder == 2 && (base64_value(text[digits - 1], profile.alphabet) & 15) != 0 ||
       remainder == 3 && (base64_value(text[digits - 1], profile.alphabet) & 3) != 0 {
        return invalid(ws, goose_wire_error::Category.InvalidText, (digits - 1) as u64, "nonzero base64 pad bits");
    }
    let count = digits as u64 / 4 * 3 + (if remainder == 0 { 0 } else { remainder as u64 - 1 });
    if expected_bytes != 0xFFFFFFFFFFFFFFFF && count != expected_bytes {
        return invalid(ws, goose_wire_error::Category.InvalidLength, 0, "fixed-byte base64 length mismatch");
    }
    if !goose_wire_workspace::work(ws, digits as u64, 0) || !result(ws, out, count) { return false; }
    let start = out.len;
    at = 0;
    while at < digits {
        let end = at + min(256, digits - at);
        var accumulator: u32 = 0;
        var bits: u32 = 0;
        for c in text[at..end] {
            accumulator = (accumulator << 6) | base64_value(c, profile.alphabet) as u32;
            bits += 6;
            if bits >= 8 { bits -= 8; out.push(((accumulator >> bits) & 255) as u8); }
        }
        if !goose_wire_workspace::cancellation_probe(ws, (end - at) as u64, end as u64) {
            out.resize(start);
            if !goose_wire_workspace::release_result(ws, count, end as u64) { return false; }
            return false;
        }
        at = end;
    }
    return true;
}

enum HexCase { Lowercase, CaseInsensitive }
fn hex_digit(c: u8, policy: HexCase = HexCase.Lowercase) -> u8 {
    if c >= '0' && c <= '9' { return c - '0'; }
    if c >= 'a' && c <= 'f' { return c - 'a' + 10; }
    if policy == HexCase.CaseInsensitive && c >= 'A' && c <= 'F' { return c - 'A' + 10; }
    return 255;
}
fn hex_symbol(value: u8) -> u8 {
    return if value < 10 { '0' + value } else { 'a' + value - 10 };
}
fn hex_encode(out: u8[>..]&, source: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if source.len as u64 > 0x7FFFFFFFFFFFFFFF / 2 {
        return invalid(ws, goose_wire_error::Category.LimitExceeded, 0, "hex length overflow");
    }
    let count = source.len as u64 * 2;
    if !output(ws, out, count) { return false; }
    let start = out.len;
    var at: i64 = 0;
    while at < source.len {
        let end = at + min(128, source.len - at);
        for c in source[at..end] { out.push(hex_symbol(c >> 4)); out.push(hex_symbol(c & 15)); }
        if !goose_wire_workspace::cancellation_probe(ws, (end - at) as u64 * 2, end as u64) {
            out.resize(start);
            ws.accounting.output_bytes -= count;
            return false;
        }
        at = end;
    }
    return true;
}
fn hex_decode(out: u8[>..]&, text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&,
              policy: HexCase = HexCase.Lowercase, expected_bytes: u64 = 0xFFFFFFFFFFFFFFFF) -> bool {
    if !input(ws, text) { return false; }
    if text.len % 2 != 0 {
        return invalid(ws, goose_wire_error::Category.InvalidLength, 0, "hex requires an even digit count");
    }
    if expected_bytes != 0xFFFFFFFFFFFFFFFF && text.len as u64 / 2 != expected_bytes {
        return invalid(ws, goose_wire_error::Category.InvalidLength, 0, "fixed-byte hex length mismatch");
    }
    var at: i64 = 0;
    while at < text.len {
        let end = at + min(256, text.len - at);
        for i in at..end {
            if hex_digit(text[i], policy) == 255 {
                return invalid(ws, goose_wire_error::Category.InvalidText, i as u64, "invalid hex digit or case");
            }
        }
        if !goose_wire_workspace::cancellation_probe(ws, (end - at) as u64, end as u64) { return false; }
        at = end;
    }
    let count = text.len as u64 / 2;
    if !goose_wire_workspace::work(ws, text.len as u64, 0) || !result(ws, out, count) { return false; }
    let start = out.len;
    at = 0;
    while at < text.len {
        let end = at + min(256, text.len - at);
        var i = at;
        while i < end {
            out.push(hex_digit(text[i], policy) << 4 | hex_digit(text[i + 1], policy));
            i += 2;
        }
        if !goose_wire_workspace::cancellation_probe(ws, (end - at) as u64, end as u64) {
            out.resize(start);
            if !goose_wire_workspace::release_result(ws, count, end as u64) { return false; }
            return false;
        }
        at = end;
    }
    return true;
}
// Fixed-byte adapters append to caller-owned storage only after the complete
// spelling, exact decoded length, and result budget have been validated.
fn base64_fixed(out: u8[>..]&, text: const u8[:], length: u64, ws: goose_wire_workspace::DecodeWorkspace&,
                profile: Base64Profile = Base64Profile {}) -> bool {
    if length > 0x7FFFFFFFFFFFFFFF {
        return invalid(ws, goose_wire_error::Category.InvalidLength, 0, "fixed-byte length exceeds addressable range");
    }
    return base64_decode(out, text, ws, profile, length);
}
fn hex_fixed(out: u8[>..]&, text: const u8[:], length: u64, ws: goose_wire_workspace::DecodeWorkspace&,
             policy: HexCase = HexCase.Lowercase) -> bool {
    if length > 0x7FFFFFFFFFFFFFFF {
        return invalid(ws, goose_wire_error::Category.InvalidLength, 0, "fixed-byte length exceeds addressable range");
    }
    return hex_decode(out, text, ws, policy, length);
}

enum LeadingZeros { Canonical, Allow }
struct IntegerTextProfile {
    radix: u32 = 10,
    allow_plus: bool = false,
    leading_zeros: LeadingZeros = LeadingZeros.Canonical,
    uppercase_input: bool = false
}
fn integer_digit(c: u8, uppercase: bool) -> u32 {
    if c >= '0' && c <= '9' { return (c - '0') as u32; }
    if c >= 'a' && c <= 'z' { return (c - 'a') as u32 + 10; }
    if uppercase && c >= 'A' && c <= 'Z' { return (c - 'A') as u32 + 10; }
    return 255;
}
fn multiply_radix(value: goose_wire_integer::UInt128, radix: u32) -> goose_wire_integer::UInt128, bool {
    if radix == 10 { return goose_wire_integer::multiply_ten(value); }
    var sum = goose_wire_integer::UInt128 { 0, 0 };
    var term = value;
    var bits = radix;
    while bits != 0 {
        if bits & 1 != 0 {
            let next, ok = goose_wire_integer::add(sum, term);
            if !ok { return goose_wire_integer::UInt128 { 0, 0 }, false; }
            sum = next;
        }
        bits >>= 1;
        if bits != 0 {
            let next, ok = goose_wire_integer::add(term, term);
            if !ok { return goose_wire_integer::UInt128 { 0, 0 }, false; }
            term = next;
        }
    }
    return sum, true;
}
fn parse_integer_magnitude(text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&,
                           profile: IntegerTextProfile, source_offset: u64 = 0) -> goose_wire_integer::UInt128, bool {
    var value = goose_wire_integer::UInt128 { 0, 0 };
    if text.len == 0 {
        invalid(ws, goose_wire_error::Category.InvalidText, source_offset, "integer has no digits"); return value, false;
    }
    if profile.leading_zeros == LeadingZeros.Canonical && text.len > 1 && text[0] == '0' {
        invalid(ws, goose_wire_error::Category.InvalidText, source_offset, "noncanonical integer leading zero"); return value, false;
    }
    for i in 0..text.len {
        let digit = integer_digit(text[i], profile.uppercase_input);
        if digit >= profile.radix {
            invalid(ws, goose_wire_error::Category.InvalidText, source_offset + i as u64, "digit outside integer radix");
            return goose_wire_integer::UInt128 { 0, 0 }, false;
        }
        let scaled, fits = multiply_radix(value, profile.radix);
        let next, ok = goose_wire_integer::add(scaled, goose_wire_integer::from_u64(digit));
        if !fits || !ok {
            invalid(ws, goose_wire_error::Category.Range, source_offset + i as u64, "text integer exceeds 128 bits");
            return goose_wire_integer::UInt128 { 0, 0 }, false;
        }
        value = next;
    }
    return value, true;
}
fn integer_profile(ws: goose_wire_workspace::DecodeWorkspace&, profile: IntegerTextProfile) -> bool {
    if ws.error.category != goose_wire_error::Category.None { return false; }
    if profile.radix < 2 || profile.radix > 36 {
        return invalid(ws, goose_wire_error::Category.APIState, 0, "integer radix must be 2 through 36");
    }
    return true;
}
fn unsigned_text(text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&,
                 maximum: goose_wire_integer::UInt128 = goose_wire_integer::UInt128 { 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF },
                 profile: IntegerTextProfile = IntegerTextProfile {}) -> goose_wire_integer::UInt128, bool {
    let zero = goose_wire_integer::UInt128 { 0, 0 };
    if !integer_profile(ws, profile) || !input(ws, text, true) { return zero, false; }
    let plus = text.len > 0 && text[0] == '+';
    if plus && !profile.allow_plus {
        invalid(ws, goose_wire_error::Category.InvalidText, 0, "integer plus sign is forbidden"); return zero, false;
    }
    let value, ok = parse_integer_magnitude(if plus { text[1..] } else { text }, ws, profile, if plus { 1 } else { 0 });
    if !ok { return zero, false; }
    if goose_wire_integer::compare(value, maximum) > 0 {
        invalid(ws, goose_wire_error::Category.Range, 0, "text integer exceeds declared range"); return zero, false;
    }
    return value, true;
}
fn signed_text(text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&,
               minimum: goose_wire_integer::Int128 = goose_wire_integer::Int128 { 0, 0x8000000000000000 },
               maximum: goose_wire_integer::Int128 = goose_wire_integer::Int128 { 0xFFFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF },
               profile: IntegerTextProfile = IntegerTextProfile {}) -> goose_wire_integer::Int128, bool {
    let zero = goose_wire_integer::Int128 { 0, 0 };
    if !integer_profile(ws, profile) || !input(ws, text, true) { return zero, false; }
    if goose_wire_integer::compare(minimum, maximum) > 0 {
        invalid(ws, goose_wire_error::Category.APIState, 0, "integer range is inverted"); return zero, false;
    }
    let negative = text.len > 0 && text[0] == '-';
    let plus = text.len > 0 && text[0] == '+';
    if plus && !profile.allow_plus {
        invalid(ws, goose_wire_error::Category.InvalidText, 0, "integer plus sign is forbidden"); return zero, false;
    }
    let magnitude, ok = parse_integer_magnitude(if negative || plus { text[1..] } else { text }, ws, profile, if negative || plus { 1 } else { 0 });
    if !ok { return zero, false; }
    if negative && magnitude.lo == 0 && magnitude.hi == 0 && profile.leading_zeros == LeadingZeros.Canonical {
        invalid(ws, goose_wire_error::Category.InvalidText, 0, "negative zero is not canonical integer text"); return zero, false;
    }
    let value, fits = goose_wire_integer::signed_magnitude(magnitude, negative);
    if !fits || goose_wire_integer::compare(value, minimum) < 0 || goose_wire_integer::compare(value, maximum) > 0 {
        invalid(ws, goose_wire_error::Category.Range, 0, "text integer exceeds declared range"); return zero, false;
    }
    return value, true;
}
fn divide_radix(value: goose_wire_integer::UInt128, radix: u32) -> goose_wire_integer::UInt128, u32 {
    if radix == 10 { return goose_wire_integer::divide_ten(value); }
    var limbs: u64[4] = [value.hi >> 32, value.hi & 0xFFFFFFFF, value.lo >> 32, value.lo & 0xFFFFFFFF];
    var remainder: u64 = 0;
    for i in 0..4 {
        let numerator = (remainder << 32) | limbs[i];
        limbs[i] = numerator / radix;
        remainder = numerator % radix;
    }
    return goose_wire_integer::UInt128 { (limbs[2] << 32) | limbs[3], (limbs[0] << 32) | limbs[1] }, remainder as u32;
}
fn integer_text_encode(out: u8[>..]&, magnitude: goose_wire_integer::UInt128, negative: bool,
                       ws: goose_wire_workspace::DecodeWorkspace&, radix: u32) -> bool {
    if !integer_profile(ws, IntegerTextProfile { radix: radix }) { return false; }
    if !goose_wire_workspace::work(ws, 128, 0) { return false; }
    var digits: u8[..128] = [];
    var value = magnitude;
    while true {
        let next, digit = divide_radix(value, radix);
        digits.push(if digit < 10 { ('0' + digit) as u8 } else { ('a' + digit - 10) as u8 });
        value = next;
        if value.lo == 0 && value.hi == 0 { break; }
    }
    let count = digits.len as u64 + (if negative { 1 } else { 0 });
    if count > ws.limits.numeric_bytes {
        return invalid(ws, goose_wire_error::Category.LimitExceeded, 0, "integer spelling exceeds numeric byte bound");
    }
    if !output(ws, out, count) { return false; }
    if negative { out.push('-'); }
    var i = digits.len;
    while i > 0 { i--; out.push(digits[i]); }
    return true;
}
fn unsigned_text_encode(out: u8[>..]&, value: goose_wire_integer::UInt128,
                        ws: goose_wire_workspace::DecodeWorkspace&, radix: u32 = 10) -> bool {
    return integer_text_encode(out, value, false, ws, radix);
}
fn signed_text_encode(out: u8[>..]&, value: goose_wire_integer::Int128,
                      ws: goose_wire_workspace::DecodeWorkspace&, radix: u32 = 10) -> bool {
    return integer_text_encode(out, goose_wire_integer::magnitude(value), value.hi >> 63 != 0, ws, radix);
}

struct UUID { bytes: u8[16] = [0; 16] }
fn uuid_text(text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> UUID, bool {
    var value = UUID {};
    if !input(ws, text) { return value, false; }
    if text.len != 36 {
        invalid(ws, goose_wire_error::Category.InvalidLength, 0, "UUID text must have 36 bytes"); return value, false;
    }
    var at: i64 = 0;
    for i in 0..16 {
        if at == 8 || at == 13 || at == 18 || at == 23 {
            if text[at] != '-' {
                invalid(ws, goose_wire_error::Category.InvalidText, at as u64, "UUID hyphen is missing"); return UUID {}, false;
            }
            at++;
        }
        let high = hex_digit(text[at], HexCase.CaseInsensitive);
        let low = hex_digit(text[at + 1], HexCase.CaseInsensitive);
        if high == 255 || low == 255 {
            invalid(ws, goose_wire_error::Category.InvalidText, at as u64, "invalid UUID hex octet"); return UUID {}, false;
        }
        value.bytes[i] = high << 4 | low;
        at += 2;
    }
    return value, true;
}
fn uuid_binary(bytes: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> UUID, bool {
    var value = UUID {};
    if !input(ws, bytes) { return value, false; }
    if bytes.len != 16 {
        invalid(ws, goose_wire_error::Category.InvalidLength, 0, "UUID binary must have 16 bytes"); return value, false;
    }
    for i in 0..16 { value.bytes[i] = bytes[i]; }
    return value, true;
}
fn uuid_text_encode(out: u8[>..]&, value: const UUID&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !output(ws, out, 36) { return false; }
    for i in 0..16 {
        if i == 4 || i == 6 || i == 8 || i == 10 { out.push('-'); }
        out.push(hex_symbol(value.bytes[i] >> 4)); out.push(hex_symbol(value.bytes[i] & 15));
    }
    return true;
}
fn uuid_binary_encode(out: u8[>..]&, value: const UUID&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !output(ws, out, 16) { return false; }
    out.append(value.bytes);
    return true;
}
// Application validation is deliberately separate from syntax/byte ordering.
fn uuid_version(value: const UUID&) -> u8 { return value.bytes[6] >> 4; }
fn uuid_rfc_variant(value: const UUID&) -> bool { return value.bytes[8] & 0xC0 == 0x80; }

enum OffsetStatus { UTC, Known, Unknown }
struct Timestamp {
    year: u16 = 1, month: u8 = 1, day: u8 = 1,
    hour: u8 = 0, minute: u8 = 0, second: u8 = 0,
    nanosecond: u32 = 0, fractional_digits: u8 = 0,
    offset_status: OffsetStatus = OffsetStatus.UTC,
    offset_minutes: i32 = 0
}
struct UnixTimestamp { seconds: i64 = 0, nanosecond: u32 = 0 }
fn leap_year(year: u32) -> bool { return year % 4 == 0 && (year % 100 != 0 || year % 400 == 0); }
fn month_days(year: u32, month: u32) -> u32 {
    if month == 2 { return if leap_year(year) { 29 } else { 28 }; }
    if month == 4 || month == 6 || month == 9 || month == 11 { return 30; }
    return 31;
}
fn decimal_power(exponent: u8) -> u32 {
    var value: u32 = 1;
    for i in 0..exponent { value *= 10; }
    return value;
}
fn timestamp_valid(value: const Timestamp&) -> bool {
    return value.year >= 1 && value.year <= 9999 && value.month >= 1 && value.month <= 12 &&
        value.day >= 1 && value.day <= month_days(value.year, value.month) &&
        value.hour <= 23 && value.minute <= 59 && value.second <= 59 &&
        value.fractional_digits <= 9 && value.nanosecond < 1000000000 &&
        value.nanosecond % decimal_power(9 - value.fractional_digits) == 0 &&
        value.offset_minutes >= -1439 && value.offset_minutes <= 1439 &&
        (value.offset_status == OffsetStatus.Known || value.offset_minutes == 0);
}
fn timestamp_number(text: const u8[:], start: i64, count: i64) -> u32, bool {
    if start < 0 || start > text.len || count > text.len - start { return 0, false; }
    var value: u32 = 0;
    for c in text[start..start + count] {
        if c < '0' || c > '9' { return 0, false; }
        value = value * 10 + (c - '0') as u32;
    }
    return value, true;
}
fn timestamp_text(text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> Timestamp, bool {
    var value = Timestamp {};
    if !input(ws, text) { return value, false; }
    if text.len < 20 || text.len > 35 {
        invalid(ws, goose_wire_error::Category.InvalidLength, 0, "RFC3339TextNano length outside profile"); return value, false;
    }
    if text[4] != '-' || text[7] != '-' || text[10] != 'T' || text[13] != ':' || text[16] != ':' {
        invalid(ws, goose_wire_error::Category.InvalidText, 0, "invalid RFC3339TextNano separators"); return value, false;
    }
    let year, y = timestamp_number(text, 0, 4);
    let month, m = timestamp_number(text, 5, 2);
    let day, d = timestamp_number(text, 8, 2);
    let hour, h = timestamp_number(text, 11, 2);
    let minute, n = timestamp_number(text, 14, 2);
    let second, s = timestamp_number(text, 17, 2);
    if !y || !m || !d || !h || !n || !s {
        invalid(ws, goose_wire_error::Category.InvalidText, 0, "invalid timestamp calendar digit"); return value, false;
    }
    value.year = year as u16; value.month = month as u8; value.day = day as u8;
    value.hour = hour as u8; value.minute = minute as u8; value.second = second as u8;
    var at: i64 = 19;
    if text[at] == '.' {
        at++;
        while at < text.len && text[at] >= '0' && text[at] <= '9' {
            if value.fractional_digits == 9 {
                invalid(ws, goose_wire_error::Category.InvalidLength, at as u64, "timestamp exceeds nanosecond precision"); return Timestamp {}, false;
            }
            value.nanosecond = value.nanosecond * 10 + (text[at] - '0') as u32;
            value.fractional_digits++; at++;
        }
        if value.fractional_digits == 0 {
            invalid(ws, goose_wire_error::Category.InvalidText, at as u64, "empty timestamp fraction"); return Timestamp {}, false;
        }
        value.nanosecond *= decimal_power(9 - value.fractional_digits);
    }
    if at < text.len && text[at] == 'Z' && at + 1 == text.len { value.offset_status = OffsetStatus.UTC; }
    else if text.len - at == 6 && (text[at] == '+' || text[at] == '-') && text[at + 3] == ':' {
        let hours, oh = timestamp_number(text, at + 1, 2);
        let minutes, om = timestamp_number(text, at + 4, 2);
        if !oh || !om || hours > 23 || minutes > 59 {
            invalid(ws, goose_wire_error::Category.Range, at as u64, "timestamp offset outside profile"); return Timestamp {}, false;
        }
        let amount = (hours * 60 + minutes) as i32;
        value.offset_minutes = if text[at] == '-' { -amount } else { amount };
        value.offset_status = if text[at] == '-' && amount == 0 { OffsetStatus.Unknown } else { OffsetStatus.Known };
    } else {
        invalid(ws, goose_wire_error::Category.InvalidText, at as u64, "timestamp requires uppercase Z or numeric offset"); return Timestamp {}, false;
    }
    if !timestamp_valid(value) {
        invalid(ws, goose_wire_error::Category.Range, 0, "timestamp calendar fields outside profile"); return Timestamp {}, false;
    }
    return value, true;
}
fn append_fixed_decimal(out: u8[>..]&, value: u32, width: u8) {
    var divisor = decimal_power(width - 1);
    while divisor != 0 { out.push(('0' + value / divisor % 10) as u8); divisor /= 10; }
}
fn timestamp_text_encode(out: u8[>..]&, value: const Timestamp&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !timestamp_valid(value) { return invalid(ws, goose_wire_error::Category.Range, 0, "invalid timestamp value"); }
    let count: u64 = 19 + (if value.fractional_digits == 0 { 0 } else { 1 + value.fractional_digits as u64 }) +
        (if value.offset_status == OffsetStatus.UTC { 1 } else { 6 });
    if !output(ws, out, count) { return false; }
    append_fixed_decimal(out, value.year, 4); out.push('-'); append_fixed_decimal(out, value.month, 2);
    out.push('-'); append_fixed_decimal(out, value.day, 2); out.push('T');
    append_fixed_decimal(out, value.hour, 2); out.push(':'); append_fixed_decimal(out, value.minute, 2);
    out.push(':'); append_fixed_decimal(out, value.second, 2);
    if value.fractional_digits > 0 {
        out.push('.'); append_fixed_decimal(out, value.nanosecond / decimal_power(9 - value.fractional_digits), value.fractional_digits);
    }
    if value.offset_status == OffsetStatus.UTC { out.push('Z'); }
    else {
        out.push(if value.offset_status == OffsetStatus.Unknown || value.offset_minutes < 0 { '-' } else { '+' });
        let amount = (if value.offset_minutes < 0 { -value.offset_minutes } else { value.offset_minutes }) as u32;
        append_fixed_decimal(out, amount / 60, 2); out.push(':'); append_fixed_decimal(out, amount % 60, 2);
    }
    return true;
}
fn days_before_year(year: i64) -> i64 {
    let previous = year - 1;
    return previous * 365 + previous / 4 - previous / 100 + previous / 400;
}
fn timestamp_to_unix(value: const Timestamp&, ws: goose_wire_workspace::DecodeWorkspace&) -> UnixTimestamp, bool {
    if ws.error.category != goose_wire_error::Category.None { return UnixTimestamp {}, false; }
    if !goose_wire_workspace::work(ws, 14, 0) { return UnixTimestamp {}, false; }
    if !timestamp_valid(value) {
        invalid(ws, goose_wire_error::Category.Range, 0, "invalid timestamp value"); return UnixTimestamp {}, false;
    }
    if value.offset_status == OffsetStatus.Unknown {
        invalid(ws, goose_wire_error::Category.Conversion, 0, "Unix conversion requires a known offset"); return UnixTimestamp {}, false;
    }
    var days = days_before_year(value.year) - days_before_year(1970);
    var month: u32 = 1;
    while month < value.month { days += month_days(value.year, month) as i64; month++; }
    days += value.day as i64 - 1;
    // All operands are bounded by the four-digit calendar and ±23:59 offset;
    // seconds are within [-62135683140, 253402387139], safely inside i64.
    return UnixTimestamp { days * 86400 + value.hour as i64 * 3600 + value.minute as i64 * 60 +
        value.second as i64 - value.offset_minutes as i64 * 60, value.nanosecond }, true;
}
fn timestamp_from_unix(value: UnixTimestamp, ws: goose_wire_workspace::DecodeWorkspace&,
                       fractional_digits: u8 = 9) -> Timestamp, bool {
    var result = Timestamp {};
    if ws.error.category != goose_wire_error::Category.None { return result, false; }
    if !goose_wire_workspace::work(ws, 48, 0) { return result, false; }
    if value.seconds < -62135596800 || value.seconds > 253402300799 || value.nanosecond >= 1000000000 ||
       fractional_digits > 9 || value.nanosecond % decimal_power(9 - fractional_digits) != 0 {
        invalid(ws, goose_wire_error::Category.Range, 0, "Unix timestamp exceeds calendar or precision range"); return result, false;
    }
    let absolute = value.seconds + 62135596800;
    let day_index = absolute / 86400;
    var low: i64 = 1;
    var high: i64 = 10000;
    while low + 1 < high {
        let middle = (low + high) / 2;
        if days_before_year(middle) <= day_index { low = middle; } else { high = middle; }
    }
    result.year = low as u16;
    var remaining = day_index - days_before_year(low);
    while remaining >= month_days(result.year, result.month) as i64 {
        remaining -= month_days(result.year, result.month) as i64; result.month++;
    }
    result.day = (remaining + 1) as u8;
    let seconds = absolute % 86400;
    result.hour = (seconds / 3600) as u8;
    result.minute = (seconds / 60 % 60) as u8; result.second = (seconds % 60) as u8;
    result.nanosecond = value.nanosecond; result.fractional_digits = fractional_digits;
    return result, true;
}

// Little-endian coefficient limbs in base 10^9; at most 128 limbs / 1152
// digits. Scale means value = (-1)^negative * coefficient * 10^(-scale).
// PreserveScale retains trailing zeroes and signed zero, not source lexemes.
enum DecimalNormalization { PreserveScale, Canonical }
struct DecimalLimits {
    coefficient_digits: u32 = 1024,
    absolute_scale: i32 = 1024
}
struct Decimal {
    negative: bool = false,
    coefficient: u32[..128] = [],
    scale: i32 = 0
}
fn decimal_limits(ws: goose_wire_workspace::DecodeWorkspace&, limits: DecimalLimits) -> bool {
    if ws.error.category != goose_wire_error::Category.None { return false; }
    if limits.coefficient_digits == 0 || limits.coefficient_digits > 1152 || limits.absolute_scale < 0 {
        return invalid(ws, goose_wire_error::Category.APIState, 0, "invalid decimal coefficient or scale bound");
    }
    return true;
}
fn coefficient_digits(value: const Decimal&) -> u32 {
    if value.coefficient.len == 0 { return 1; }
    var high = value.coefficient[value.coefficient.len - 1];
    var digits: u32 = 1;
    while high >= 10 { high /= 10; digits++; }
    return (value.coefficient.len as u32 - 1) * 9 + digits;
}
fn decimal_valid(value: const Decimal&, limits: DecimalLimits) -> bool {
    if value.scale < -limits.absolute_scale || value.scale > limits.absolute_scale { return false; }
    if value.coefficient.len > 0 && value.coefficient[value.coefficient.len - 1] == 0 { return false; }
    for limb in value.coefficient { if limb >= 1000000000 { return false; } }
    return coefficient_digits(value) <= limits.coefficient_digits;
}
fn decimal_trailing_zeros(value: const Decimal&) -> i32 {
    var zeros: i32 = 0;
    for limb in value.coefficient {
        if limb == 0 { zeros += 9; }
        else {
            var tail = limb;
            while tail % 10 == 0 { tail /= 10; zeros++; }
            break;
        }
    }
    return zeros;
}
fn decimal_normalize(value: Decimal&, ws: goose_wire_workspace::DecodeWorkspace&,
                      limits: DecimalLimits = DecimalLimits {},
                      policy: DecimalNormalization = DecimalNormalization.Canonical) -> bool {
    if !decimal_limits(ws, limits) { return false; }
    if !goose_wire_workspace::work(ws, value.coefficient.len as u64 * 3 + 1, 0) { return false; }
    if !decimal_valid(value, limits) { return invalid(ws, goose_wire_error::Category.Range, 0, "invalid or oversized decimal"); }
    if policy == DecimalNormalization.PreserveScale { return true; }
    if value.coefficient.len == 0 { value.negative = false; value.scale = 0; return true; }
    // Preflight the resulting scale, so failed normalization never mutates value.
    let zeros = decimal_trailing_zeros(value);
    if value.scale as i64 - zeros as i64 < -(limits.absolute_scale as i64) {
        return invalid(ws, goose_wire_error::Category.Range, 0, "normalized decimal scale exceeds bound");
    }
    if zeros == 0 { return true; }
    let skipped = (zeros / 9) as i64;
    let divisor = decimal_power((zeros % 9) as u8) as u64;
    let count = value.coefficient.len - skipped;
    for i in 0..count { value.coefficient[i] = value.coefficient[i + skipped]; }
    value.coefficient.resize(count, 0);
    if divisor != 1 {
        var carry: u64 = 0;
        var i = value.coefficient.len;
        while i > 0 {
            i--;
            let numerator = carry * 1000000000 + value.coefficient[i] as u64;
            value.coefficient[i] = (numerator / divisor) as u32; carry = numerator % divisor;
        }
        if value.coefficient[value.coefficient.len - 1] == 0 { value.coefficient.resize(value.coefficient.len - 1, 0); }
    }
    value.scale -= zeros;
    return true;
}
fn decimal_json(text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&,
                 limits: DecimalLimits = DecimalLimits {},
                 normalization: DecimalNormalization = DecimalNormalization.PreserveScale) -> Decimal, bool {
    var value = Decimal {};
    if !decimal_limits(ws, limits) || !input(ws, text, true) { return value, false; }
    if text.len == 0 {
        invalid(ws, goose_wire_error::Category.InvalidText, 0, "empty decimal text"); return value, false;
    }
    var at: i64 = 0;
    if text[0] == '-' { value.negative = true; at++; }
    let integer_start = at;
    while at < text.len && text[at] >= '0' && text[at] <= '9' { at++; }
    let integer_end = at;
    if integer_end == integer_start || (integer_end - integer_start > 1 && text[integer_start] == '0') {
        invalid(ws, goose_wire_error::Category.InvalidText, at as u64, "invalid JSON decimal integer part"); return Decimal {}, false;
    }
    var fraction_start = at;
    var fraction_end = at;
    if at < text.len && text[at] == '.' {
        at++; fraction_start = at;
        while at < text.len && text[at] >= '0' && text[at] <= '9' { at++; }
        fraction_end = at;
        if fraction_start == fraction_end {
            invalid(ws, goose_wire_error::Category.InvalidText, at as u64, "empty JSON decimal fraction"); return Decimal {}, false;
        }
    }
    var exponent: i64 = 0;
    var exponent_negative = false;
    if at < text.len && (text[at] == 'e' || text[at] == 'E') {
        at++;
        if at < text.len && (text[at] == '-' || text[at] == '+') { exponent_negative = text[at] == '-'; at++; }
        let start = at;
        // Exponents exceeding scale + input digit bounds cannot produce a valid
        // scale. Check before multiplication; no powers or digit buffers exist.
        let bound = limits.absolute_scale as i64 + text.len;
        while at < text.len && text[at] >= '0' && text[at] <= '9' {
            let digit = (text[at] - '0') as i64;
            if exponent > bound / 10 || (exponent == bound / 10 && digit > bound % 10) {
                invalid(ws, goose_wire_error::Category.Range, at as u64, "decimal exponent exceeds scale bound"); return Decimal {}, false;
            }
            exponent = exponent * 10 + digit; at++;
        }
        if start == at {
            invalid(ws, goose_wire_error::Category.InvalidText, at as u64, "empty JSON decimal exponent"); return Decimal {}, false;
        }
    }
    if at != text.len {
        invalid(ws, goose_wire_error::Category.InvalidText, at as u64, "invalid JSON decimal suffix"); return Decimal {}, false;
    }
    if exponent_negative { exponent = -exponent; }
    let scale = fraction_end - fraction_start - exponent;
    if scale < -(limits.absolute_scale as i64) || scale > limits.absolute_scale as i64 {
        invalid(ws, goose_wire_error::Category.Range, 0, "decimal scale exceeds bound"); return Decimal {}, false;
    }
    value.scale = scale as i32;
    // Leading coefficient zeroes consume lexical budget, not coefficient limbs.
    var significant: u64 = 0;
    var started = false;
    for i in integer_start..fraction_end {
        if text[i] == '.' { continue; }
        if text[i] != '0' { started = true; }
        if started { significant++; }
    }
    if significant > limits.coefficient_digits {
        invalid(ws, goose_wire_error::Category.Range, 0, "decimal coefficient exceeds digit bound"); return Decimal {}, false;
    }
    let limbs = (significant + 8) / 9;
    if !goose_wire_workspace::work(ws, text.len as u64 * 2 + limbs, 0) { return Decimal {}, false; }
    // Pack right to left in groups of nine, rather than repeatedly multiplying
    // an expanding coefficient. Leading zeroes need no storage.
    var remaining = significant;
    var position = fraction_end;
    while remaining > 0 {
        var limb: u32 = 0;
        var place: u32 = 1;
        var group: u32 = 0;
        while group < 9 && remaining > 0 {
            position--;
            if text[position] == '.' { continue; }
            limb += (text[position] - '0') as u32 * place;
            place *= 10; group++; remaining--;
        }
        value.coefficient.push(limb);
    }
    if !decimal_normalize(value, ws, limits, normalization) { return Decimal {}, false; }
    return value, true;
}
fn small_digits(value: u32) -> u8 {
    var n = value;
    var count: u8 = 1;
    while n >= 10 { n /= 10; count++; }
    return count;
}
fn decimal_json_encode(out: u8[>..]&, value: const Decimal&, ws: goose_wire_workspace::DecodeWorkspace&,
                        limits: DecimalLimits = DecimalLimits {}) -> bool {
    if !decimal_limits(ws, limits) { return false; }
    if !decimal_valid(value, limits) { return invalid(ws, goose_wire_error::Category.Range, 0, "invalid or oversized decimal"); }
    let scale_magnitude = (if value.scale < 0 { -(value.scale as i64) } else { value.scale as i64 }) as u32;
    let digits = coefficient_digits(value);
    let suffix: u64 = if value.scale == 0 { 0 } else { 1 + (if value.scale > 0 { 1 } else { 0 }) + small_digits(scale_magnitude) as u64 };
    let count = digits as u64 + (if value.negative { 1 } else { 0 }) + suffix;
    if count > ws.limits.numeric_bytes {
        return invalid(ws, goose_wire_error::Category.LimitExceeded, 0, "decimal JSON spelling exceeds numeric byte bound");
    }
    if !output(ws, out, count) { return false; }
    if value.negative { out.push('-'); }
    if value.coefficient.len == 0 { out.push('0'); }
    else {
        var i = value.coefficient.len - 1;
        append_fixed_decimal(out, value.coefficient[i], small_digits(value.coefficient[i]));
        while i > 0 { i--; append_fixed_decimal(out, value.coefficient[i], 9); }
    }
    if value.scale != 0 {
        out.push('e'); if value.scale > 0 { out.push('-'); }
        append_fixed_decimal(out, scale_magnitude, small_digits(scale_magnitude));
    }
    return true;
}
// Equality is explicit: representation equality distinguishes scales and signed
// zero. Canonical equality compares normalized limbs without copying values.
fn decimal_normalized_limb(value: const Decimal&, index: i64, zeros: i32) -> u32 {
    let position = index + (zeros / 9) as i64;
    let divisor = decimal_power((zeros % 9) as u8);
    let low = value.coefficient[position] / divisor;
    let high = if position + 1 < value.coefficient.len {
        value.coefficient[position + 1] % divisor * (1000000000 / divisor)
    } else { 0 };
    return low + high;
}
fn decimal_equal(a: const Decimal&, b: const Decimal&, ws: goose_wire_workspace::DecodeWorkspace&,
                  policy: DecimalNormalization, limits: DecimalLimits = DecimalLimits {}) -> bool, bool {
    if !decimal_limits(ws, limits) { return false, false; }
    if !goose_wire_workspace::work(ws, (a.coefficient.len + b.coefficient.len) as u64 * 3 + 1, 0) { return false, false; }
    if !decimal_valid(a, limits) || !decimal_valid(b, limits) {
        invalid(ws, goose_wire_error::Category.Range, 0, "invalid or oversized decimal"); return false, false;
    }
    if policy == DecimalNormalization.PreserveScale {
        if a.negative != b.negative || a.scale != b.scale || a.coefficient.len != b.coefficient.len { return false, true; }
        for i in 0..a.coefficient.len { if a.coefficient[i] != b.coefficient[i] { return false, true; } }
        return true, true;
    }
    let az = decimal_trailing_zeros(a);
    let bz = decimal_trailing_zeros(b);
    if a.scale as i64 - az as i64 < -(limits.absolute_scale as i64) ||
       b.scale as i64 - bz as i64 < -(limits.absolute_scale as i64) {
        invalid(ws, goose_wire_error::Category.Range, 0, "normalized decimal scale exceeds bound"); return false, false;
    }
    if a.coefficient.len == 0 || b.coefficient.len == 0 { return a.coefficient.len == b.coefficient.len, true; }
    let digits = coefficient_digits(a) - az as u32;
    if a.negative != b.negative || a.scale as i64 - az as i64 != b.scale as i64 - bz as i64 ||
       digits != coefficient_digits(b) - bz as u32 { return false, true; }
    let count = (digits + 8) / 9;
    for i in 0..count {
        if decimal_normalized_limb(a, i, az) != decimal_normalized_limb(b, i, bz) { return false, true; }
    }
    return true, true;
}
