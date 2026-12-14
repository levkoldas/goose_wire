import std;
import integer;
import binary;

fn assert_equal(a: goose_wire_integer::UInt128, b: goose_wire_integer::UInt128) {
    assert(a.lo == b.lo && a.hi == b.hi);
}

fn assert_equal(a: goose_wire_integer::Int128, b: goose_wire_integer::Int128) {
    assert(a.lo == b.lo && a.hi == b.hi);
}

fn unsigned_roundtrip(value: goose_wire_integer::UInt128) {
    var text: u8[>..] = [];
    goose_wire_integer::append_decimal(text, value);
    let parsed, parsed_ok = goose_wire_integer::parse_decimal(text);
    assert(parsed_ok);
    assert_equal(parsed, value);

    let quotient, remainder = goose_wire_integer::divide_ten(value);
    assert(remainder < 10);
    let scaled, scaled_ok = goose_wire_integer::multiply_ten(quotient);
    let restored, restored_ok = goose_wire_integer::add(scaled, goose_wire_integer::from_u64(remainder));
    assert(scaled_ok && restored_ok);
    assert_equal(restored, value);

    var little: u8[>..] = [];
    var big: u8[>..] = [];
    goose_wire_integer::write_u128le(little, value);
    goose_wire_integer::write_u128be(big, value);
    assert(little.len == 16 && big.len == 16);
    for i in 0..16 { assert(little[i] == big[15 - i]); }
    let le, le_ok = goose_wire_integer::read_u128le(little, 0);
    let be, be_ok = goose_wire_integer::read_u128be(big, 0);
    assert(le_ok && be_ok);
    assert_equal(le, value);
    assert_equal(be, value);

    let signed = goose_wire_integer::zigzag_decode(value);
    assert_equal(goose_wire_integer::zigzag_encode(signed), value);
}

fn signed_roundtrip(value: goose_wire_integer::Int128) {
    var text: u8[>..] = [];
    goose_wire_integer::append_decimal(text, value);
    let parsed, ok = goose_wire_integer::parse_signed_decimal(text);
    assert(ok);
    assert_equal(parsed, value);
    assert_equal(goose_wire_integer::zigzag_decode(goose_wire_integer::zigzag_encode(value)), value);

    let quotient, remainder = goose_wire_integer::divide_ten(value);
    assert(remainder > -10 && remainder < 10);
    assert(remainder == 0 || (remainder < 0) == (value.hi >> 63 != 0));
    let scaled, scaled_ok = goose_wire_integer::multiply_ten(quotient);
    let restored, restored_ok = goose_wire_integer::add(scaled, goose_wire_integer::from_i64(remainder));
    assert(scaled_ok && restored_ok);
    assert_equal(restored, value);

    var bytes: u8[>..] = [];
    goose_wire_integer::write_i128le(bytes, value);
    goose_wire_integer::write_i128be(bytes, value);
    let le, le_ok = goose_wire_integer::read_i128le(bytes, 0);
    let be, be_ok = goose_wire_integer::read_i128be(bytes, 16);
    assert(le_ok && be_ok);
    assert_equal(le, value);
    assert_equal(be, value);
}

