namespace goose_wire_decimal_wire;
import std;
import adapters;
import integer;
import model;
import workspace;
import error;
import encode;
import decode;
import tape;

// Explicit, non-default mappings. RFC 8949 section 3.4.4 defines tag 4 as
// [exponent, mantissa], exponent = -scale; integer/bignum emission belongs to
// the common CBOR backend. https://www.rfc-editor.org/rfc/rfc8949#section-3.4.4
// MessagePack surrogate: [scale:i32, coefficient:bin16], coefficient is signed
// two's-complement big endian. Postcard surrogate: (scale:i32, coefficient:i128).
// All retain coefficient and scale exactly. Signed zero is not representable:
// reject it rather than silently losing PreserveScale representation fidelity.
// Canonical wire spelling is the responsibility of each format's primitives;
// readers accept nonminimal integer widths accepted by the selected profile.
enum Mapping { CBORTag4, MessagePackCoefficientBytes, PostcardCoefficientScale }
struct Fidelity { exact_value: bool = true, exact_scale: bool = true, signed_zero: bool = false }
fn fidelity(mapping: Mapping) -> Fidelity { return Fidelity {}; }

fn coefficient(value: const goose_wire_adapters::Decimal&, ws: goose_wire_workspace::DecodeWorkspace&,
               limits: goose_wire_adapters::DecimalLimits = goose_wire_adapters::DecimalLimits {}) -> goose_wire_integer::Int128, bool {
    let zero = goose_wire_integer::Int128 { 0, 0 };
    if !goose_wire_adapters::decimal_limits(ws, limits) { return zero, false; }
    if !goose_wire_workspace::work(ws, value.coefficient.len as u64 * 10 + 1, 0) { return zero, false; }
    if !goose_wire_adapters::decimal_valid(value, limits) || (value.negative && value.coefficient.len == 0) {
        goose_wire_adapters::invalid(ws, goose_wire_error::Category.Range, 0, "decimal binary coefficient or signed zero is unrepresentable"); return zero, false;
    }
    var magnitude = goose_wire_integer::UInt128 { 0, 0 };
    var i = value.coefficient.len;
    while i > 0 {
        i--;
        for digit in 0..9 {
            let next, ok = goose_wire_integer::multiply_ten(magnitude);
            if !ok { goose_wire_adapters::invalid(ws, goose_wire_error::Category.Range, 0, "decimal coefficient exceeds signed128"); return zero, false; }
            magnitude = next;
        }
        let next, ok = goose_wire_integer::add(magnitude, goose_wire_integer::from_u64(value.coefficient[i]));
        if !ok { goose_wire_adapters::invalid(ws, goose_wire_error::Category.Range, 0, "decimal coefficient exceeds signed128"); return zero, false; }
        magnitude = next;
    }
    let signed, ok = goose_wire_integer::signed_magnitude(magnitude, value.negative);
    if !ok { goose_wire_adapters::invalid(ws, goose_wire_error::Category.Range, 0, "decimal coefficient exceeds signed128"); }
    return signed, ok;
}
fn from_coefficient(coefficient: goose_wire_integer::Int128, scale: i64, ws: goose_wire_workspace::DecodeWorkspace&,
                    limits: goose_wire_adapters::DecimalLimits = goose_wire_adapters::DecimalLimits {}) -> goose_wire_adapters::Decimal, bool {
    var value = goose_wire_adapters::Decimal {};
    if !goose_wire_adapters::decimal_limits(ws, limits) || !goose_wire_workspace::work(ws, 45, 0) { return value, false; }
    if scale < -(limits.absolute_scale as i64) || scale > limits.absolute_scale as i64 {
        goose_wire_adapters::invalid(ws, goose_wire_error::Category.Range, 0, "decimal binary scale exceeds bound"); return value, false;
    }
    value.scale = scale as i32;
    value.negative = coefficient.hi >> 63 != 0;
    var magnitude = goose_wire_integer::magnitude(coefficient);
    // Base conversion by nine bounded divisions; no powers, strings or heap.
    while magnitude.lo != 0 || magnitude.hi != 0 {
        var limb: u32 = 0;
        var place: u32 = 1;
        for digit in 0..9 {
            let quotient, remainder = goose_wire_integer::divide_ten(magnitude);
            magnitude = quotient; limb += remainder * place; place *= 10;
        }
        value.coefficient.push(limb);
    }
    if !goose_wire_adapters::decimal_valid(value, limits) {
        goose_wire_adapters::invalid(ws, goose_wire_error::Category.Range, 0, "decimal binary coefficient exceeds digit bound"); return goose_wire_adapters::Decimal {}, false;
    }
    return value, true;
}
fn encode(document: goose_wire_tape::DocumentOwner&, value: const goose_wire_adapters::Decimal&, mapping: Mapping,
          ws: goose_wire_workspace::DecodeWorkspace&, limits: goose_wire_adapters::DecimalLimits = goose_wire_adapters::DecimalLimits {}) -> bool {
    let bits, ok = coefficient(value, ws, limits);
    if !ok { return false; }
    if mapping == Mapping.CBORTag4 && !goose_wire_encode::begin_compound(document, ws, goose_wire_model::TAG, true, 1, 4) { return false; }
    if !goose_wire_encode::begin_compound(document, ws, goose_wire_model::TUPLE, true, 2, 0) { return false; }
    let scale = if mapping == Mapping.CBORTag4 { -(value.scale as i64) } else { value.scale as i64 };
    if !goose_wire_encode::signed(document, ws, if mapping == Mapping.CBORTag4 { goose_wire_model::I64 } else { goose_wire_model::I32 }, scale) { return false; }
    if mapping == Mapping.MessagePackCoefficientBytes {
        var bytes: u8[..16] = [];
        for i in 0..8 { bytes.push(((bits.hi >> ((7 - i) * 8)) & 255) as u8); }
        for i in 0..8 { bytes.push(((bits.lo >> ((7 - i) * 8)) & 255) as u8); }
        if !goose_wire_encode::bytes(document, ws, bytes) { return false; }
    } else if !goose_wire_encode::signed128(document, ws, bits) { return false; }
    return goose_wire_encode::end_compound(document, ws) &&
           (mapping != Mapping.CBORTag4 || goose_wire_encode::end_compound(document, ws));
}
fn decode(cursor: goose_wire_decode::Cursor, mapping: Mapping, ws: goose_wire_workspace::DecodeWorkspace&,
          limits: goose_wire_adapters::DecimalLimits = goose_wire_adapters::DecimalLimits {}) -> goose_wire_adapters::Decimal, bool {
    let empty = goose_wire_adapters::Decimal {};
    if !goose_wire_adapters::decimal_limits(ws, limits) { return empty, false; }
    let token, valid = goose_wire_decode::peek(cursor, ws);
    if !valid { return empty, false; }
    var tuple = cursor;
    if mapping == Mapping.CBORTag4 {
        if token.kind != goose_wire_model::TAG || token.a != 4 || token.c != 1 {
            goose_wire_decode::fail_value(cursor, ws, goose_wire_error::Category.TypeMismatch, "decimal requires CBOR tag 4"); return empty, false;
        }
        if !goose_wire_decode::open(cursor, ws, false) { return empty, false; }
        let child, ok = goose_wire_decode::next_element(cursor, ws);
        if !ok { return empty, false; }
        tuple = child;
    }
    let shape, shaped = goose_wire_decode::peek(tuple, ws);
    if !shaped { return empty, false; }
    if (shape.kind != goose_wire_model::TUPLE && shape.kind != goose_wire_model::SEQUENCE) || shape.c != 2 {
        goose_wire_decode::fail_value(tuple, ws, goose_wire_error::Category.InvalidLength, "decimal requires exactly two elements"); return empty, false;
    }
    if !goose_wire_decode::open(tuple, ws, false) { return empty, false; }
    let first, first_ok = goose_wire_decode::next_element(tuple, ws);
    if !first_ok { return empty, false; }
    let raw_scale, scale_ok = goose_wire_decode::signed(first, ws, if mapping == Mapping.CBORTag4 { 64 } else { 32 });
    if !scale_ok || !goose_wire_decode::finish_child(tuple, first, ws) { return empty, false; }
    // Check before negating: even i64 minimum is rejected without overflow.
    if raw_scale < -(limits.absolute_scale as i64) || raw_scale > limits.absolute_scale as i64 {
        goose_wire_decode::fail_value(first, ws, goose_wire_error::Category.Range, "decimal binary scale exceeds bound"); return empty, false;
    }
    let second, second_ok = goose_wire_decode::next_element(tuple, ws);
    if !second_ok { return empty, false; }
    var bits = goose_wire_integer::Int128 { 0, 0 };
    if mapping == Mapping.MessagePackCoefficientBytes {
        let bytes, ok = goose_wire_decode::bytes(second, ws);
        if !ok { return empty, false; }
        if bytes.len != 16 { goose_wire_decode::fail_value(second, ws, goose_wire_error::Category.InvalidLength, "decimal coefficient requires bin16"); return empty, false; }
        for i in 0..8 { bits.hi = (bits.hi << 8) | bytes[i] as u64; }
        for i in 8..16 { bits.lo = (bits.lo << 8) | bytes[i] as u64; }
    } else {
        let number, ok = goose_wire_decode::signed128(second, ws);
        if !ok { return empty, false; }
        bits = number;
    }
    if !goose_wire_decode::finish_child(tuple, second, ws) || !goose_wire_decode::close(tuple, ws) { return empty, false; }
    if mapping == Mapping.CBORTag4 && (!goose_wire_decode::finish_child(cursor, tuple, ws) || !goose_wire_decode::close(cursor, ws)) { return empty, false; }
    return from_coefficient(bits, if mapping == Mapping.CBORTag4 { -raw_scale } else { raw_scale }, ws, limits);
}
