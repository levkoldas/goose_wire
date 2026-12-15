import std;
import base64;
import adapters;
import model;
import error;
import workspace;
import integer;

fn base64_roundtrip(source: const u8[:], spelling: const u8[:], profile: goose_wire_adapters::Base64Profile) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var encoded: u8[>..] = [];
    assert(goose_wire_adapters::base64_encode(encoded, source, ws, profile));
    assert(encoded == spelling && ws.accounting.output_bytes == spelling.len as u64);
    var decoded: u8[>..] = [];
    assert(goose_wire_adapters::base64_decode(decoded, spelling, ws, profile));
    assert(decoded == source && ws.accounting.result_bytes == source.len as u64);
}
fn base64_profiles() {
    let standard = goose_wire_adapters::Base64Profile {};
    let unpadded = goose_wire_adapters::Base64Profile { padded: false };
    let url = goose_wire_adapters::Base64Profile { alphabet: goose_wire_adapters::Base64Alphabet.URLSafe };
    let url_unpadded = goose_wire_adapters::Base64Profile { alphabet: goose_wire_adapters::Base64Alphabet.URLSafe, padded: false };
    base64_roundtrip("", "", standard);
    base64_roundtrip("f", "Zg==", standard); // Appendix C: 66 hex, not decimal 66.
    base64_roundtrip("fo", "Zm8=", standard);
    base64_roundtrip("foo", "Zm9v", standard);
    base64_roundtrip("foob", "Zm9vYg==", standard);
    base64_roundtrip("fooba", "Zm9vYmE=", standard);
    base64_roundtrip("foobar", "Zm9vYmFy", standard);
    base64_roundtrip("f", "Zg", unpadded);
    base64_roundtrip("fo", "Zm8", unpadded);
    base64_roundtrip("foo", "Zm9v", unpadded);
    let bytes: u8[2] = [0xFB, 0xFF];
    base64_roundtrip(bytes, "+/8=", standard);
    base64_roundtrip(bytes, "-_8=", url);
    base64_roundtrip(bytes, "+/8", unpadded);
    base64_roundtrip(bytes, "-_8", url_unpadded);
    base64_roundtrip(bytes[..1], "-w==", url);
    base64_roundtrip(bytes[..1], "-w", url_unpadded);
    base64_roundtrip("foob", "Zm9vYg", unpadded);
    for text in ["Zh==", "Zm9=", "Zg", "Zg=", "Zg===", "Z===", "====", "=AAA", "AA=A", "AA==AAAA", "Zg==\n", "Z g==", "-_8="] {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var out: u8[>..] = [0xA5];
        assert(!goose_wire_adapters::base64_decode(out, text, ws));
        assert(out.len == 1 && out[0] == 0xA5 && ws.error.category != goose_wire_error::Category.None);
        assert(ws.accounting.result_bytes == 0);
    }
    for text in ["A", "Zh", "Zm9", "Zg==", "Zm8=", "+/8="] {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var out: u8[>..] = [];
        assert(!goose_wire_adapters::base64_decode(out, text, ws, unpadded));
        assert(out.len == 0);
    }
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var out: u8[>..] = [];
    assert(!goose_wire_adapters::base64_decode(out, "+/8=", ws, url));
    assert(ws.error.category == goose_wire_error::Category.InvalidText);
    assert(goose_wire_workspace::reset(ws));
    var fixed: u8[>..] = [];
    let fixed_ok = goose_wire_adapters::base64_fixed(fixed, "Zg==", 1, ws);
    assert(fixed_ok && fixed.len == 1 && fixed[0] == 0x66);
    assert(goose_wire_workspace::reset(ws));
    var wrong: u8[>..] = [];
    let wrong_ok = goose_wire_adapters::base64_fixed(wrong, "Zg==", 2, ws);
    assert(!wrong_ok && wrong.len == 0 && ws.error.category == goose_wire_error::Category.InvalidLength);
    assert(goose_wire_workspace::reset(ws));
    var reserved: u8[>..] = [];
    let reserved_ok = goose_wire_adapters::base64_fixed(reserved, "Zg==", 0xFFFFFFFFFFFFFFFF, ws);
    assert(!reserved_ok && reserved.len == 0 && ws.error.category == goose_wire_error::Category.InvalidLength);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_adapters::base64_fixed(fixed, "Zm8=", 2, ws));
    assert(fixed == "ffo" && ws.accounting.result_bytes == 2);
    let lengths: u64[3] = [0, 2, 0xFFFFFFFFFFFFFFFF];
    for length in lengths {
        var local = goose_wire_workspace::DecodeWorkspace {};
        var destination: u8[>..] = [7];
        assert(!goose_wire_adapters::base64_fixed(destination, "Zg==", length, local));
        assert(destination.len == 1 && destination[0] == 7 && local.accounting.result_bytes == 0);
        assert(local.error.category == goose_wire_error::Category.InvalidLength);
    }
    for text in ["Zh==", "Z g==", "Zg==="] {
        var local = goose_wire_workspace::DecodeWorkspace {};
        var destination: u8[>..] = [7];
        assert(!goose_wire_adapters::base64_fixed(destination, text, 1, local));
        assert(destination.len == 1 && destination[0] == 7 && local.accounting.result_bytes == 0);
    }
    var limited = goose_wire_workspace::DecodeWorkspace {};
    limited.limits.result_bytes = 0;
    assert(!goose_wire_adapters::base64_fixed(fixed, "Zg==", 1, limited));
    assert(fixed == "ffo" && limited.accounting.result_bytes == 0);
    assert(limited.error.category == goose_wire_error::Category.LimitExceeded);
    // Exhaust all forbidden unused bits, in both partial-quantum sizes.
    for low in 1..16 {
        var local = goose_wire_workspace::DecodeWorkspace {};
        var text: u8[4] = ['Z', base64::symbol((32 + low) as u8), '=', '='];
        var decoded: u8[>..] = [];
        assert(!goose_wire_adapters::base64_decode(decoded, text, local));
        assert(local.error.offset == 1 && decoded.len == 0);
    }
    for low in 1..4 {
        var local = goose_wire_workspace::DecodeWorkspace {};
        let text: u8[4] = ['Z', 'm', base64::symbol((60 + low) as u8), '='];
        var decoded: u8[>..] = [];
        assert(!goose_wire_adapters::base64_decode(decoded, text, local));
        assert(local.error.offset == 2 && decoded.len == 0);
    }
}
fn hex_profiles() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let bytes: u8[4] = [0, 1, 0xAF, 0xFF];
    var text: u8[>..] = [];
    assert(goose_wire_adapters::hex_encode(text, bytes, ws));
    assert(text == "0001afff");
    var decoded: u8[>..] = [];
    assert(goose_wire_adapters::hex_decode(decoded, text, ws));
    assert(decoded == bytes);
    for bad in ["0", "001", "aF", "gg", "ff ", "0x12"] {
        var local = goose_wire_workspace::DecodeWorkspace {};
        var out: u8[>..] = [7];
        assert(!goose_wire_adapters::hex_decode(out, bad, local));
        assert(out.len == 1 && out[0] == 7);
    }
    var fixed: u8[>..] = [];
    let ok = goose_wire_adapters::hex_fixed(fixed, "0001AfFF", 4, ws, goose_wire_adapters::HexCase.CaseInsensitive);
    assert(ok && fixed == bytes);
    var empty: u8[>..] = [];
    let empty_ok = goose_wire_adapters::hex_fixed(empty, "", 0, ws);
    assert(empty_ok && empty.len == 0);
    var wrong: u8[>..] = [];
    let wrong_ok = goose_wire_adapters::hex_fixed(wrong, "ff", 2, ws);
    assert(!wrong_ok && wrong.len == 0 && ws.error.category == goose_wire_error::Category.InvalidLength);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_adapters::hex_fixed(fixed, "ff", 1, ws));
    assert(fixed.len == 5 && fixed[4] == 0xFF && ws.accounting.result_bytes == 1);
    let lengths: u64[3] = [0, 2, 0xFFFFFFFFFFFFFFFF];
    for length in lengths {
        var local = goose_wire_workspace::DecodeWorkspace {};
        var destination: u8[>..] = [7];
        assert(!goose_wire_adapters::hex_fixed(destination, "ff", length, local));
        assert(destination.len == 1 && destination[0] == 7 && local.accounting.result_bytes == 0);
        assert(local.error.category == goose_wire_error::Category.InvalidLength);
    }
    for text in ["g0", "aF", "00gg"] {
        var local = goose_wire_workspace::DecodeWorkspace {};
        var destination: u8[>..] = [7];
        assert(!goose_wire_adapters::hex_fixed(destination, text, text.len as u64 / 2, local));
        assert(destination.len == 1 && destination[0] == 7 && local.accounting.result_bytes == 0);
        assert(local.error.category == goose_wire_error::Category.InvalidText);
    }
    var limited = goose_wire_workspace::DecodeWorkspace {};
    limited.limits.result_bytes = 0;
    assert(!goose_wire_adapters::hex_fixed(fixed, "ff", 1, limited));
    assert(fixed.len == 5 && fixed[4] == 0xFF && limited.accounting.result_bytes == 0);
    assert(limited.error.category == goose_wire_error::Category.LimitExceeded);
}
fn integer_profiles() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let maximum, max_ok = goose_wire_adapters::unsigned_text("340282366920938463463374607431768211455", ws);
    assert(max_ok && maximum.lo == 0xFFFFFFFFFFFFFFFF && maximum.hi == 0xFFFFFFFFFFFFFFFF);
    var out: u8[>..] = [];
    assert(goose_wire_adapters::unsigned_text_encode(out, maximum, ws));
    assert(out == "340282366920938463463374607431768211455");
    let minimum, min_ok = goose_wire_adapters::signed_text("-170141183460469231731687303715884105728", ws);
    assert(min_ok && minimum.lo == 0 && minimum.hi == 0x8000000000000000);
    out.resize(0);
    assert(goose_wire_adapters::signed_text_encode(out, minimum, ws));
    assert(out == "-170141183460469231731687303715884105728");
    for bad in ["", "-1", "+1", "01", " 1", "1 ", "1.0", "1e0", "340282366920938463463374607431768211456"] {
        var local = goose_wire_workspace::DecodeWorkspace {};
        let value, ok = goose_wire_adapters::unsigned_text(bad, local);
        assert(!ok && value.lo == 0 && value.hi == 0);
    }
    for bad in ["-0", "-01", "+1", "--1", "170141183460469231731687303715884105728", "-170141183460469231731687303715884105729"] {
        var local = goose_wire_workspace::DecodeWorkspace {};
        let value, ok = goose_wire_adapters::signed_text(bad, local);
        assert(!ok && value.lo == 0 && value.hi == 0);
    }
    let permissive = goose_wire_adapters::IntegerTextProfile { allow_plus: true, leading_zeros: goose_wire_adapters::LeadingZeros.Allow };
    let plus, plus_ok = goose_wire_adapters::unsigned_text("+00042", ws, goose_wire_integer::from_u64(255), permissive);
    assert(plus_ok && plus.lo == 42);
    let minus_zero, minus_ok = goose_wire_adapters::signed_text("-000", ws, goose_wire_integer::from_i64(-128), goose_wire_integer::from_i64(127), permissive);
    assert(minus_ok && minus_zero.lo == 0 && minus_zero.hi == 0);
    let profile = goose_wire_adapters::IntegerTextProfile { radix: 16, uppercase_input: true };
    let hex, hex_ok = goose_wire_adapters::unsigned_text("FF", ws, goose_wire_integer::from_u64(255), profile);
    assert(hex_ok && hex.lo == 255);
    out.resize(0);
    assert(goose_wire_adapters::unsigned_text_encode(out, hex, ws, 16));
    assert(out == "ff");
    out.resize(0);
    assert(goose_wire_adapters::signed_text_encode(out, goose_wire_integer::from_i64(-5), ws, 2));
    assert(out == "-101");
    let narrow, narrow_ok = goose_wire_adapters::signed_text("128", ws, goose_wire_integer::from_i64(-128), goose_wire_integer::from_i64(127));
    assert(!narrow_ok && ws.error.category == goose_wire_error::Category.Range);
    assert(goose_wire_workspace::reset(ws));
    let wide, wide_ok = goose_wire_adapters::unsigned_text("256", ws, goose_wire_integer::from_u64(255));
    assert(!wide_ok && ws.error.category == goose_wire_error::Category.Range);
    assert(goose_wire_workspace::reset(ws));
    let invalid, invalid_ok = goose_wire_adapters::unsigned_text("1", ws, maximum, goose_wire_adapters::IntegerTextProfile { radix: 1 });
    assert(!invalid_ok && ws.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_workspace::reset(ws));
    let malformed, malformed_ok = goose_wire_adapters::signed_text("-12x", ws);
    assert(!malformed_ok && ws.error.offset == 3 && ws.error.category == goose_wire_error::Category.InvalidText);
    for radix in 2..37 {
        var local = goose_wire_workspace::DecodeWorkspace {};
        var spelling: u8[>..] = [];
        assert(goose_wire_adapters::unsigned_text_encode(spelling, maximum, local, radix as u32));
        let restored, restored_ok = goose_wire_adapters::unsigned_text(spelling, local, maximum, goose_wire_adapters::IntegerTextProfile { radix: radix as u32 });
        assert(restored_ok && restored.lo == maximum.lo && restored.hi == maximum.hi);
    }
}
fn uuid_profiles() {
    for spelling in ["00000000-0000-0000-0000-000000000000", "ffffffff-ffff-ffff-ffff-ffffffffffff", "00112233-4455-6677-8899-aabbccddeeff"] {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        let parsed, ok = goose_wire_adapters::uuid_text(spelling, ws);
        assert(ok);
        var value = parsed;
        var text: u8[>..] = [];
        var bytes: u8[>..] = [];
        assert(goose_wire_adapters::uuid_text_encode(text, value, ws) && text == spelling);
        assert(goose_wire_adapters::uuid_binary_encode(bytes, value, ws) && bytes.len == 16);
        let binary, binary_ok = goose_wire_adapters::uuid_binary(bytes, ws);
        assert(binary_ok && binary.bytes == value.bytes);
    }
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let upper, upper_ok = goose_wire_adapters::uuid_text("00112233-4455-6677-8899-AABBCCDDEEFF", ws);
    assert(upper_ok);
    let ordered: u8[16] = [0x00, 0x11, 0x22, 0x33, 0x44, 0x55, 0x66, 0x77, 0x88, 0x99, 0xAA, 0xBB, 0xCC, 0xDD, 0xEE, 0xFF];
    assert(upper.bytes == ordered);
    for bad in ["00000000000000000000000000000000", "00000000_0000-0000-0000-000000000000", "g0000000-0000-0000-0000-000000000000", "00000000-0000-0000-0000-000000000000 "] {
        var local = goose_wire_workspace::DecodeWorkspace {};
        let value, ok = goose_wire_adapters::uuid_text(bad, local);
        assert(!ok && local.error.category != goose_wire_error::Category.None);
    }
    let short, short_ok = goose_wire_adapters::uuid_binary("short", ws);
    assert(!short_ok && ws.error.category == goose_wire_error::Category.InvalidLength);
}
fn timestamp_roundtrip(spelling: const u8[:]) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let parsed, ok = goose_wire_adapters::timestamp_text(spelling, ws);
    assert(ok);
    var value = parsed;
    var text: u8[>..] = [];
    assert(goose_wire_adapters::timestamp_text_encode(text, value, ws));
    assert(text == spelling);
}
fn timestamp_profiles() {
    for spelling in ["0001-01-01T00:00:00Z", "9999-12-31T23:59:59.999999999Z", "2000-02-29T12:00:00Z", "2024-02-29T00:00:00.100Z", "1900-03-01T00:00:00+00:00", "2000-01-01T00:00:00-00:00", "2000-01-01T00:00:00+23:59", "2000-01-01T00:00:00-23:59"] { timestamp_roundtrip(spelling); }
    for spelling in ["2000-01-01T00:00:00.1Z", "2000-01-01T00:00:00.12Z", "2000-01-01T00:00:00.123Z", "2000-01-01T00:00:00.1234Z", "2000-01-01T00:00:00.12345Z", "2000-01-01T00:00:00.123456Z", "2000-01-01T00:00:00.1234567Z", "2000-01-01T00:00:00.12345678Z", "2000-01-01T00:00:00.123456789Z"] { timestamp_roundtrip(spelling); }
    for bad in ["0000-01-01T00:00:00Z", "10000-01-01T00:00:00Z", "1900-02-29T00:00:00Z", "2100-02-29T00:00:00Z", "2023-02-29T00:00:00Z", "2024-04-31T00:00:00Z", "2024-00-01T00:00:00Z", "2024-13-01T00:00:00Z", "2024-01-00T00:00:00Z", "2024-01-01T24:00:00Z", "2024-01-01T00:60:00Z", "2016-12-31T23:59:60Z", "2024-01-01t00:00:00Z", "2024-01-01T00:00:00z", "2024-01-01T00:00:00.Z", "2024-01-01T00:00:00.0000000000Z", "2024-01-01T00:00:00+24:00", "2024-01-01T00:00:00+00:60", "2024-01-01T00:00:00", "2024-01-01T00:00:00Zx"] {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        let value, ok = goose_wire_adapters::timestamp_text(bad, ws);
        assert(!ok && ws.error.category != goose_wire_error::Category.None);
    }
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let unknown_parsed, unknown_ok = goose_wire_adapters::timestamp_text("1970-01-01T00:00:00-00:00", ws);
    var unknown = unknown_parsed;
    assert(unknown_ok && unknown.offset_status == goose_wire_adapters::OffsetStatus.Unknown && unknown.offset_minutes == 0);
    let forbidden, converted = goose_wire_adapters::timestamp_to_unix(unknown, ws);
    assert(!converted && ws.error.category == goose_wire_error::Category.Conversion);
    assert(goose_wire_workspace::reset(ws));
    let zero_parsed, zero_ok = goose_wire_adapters::timestamp_text("1970-01-01T00:00:00+00:00", ws);
    var zero = zero_parsed;
    assert(zero_ok && zero.offset_status == goose_wire_adapters::OffsetStatus.Known);
    let epoch, epoch_ok = goose_wire_adapters::timestamp_to_unix(zero, ws);
    assert(epoch_ok && epoch.seconds == 0 && epoch.nanosecond == 0);
    let east_parsed, east_ok = goose_wire_adapters::timestamp_text("1970-01-01T00:00:00.123456789+01:00", ws);
    var east = east_parsed;
    let before, before_ok = goose_wire_adapters::timestamp_to_unix(east, ws);
    assert(east_ok && before_ok && before.seconds == -3600 && before.nanosecond == 123456789);
    let west_parsed, west_ok = goose_wire_adapters::timestamp_text("1969-12-31T23:00:00-01:00", ws);
    var west = west_parsed;
    let same, same_ok = goose_wire_adapters::timestamp_to_unix(west, ws);
    assert(west_ok && same_ok && same.seconds == 0);
    for seconds in [-62135596800, -1, 0, 951782400, 253402300799] {
        let parsed, ok = goose_wire_adapters::timestamp_from_unix(goose_wire_adapters::UnixTimestamp { seconds, 123456789 }, ws);
        var calendar = parsed;
        let restored, restored_ok = goose_wire_adapters::timestamp_to_unix(calendar, ws);
        assert(ok && restored_ok && restored.seconds == seconds && restored.nanosecond == 123456789);
    }
    let leap_parsed, leap_ok = goose_wire_adapters::timestamp_from_unix(goose_wire_adapters::UnixTimestamp { 951782400, 0 }, ws, 0);
    assert(leap_ok && leap_parsed.year == 2000 && leap_parsed.month == 2 && leap_parsed.day == 29);
    let previous_parsed, previous_ok = goose_wire_adapters::timestamp_from_unix(goose_wire_adapters::UnixTimestamp { -1, 0 }, ws, 0);
    assert(previous_ok && previous_parsed.year == 1969 && previous_parsed.month == 12 && previous_parsed.day == 31 && previous_parsed.second == 59);
    for seconds in [-9223372036854775807, -62135596801, 253402300800, 9223372036854775807] {
        var local = goose_wire_workspace::DecodeWorkspace {};
        let invalid, ok = goose_wire_adapters::timestamp_from_unix(goose_wire_adapters::UnixTimestamp { seconds, 0 }, local);
        assert(!ok && local.error.category == goose_wire_error::Category.Range);
    }
    let precision, precision_ok = goose_wire_adapters::timestamp_from_unix(goose_wire_adapters::UnixTimestamp { 0, 1 }, ws, 8);
    assert(!precision_ok && ws.error.category == goose_wire_error::Category.Range);
}
fn decimal_profiles() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let parsed, ok = goose_wire_adapters::decimal_json("-12345678901234567890.00100", ws);
    var value = parsed;
    assert(ok && value.negative && value.scale == 5 && value.coefficient.len == 3);
    var text: u8[>..] = [];
    assert(goose_wire_adapters::decimal_json_encode(text, value, ws));
    assert(text == "-1234567890123456789000100e-5");
    let reparsed, reparsed_ok = goose_wire_adapters::decimal_json(text, ws);
    var restored = reparsed;
    let equal, comparable = goose_wire_adapters::decimal_equal(value, restored, ws, goose_wire_adapters::DecimalNormalization.PreserveScale);
    assert(reparsed_ok && comparable && equal);
    let p10, p10_ok = goose_wire_adapters::decimal_json("1.0", ws);
    let p100, p100_ok = goose_wire_adapters::decimal_json("1.00", ws);
    var ten = p10;
    var hundred = p100;
    let distinct, exact = goose_wire_adapters::decimal_equal(ten, hundred, ws, goose_wire_adapters::DecimalNormalization.PreserveScale);
    let same, normalized = goose_wire_adapters::decimal_equal(ten, hundred, ws, goose_wire_adapters::DecimalNormalization.Canonical);
    assert(p10_ok && p100_ok && exact && !distinct && normalized && same);
    assert(goose_wire_adapters::decimal_normalize(hundred, ws));
    assert(hundred.scale == 0 && hundred.coefficient.len == 1 && hundred.coefficient[0] == 1);
    let zero_parsed, zero_ok = goose_wire_adapters::decimal_json("-0.00", ws);
    var zero = zero_parsed;
    assert(zero_ok && zero.negative && zero.scale == 2 && zero.coefficient.len == 0);
    text.resize(0);
    assert(goose_wire_adapters::decimal_json_encode(text, zero, ws) && text == "-0e-2");
    assert(goose_wire_adapters::decimal_normalize(zero, ws));
    assert(!zero.negative && zero.scale == 0 && zero.coefficient.len == 0);
    let long_parsed, long_ok = goose_wire_adapters::decimal_json("123456789012000000000.000", ws);
    let short_parsed, short_ok = goose_wire_adapters::decimal_json("123456789012e9", ws);
    let limbs_equal, limbs_comparable = goose_wire_adapters::decimal_equal(long_parsed, short_parsed, ws, goose_wire_adapters::DecimalNormalization.Canonical);
    assert(long_ok && short_ok && limbs_comparable && limbs_equal);
    assert(long_parsed.scale == 3 && short_parsed.scale == -9);
    var reduced = long_parsed;
    assert(goose_wire_adapters::decimal_normalize(reduced, ws));
    assert(reduced.scale == -9 && reduced.coefficient.len == 2 && reduced.coefficient[0] == 456789012 && reduced.coefficient[1] == 123);
    for bad in ["", "+1", "01", "-01", ".1", "1.", "1e", "1e+", "1e-", "NaN", "1x", " 1", "1 "] {
        var local = goose_wire_workspace::DecodeWorkspace {};
        let invalid, accepted = goose_wire_adapters::decimal_json(bad, local);
        assert(!accepted && local.error.category == goose_wire_error::Category.InvalidText && invalid.coefficient.len == 0);
    }
    let bounds = goose_wire_adapters::DecimalLimits { coefficient_digits: 3, absolute_scale: 3 };
    let bounded, bounded_ok = goose_wire_adapters::decimal_json("999e-3", ws, bounds);
    assert(bounded_ok && bounded.scale == 3 && bounded.coefficient[0] == 999);
    for bad in ["1000", "1000e-1", "1e4", "1e-4", "1e999999999999999999999999999999999999"] {
        var local = goose_wire_workspace::DecodeWorkspace {};
        let invalid, accepted = goose_wire_adapters::decimal_json(bad, local, bounds);
        assert(!accepted && local.error.category == goose_wire_error::Category.Range && invalid.coefficient.len == 0);
    }
    let positive_parsed, positive_ok = goose_wire_adapters::decimal_json("100e3", ws, bounds);
    var positive = positive_parsed;
    assert(positive_ok);
    assert(!goose_wire_adapters::decimal_normalize(positive, ws, bounds));
    assert(positive.scale == -3 && positive.coefficient[0] == 100 && ws.error.category == goose_wire_error::Category.Range);
    assert(goose_wire_workspace::reset(ws));
    let broad = goose_wire_adapters::DecimalLimits { absolute_scale: 2147483647 };
    let huge_parsed, huge_ok = goose_wire_adapters::decimal_json("1e-2147483647", ws, broad);
    var huge = huge_parsed;
    text.resize(0);
    assert(huge_ok && goose_wire_adapters::decimal_json_encode(text, huge, ws, broad));
    assert(text == "1e-2147483647" && huge.coefficient.len == 1);
    var maximum: u8[>..] = [];
    for i in 0..1152 { maximum.push('9'); }
    ws.limits.numeric_bytes = 2048;
    let all = goose_wire_adapters::DecimalLimits { coefficient_digits: 1152 };
    let max_parsed, max_ok = goose_wire_adapters::decimal_json(maximum, ws, all);
    var max_value = max_parsed;
    assert(max_ok && max_value.coefficient.len == 128 && max_value.coefficient[127] == 999999999);
    text.resize(0);
    assert(goose_wire_adapters::decimal_json_encode(text, max_value, ws, all) && text == maximum);
    maximum.push('9');
    let overflow, overflow_ok = goose_wire_adapters::decimal_json(maximum, ws, all);
    assert(!overflow_ok && ws.error.category == goose_wire_error::Category.Range && overflow.coefficient.len == 0);
    assert(goose_wire_workspace::reset(ws));
    var malformed = goose_wire_adapters::Decimal { coefficient: [1000000000] };
    text.resize(0);
    assert(!goose_wire_adapters::decimal_json_encode(text, malformed, ws) && text.len == 0);
    assert(ws.error.category == goose_wire_error::Category.Range);
}
fn budgets_and_owned_errors() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var out: u8[>..] = [7];
    ws.limits.output_bytes = 3;
    assert(!goose_wire_adapters::base64_encode(out, "f", ws));
    assert(out.len == 1 && ws.accounting.output_bytes == 0 && ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws));
    ws.limits = goose_wire_model::Limits {};
    ws.limits.result_bytes = 0;
    assert(!goose_wire_adapters::base64_decode(out, "Zg==", ws));
    assert(out.len == 1 && ws.accounting.result_bytes == 0 && ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws));
    ws.limits = goose_wire_model::Limits {};
    ws.limits.input_bytes = 3;
    assert(!goose_wire_adapters::base64_decode(out, "Zg==", ws));
    assert(out.len == 1 && ws.accounting.input_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    ws.limits = goose_wire_model::Limits {};
    ws.limits.numeric_bytes = 2;
    let oversized, oversized_ok = goose_wire_adapters::decimal_json("123", ws);
    assert(!oversized_ok && ws.accounting.work == 0 && ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws));
    ws.limits = goose_wire_model::Limits {};
    ws.limits.work = 1;
    assert(!goose_wire_adapters::hex_decode(out, "ff", ws));
    assert(out.len == 1 && ws.accounting.work == 0 && ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws));
    ws.limits = goose_wire_model::Limits {};
    ws.cancelled = true;
    assert(!goose_wire_adapters::base64_encode(out, "f", ws));
    assert(out.len == 1 && ws.accounting.output_bytes == 0 && ws.error.category == goose_wire_error::Category.Cancelled);
    assert(goose_wire_workspace::reset(ws));
    var segment = goose_wire_error::Segment { goose_wire_error::SegmentKind.Field, 3 };
    segment.excerpt.append("payload");
    ws.path.push(segment);
    var source: u8[>..] = ['Z', 'h', '=', '='];
    assert(!goose_wire_adapters::base64_decode(out, source, ws));
    source[1] = 'g';
    ws.path.resize(0, goose_wire_error::Segment { goose_wire_error::SegmentKind.Field });
    assert(ws.error.category == goose_wire_error::Category.InvalidText && ws.error.offset == 1);
    assert(ws.error.detail == "nonzero base64 pad bits" && ws.error.path.len == 1 && ws.error.path[0].excerpt == "payload");
    let work = ws.accounting.work;
    assert(!goose_wire_adapters::hex_decode(out, "ff", ws));
    assert(out.len == 1 && ws.accounting.work == work && ws.error.offset == 1);
}
fn byte_cancellation() {
    let text: u8[1024] = ['a'; 1024];
    let raw: u8[577] = [255; 577];
    let url = goose_wire_adapters::Base64Profile { alphabet: goose_wire_adapters::Base64Alphabet.URLSafe, padded: false };
    for mode in 0..6 {
        let decoding = mode >= 3;
        for pass in 0..(if decoding { 2 } else { 1 }) {
            var ws = goose_wire_workspace::DecodeWorkspace {};
            // Stop inside validation, or after validation during construction.
            let after: u64 = if pass == 0 { 257 } else { 1024 + 257 };
            assert(goose_wire_workspace::configure_test_cancellation(ws, after));
            var out: u8[>..] = [7];
            let ok = if mode == 0 { goose_wire_adapters::base64_encode(out, raw, ws) }
                else if mode == 1 { goose_wire_adapters::base64_encode(out, raw, ws, url) }
                else if mode == 2 { goose_wire_adapters::hex_encode(out, raw, ws) }
                else if mode == 3 { goose_wire_adapters::base64_fixed(out, text, 768, ws) }
                else if mode == 4 { goose_wire_adapters::base64_decode(out, text, ws, url) }
                else { goose_wire_adapters::hex_fixed(out, text, 512, ws) };
            assert(!ok && ws.error.category == goose_wire_error::Category.Cancelled && ws.test_cancellation_plan.fired);
            assert(ws.test_cancellation_plan.observed_work - after < goose_wire_model::CANCELLATION_PROBE_WORK);
            assert(out.len == 1 && out[0] == 7 && ws.accounting.output_bytes == 0 && ws.accounting.result_bytes == 0);
            assert(goose_wire_workspace::reset(ws));
            out.resize(0);
            var recovered: u8[>..] = [];
            if mode == 2 || mode == 5 {
                assert(goose_wire_adapters::hex_encode(out, raw, ws) && goose_wire_adapters::hex_decode(recovered, out, ws));
            } else {
                let profile = if mode == 1 || mode == 4 { url } else { goose_wire_adapters::Base64Profile {} };
                assert(goose_wire_adapters::base64_encode(out, raw, ws, profile) && goose_wire_adapters::base64_decode(recovered, out, ws, profile));
            }
            assert(recovered == raw);
        }
    }
}
fn main() {
    base64_profiles();
    hex_profiles();
    integer_profiles();
    uuid_profiles();
    timestamp_profiles();
    decimal_profiles();
    budgets_and_owned_errors();
    byte_cancellation();
    print("strict scalar adapter profiles, exact fixtures and budgets passed");
}
