namespace goose_wire_orc;
import std;
import binary;
import integer;
import columnar;
import workspace;
import orc_common;
namespace w = goose_wire_workspace;
namespace c = goose_wire_columnar;
namespace wide = goose_wire_integer;

// https://orc.apache.org/specification/ORCv1/#decimal-columns
// Decimal varints have up to 128 significant bits, unlike protobuf uint64.
fn decimal_limit(precision: i32) -> wide::UInt128 {
    var limit = wide::from_u64(1);
    for i in precision { let next, fits = wide::multiply_ten(limit); limit = next; }
    return limit;
}
fn decimal_read(bytes: const u8[:], at: i64&, scale: i64, target: i32, limit: wide::UInt128, ws: w::DecodeWorkspace&) -> wide::Int128, bool {
    let zero = wide::from_i64(0);
    var raw = wide::from_u64(0);
    var shift: u32 = 0;
    loop {
        if at == bytes.len || (shift == 126 && bytes[at] > 3) { return zero, bad(ws, at, "invalid ORC decimal varint"); }
        let byte = bytes[at]; at++;
        let chunk = wide::shift_left(wide::from_u64(byte & 127), shift);
        raw.lo |= chunk.lo; raw.hi |= chunk.hi;
        if byte < 128 { break; }
        shift += 7;
    }
    var value = wide::zigzag_decode(raw);
    if value.lo == 0 && value.hi == 0 { return value, true; }
    if scale < target - 38 || scale > target + 38 { return zero, bad(ws, at, "ORC decimal scale out of range"); }
    var current = scale;
    while current < target {
        let next, fits = wide::multiply_ten(value);
        if !fits { return zero, bad(ws, at, "ORC decimal rescale overflow"); }
        value = next; current++;
    }
    while current > target {
        let next, remainder = wide::divide_ten(value);
        if remainder != 0 { return zero, bad(ws, at, "ORC decimal cannot be rescaled exactly"); }
        value = next; current--;
    }
    if wide::compare(wide::magnitude(value), limit) >= 0 { return zero, bad(ws, at, "ORC decimal exceeds precision"); }
    return value, true;
}
fn decimal_write(out: u8[>..<]&, value: wide::Int128, limit: wide::UInt128, ws: w::DecodeWorkspace&) -> bool {
    if wide::compare(wide::magnitude(value), limit) >= 0 { return bad(ws, 0, "ORC decimal exceeds precision"); }
    var bits = wide::zigzag_encode(value);
    var buf: u8[..19] = [];
    while bits.hi != 0 || bits.lo >= 128 {
        buf.push(((bits.lo & 127) | 128) as u8); bits = wide::shift_right(bits,7);
    }
    buf.push(bits.lo as u8);
    return scratch(out, buf, ws);
}
fn decimal_string<A>(out: A&, value: wide::Int128, scale: i32) {
    if value.hi >> 63 != 0 { out.push('-'); }
    var digits: u8[..40] = [];
    wide::append_decimal(digits, wide::magnitude(value));
    if scale == 0 { out.append(digits); }
    else if scale >= digits.len {
        out.append("0.");
        for i in scale - digits.len { out.push('0'); }
        out.append(digits);
    } else {
        out.append(digits[..digits.len-scale]); out.push('.'); out.append(digits[digits.len-scale..]);
    }
}
fn signed_at(data: const u8[:], row: i64, width: i64) -> i64 {
    if width == 1 { return data[row] as! i8; }
    if width == 2 { return binary::u16le(data, row*2) as! i16; }
    if width == 4 { return binary::u32le(data, row*4) as! i32; }
    return binary::u64le(data, row*8) as! i64;
}
fn store_bits(batch: c::Batch&, offset: i64, width: i64, bits: u64) {
    for j in width { batch.bytes[offset+j] = (bits >> (j*8)) as! u8; }
}
// https://github.com/apache/orc/blob/main/c%2B%2B/src/Timezone.cc
fn valid_zones(zones: const Zone[:], ws: w::DecodeWorkspace&) -> bool {
    for zone in zones {
        if !w::work(ws,1,0) { return false; }
        if zone.initial < -86400 || zone.initial > 86400 { return bad(ws,0,"invalid ORC zone offset"); }
        for item, i in zone.transitions {
            if !w::work(ws,1,i as u64) { return false; }
            if item.offset < -86400 || item.offset > 86400 || (i > 0 && zone.transitions[i-1].at >= item.at) {
                return bad(ws,i,"invalid ORC zone transition table");
            }
        }
    }
    return true;
}
fn offset_at(zone: Zone, seconds: i64) -> i64 {
    var low = 0;
    var high = zone.transitions.len;
    while low < high {
        let mid = low + ((high-low) >> 1);
        if zone.transitions[mid].at <= seconds { low = mid+1; } else { high = mid; }
    }
    return if low == 0 { zone.initial } else { zone.transitions[low-1].offset };
}
fn ticks(unit: c::TimeUnit) -> i64 {
    match unit { Second => 1, Millisecond => 1000, Microsecond => 1000000, Nanosecond => 1000000000, }
}
// The C++ ORC writer/reader correct pre-epoch seconds only for a non-zero
// millisecond fraction. Preserve that convention, including sub-ms precision.
// https://github.com/apache/orc/blob/main/c%2B%2B/src/ColumnReader.cc (TimestampColumnReader::next)
// https://github.com/apache/orc/blob/main/c%2B%2B/src/ColumnWriter.cc (TimestampColumnWriter::add)
fn timestamp_read(encoded: i64, fraction: i64, zone: i64, options: Options, ws: w::DecodeWorkspace&) -> i64, bool {
    // Arrow's TimestampAppender divides integers towards zero and therefore
    // emits signed remainders for negative timestamps in an unsigned stream.
    // https://github.com/apache/arrow/blob/main/cpp/src/arrow/adapters/orc/util.cc
    if fraction < -7999999999 || fraction > 7999999999 { return 0, bad(ws, 0, "invalid ORC nanos"); }
    let zeros = fraction & 7;
    var nanos = fraction >> 3;
    if zeros != 0 { for i in zeros + 1 { nanos *= 10; } }
    if zone == -2 { return 0, unsupported(ws, "ORC local timestamp requires writer zone transitions"); }
    var epoch = EPOCH;
    if zone >= 0 {
        let rules = options.zones[zone];
        epoch -= offset_at(rules,EPOCH-offset_at(rules,EPOCH));
    }
    if nanos <= -1000000000 || nanos >= 1000000000 || encoded > MAX_INT - epoch { return 0, bad(ws, 0, "invalid ORC timestamp"); }
    var seconds = encoded + epoch;
    if nanos < 0 && seconds > 0 { return 0, bad(ws, 0, "negative ORC nanos after epoch"); }
    if seconds < 0 && nanos > 999999 { seconds--; }
    if zone >= 0 {
        let wall, valid = checked_sum(seconds,offset_at(options.zones[zone],seconds));
        if !valid { return 0,bad(ws,0,"ORC timestamp zone adjustment overflow"); }
        seconds = wall;
    }
    let factor = ticks(options.timestamp_unit);
    let quantum = 1000000000 / factor;
    if nanos % quantum != 0 { return 0,bad(ws,0,"ORC timestamp cannot be rescaled exactly"); }
    if seconds < 0 && nanos > 0 { seconds++; nanos -= 1000000000; }
    if seconds < MIN_INT / factor || seconds > MAX_INT / factor { return 0, bad(ws, 0, "ORC timestamp outside requested range"); }
    let value, fits = checked_sum(seconds * factor, nanos / quantum);
    if !fits { return 0, bad(ws, 0, "ORC timestamp outside requested range"); }
    return value, true;
}
fn timestamp_parts(value: i64, unit: c::TimeUnit) -> i64, i64 {
    let factor = ticks(unit);
    return div_euclid(value,factor), (value % factor) * (1000000000 / factor);
}
fn format_nanos(nanos: i64) -> i64 {
    if nanos == 0 || nanos % 100 != 0 { return nanos << 3; }
    var digits = nanos / 100;
    var zeros = 1;
    while digits % 10 == 0 && zeros < 7 { digits /= 10; zeros++; }
    return (digits << 3) | zeros;
}