fn decimal_boundaries() {
    let maximum, max_ok = goose_wire_integer::parse_decimal("340282366920938463463374607431768211455");
    assert(max_ok);
    assert_equal(maximum, goose_wire_integer::UInt128 { 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF });
    var output: u8[>..] = [];
    goose_wire_integer::append_decimal(output, maximum);
    assert(output == "340282366920938463463374607431768211455");
    for text in ["", "-1", "+1", " 1", "1 ", "12x", "1.0", "1e0",
                 "340282366920938463463374607431768211456",
                 "999999999999999999999999999999999999999999999999999999999999"] {
        let invalid, valid = goose_wire_integer::parse_decimal(text);
        assert(!valid);
        assert_equal(invalid, goose_wire_integer::UInt128 { 0, 0 });
    }
    let minimum, min_ok = goose_wire_integer::parse_signed_decimal("-170141183460469231731687303715884105728");
    let signed_maximum, signed_max_ok = goose_wire_integer::parse_signed_decimal("170141183460469231731687303715884105727");
    assert(min_ok && signed_max_ok);
    assert_equal(minimum, goose_wire_integer::Int128 { 0, 0x8000000000000000 });
    assert_equal(signed_maximum, goose_wire_integer::Int128 { 0xFFFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF });
    var min_output: u8[>..] = [];
    var max_output: u8[>..] = [];
    goose_wire_integer::append_decimal(min_output, minimum);
    goose_wire_integer::append_decimal(max_output, signed_maximum);
    assert(min_output == "-170141183460469231731687303715884105728");
    assert(max_output == "170141183460469231731687303715884105727");
    for text in ["", "-", "+1", "--1", "- 1", "-1x", "1.5", "1e1",
                 "170141183460469231731687303715884105728",
                 "-170141183460469231731687303715884105729",
                 "340282366920938463463374607431768211456"] {
        let invalid, valid = goose_wire_integer::parse_signed_decimal(text);
        assert(!valid);
        assert_equal(invalid, goose_wire_integer::Int128 { 0, 0 });
    }
    let zero, zero_ok = goose_wire_integer::parse_signed_decimal("-0000");
    assert(zero_ok);
    assert_equal(zero, goose_wire_integer::from_i64(0));
    var zero_text: u8[>..] = [];
    goose_wire_integer::append_decimal(zero_text, zero);
    assert(zero_text == "0");
}

