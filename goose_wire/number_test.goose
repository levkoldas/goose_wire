import std;
import binary;
import os;
import number;
import model;
import error;
import workspace;

fn check32(text: const u8[:], expected: u32) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let value, ok = goose_wire_number::parse_f32(text, ws);
    assert(ok && binary::bits_of_f32(value) == expected);
    assert(ws.accounting.scratch_bytes == 0);
}
fn check64(text: const u8[:], expected: u64) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let value, ok = goose_wire_number::parse_f64(text, ws);
    assert(ok && binary::bits_of_f64(value) == expected);
    assert(ws.accounting.scratch_bytes == 0);
}
fn boundaries() {
    check32("0", 0);
    check32("-0.000e999999999999999999999999", 0x80000000);
    check32("-1e-999999999999999999999999", 0x80000000);
    check32("0.1", 0x3DCCCCCD);
    check32("16777217", 0x4B800000);
    check32("16777219", 0x4B800002);
    check32("1.000000059604644775390625", 0x3F800000);
    // These lie closer to the midpoint than binary64 can distinguish:
    // parsing to binary64 followed by a cast gives the wrong f32.
    check32("1.000000059604644775390625000000000000000001", 0x3F800001);
    check32("1.000000178813934326171874999999999999999999", 0x3F800001);
    check32("1.000000178813934326171875", 0x3F800002);
    check32("7.00649232162408535461864791644958065640130970938257885878534141944895541342930300743319094181060791015625e-46", 0);
    check32("7.006492321624086e-46", 1);
    check32("1.401298464324817e-45", 1);
    check32("1.17549428075736429172788299103576651332285899275899042768296311842500364780426025390625e-38", 0x00800000);
    check32("3.40282346638528859811704183484516925440e38", 0x7F7FFFFF);
    check64("-0", 0x8000000000000000);
    check64("-1e-99999999999999999999999", 0x8000000000000000);
    check64("0.1", 0x3FB999999999999A);
    check64("9007199254740993", 0x4340000000000000);
    check64("9007199254740995", 0x4340000000000002);
    check64("1.00000000000000011102230246251565404236316680908203125", 0x3FF0000000000000);
    check64("1.00000000000000011102230246251565404236316680908203125001", 0x3FF0000000000001);
    check64("2.4703282292062327e-324", 0);
    check64("2.4703282292062328e-324", 1);
    check64("4.9406564584124654e-324", 1);
    check64("2.2250738585072014e-308", 0x0010000000000000);
    check64("1.7976931348623158e308", 0x7FEFFFFFFFFFFFFF);
    var compensated: u8[>..] = [];
    compensated.append("0.");
    for i in 600 { compensated.push('0'); }
    compensated.append("1e601");
    check32(compensated, 0x3F800000);
    check64(compensated, 0x3FF0000000000000);
}
fn rejection_and_budgets() {
    for text in ["", "-", "+1", "01", "-01", ".1", "1.", "1e", "1e+", "1e-", "1e2x", "NaN", "Infinity", " 1", "1 ", "1_0"] {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        let value, ok = goose_wire_number::parse_f64(text, ws, 7);
        assert(!ok && ws.error.category == goose_wire_error::Category.Syntax && ws.error.offset == 7);
        let cleared = goose_wire_workspace::reset(ws);
        assert(cleared);
        let narrow, narrow_ok = goose_wire_number::parse_f32(text, ws);
        assert(!narrow_ok && ws.error.category == goose_wire_error::Category.Syntax);
    }
    for text in ["1e999999999999999999999999", "1.7976931348623159e308"] {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        let value, ok = goose_wire_number::parse_f64(text, ws);
        assert(!ok && ws.error.category == goose_wire_error::Category.Range);
        assert(ws.accounting.scratch_bytes == 0);
    }
    for text in ["1e39", "340282356779733661637539395458142568448"] {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        let value, ok = goose_wire_number::parse_f32(text, ws);
        assert(!ok && ws.error.category == goose_wire_error::Category.Range);
        assert(ws.accounting.scratch_bytes == 0);
    }
    var ws = goose_wire_workspace::DecodeWorkspace {};
    ws.limits.numeric_bytes = 2;
    let oversized, size_ok = goose_wire_number::parse_f32("123", ws);
    assert(!size_ok && ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(ws.accounting.work == 0);
    assert(goose_wire_workspace::reset(ws));
    ws.limits = goose_wire_model::Limits {};
    ws.limits.scratch_bytes = 1;
    let no_scratch, scratch_ok = goose_wire_number::parse_f32("1.000000059604644775390625", ws);
    assert(!scratch_ok && ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(ws.accounting.scratch_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    ws.limits = goose_wire_model::Limits {};
    // Algorithm D does one division, not the old 63 exact comparisons.
    ws.limits.work = 128;
    let no_work, work_ok = goose_wire_number::parse_f64("1.00000000000000011102230246251565404236316680908203125", ws);
    assert(!work_ok && ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.work <= ws.limits.work);
    assert(goose_wire_workspace::reset(ws));
    ws.cancelled = true;
    let cancelled, cancel_ok = goose_wire_number::parse_f32("0", ws);
    assert(!cancel_ok && ws.error.category == goose_wire_error::Category.Cancelled);
}
fn maximum_tokens() {
    for limit in [1024, 4096] {
        var token: u8[>..<] = [];
        let digits = if limit == 1024 { 1018 } else { 4090 };
        for i in digits { token.push('1'); }
        token.append("e-");
        format(token, digits - 1);
        assert(token.len == limit);
        var ws = goose_wire_workspace::DecodeWorkspace {};
        ws.limits.numeric_bytes = limit as u64;
        let value64, ok64 = goose_wire_number::parse_f64(token, ws);
        assert(ok64 && binary::bits_of_f64(value64) == 0x3FF1C71C71C71C72);
        let first_work = ws.accounting.work;
        let value32, ok32 = goose_wire_number::parse_f32(token, ws);
        assert(ok32 && binary::bits_of_f32(value32) == 0x3F8E38E4);
        assert(ws.accounting.work > first_work && ws.accounting.work <= ws.limits.work);
        assert(ws.accounting.scratch_bytes == 0 && ws.accounting.peak_scratch_bytes > 0);
        assert(ws.numeric_numerator.len == 0 && ws.numeric_denominator.len == 0 && ws.numeric_comparison.len == 0);
        assert(goose_wire_workspace::reset(ws));
        ws.limits.numeric_bytes = (limit - 1) as u64;
        let rejected, accepted = goose_wire_number::parse_f64(token, ws);
        assert(!accepted && ws.error.category == goose_wire_error::Category.LimitExceeded && ws.accounting.work == 0);
    }
}
// Values from Go go1.23.4 src/strconv/ftoa_test.go: cancellation around the
// normal boundary, ties-to-even, and the historic issue 2625 case. Layout is
// checked via JCS so that significant digits are independent of %g thresholds.
fn upstream_ryu_cases() {
    let values = [1e23, 99999999999999974834176.0, 100000000000000008388608.0,
                  108678236358137.625, 383260575764816448.0, 2.2250738585072012e-308];
    let expected = ["1e+23", "9.999999999999997e+22", "1.0000000000000001e+23",
                    "108678236358137.62", "383260575764816450", "2.2250738585072014e-308"];
    for value, i in values {
        var text: u8[>..<] = [];
        assert(goose_wire_number::append_jcs_f64(text, value));
        assert(text == expected[i]);
    }
}
// --format-oracle: \"32 <unsigned bits>\" / \"64 <unsigned bits>\" -> text.
fn format_oracle() {
    loop {
        var line: u8[>..] = [];
        if !read_line(line) { break; }
        assert(line.len >= 4 && line[2] == ' ');
        var bits: u64 = 0;
        for c in line[3..] {
            assert(c >= '0' && c <= '9');
            let digit = (c - '0') as u64;
            assert(bits <= (0xFFFFFFFFFFFFFFFF - digit) / 10);
            bits = bits * 10 + digit;
        }
        var out: u8[>..<] = [];
        if line[..2] == "32" {
            assert(bits <= 0xFFFFFFFF);
            assert(goose_wire_number::append_f32(out, binary::f32_of_bits(bits as! u32)));
        } else {
            assert(line[..2] == "64");
            assert(goose_wire_number::append_f64(out, binary::f64_of_bits(bits)));
        }
        print(out);
    }
}
fn formatting() {
    var text: u8[>..<] = [];
    assert(goose_wire_number::append_f32(text, 0.1 as f32));
    assert(text == "0.1");
    text.resize(0, 0);
    assert(goose_wire_number::append_f64(text, binary::f64_of_bits(0x8000000000000000)));
    assert(text == "-0.0");
    let float32_bits: u32[8] = [0, 0x80000000, 1, 0x007FFFFF, 0x00800000, 0x3DCCCCCD, 0x3F800001, 0x7F7FFFFF];
    for bits in float32_bits {
        text.resize(0, 0);
        assert(goose_wire_number::append_f32(text, binary::f32_of_bits(bits)));
        var ws = goose_wire_workspace::DecodeWorkspace {};
        let value, ok = goose_wire_number::parse_f32(text, ws);
        assert(ok && binary::bits_of_f32(value) == bits);
    }
    let float64_bits: u64[8] = [0, 0x8000000000000000, 1, 0x000FFFFFFFFFFFFF, 0x0010000000000000,
                              0x3FB999999999999A, 0x3FF0000000000001, 0x7FEFFFFFFFFFFFFF];
    for bits in float64_bits {
        text.resize(0, 0);
        assert(goose_wire_number::append_f64(text, binary::f64_of_bits(bits)));
        var ws = goose_wire_workspace::DecodeWorkspace {};
        let value, ok = goose_wire_number::parse_f64(text, ws);
        assert(ok && binary::bits_of_f64(value) == bits);
    }
    let cases = ["0", "0.000001", "1e-7", "100000000000000000000", "1e+21", "333333333.3333333"];
    let values: f64[6] = [-0.0, 1e-6, 1e-7, 1e20, 1e21, 333333333.33333329];
    for value, i in values {
        text.resize(0, 0);
        assert(goose_wire_number::append_jcs_f64(text, value));
        assert(text == cases[i]);
    }
    text.resize(0, 0);
    text.append("prefix");
    assert(!goose_wire_number::append_f32(text, binary::f32_of_bits(0x7F800000)));
    assert(!goose_wire_number::append_f64(text, binary::f64_of_bits(0x7FF8000000000000)));
    assert(!goose_wire_number::append_jcs_f64(text, binary::f64_of_bits(0xFFF0000000000000)));
    assert(text == "prefix");
}
// --oracle is a line protocol for tests/numeric_oracle.py. Each input line
// is "32 <decimal>" or "64 <decimal>"; output is unsigned raw bits or Range.
fn oracle() {
    loop {
        var line: u8[>..] = [];
        if !read_line(line) { break; }
        assert(line.len >= 4 && line[2] == ' ');
        var ws = goose_wire_workspace::DecodeWorkspace {};
        ws.limits.numeric_bytes = 4096;
        if line[..2] == "32" {
            let value, ok = goose_wire_number::parse_f32(line[3..], ws);
            if ok { print(binary::bits_of_f32(value)); }
            else { assert(ws.error.category == goose_wire_error::Category.Range); print("Range"); }
        } else {
            assert(line[..2] == "64");
            let value, ok = goose_wire_number::parse_f64(line[3..], ws);
            if ok { print(binary::bits_of_f64(value)); }
            else { assert(ws.error.category == goose_wire_error::Category.Range); print("Range"); }
        }
    }
}
fn main() {
    if arg_count() > 1 {
        var mode: u8[>..] = [];
        arg(1, mode);
        if mode == "--oracle" { oracle(); }
        else { assert(mode == "--format-oracle"); format_oracle(); }
        return;
    }
    boundaries();
    rejection_and_budgets();
    formatting();
    maximum_tokens();
    upstream_ryu_cases();
    print("strict target-precision numeric boundaries and formatting passed");
}
