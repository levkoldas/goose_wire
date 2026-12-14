namespace harness_numeric;
import std;
import binary;
import goose_wire from "../goose_wire";
import goose_wire.model;
import goose_wire.error;
import goose_wire.workspace;
import goose_wire.number;
import goose_wire.numeric_limb;
import goose_wire.integer;

fn clean(ws: goose_wire_workspace::DecodeWorkspace&) {
    assert(ws.accounting.scratch_bytes == 0 && ws.numeric_numerator.len == 0 && ws.numeric_denominator.len == 0 && ws.numeric_comparison.len == 0);
}
fn rejected(ws: goose_wire_workspace::DecodeWorkspace&) {
    assert(ws.error.category == goose_wire_error::Category.Syntax || ws.error.category == goose_wire_error::Category.Range || ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(ws.accounting.work <= ws.limits.work); clean(ws);
}
fn decimal(input: const u8[:]) {
    var ws = goose_wire_workspace::DecodeWorkspace {}; ws.limits.numeric_bytes = 4096;
    let wide, wide_ok = goose_wire_number::parse_f64(input, ws, 11);
    clean(ws);
    if wide_ok {
        assert(ws.error.category == goose_wire_error::Category.None);
        let before = ws.accounting.work;
        let repeated, repeated_ok = goose_wire_number::parse_f64(input, ws, 11);
        assert(ws.accounting.work >= before);
        if repeated_ok { assert(binary::bits_of_f64(wide) == binary::bits_of_f64(repeated)); }
        else { assert(ws.error.category == goose_wire_error::Category.LimitExceeded); clean(ws); }
        var text: u8[>..<] = []; assert(goose_wire_number::append_f64(text, wide));
        var replay_ws = goose_wire_workspace::DecodeWorkspace {};
        let replay, replay_ok = goose_wire_number::parse_f64(text, replay_ws);
        assert(replay_ok && binary::bits_of_f64(replay) == binary::bits_of_f64(wide)); clean(replay_ws);
    } else { rejected(ws); assert(ws.error.offset == 11); }
    assert(goose_wire_workspace::reset(ws)); ws.limits.numeric_bytes = 4096;
    let narrow, narrow_ok = goose_wire_number::parse_f32(input, ws, 11);
    clean(ws);
    if narrow_ok {
        assert(ws.error.category == goose_wire_error::Category.None);
        var text: u8[>..<] = []; assert(goose_wire_number::append_f32(text, narrow));
        var replay_ws = goose_wire_workspace::DecodeWorkspace {};
        let replay, replay_ok = goose_wire_number::parse_f32(text, replay_ws);
        assert(replay_ok && binary::bits_of_f32(replay) == binary::bits_of_f32(narrow)); clean(replay_ws);
    } else { rejected(ws); assert(ws.error.offset == 11); }
    // Fail a numeric admission and recover using this same caller-owned workspace.
    assert(goose_wire_workspace::reset(ws)); ws.limits.work = 0;
    let denied, denied_ok = goose_wire_number::parse_f64("1", ws);
    assert(!denied_ok && ws.error.category == goose_wire_error::Category.LimitExceeded && ws.accounting.work == 0); clean(ws);
    assert(goose_wire_workspace::reset(ws)); ws.limits = goose_wire_model::Limits {};
    let recovered, recovered_ok = goose_wire_number::parse_f64("1", ws);
    assert(recovered_ok && binary::bits_of_f64(recovered) == 0x3FF0000000000000); clean(ws);
    print("decimal");
}
fn expected_decimal(mode: const u8[:], input: const u8[:], expected: const u8[:], outcome: const u8[:]) {
    var ws = goose_wire_workspace::DecodeWorkspace {}; ws.limits.numeric_bytes = 4096;
    if mode == "decimal32" {
        let value, ok = goose_wire_number::parse_f32(input, ws);
        if outcome == "bits" { assert(expected.len == 4 && ok && binary::bits_of_f32(value) == binary::u32le(expected, 0)); }
        else { assert(!ok && ((outcome == "Range" && ws.error.category == goose_wire_error::Category.Range) || (outcome == "Syntax" && ws.error.category == goose_wire_error::Category.Syntax))); }
    } else {
        assert(mode == "decimal64");
        let value, ok = goose_wire_number::parse_f64(input, ws);
        if outcome == "bits" { assert(expected.len == 8 && ok && binary::bits_of_f64(value) == binary::u64le(expected, 0)); }
        else { assert(!ok && ((outcome == "Range" && ws.error.category == goose_wire_error::Category.Range) || (outcome == "Syntax" && ws.error.category == goose_wire_error::Category.Syntax))); }
    }
    clean(ws); print(mode);
}
fn byte(input: const u8[:], index: i64) -> u8 { return if index < input.len { input[index] } else { 0 }; }
fn limbs(input: const u8[:]) {
    var a: u64 = 0;
    for i in 4 { a |= byte(input, i) as u64 << (i * 8); }
    let factor = 1 + byte(input, 4) as u64 + (byte(input, 5) as u64 << 8);
    let remainder = byte(input, 6) as u64 % factor;
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var product: u32[>..<] = [a as! u32];
    assert(goose_wire_numeric_limb::multiply(product, factor as u32, remainder as u32, ws, 0));
    let expected = a * factor + remainder;
    assert(goose_wire_numeric_limb::trim(product, ws, 0));
    assert(product.len <= 2);
    let low = if product.len == 0 { 0 as u64 } else { product[0] as u64 };
    let high = if product.len < 2 { 0 as u64 } else { product[1] as u64 };
    assert(low | (high << 32) == expected);
    var divisor: u32[>..<] = [factor as u32];
    let normalization = clz(divisor[0]) - 32;
    let quotient, divided = goose_wire_numeric_limb::divide(product, divisor, ws, 0);
    assert(divided && quotient == a);
    let remaining_low = if product.len == 0 { 0 as u64 } else { product[0] as u64 };
    let remaining_high = if product.len < 2 { 0 as u64 } else { product[1] as u64 };
    assert(remaining_low | (remaining_high << 32) == (if expected < factor { remainder } else { remainder << normalization }));
    var shifted: u32[>..<] = [a as! u32];
    assert(goose_wire_numeric_limb::trim(shifted, ws, 0));
    let power = byte(input, 7) as i64 % 96;
    assert(goose_wire_numeric_limb::shift(shifted, power, ws, 0));
    let integer = goose_wire_integer::shift_left(goose_wire_integer::UInt128 { a, 0 }, power as u32);
    var actual = goose_wire_integer::UInt128 { 0, 0 };
    for word, i in shifted { if i < 2 { actual.lo |= word as u64 << (i * 32); } else { actual.hi |= word as u64 << ((i - 2) * 32); } }
    assert(actual == integer);
    var five: u32[>..<] = [1];
    let exponent = byte(input, 8) as i64 % 14;
    assert(goose_wire_numeric_limb::power5(five, exponent, ws, 0));
    var expected5: u32 = 1; for i in exponent { expected5 *= 5; }
    assert(five.len == 1 && five[0] == expected5);
    var duplicate: u32[>..<] = [];
    assert(goose_wire_numeric_limb::copy(duplicate, shifted, ws, 0));
    let equal, compared = goose_wire_numeric_limb::compare(duplicate, shifted, ws, 0);
    assert(compared && equal == 0 && ws.accounting.work > 0);
    if a != 0 { assert(goose_wire_numeric_limb::bits(shifted) == 64 - clz(a) + power); }
    else { assert(goose_wire_numeric_limb::bits(shifted) == 0); }
    assert(goose_wire_workspace::reset(ws)); ws.limits.work = 0;
    var denied: u32[>..<] = [0xFFFFFFFF];
    assert(!goose_wire_numeric_limb::multiply(denied, 0xFFFFFFFF, 0xFFFFFFFF, ws, 0));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && denied.len == 1 && denied[0] == 0xFFFFFFFF && ws.accounting.work == 0);
    print("limb");
}