fn conversions() {
    let unsigned_values: u64[16] = [
        0, 127, 128, 255, 256, 32767, 32768, 65535, 65536,
        2147483647, 2147483648, 4294967295, 4294967296,
        9223372036854775807, 9223372036854775808, 0xFFFFFFFFFFFFFFFF
    ];
    for value in unsigned_values {
        let wide = goose_wire_integer::from_u64(value);
        let signed, signed_ok = goose_wire_integer::to_signed(wide);
        assert(signed_ok);
        let unsigned_again, unsigned_ok = goose_wire_integer::to_unsigned(signed);
        assert(unsigned_ok);
        assert_equal(unsigned_again, wide);
        let native, native_ok = goose_wire_integer::to_u64(wide);
        let signed_native, signed_native_ok = goose_wire_integer::to_u64(signed);
        assert(native_ok && signed_native_ok && native == value && signed_native == value);
        let u8_value, u8_ok = goose_wire_integer::to_u8(wide);
        let u16_value, u16_ok = goose_wire_integer::to_u16(wide);
        let u32_value, u32_ok = goose_wire_integer::to_u32(wide);
        let i8_value, i8_ok = goose_wire_integer::to_i8(wide);
        let i16_value, i16_ok = goose_wire_integer::to_i16(wide);
        let i32_value, i32_ok = goose_wire_integer::to_i32(wide);
        let i64_value, i64_ok = goose_wire_integer::to_i64(wide);
        assert(u8_ok == (value <= 255));
        assert(u16_ok == (value <= 65535));
        assert(u32_ok == (value <= 4294967295));
        assert(i8_ok == (value <= 127));
        assert(i16_ok == (value <= 32767));
        assert(i32_ok == (value <= 2147483647));
        assert(i64_ok == (value <= 9223372036854775807));
        if u8_ok { assert(u8_value == value); } else { assert(u8_value == 0); }
        if u16_ok { assert(u16_value == value); } else { assert(u16_value == 0); }
        if u32_ok { assert(u32_value == value); } else { assert(u32_value == 0); }
        if i8_ok { assert(i8_value as u64 == value); } else { assert(i8_value == 0); }
        if i16_ok { assert(i16_value as u64 == value); } else { assert(i16_value == 0); }
        if i32_ok { assert(i32_value as u64 == value); } else { assert(i32_value == 0); }
        if i64_ok { assert(i64_value as u64 == value); } else { assert(i64_value == 0); }
    }
    for value in [-9223372036854775807 - 1, -2147483649, -2147483648,
                       -32769, -32768, -129, -128, -1, 0, 127, 128, 255,
                       256, 32767, 32768, 65535, 65536, 2147483647, 2147483648,
                       4294967295, 4294967296, 9223372036854775807] {
        let wide = goose_wire_integer::from_i64(value);
        let native, native_ok = goose_wire_integer::to_i64(wide);
        assert(native_ok && native == value);
        let i8_value, i8_ok = goose_wire_integer::to_i8(wide);
        let i16_value, i16_ok = goose_wire_integer::to_i16(wide);
        let i32_value, i32_ok = goose_wire_integer::to_i32(wide);
        let u8_value, u8_ok = goose_wire_integer::to_u8(wide);
        let u16_value, u16_ok = goose_wire_integer::to_u16(wide);
        let u32_value, u32_ok = goose_wire_integer::to_u32(wide);
        let u64_value, u64_ok = goose_wire_integer::to_u64(wide);
        let unsigned_value, unsigned_ok = goose_wire_integer::to_unsigned(wide);
        assert(i8_ok == (value >= -128 && value <= 127));
        assert(i16_ok == (value >= -32768 && value <= 32767));
        assert(i32_ok == (value >= -2147483648 && value <= 2147483647));
        assert(u8_ok == (value >= 0 && value <= 255));
        assert(u16_ok == (value >= 0 && value <= 65535));
        assert(u32_ok == (value >= 0 && value <= 4294967295));
        assert(u64_ok == (value >= 0) && unsigned_ok == (value >= 0));
        if i8_ok { assert(i8_value == value); } else { assert(i8_value == 0); }
        if i16_ok { assert(i16_value == value); } else { assert(i16_value == 0); }
        if i32_ok { assert(i32_value == value); } else { assert(i32_value == 0); }
        if u8_ok { assert(u8_value as i64 == value); } else { assert(u8_value == 0); }
        if u16_ok { assert(u16_value as i64 == value); } else { assert(u16_value == 0); }
        if u32_ok { assert(u32_value as i64 == value); } else { assert(u32_value == 0); }
        if u64_ok { assert(u64_value == value as u64); } else { assert(u64_value == 0); }
        if unsigned_ok { assert_equal(unsigned_value, goose_wire_integer::from_u64(value as u64)); }
        else { assert_equal(unsigned_value, goose_wire_integer::UInt128 { 0, 0 }); }
    }
    let too_wide = goose_wire_integer::UInt128 { 0, 1 };
    let narrow, narrow_ok = goose_wire_integer::to_u64(too_wide);
    let signed_narrow, signed_narrow_ok = goose_wire_integer::to_i64(too_wide);
    let signed_overflow, signed_overflow_ok = goose_wire_integer::to_signed(
        goose_wire_integer::UInt128 { 0, 0x8000000000000000 });
    assert(!narrow_ok && narrow == 0 && !signed_narrow_ok && signed_narrow == 0);
    assert(!signed_overflow_ok);
    assert_equal(signed_overflow, goose_wire_integer::Int128 { 0, 0 });
    for value in [goose_wire_integer::Int128 { 0, 1 },
                  goose_wire_integer::Int128 { 0, 0xFFFFFFFFFFFFFFFF },
                  goose_wire_integer::Int128 { 0, 0x8000000000000000 },
                  goose_wire_integer::Int128 { 0xFFFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF }] {
        let result, ok = goose_wire_integer::to_i64(value);
        assert(!ok && result == 0);
    }
}

