namespace goose_wire_ron;
import std;
import binary;
import model;
import workspace;
import error;
import tape;
import unicode;
import integer;
import number;
import adapters;
import ron_xid;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace e = goose_wire_error;
namespace t = goose_wire_tape;
namespace wide = goose_wire_integer;
namespace utf = goose_wire_unicode;
namespace num = goose_wire_number;

// https://docs.rs/crate/ron/0.12.3/source/docs/grammar.md (Numbers through Identifier).
// These are Wire observations, not flags on a user's typed Model tokens.
let SUFFIX: u8 = 1;
let BYTE_LITERAL: u8 = 2;
let RAW_STRING: u8 = 4;
// Flags are kind-specific. Retain exact unsuffixed float observations when
// printing: a shortest f32 decimal need not decode to the same dynamic value.
let INFERRED_F32: u8 = 4;
let RANGE_LITERAL: u8 = 8;
let TRANSPARENT: u8 = 16;
let FLATTENED: u8 = 32;
let SOME_GROUP: u8 = 64;
let EXPLICIT_SIGN: u8 = 128;

fn syntax(ws: w::DecodeWorkspace&, offset: u64, message: const u8[:]) -> bool {
    return w::fail(ws, e::Category.Syntax, offset, message);
}
fn mismatch(ws: w::DecodeWorkspace&, offset: u64) -> bool {
    return w::fail(ws, e::Category.TypeMismatch, offset, "RON value does not match the requested type");
}
fn append_token(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, token: m::Token, at: u64, end: u64) -> bool {
    if !t::admit_token_count(doc.tokens.len as u64, 1, ws, at) { return false; }
    var item = token;
    item.next = doc.tokens.len as u32 + 1;
    return t::append_span(doc, ws, item, at, end);
}
fn hex(c: u8) -> u8 {
    return goose_wire_adapters::hex_digit(c, goose_wire_adapters::HexCase.CaseInsensitive);
}
fn length_ok(n: u64, ws: w::DecodeWorkspace&, at: u64) -> bool {
    return w::admit_extent(ws, 0, n, ws.limits.string_bytes, at, "RON string or identifier exceeds limit");
}
fn special(word: const u8[:]) -> bool {
    return word == "inf" || word == "NaN" || word == "inff32" || word == "NaNf32" ||
           word == "inff64" || word == "NaNf64";
}
fn keyword(word: const u8[:]) -> bool {
    return word == "true" || word == "false" || word == "Some" || word == "None" || special(word);
}
fn identifier(name: const u8[:], raw: bool, writing: bool, ws: w::DecodeWorkspace&, at: u64) -> bool, bool {
    if !length_ok(name.len as u64, ws, at) || !w::key_work(ws, name.len as u64, at) { return false, false; }
    if name.len == 0 { return false, syntax(ws, at, "empty RON identifier"); }
    var prefix = raw || writing && keyword(name);
    var i = 0;
    var last = 0;
    while i < name.len {
        let cp, next, valid = utf::scan_scalar(name, i);
        if !valid { return false, w::fail(ws, e::Category.InvalidText, at + i as u64, "invalid UTF-8 identifier"); }
        if !xid(cp, i == 0 && !prefix) {
            if !(raw || writing) || !(cp == '.' || cp == '+' || cp == '-' || xid(cp, false)) {
                return false, syntax(ws, at + i as u64, "invalid RON identifier");
            }
            prefix = true;
        }
        i = next;
        if i - last >= 128 {
            if !w::cancellation_probe(ws, (i - last) as u64, at + i as u64) { return false, false; }
            last = i;
        }
    }
    return prefix, true;
}
fn read_name(word: const u8[:], ws: w::DecodeWorkspace&, at: u64) -> const u8[:], bool {
    let raw = word.len >= 2 && word[..2] == "r#";
    let skip = if raw { 2 } else { 0 };
    let prefix, ok = identifier(word[skip..], raw, false, ws, at + skip as u64);
    return word[skip..], ok;
}
fn unescape(body: const u8[:], i: i64&, byte: bool, character: bool,
            ws: w::DecodeWorkspace&, at: u64) -> u32, bool {
    if i >= body.len { return 0, syntax(ws, at + i as u64, "missing RON escape"); }
    let c = body[i]; i++;
    if c == 'n' { return 10, true; }
    if c == 'r' { return 13, true; }
    if c == 't' { return 9, true; }
    if c == '0' { return 0, true; }
    if c == '\\' || c == '"' || c == 39 { return c, true; }
    if c == 'x' {
        if body.len - i < 2 || hex(body[i]) == 255 || hex(body[i + 1]) == 255 {
            return 0, syntax(ws, at + i as u64, "expected two hexadecimal digits");
        }
        let b = (hex(body[i]) << 4) | hex(body[i + 1]);
        if character && !byte && b >= 128 { return 0, syntax(ws, at + i as u64, "non-ASCII char byte escape"); }
        i += 2;
        return b, true;
    }
    if c == 'u' && !(byte && character) && i < body.len && body[i] == '{' {
        i++;
        let start = i;
        var value: u32 = 0;
        while i < body.len && i - start < 6 && hex(body[i]) != 255 {
            value = (value << 4) | hex(body[i]); i++;
        }
        if i == start || i == body.len || body[i] != '}' || !m::is_scalar(value) {
            return 0, syntax(ws, at + start as u64, "invalid RON Unicode scalar escape");
        }
        i++;
        return value, true;
    }
    return 0, syntax(ws, at + (i - 1) as u64, "unknown RON escape");
}
fn character(word: const u8[:], byte: bool, ws: w::DecodeWorkspace&, at: u64) -> m::Token, bool {
    let first = if byte { 2 } else { 1 };
    let token = m::Token { if byte { m::U8 } else { m::CHAR } };
    if word.len <= first + 1 || word[word.len - 1] != 39 { return token, syntax(ws, at, "expected one RON character"); }
    let body = word[first..word.len - 1];
    var i = 0;
    var cp: u32 = 0;
    if body[0] == '\\' {
        i++;
        let value, ok = unescape(body, i, byte, true, ws, at + first as u64);
        if !ok { return token, false; }
        cp = value;
    } else {
        let value, end, valid = utf::scan_scalar(body, 0);
        if !valid || value == 39 || byte && value > 127 { return token, syntax(ws, at + first as u64, "invalid RON character"); }
        cp = value; i = end;
    }
    if i != body.len { return token, syntax(ws, at + (i + first) as u64, "multiple characters in RON literal"); }
    return m::Token { kind: token.kind, a: cp, flags: if byte { BYTE_LITERAL } else { 0 } }, true;
}
fn string_bytes(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, start: u64, data: const u8[:],
                at: u64, text: bool) -> bool {
    if !w::admit_extent(ws, doc.bytes.len as u64 - start, data.len as u64, ws.limits.string_bytes, at,
                        "decoded RON string exceeds limit") { return false; }
    return t::append_bytes(doc, ws, data, at, text);
}
fn string_token(word: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, at: u64) -> m::Token, bool {
    let byte = word[0] == 'b';
    var i = if byte { 1 } else { 0 };
    let raw = i < word.len && word[i] == 'r';
    let start = doc.bytes.len as u64;
    var token = m::Token { kind: if byte { m::BYTES } else { m::TEXT }, a: start };
    if !w::work(ws, word.len as u64, at) { return token, false; }
    var hashes = 0;
    if raw {
        token.flags = RAW_STRING; i++;
        while i < word.len && word[i] == '#' {
            hashes++; i++;
            if hashes % 128 == 0 && !w::cancellation_probe(ws, 128, at + i as u64) { return token, false; }
        }
    }
    if word.len - i < 2 || word[i] != '"' || hashes > word.len - i - 2 || word[word.len - hashes - 1] != '"' {
        return token, syntax(ws, at, "invalid RON string delimiter");
    }
    i++;
    let end = word.len - hashes - 1;
    if raw {
        if !string_bytes(doc, ws, start, word[i..end], at + i as u64, !byte) { return token, false; }
    } else {
        while i < end {
            let run = i;
            while i < end && word[i] != '\\' && i - run < 256 { i++; }
            if i != run {
                if !string_bytes(doc, ws, start, word[run..i], at + run as u64, !byte) { return token, false; }
                continue;
            }
            i++;
            if i < end && word[i] == '\r' && end - i > 1 && word[i + 1] == '\n' { i++; }
            if i < end && word[i] == '\n' {
                while i < end && (word[i] == ' ' || word[i] == '\n' || word[i] == '\t' || word[i] == '\r') {
                    i++;
                    if (i - run) % 128 == 0 && !w::cancellation_probe(ws, 128, at + i as u64) { return token, false; }
                }
                if !w::cancellation_probe(ws, ((i - run) % 128) as u64, at + i as u64) { return token, false; }
                continue;
            }
            let cp, valid = unescape(word[..end], i, byte, false, ws, at);
            if !valid { return token, false; }
            var encoded: u8[..4] = [];
            if word[run + 1] == 'x' {
                // Text byte escapes must spell a scalar in consecutive \\xNN
                // sequences; a continuation escape cannot split that scalar.
                // https://docs.rs/crate/ron/0.12.3/source/src/parse.rs
                encoded.push(cp as u8);
                if !byte && cp >= 128 {
                    let size = if cp < 0xE0 { 2 } else if cp < 0xF0 { 3 } else { 4 };
                    while encoded.len < size && end - i >= 4 && word[i] == '\\' && word[i + 1] == 'x' {
                        i++;
                        let b, ok = unescape(word[..end], i, true, false, ws, at);
                        if !ok { return token, false; }
                        encoded.push(b as u8);
                    }
                    let scalar, next, ok = utf::scan_scalar(encoded, 0);
                    if !ok { return token, w::fail(ws, e::Category.InvalidText, at + run as u64, "invalid byte-escaped RON scalar"); }
                }
            } else if !utf::append_scalar(encoded, cp) { return token, syntax(ws, at + run as u64, "invalid scalar"); }
            if !string_bytes(doc, ws, start, encoded, at + run as u64, !byte) { return token, false; }
        }
    }
    token.b = doc.bytes.len as u64 - start;
    return token, true;
}

