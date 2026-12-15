namespace goose_wire_avro;
import std;
import model;
import error;
import workspace;
import adapters;
import numeric_limb;
import avro_schema;
import avro_binary;
import avro_encode;
namespace a = goose_wire_adapters;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace e = goose_wire_error;

// Optional typed views of https://avro.apache.org/docs/1.12.0/specification/#logical-types.
// The generic tape always preserves the exact underlying physical representation,
// including sign-extension bytes and timestamps outside civil calendar ranges.
// Local timestamps use the local epoch; these helpers never infer a timezone.
fn ticks_per_second(logical: Logical) -> i64 {
    if logical == Logical.TimestampMillis || logical == Logical.LocalTimestampMillis || logical == Logical.TimeMillis { return 1000; }
    if logical == Logical.TimestampMicros || logical == Logical.LocalTimestampMicros || logical == Logical.TimeMicros { return 1000000; }
    if logical == Logical.TimestampNanos || logical == Logical.LocalTimestampNanos { return 1000000000; }
    return 0;
}
fn split_time(t: Type, ticks: i64, ws: w::DecodeWorkspace&) -> a::UnixTimestamp, bool {
    let unit = ticks_per_second(t.logical);
    if unit == 0 { return a::UnixTimestamp {}, mismatch(ws, "expected an Avro time or timestamp"); }
    if !logical_integer(t, ticks, ws) { return a::UnixTimestamp {}, false; }
    let seconds = div_euclid(ticks, unit); let remainder = ticks % unit;
    return a::UnixTimestamp { seconds, (remainder * (1000000000 / unit)) as u32 }, true;
}
fn join_time(t: Type, value: a::UnixTimestamp, ws: w::DecodeWorkspace&) -> i64, bool {
    let unit = ticks_per_second(t.logical);
    if unit == 0 { return 0, mismatch(ws, "expected an Avro time or timestamp"); }
    let quantum = 1000000000 / unit;
    if value.nanosecond >= 1000000000 || value.nanosecond % quantum != 0 {
        return 0, w::fail(ws, e::Category.Range, 0, "fraction not representable at requested resolution");
    }
    let low: i64 = -9223372036854775807 - 1; let high: i64 = 9223372036854775807;
    let fraction = value.nanosecond / quantum;
    // Shift a negative epoch towards zero before multiplication. At the low
    // endpoint the seconds alone may be out of range even when the sum fits.
    let negative = value.seconds < 0;
    let seconds = if negative { value.seconds + 1 } else { value.seconds };
    let tail = if negative { fraction - unit } else { fraction };
    if seconds < low / unit || seconds > high / unit ||
       negative && seconds * unit < low - tail || !negative && seconds * unit > high - tail {
        return 0, w::fail(ws, e::Category.Range, 0, "timestamp exceeds signed 64-bit ticks");
    }
    let ticks = seconds * unit + tail;
    return ticks, logical_integer(t, ticks, ws);
}
// The application's bounded Decimal is optional. Binary Avro decimals of any
// legal precision still pass through the generic reader and writer intact.
fn decimal_step(value: a::Decimal&, multiplier: u32, add: u32, ws: w::DecodeWorkspace&) -> bool {
    if !w::work(ws, value.coefficient.len as u64 + 1, 0) { return false; }
    var carry: u64 = add;
    for pos in value.coefficient.len {
        let limb = value.coefficient[pos] as u64 * multiplier + carry;
        value.coefficient[pos] = (limb % 1000000000) as u32;
        carry = limb / 1000000000;
    }
    if carry != 0 {
        if value.coefficient.len == 128 { return w::fail(ws, e::Category.Range, 0, "decimal exceeds typed coefficient capacity"); }
        value.coefficient.push(carry as u32);
    }
    return w::cancellation_probe(ws, value.coefficient.len as u64 + 1, 0);
}
// Input is the BYTES token payload, not its length prefix.
fn read_decimal(t: Type, bytes: const u8[:], ws: w::DecodeWorkspace&, limits: a::DecimalLimits = a::DecimalLimits {}) -> a::Decimal, bool {
    var value = a::Decimal {};
    if !a::decimal_limits(ws, limits) || !w::admit_extent(ws, 0, bytes.len as u64, ws.limits.string_bytes, 0, "Avro decimal byte limit") { return value, false; }
    var span = Span { 0, bytes.len };
    if t.logical == Logical.BigDecimal {
        let magnitude, scale, ok = big_decimal(bytes, ws);
        if !ok { return value, false; }
        span = magnitude; value.scale = scale;
    } else if t.logical == Logical.Decimal {
        if bytes.len == 0 || t.kind == Kind.Fixed && bytes.len != t.size { return value, w::fail(ws, e::Category.InvalidLength, 0, "wrong decimal byte length"); }
        value.scale = t.scale as i32;
    } else { return value, mismatch(ws, "not a decimal logical type"); }
    value.negative = bytes[span.start] >= 128;
    let mask: u8 = if value.negative { 255 } else { 0 };
    for byte in bytes[span.start..span.end] {
        if !decimal_step(value, 256, byte ^ mask, ws) { return a::Decimal {}, false; }
    }
    if value.negative && !decimal_step(value, 1, 1, ws) { return a::Decimal {}, false; }
    if !a::decimal_valid(value, limits) || t.logical == Logical.Decimal && a::coefficient_digits(value) > t.precision {
        return a::Decimal {}, w::fail(ws, e::Category.Range, 0, "decimal exceeds declared precision or typed limits");
    }
    return value, true;
}
fn unscaled_bytes(value: const a::Decimal&, fixed: i64, bytes: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    if !w::reserve_array(ws, value.coefficient.len as u64, 4, 0) { return false; }
    var words: u32[>..<] = [];
    var j = value.coefficient.len;
    while j > 0 {
        j--;
        if !goose_wire_numeric_limb::multiply(words, 1000000000, value.coefficient[j], ws, 0) { return false; }
    }
    if value.negative {
        var carry: u64 = 1;
        for pos in words.len {
            let limb = (~words[pos]) + carry;
            words[pos] = limb as! u32; carry = limb >> 32;
        }
    }
    let extension: u8 = if value.negative { 255 } else { 0 };
    var size = words.len * 4;
    while size > 0 {
        if !w::work(ws, 1, 0) { return false; }
        let pos = size - 1;
        let high = (words[pos / 4] >> (8 * (pos % 4))) as! u8;
        if high != extension { break; }
        size--;
    }
    var width = size;
    if size == 0 || ((words[(size - 1) / 4] >> (8 * ((size - 1) % 4))) & 128 != 0) != value.negative { width++; }
    if fixed >= 0 {
        if width > fixed { return w::fail(ws, e::Category.Range, 0, "coefficient does not fit Avro fixed"); }
        width = fixed;
    }
    if !w::admit_extent(ws, 0, width as u64, ws.limits.string_bytes, 0, "decimal byte limit") || !w::reserve(ws, width as u64, 0) { return false; }
    while width > 0 {
        if !w::work(ws, 1, 0) { return false; }
        width--;
        if width >= size { bytes.push(extension); }
        else { bytes.push((words[width / 4] >> (8 * (width % 4))) as! u8); }
    }
    return true;
}
// Encode a complete binary or JSON datum, not just the coefficient. A
// different scale must be explicitly rescaled by the caller before encoding.
fn write_decimal(value: const a::Decimal&, t: Type, out: u8[>..<]&, ws: w::DecodeWorkspace&, json: bool = false,
                 limits: a::DecimalLimits = a::DecimalLimits {}) -> bool {
    if !w::begin(ws, m::Format.Avro, ws.limits, 1) || !a::decimal_limits(ws, limits) { return false; }
    if t.logical != Logical.Decimal && t.logical != Logical.BigDecimal { return mismatch(ws, "not a decimal logical type"); }
    if !a::decimal_valid(value, limits) || value.negative && value.coefficient.len == 0 ||
       t.logical == Logical.Decimal && (value.scale != t.scale || a::coefficient_digits(value) > t.precision) {
        return w::fail(ws, e::Category.Range, 0, "unrepresentable decimal scale, precision or signed zero");
    }
    let saved = w::mark(ws);
    defer assert(w::restore(ws, saved));
    var bytes: u8[>..<] = [];
    if !unscaled_bytes(value, if t.kind == Kind.Fixed { t.size } else { -1 }, bytes, ws) { return false; }
    var nested: u8[>..<] = [];
    if t.logical == Logical.BigDecimal {
        ws.output_is_scratch = true;
        let ok = put_bytes(nested, bytes, ws) && put_long(nested, value.scale, ws);
        ws.output_is_scratch = false;
        if !ok { return false; }
    }
    let payload = if t.logical == Logical.BigDecimal { nested[..] } else { bytes[..] };
    let start = out.len; let before = ws.accounting.result_bytes;
    if !write_string_bytes(t, payload, json, out, ws) { rollback_output(out, start, before, ws); return false; }
    ws.state = m::State.Complete; return true;
}