fn arithmetic() {
    let zero = goose_wire_integer::UInt128 { 0, 0 };
    let one = goose_wire_integer::from_u64(1);
    let maximum = goose_wire_integer::UInt128 { 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF };
    let minimum = goose_wire_integer::Int128 { 0, 0x8000000000000000 };
    let signed_maximum = goose_wire_integer::Int128 { 0xFFFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF };
    let signed_one = goose_wire_integer::from_i64(1);
    let minus_one = goose_wire_integer::from_i64(-1);
    let overflow, overflow_ok = goose_wire_integer::add(maximum, one);
    let underflow, underflow_ok = goose_wire_integer::subtract(zero, one);
    let mul_overflow, mul_overflow_ok = goose_wire_integer::multiply_ten(maximum);
    assert(!overflow_ok && !underflow_ok && !mul_overflow_ok);
    assert_equal(overflow, zero);
    assert_equal(underflow, zero);
    assert_equal(mul_overflow, zero);
    let carry, carry_ok = goose_wire_integer::add(goose_wire_integer::from_u64(0xFFFFFFFFFFFFFFFF), one);
    let borrow, borrow_ok = goose_wire_integer::subtract(goose_wire_integer::UInt128 { 0, 1 }, one);
    assert(carry_ok && borrow_ok);
    assert_equal(carry, goose_wire_integer::UInt128 { 0, 1 });
    assert_equal(borrow, goose_wire_integer::from_u64(0xFFFFFFFFFFFFFFFF));
    let positive_overflow, positive_ok = goose_wire_integer::add(signed_maximum, signed_one);
    let negative_overflow, negative_ok = goose_wire_integer::add(minimum, minus_one);
    let sub_positive, sub_positive_ok = goose_wire_integer::subtract(signed_maximum, minus_one);
    let sub_negative, sub_negative_ok = goose_wire_integer::subtract(minimum, signed_one);
    let neg_overflow, neg_ok = goose_wire_integer::negate(minimum);
    assert(!positive_ok && !negative_ok && !sub_positive_ok && !sub_negative_ok && !neg_ok);
    assert_equal(positive_overflow, goose_wire_integer::from_i64(0));
    assert_equal(negative_overflow, goose_wire_integer::from_i64(0));
    assert_equal(sub_positive, goose_wire_integer::from_i64(0));
    assert_equal(sub_negative, goose_wire_integer::from_i64(0));
    assert_equal(neg_overflow, goose_wire_integer::from_i64(0));
    let extremes_sum, extremes_ok = goose_wire_integer::add(minimum, signed_maximum);
    let same_difference, same_ok = goose_wire_integer::subtract(minimum, minimum);
    let zero_negation, zero_negation_ok = goose_wire_integer::negate(goose_wire_integer::from_i64(0));
    assert(extremes_ok && same_ok && zero_negation_ok);
    assert_equal(extremes_sum, minus_one);
    assert_equal(same_difference, goose_wire_integer::from_i64(0));
    assert_equal(zero_negation, goose_wire_integer::from_i64(0));
    assert(goose_wire_integer::compare(minimum, minus_one) < 0);
    assert(goose_wire_integer::compare(minus_one, goose_wire_integer::from_i64(0)) < 0);
    assert(goose_wire_integer::compare(signed_one, signed_maximum) < 0);
    assert(goose_wire_integer::compare(goose_wire_integer::from_i64(-2), minus_one) < 0);
    let high_negative = goose_wire_integer::Int128 { 0, 0xFFFFFFFFFFFFFFFF };
    let low_positive = goose_wire_integer::Int128 { 0xFFFFFFFFFFFFFFFF, 0 };
    assert(goose_wire_integer::compare(high_negative, minus_one) < 0);
    assert(goose_wire_integer::compare(low_positive, signed_one) > 0);

    let unsigned_tenth, last_unsigned_digit = goose_wire_integer::divide_ten(maximum);
    let unsigned_product, unsigned_product_ok = goose_wire_integer::multiply_ten(unsigned_tenth);
    let unsigned_beyond, unsigned_beyond_ok = goose_wire_integer::add(unsigned_tenth, one);
    let unsigned_bad_product, unsigned_bad_product_ok = goose_wire_integer::multiply_ten(unsigned_beyond);
    assert(last_unsigned_digit == 5 && unsigned_product_ok && unsigned_beyond_ok);
    assert(!unsigned_bad_product_ok);
    assert_equal(unsigned_bad_product, zero);
    let unsigned_restored, unsigned_restored_ok = goose_wire_integer::add(unsigned_product, goose_wire_integer::from_u64(5));
    assert(unsigned_restored_ok);
    assert_equal(unsigned_restored, maximum);
    let max_tenth, max_digit = goose_wire_integer::divide_ten(signed_maximum);
    let min_tenth, min_digit = goose_wire_integer::divide_ten(minimum);
    assert(max_digit == 7 && min_digit == -8);
    let max_scaled, max_scaled_ok = goose_wire_integer::multiply_ten(max_tenth);
    let min_scaled, min_scaled_ok = goose_wire_integer::multiply_ten(min_tenth);
    assert(max_scaled_ok && min_scaled_ok);
    let max_restored, max_restored_ok = goose_wire_integer::add(max_scaled, goose_wire_integer::from_i64(7));
    let min_restored, min_restored_ok = goose_wire_integer::add(min_scaled, goose_wire_integer::from_i64(-8));
    assert(max_restored_ok && min_restored_ok);
    assert_equal(max_restored, signed_maximum);
    assert_equal(min_restored, minimum);
    let max_beyond, max_beyond_ok = goose_wire_integer::add(max_tenth, signed_one);
    let min_beyond, min_beyond_ok = goose_wire_integer::subtract(min_tenth, signed_one);
    let max_bad, max_bad_ok = goose_wire_integer::multiply_ten(max_beyond);
    let min_bad, min_bad_ok = goose_wire_integer::multiply_ten(min_beyond);
    assert(max_beyond_ok && min_beyond_ok && !max_bad_ok && !min_bad_ok);
    assert_equal(max_bad, goose_wire_integer::from_i64(0));
    assert_equal(min_bad, goose_wire_integer::from_i64(0));

    for a: i64 in -64..65 {
        for b: i64 in -64..65 {
            let left = goose_wire_integer::from_i64(a);
            let right = goose_wire_integer::from_i64(b);
            let sum, sum_ok = goose_wire_integer::add(left, right);
            let difference, difference_ok = goose_wire_integer::subtract(left, right);
            assert(sum_ok && difference_ok);
            assert_equal(sum, goose_wire_integer::from_i64(a + b));
            assert_equal(difference, goose_wire_integer::from_i64(a - b));
            assert(goose_wire_integer::compare(left, right) == (if a < b { -1 } else { if a > b { 1 } else { 0 } }));
        }
    }
}