fn suffix(kind: u8) -> const u8[:] {
    if kind == m::I8 { return "i8"; }
    if kind == m::I16 { return "i16"; }
    if kind == m::I32 { return "i32"; }
    if kind == m::I64 { return "i64"; }
    if kind == m::I128 { return "i128"; }
    if kind == m::U8 { return "u8"; }
    if kind == m::U16 { return "u16"; }
    if kind == m::U32 { return "u32"; }
    if kind == m::U64 { return "u64"; }
    if kind == m::U128 { return "u128"; }
    if kind == m::F32 { return "f32"; }
    if kind == m::F64 { return "f64"; }
    return "";
}
// Rust FromStr rounds overflow to infinity (unlike a JSON numeric projection).
// Detect only the overflow interval here; all finite rounding stays with the
// shared Eisel-Lemire/exact converter. The two ties-to-even boundaries below
// are the exact integers 2^128 - 2^103 and 2^1024 - 2^970.
// https://doc.rust-lang.org/std/primitive.f64.html#impl-FromStr-for-f64
// https://arxiv.org/abs/2101.11408 (Lemire, fast decimal conversion).
fn overflow_boundary(data: const u8[:], first: i64, narrow: bool) -> bool {
    let boundary = if narrow { "340282356779733661637539395458142568448" } else {
        "179769313486231580793728971405303415079934132710037826936173778980444968292764750946649017977587207096330286416692887910946555547851940402630657488671505820681908902000708383676273854845817711531764475730270069855571366959622842914819860834936475292719074168444365510704342711559699508093042880177904174497792"
    };
    var i = first;
    for digit in boundary {
        if i < data.len && data[i] == '.' { i++; }
        if i == data.len || data[i] == 'e' { return false; }
        if data[i] != digit { return data[i] > digit; }
        i++;
    }
    return true;
}
fn parse_float<A>(src: const u8[:], buf: A&, token: m::Token&, ws: w::DecodeWorkspace&, at: u64) -> bool {
    let negative = src[0] == '-';
    var i = if negative || src[0] == '+' { 1 } else { 0 };
    if src[i..] == "NaN" || src[i..] == "inf" {
        let nan = src[i..] == "NaN";
        if token.kind == m::F32 {
            token.a = if nan { 0x7FC00000 } else { 0x7F800000 };
            if negative { token.a |= 0x80000000; }
        } else {
            token.a = if nan { 0x7FF8000000000000 } else { 0x7FF0000000000000 };
            if negative { token.a |= 0x8000000000000000; }
        }
        return true;
    }
    if negative { buf.push('-'); }
    var digits = 0;
    var dot = false;
    var exponent = false;
    var exponent_digits = false;
    var nonzero = false;
    var first = 0;
    var order = 0;
    var power = 0;
    var negative_power = false;
    while i < src.len {
        if i % 128 == 127 && !w::cancellation_probe(ws, 128, at + i as u64) { return false; }
        let c = src[i];
        if c >= '0' && c <= '9' {
            if exponent {
                exponent_digits = true;
                if power <= src.len + 1024 { power = power * 10 + (c - '0'); }
            } else {
                digits++;
                if !nonzero && c != '0' { nonzero = true; first = buf.len; }
                if nonzero && !dot { order++; }
                else if !nonzero && dot { order--; }
            }
            if dot || nonzero || exponent { buf.push(c); }
        } else if c == '_' && (digits != 0 || exponent) && i != 0 && src[i - 1] != '.' {
            // RON permits embedded and trailing separators, even in exponents.
        } else if c == '.' && !dot && !exponent {
            if !nonzero { buf.push('0'); }
            if i + 1 < src.len && src[i + 1] >= '0' && src[i + 1] <= '9' { buf.push('.'); }
            dot = true;
        } else if (c == 'e' || c == 'E') && !exponent && digits > 0 {
            if !dot && !nonzero { buf.push('0'); }
            exponent = true; buf.push('e');
        } else if (c == '+' || c == '-') && exponent && buf[buf.len - 1] == 'e' {
            negative_power = c == '-'; buf.push(c);
        } else { return syntax(ws, at + i as u64, "invalid RON float"); }
        i++;
    }
    if digits == 0 || exponent && !exponent_digits { return syntax(ws, at, "missing float digits"); }
    if !exponent && !dot && !nonzero { buf.push('0'); }
    order += if negative_power { -power } else { power };
    let narrow = token.kind == m::F32;
    let limit = if narrow { 39 } else { 309 };
    if nonzero && order >= limit {
        if !w::work(ws, limit as u64, at) { return false; }
        if order > limit || overflow_boundary(buf, first, narrow) {
            token.a = if narrow { 0x7F800000 } else { 0x7FF0000000000000 };
            if negative { token.a |= if narrow { 0x80000000 } else { 0x8000000000000000 }; }
            return true;
        }
    }
    if token.kind == m::F32 {
        let value, ok = num::parse_f32(buf, ws, at);
        if ok { token.a = binary::bits_of_f32(value); }
        return ok;
    }
    let value, ok = num::parse_f64(buf, ws, at);
    if ok { token.a = binary::bits_of_f64(value); }
    return ok;
}
fn floating_number(src: const u8[:], initial: m::Token, ws: w::DecodeWorkspace&, at: u64) -> m::Token, bool {
    var token = initial;
    if token.kind == 0 { token.kind = m::F64; }
    if src.len < 64 {
        var tmp: u8[..64] = [];
        if !parse_float(src, tmp, token, ws, at) { return token, false; }
    } else {
        if !w::reserve(ws, src.len as u64 + 1, at) { return token, false; }
        var tmp: u8[>..<] = [];
        let ok = parse_float(src, tmp, token, ws, at);
        if !w::release_scratch(ws, src.len as u64 + 1, at) || !ok { return token, false; }
    }
    // ron::ParsedFloat first parses an unsuffixed dynamic number as f64
    // and narrows only if the round-trip is exact (including signed zero).
    // https://docs.rs/crate/ron/0.12.3/source/src/parse.rs
    if initial.kind == 0 {
        if token.a & 0x7FFFFFFFFFFFFFFF > 0x7FF0000000000000 {
            // A hardware float cast need not preserve the sign of a NaN.
            token.kind = m::F32; token.a = 0x7FC00000 | ((token.a >> 32) & 0x80000000);
            return token, true;
        }
        let narrow = binary::f64_of_bits(token.a) as f32;
        if binary::bits_of_f64(narrow) == token.a {
            token.kind = m::F32; token.a = binary::bits_of_f32(narrow); token.flags = INFERRED_F32;
        }
    }
    return token, true;
}
// Unlike ordinary typed numbers, compact bounds reach Serde through
// NumberDeserializer::deserialize_any. Validate the source width first,
// then apply the receiving visitor's checked integer or float conversion.
// https://docs.rs/crate/ron/0.12.3/source/src/value/number.rs
fn project_bound(token: m::Token&, want: u8, ws: w::DecodeWorkspace&, at: u64) -> bool {
    let kind = token.kind;
    if want < m::I8 || want > m::F64 ||
       (kind == m::I128 || kind == m::U128) && want != m::I128 && want != m::U128 { return mismatch(ws, at); }
    token.flags &= SUFFIX;
    token.kind = want;
    if want <= m::U128 {
        if kind > m::U128 { return mismatch(ws, at); }
        if (kind <= m::I128) != (want <= m::I128) && token.b >> 63 != 0 || !m::scalar_payload_valid(token) {
            return w::fail(ws, e::Category.Range, at, "integer exceeds RON range bound width");
        }
    } else if want == m::F32 {
        let value = if kind == m::F64 { binary::f64_of_bits(token.a) as f32 }
            else if kind <= m::I128 { (token.a as! i64) as f32 } else { token.a as f32 };
        token.a = binary::bits_of_f32(value); token.b = 0;
    } else {
        let value = if kind == m::F32 { binary::f32_of_bits(token.a as u32) as f64 }
            else if kind <= m::I128 { (token.a as! i64) as f64 } else { token.a as f64 };
        token.a = binary::bits_of_f64(value); token.b = 0;
    }
    return true;
}
fn numeric(word: const u8[:], want: u8, ws: w::DecodeWorkspace&, at: u64) -> m::Token, bool {
    var token = m::Token { want };
    if word.len == 0 { return token, syntax(ws, at, "empty RON number"); }
    if !num::admit_bytes(0, word.len as u64, ws, at) || !w::work(ws, word.len as u64 * 2, at) { return token, false; }
    if want != 0 && (want < m::I8 || want > m::F64) { return token, mismatch(ws, at); }
    if word.len >= 2 && word[0] == 'b' && word[1] == 39 {
        if want != 0 && want != m::U8 { return token, mismatch(ws, at); }
        return character(word, true, ws, at);
    }
    let neg = word[0] == '-';
    var i = if neg || word[0] == '+' { 1 } else { 0 };
    var radix: u64 = 10;
    if word.len - i >= 2 && word[i] == '0' {
        let c = word[i + 1];
        if c == 'x' { radix = 16; } else if c == 'o' { radix = 8; } else if c == 'b' { radix = 2; }
        if radix != 10 { i += 2; }
    }
    var end = word.len;
    if word.len > 2 && word[word.len - 1] >= '0' && word[word.len - 1] <= '9' {
        for k in m::I8..(m::F64 + 1) {
            if radix != 10 && k >= m::F32 { break; }
            let s = suffix(k);
            if word.len > s.len && word[word.len - s.len..] == s {
                if want != 0 && want != k { return token, mismatch(ws, at); }
                token.flags = SUFFIX; token.kind = k; end -= s.len; break;
            }
        }
    }
    if end <= i { return token, syntax(ws, at + i as u64, "missing number digits"); }
    var floating = token.kind == m::F32 || token.kind == m::F64;
    if radix == 10 && token.kind == 0 {
        floating = word[i..end] == "NaN" || word[i..end] == "inf";
        for j in i..end {
            if j % 128 == 127 && !w::cancellation_probe(ws, 128, at + j as u64) { return token, false; }
            if word[j] == '.' || word[j] == 'e' || word[j] == 'E' { floating = true; break; }
        }
    }
    if floating { return floating_number(word[..end], token, ws, at); }
    // ron::Parser::any_number retries an out-of-range decimal as a float.
    // A suffix or explicit target, however, fixes the integer width.
    let allow_float = token.kind == 0 && radix == 10;
    if word[i] == '_' { return token, syntax(ws, at + i as u64, "leading digit separator"); }
    // Two-limb Horner accumulation, checking *both* carries before narrowing.
    // https://gmplib.org/manual/Radix-to-Binary.html (power-of-two vs decimal).
    var mag = wide::UInt128 { 0, 0 };
    while i < end {
        if i % 128 == 127 && !w::cancellation_probe(ws, 128, at + i as u64) { return token, false; }
        let c = word[i]; i++;
        if c == '_' { continue; }
        let digit = hex(c);
        if digit >= radix { return token, syntax(ws, at + (i - 1) as u64, "invalid RON integer digit"); }
        let carry, lo = mul_wide(mag.lo, radix);
        let overflow, hi = mul_wide(mag.hi, radix);
        let lower, extra = add_carry(lo, digit, 0);
        let upper, exceeded = add_carry(hi, carry, extra);
        if overflow != 0 || exceeded != 0 {
            if allow_float { return floating_number(word, token, ws, at); }
            return token, w::fail(ws, e::Category.Range, at, "integer exceeds 128 bits");
        }
        mag = wide::UInt128 { lower, upper };
    }
    // ron 0.12.3 ParsedInteger selects signed widths only for '-'.
    // https://docs.rs/crate/ron/0.12.3/source/src/parse.rs
    let signed = if token.kind == 0 { neg } else { token.kind <= m::I128 };
    let zero = mag.lo == 0 && mag.hi == 0;
    if signed {
        let value, ok = wide::signed_magnitude(mag, neg);
        if !ok && allow_float { return floating_number(word, token, ws, at); }
        if !ok { return token, w::fail(ws, e::Category.Range, at, "signed RON integer overflow"); }
        token.a = value.lo; token.b = value.hi;
        if neg && zero || word[0] == '+' && !zero { token.flags |= EXPLICIT_SIGN; }
    } else {
        if neg && !zero { return token, w::fail(ws, e::Category.Range, at, "negative unsigned RON integer"); }
        if word[0] == '+' { token.flags |= EXPLICIT_SIGN; }
        token.a = mag.lo; token.b = mag.hi;
    }
    if token.kind == 0 {
        token.kind = if signed { m::I8 } else { m::U8 };
        while !m::scalar_payload_valid(token) { token.kind++; }
    }
    if !m::scalar_payload_valid(token) { return token, w::fail(ws, e::Category.Range, at, "integer exceeds RON width"); }
    return token, true;
}
