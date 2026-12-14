import std;
import os;
import goose_wire from "../goose_wire";
import goose_wire.integer;
import goose_wire.numeric_limb;
import goose_wire.workspace;

// Native side of the independent Python-bigint oracle. Raw operands are hex,
// deliberately not parsed through the decimal functions being tested. Protocol:
// op A B N, where A/B are unsigned hex bit patterns and N is a decimal u32.
// Decimal parse operations instead interpret A as the original decimal token.
// One result line per request; no expected values are supplied to this process.
fn nibble(c: u8) -> u64 {
    if c >= '0' && c <= '9' { return c - '0'; }
    assert(c >= 'a' && c <= 'f');
    return c - 'a' + 10;
}
fn raw(text: const u8[:]) -> goose_wire_integer::UInt128 {
    assert(text.len > 0 && text.len <= 32);
    var lo: u64 = 0;
    var hi: u64 = 0;
    for c in text {
        hi = (hi << 4) | (lo >> 60);
        lo = (lo << 4) | nibble(c);
    }
    return goose_wire_integer::UInt128 { lo, hi };
}
fn limbs(text: const u8[:], out: u32[>..<]&) {
    assert(text.len > 0 && text.len <= 1024);
    var end = text.len;
    while end > 0 {
        let start = max(0, end - 8);
        var word: u32 = 0;
        for c in text[start..end] { word = (word << 4) | nibble(c) as! u32; }
        out.push(word);
        end = start;
    }
    while out.len > 0 && out[out.len - 1] == 0 { out.resize(out.len - 1, 0); }
}
fn scalar<A, T>(out: A&, value: T) { format(out, value); out.push(' '); }
fn checked<A, T>(out: A&, value: T, ok: bool) {
    scalar(out, if ok { 1 } else { 0 });
    scalar(out, value.lo);
    scalar(out, value.hi);
}
fn checked_scalar<A, T>(out: A&, value: T, ok: bool) {
    scalar(out, if ok { 1 } else { 0 });
    scalar(out, value);
}
fn words<A>(out: A&, data: const u32[:]) {
    scalar(out, data.len);
    for word in data { scalar(out, word); }
}
fn bounds<A, T>(out: A&, value: T) {
    let u8value, u8ok = goose_wire_integer::to_u8(value);
    checked_scalar(out, u8value, u8ok);
    let i8value, i8ok = goose_wire_integer::to_i8(value);
    checked_scalar(out, i8value, i8ok);
    let u16value, u16ok = goose_wire_integer::to_u16(value);
    checked_scalar(out, u16value, u16ok);
    let i16value, i16ok = goose_wire_integer::to_i16(value);
    checked_scalar(out, i16value, i16ok);
    let u32value, u32ok = goose_wire_integer::to_u32(value);
    checked_scalar(out, u32value, u32ok);
    let i32value, i32ok = goose_wire_integer::to_i32(value);
    checked_scalar(out, i32value, i32ok);
    let u64value, u64ok = goose_wire_integer::to_u64(value);
    checked_scalar(out, u64value, u64ok);
    let i64value, i64ok = goose_wire_integer::to_i64(value);
    checked_scalar(out, i64value, i64ok);
}
fn operation(op: const u8[:], left: const u8[:], right: const u8[:], n: u32, out: u8[>..<]&) {
    if op == "parseu" {
        let text = if left == "_" { left[..0] } else { left };
        let value, ok = goose_wire_integer::parse_decimal(text);
        checked(out, value, ok);
        return;
    }
    if op == "parses" {
        let text = if left == "_" { left[..0] } else { left };
        let value, ok = goose_wire_integer::parse_signed_decimal(text);
        checked(out, value, ok);
        return;
    }
    if op == "readule" || op == "readube" || op == "readile" || op == "readibe" {
        var data: u8[>..] = [];
        if left != "_" {
            assert(left.len % 2 == 0 && left.len <= 64);
            for i in left.len / 2 { data.push(((nibble(left[2 * i]) << 4) | nibble(left[2 * i + 1])) as! u8); }
        }
        let at: i64 = n as! i32;
        if op == "readule" { let v, ok = goose_wire_integer::read_u128le(data, at); checked(out, v, ok); }
        else if op == "readube" { let v, ok = goose_wire_integer::read_u128be(data, at); checked(out, v, ok); }
        else if op == "readile" { let v, ok = goose_wire_integer::read_i128le(data, at); checked(out, v, ok); }
        else { let v, ok = goose_wire_integer::read_i128be(data, at); checked(out, v, ok); }
        return;
    }
    if op.len > 0 && op[0] == 'l' {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        limbs(left, ws.numeric_numerator);
        limbs(right, ws.numeric_denominator);
        if op == "lmul" {
            assert(ws.numeric_denominator.len <= 1);
            let factor = if ws.numeric_denominator.len == 0 { 0 } else { ws.numeric_denominator[0] };
            assert(goose_wire_numeric_limb::multiply(ws.numeric_numerator, factor, n, ws, 0));
            words(out, ws.numeric_numerator);
        } else if op == "lpower5" {
            assert(n <= 1024);
            assert(goose_wire_numeric_limb::power5(ws.numeric_numerator, n as i64, ws, 0));
            words(out, ws.numeric_numerator);
        } else if op == "lshift" {
            assert(n <= 4096);
            assert(goose_wire_numeric_limb::shift(ws.numeric_numerator, n as i64, ws, 0));
            words(out, ws.numeric_numerator);
        } else if op == "lcmp" {
            let order, ok = goose_wire_numeric_limb::compare(ws.numeric_numerator, ws.numeric_denominator, ws, 0);
            assert(ok);
            scalar(out, order);
        } else if op == "lcopy" {
            assert(goose_wire_numeric_limb::copy(ws.numeric_comparison, ws.numeric_numerator, ws, 0));
            words(out, ws.numeric_comparison);
        } else if op == "ltrim" {
            assert(n <= 128);
            for i in n { ws.numeric_numerator.push(0); }
            assert(goose_wire_numeric_limb::trim(ws.numeric_numerator, ws, 0));
            words(out, ws.numeric_numerator);
        } else if op == "lbits" {
            scalar(out, goose_wire_numeric_limb::bits(ws.numeric_numerator));
        } else {
            assert(op == "ldiv" && ws.numeric_denominator.len > 0);
            // The production caller requires a <=54-bit quotient. Corpus
            // construction enforces this before any input reaches the driver.
            let quotient, ok = goose_wire_numeric_limb::divide(ws.numeric_numerator, ws.numeric_denominator, ws, 0);
            assert(ok);
            scalar(out, quotient);
            words(out, ws.numeric_numerator);
            words(out, ws.numeric_denominator);
        }
        return;
    }
    let a = raw(left);
    let b = raw(right);
    let sa = goose_wire_integer::Int128 { a.lo, a.hi };
    let sb = goose_wire_integer::Int128 { b.lo, b.hi };
    if op == "uadd" { let v, ok = goose_wire_integer::add(a, b); checked(out, v, ok); }
    else if op == "sadd" { let v, ok = goose_wire_integer::add(sa, sb); checked(out, v, ok); }
    else if op == "wide" {
        let hi, lo = float_text::mul_wide(a.lo, b.lo);
        checked(out, goose_wire_integer::UInt128 { lo, hi }, true);
    }
    else if op == "usub" { let v, ok = goose_wire_integer::subtract(a, b); checked(out, v, ok); }
    else if op == "ssub" { let v, ok = goose_wire_integer::subtract(sa, sb); checked(out, v, ok); }
    else if op == "carry" { let v, carry = goose_wire_integer::add_carry(a, b); checked(out, v, carry); }
    else if op == "ucmp" { scalar(out, goose_wire_integer::compare(a, b)); }
    else if op == "scmp" { scalar(out, goose_wire_integer::compare(sa, sb)); }
    else if op == "ushl" { checked(out, goose_wire_integer::shift_left(a, n), true); }
    else if op == "ushr" { checked(out, goose_wire_integer::shift_right(a, n), true); }
    else if op == "sshl" { checked(out, goose_wire_integer::shift_left(sa, n), true); }
    else if op == "sshr" { checked(out, goose_wire_integer::shift_right(sa, n), true); }
    else if op == "umul10" { let v, ok = goose_wire_integer::multiply_ten(a); checked(out, v, ok); }
    else if op == "smul10" { let v, ok = goose_wire_integer::multiply_ten(sa); checked(out, v, ok); }
    else if op == "udiv10" { let v, rem = goose_wire_integer::divide_ten(a); checked(out, v, true); scalar(out, rem); }
    else if op == "sdiv10" { let v, rem = goose_wire_integer::divide_ten(sa); checked(out, v, true); scalar(out, rem); }
    else if op == "sneg" { let v, ok = goose_wire_integer::negate(sa); checked(out, v, ok); }
    else if op == "negatebits" { checked(out, goose_wire_integer::negate_bits(a), true); }
    else if op == "magnitude" { checked(out, goose_wire_integer::magnitude(sa), true); }
    else if op == "signedmag" { let v, ok = goose_wire_integer::signed_magnitude(a, n != 0); checked(out, v, ok); }
    else if op == "signed" { let v, ok = goose_wire_integer::to_signed(a); checked(out, v, ok); }
    else if op == "unsigned" { let v, ok = goose_wire_integer::to_unsigned(sa); checked(out, v, ok); }
    else if op == "zigenc" { checked(out, goose_wire_integer::zigzag_encode(sa), true); }
    else if op == "zigdec" { checked(out, goose_wire_integer::zigzag_decode(a), true); }
    else if op == "ufrom" { checked(out, goose_wire_integer::from_u64(a.lo), true); }
    else if op == "sfrom" { checked(out, goose_wire_integer::from_i64(a.lo as! i64), true); }
    else if op == "ubounds" { bounds(out, a); }
    else if op == "sbounds" { bounds(out, sa); }
    else if op == "formatu" { goose_wire_integer::append_decimal(out, a); }
    else if op == "formats" { goose_wire_integer::append_decimal(out, sa); }
    else if op == "writeule" || op == "writeube" || op == "writeile" || op == "writeibe" {
        var data: u8[>..] = [];
        if op == "writeule" { goose_wire_integer::write_u128le(data, a); }
        else if op == "writeube" { goose_wire_integer::write_u128be(data, a); }
        else if op == "writeile" { goose_wire_integer::write_i128le(data, sa); }
        else { goose_wire_integer::write_i128be(data, sa); }
        for byte in data { scalar(out, byte); }
    }
    else { assert(false); }
}
fn main() {
    loop {
        var line: u8[>..] = [];
        if !read_line(line) { break; }
        assert(line.len > 0 && line.len <= 4096);
        var at = 0;
        while at < line.len && line[at] != ' ' { at++; }
        let op_end = at;
        at++;
        let left_start = at;
        while at < line.len && line[at] != ' ' { at++; }
        let left_end = at;
        at++;
        let right_start = at;
        while at < line.len && line[at] != ' ' { at++; }
        let right_end = at;
        assert(at < line.len);
        at++;
        var n: u32 = 0;
        assert(at < line.len);
        for c in line[at..] {
            assert(c >= '0' && c <= '9');
            let digit = (c - '0') as u32;
            assert(n <= (0xFFFFFFFF - digit) / 10);
            n = n * 10 + digit;
        }
        var out: u8[>..<] = [];
        operation(line[..op_end], line[left_start..left_end], line[right_start..right_end], n, out);
        while out.len > 0 && out[out.len - 1] == ' ' { out.resize(out.len - 1, 0); }
        print(out);
    }
}