fn shifts_and_zigzag() {
    let one = goose_wire_integer::from_u64(1);
    let zero = goose_wire_integer::from_u64(0);
    let minus_one = goose_wire_integer::from_i64(-1);
    let minimum = goose_wire_integer::Int128 { 0, 0x8000000000000000 };
    let maximum = goose_wire_integer::Int128 { 0xFFFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF };
    for count: u32 in 0..128 {
        assert_equal(goose_wire_integer::shift_right(goose_wire_integer::shift_left(one, count), count), one);
        assert_equal(goose_wire_integer::shift_right(minus_one, count), minus_one);
    }
    assert_equal(goose_wire_integer::shift_left(one, 0), one);
    assert_equal(goose_wire_integer::shift_right(one, 0), one);
    assert_equal(goose_wire_integer::shift_left(one, 64), goose_wire_integer::UInt128 { 0, 1 });
    assert_equal(goose_wire_integer::shift_right(goose_wire_integer::UInt128 { 0, 1 }, 64), one);
    assert_equal(goose_wire_integer::shift_right(minimum, 64), goose_wire_integer::Int128 { 0x8000000000000000, 0xFFFFFFFFFFFFFFFF });
    assert_equal(goose_wire_integer::shift_left(minus_one, 64), goose_wire_integer::Int128 { 0, 0xFFFFFFFFFFFFFFFF });
    assert_equal(goose_wire_integer::shift_right(minimum, 127), minus_one);
    let full_width_counts: u32[3] = [128, 129, 4294967295];
    for count in full_width_counts {
        assert_equal(goose_wire_integer::shift_left(one, count), zero);
        assert_equal(goose_wire_integer::shift_right(one, count), zero);
        assert_equal(goose_wire_integer::shift_left(minus_one, count), goose_wire_integer::from_i64(0));
        assert_equal(goose_wire_integer::shift_right(minimum, count), minus_one);
        assert_equal(goose_wire_integer::shift_right(maximum, count), goose_wire_integer::from_i64(0));
    }
    for value: i64 in -256..257 {
        let encoded = goose_wire_integer::zigzag_encode(goose_wire_integer::from_i64(value));
        let expected = if value < 0 { -value * 2 - 1 } else { value * 2 };
        assert_equal(encoded, goose_wire_integer::from_u64(expected as u64));
    }
    assert_equal(goose_wire_integer::zigzag_encode(goose_wire_integer::from_i64(-64)), goose_wire_integer::from_u64(127));
    assert_equal(goose_wire_integer::zigzag_encode(goose_wire_integer::from_i64(64)), goose_wire_integer::from_u64(128));
    assert_equal(goose_wire_integer::zigzag_encode(goose_wire_integer::from_i64(-65)), goose_wire_integer::from_u64(129));
    assert_equal(goose_wire_integer::zigzag_encode(goose_wire_integer::from_i64(-9223372036854775807 - 1)),
                 goose_wire_integer::from_u64(0xFFFFFFFFFFFFFFFF));
    assert_equal(goose_wire_integer::zigzag_encode(goose_wire_integer::from_i64(9223372036854775807)),
                 goose_wire_integer::from_u64(0xFFFFFFFFFFFFFFFE));
    assert_equal(goose_wire_integer::zigzag_encode(minimum),
                 goose_wire_integer::UInt128 { 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF });
    assert_equal(goose_wire_integer::zigzag_encode(maximum),
                 goose_wire_integer::UInt128 { 0xFFFFFFFFFFFFFFFE, 0xFFFFFFFFFFFFFFFF });
}

fn binary_boundaries() {
    let value = goose_wire_integer::UInt128 { 0x0807060504030201, 0x100F0E0D0C0B0A09 };
    var bytes: u8[>..] = [];
    bytes.push(99);
    goose_wire_integer::write_u128le(bytes, value);
    goose_wire_integer::write_u128be(bytes, value);
    goose_wire_integer::write_i128le(bytes, goose_wire_integer::from_i64(-1));
    goose_wire_integer::write_i128be(bytes, goose_wire_integer::Int128 { 0, 0x8000000000000000 });
    for i in 0..16 {
        assert(bytes[1 + i] == i + 1);
        assert(bytes[17 + i] == 16 - i);
        assert(bytes[33 + i] == 255);
        assert(bytes[49 + i] == (if i == 0 { 128 } else { 0 }));
    }
    let unaligned, unaligned_ok = goose_wire_integer::read_u128le(bytes, 1);
    assert(unaligned_ok);
    assert_equal(unaligned, value);
    for at in [-1, 50, 65, 9223372036854775807, -9223372036854775807 - 1] {
        let le, le_ok = goose_wire_integer::read_u128le(bytes, at);
        let be, be_ok = goose_wire_integer::read_u128be(bytes, at);
        let signed_le, signed_le_ok = goose_wire_integer::read_i128le(bytes, at);
        let signed_be, signed_be_ok = goose_wire_integer::read_i128be(bytes, at);
        assert(!le_ok && !be_ok && !signed_le_ok && !signed_be_ok);
        assert_equal(le, goose_wire_integer::from_u64(0));
        assert_equal(be, goose_wire_integer::from_u64(0));
        assert_equal(signed_le, goose_wire_integer::from_i64(0));
        assert_equal(signed_be, goose_wire_integer::from_i64(0));
    }
    for size in 0..16 {
        let short, short_ok = goose_wire_integer::read_u128le(bytes[..size], 0);
        assert(!short_ok);
        assert_equal(short, goose_wire_integer::from_u64(0));
    }
    var reader = binary::reader(bytes);
    assert(binary::skip(reader, 1));
    let le, le_ok = goose_wire_integer::read_u128le(reader);
    let be, be_ok = goose_wire_integer::read_u128be(reader);
    let signed_le, signed_le_ok = goose_wire_integer::read_i128le(reader);
    let signed_be, signed_be_ok = goose_wire_integer::read_i128be(reader);
    assert(le_ok && be_ok && signed_le_ok && signed_be_ok && reader.pos == 65);
    assert_equal(le, value);
    assert_equal(be, value);
    assert_equal(signed_le, goose_wire_integer::from_i64(-1));
    assert_equal(signed_be, goose_wire_integer::Int128 { 0, 0x8000000000000000 });
    let past, past_ok = goose_wire_integer::read_u128be(reader);
    assert(!past_ok && reader.pos == 65);
    assert_equal(past, goose_wire_integer::from_u64(0));
    var short_reader = binary::reader(bytes[..15]);
    let short_signed, short_signed_ok = goose_wire_integer::read_i128le(short_reader);
    assert(!short_signed_ok && short_reader.pos == 0);
    assert_equal(short_signed, goose_wire_integer::from_i64(0));
    let retry, retry_ok = binary::read_u8(short_reader);
    assert(retry_ok && retry == 99 && short_reader.pos == 1);
}

fn deterministic_properties() {
    for value in [goose_wire_integer::UInt128 { 0, 0 },
                  goose_wire_integer::UInt128 { 1, 0 },
                  goose_wire_integer::UInt128 { 0xFFFFFFFFFFFFFFFF, 0 },
                  goose_wire_integer::UInt128 { 0, 1 },
                  goose_wire_integer::UInt128 { 0, 0x8000000000000000 },
                  goose_wire_integer::UInt128 { 0xFFFFFFFFFFFFFFFF, 0x7FFFFFFFFFFFFFFF },
                  goose_wire_integer::UInt128 { 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF }] {
        unsigned_roundtrip(value);
        signed_roundtrip(goose_wire_integer::Int128 { value.lo, value.hi });
    }
    // Xorshift uses only bit operations, never overflowing native arithmetic.
    var state: u64 = 0x9E3779B97F4A7C15;
    for iteration in 0..128 {
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        let lo = state;
        state ^= state << 13;
        state ^= state >> 7;
        state ^= state << 17;
        let value = goose_wire_integer::UInt128 { lo, state };
        let signed = goose_wire_integer::Int128 { value.lo, value.hi };
        unsigned_roundtrip(value);
        signed_roundtrip(signed);
        let negative, negative_ok = goose_wire_integer::negate(signed);
        assert(negative_ok);
        let cancelled, cancelled_ok = goose_wire_integer::add(signed, negative);
        assert(cancelled_ok);
        assert_equal(cancelled, goose_wire_integer::from_i64(0));
        let smaller = goose_wire_integer::shift_right(value, 1);
        let difference, difference_ok = goose_wire_integer::subtract(value, smaller);
        let restored, restored_ok = goose_wire_integer::add(difference, smaller);
        assert(difference_ok && restored_ok);
        assert_equal(restored, value);
        var left = value;
        var right = value;
        var signed_right = signed;
        for count: u32 in 0..130 {
            assert_equal(goose_wire_integer::shift_left(value, count), left);
            assert_equal(goose_wire_integer::shift_right(value, count), right);
            assert_equal(goose_wire_integer::shift_right(signed, count), signed_right);
            left = goose_wire_integer::shift_left(left, 1);
            right = goose_wire_integer::shift_right(right, 1);
            signed_right = goose_wire_integer::shift_right(signed_right, 1);
        }
    }
}

fn main() {
    decimal_boundaries();
    conversions();
    arithmetic();
    shifts_and_zigzag();
    binary_boundaries();
    deterministic_properties();
    print("integer boundaries passed");
}
