namespace goose_wire_ion;
import std;
import adapters;
import workspace;
import tape;
namespace t = goose_wire_tape;
import error;
import number;
import model;
import ion_types;
import ion_numbers;
namespace a = goose_wire_adapters;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace e = goose_wire_error;
namespace n = goose_wire_number;

// https://amazon-ion.github.io/ion-docs/docs/binary.html#0x6-timestamp
// The stored text retains precision and offset. Binary fields are UTC, while
// text fields are local. No epoch conversion or platform time library needed:
// a legal offset can cross at most one Gregorian day boundary.
struct Timestamp {
    fields: u32[6] = [1,1,1,0,0,0], precision: i64 = 0,
    offset: i64 = 0, unknown: bool = true, fraction: i64 = 0
}
fn valid_date(x: Timestamp) -> bool {
    return x.fields[0] > 0 && x.fields[0] <= 9999 && x.fields[1] > 0 && x.fields[1] <= 12 &&
        x.fields[2] > 0 && x.fields[2] <= a::month_days(x.fields[0], x.fields[1]) &&
        x.fields[3] < 24 && x.fields[4] < 60 && x.fields[5] < 60;
}
fn shift_date(x: Timestamp&, minutes: i64) -> bool {
    var total = x.fields[3] as i64 * 60 + x.fields[4] + minutes;
    if total < 0 {
        total += 1440; x.fields[2]--;
        if x.fields[2] == 0 {
            x.fields[1]--;
            if x.fields[1] == 0 { x.fields[0]--; x.fields[1] = 12; }
            x.fields[2] = a::month_days(x.fields[0], x.fields[1]);
        }
    } else if total >= 1440 {
        total -= 1440; x.fields[2]++;
        if x.fields[2] > a::month_days(x.fields[0], x.fields[1]) {
            x.fields[2] = 1; x.fields[1]++;
            if x.fields[1] == 13 { x.fields[0]++; x.fields[1] = 1; }
        }
    }
    x.fields[3] = (total / 60) as u32; x.fields[4] = (total % 60) as u32;
    return x.fields[0] >= 1 && x.fields[0] <= 9999;
}
fn time_text(text: const u8[:], x: Timestamp&, ws: w::DecodeWorkspace&, at: u64) -> bool {
    var i = 0;
    for j in 6 {
        let width = if j == 0 { 4 } else { 2 };
        let field, ok = a::timestamp_number(text, i, width);
        if !ok { return false; }
        x.fields[j] = field; x.precision++; i += width;
        if j <= 2 && i + 1 == text.len && text[i] == 'T' { return valid_date(x); }
        if j == 2 && i == text.len { return valid_date(x); }
        if i >= text.len { return false; }
        if j == 5 || j == 4 && text[i] != ':' { break; }
        if text[i] != "--T::"[j] { return false; }
        i++;
    }
    if !valid_date(x) { return false; }
    if text[i] == '.' {
        if x.precision != 6 { return false; }
        i++;
        while i < text.len && ascii::is_digit(text[i]) {
            if !w::work(ws, 1, at) { return false; }
            i++; x.fraction++;
        }
        if x.fraction == 0 || i == text.len { return false; }
    }
    if text[i] == 'Z' { x.unknown = false; return i + 1 == text.len; }
    if text.len - i != 6 || (text[i] != '-' && text[i] != '+') || text[i+3] != ':' { return false; }
    let hour, h = a::timestamp_number(text, i+1, 2);
    let minute, b = a::timestamp_number(text, i+4, 2);
    if !h || !b || hour >= 24 || minute >= 60 { return false; }
    x.offset = hour * 60 + minute;
    x.unknown = text[i] == '-' && x.offset == 0;
    if text[i] == '-' { x.offset = -x.offset; }
    return shift_date(x, -x.offset);
}
fn pack_time(text: const u8[:], ws: w::DecodeWorkspace&, at: u64) -> bool {
    var x = Timestamp {};
    if !time_text(text, x, ws, at) { return w::fail(ws, e::Category.Syntax, at, "invalid Ion timestamp"); }
    if !numeric_space(ws, 24, at) { return false; }
    put_var(ws.bytes, abs(x.offset) as u64, true, x.unknown || x.offset < 0);
    for i in x.precision { put_var(ws.bytes, x.fields[i]); }
    if x.fraction == 0 { return true; }
    put_var(ws.bytes, x.fraction as u64, true, true);
    let base = ws.indices.len;
    return pack_digits(text[20..20+x.fraction], 10, ws, at) && magnitude_bytes(ws, base, true, false, at);
}
fn two_digits(ws: w::DecodeWorkspace&, value: u32) {
    ws.bytes.push(('0' + value / 10) as u8);
    ws.bytes.push(('0' + value % 10) as u8);
}
fn binary_time(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, r: Reader&, start: i64, data: const u8[:]) -> bool {
    if data.len < 2 { return syntax(ws, r, "missing timestamp offset or year"); }
    let at = (r.pos - data.len) as u64;
    var i = 0;
    let offset, ok = get_var(data, i, ws, at, true);
    if !ok || offset >= 1440 { return syntax(ws, r, "invalid timestamp offset"); }
    var x = Timestamp { offset: offset as i64, unknown: offset == 0 && data[0] & 64 != 0 };
    if data[0] & 64 != 0 { x.offset = -x.offset; }
    while i < data.len && x.precision < 6 {
        let field, valid = get_var(data, i, ws, at);
        if !valid || field > 9999 { return syntax(ws, r, "invalid timestamp field"); }
        x.fields[x.precision] = field as u32; x.precision++;
    }
    if x.precision == 0 || x.precision == 4 || !valid_date(x) ||
       (x.precision >= 5 && !shift_date(x, x.offset)) { return syntax(ws, r, "invalid timestamp calendar"); }
    let first = ws.bytes.len;
    if !numeric_space(ws, 26, at) { return false; }
    for j in x.precision {
        if j != 0 { ws.bytes.push("--T::"[j - 1]); }
        if j == 0 { two_digits(ws, x.fields[j] / 100); }
        two_digits(ws, x.fields[j] % 100);
    }
    if x.precision < 3 { ws.bytes.push('T'); }
    if i < data.len {
        let neg = data[i] & 64 != 0;
        let scale, valid = get_var(data, i, ws, at, true);
        if !valid { return false; }
        let signed = i < data.len && data[i] >= 128;
        if !neg || scale == 0 {
            for c, j in data[i..] {
                if !w::work(ws, 1, at) { return false; }
                if c != 0 && !(j == 0 && c == 128) { return syntax(ws, r, "fractional seconds must be in [0,1)"); }
            }
        } else {
            // A tiny VarInt can require millions of fractional zeroes. The
            // final size includes the decimal point and Z or signed offset.
            let fixed = (ws.bytes.len - first) as u64 + (if x.offset == 0 && !x.unknown { 2 as u64 } else { 7 });
            if !n::admit_bytes(fixed, scale, ws, at) ||
               !w::admit_extent(ws, ws.accounting.result_bytes, fixed + scale + 48, ws.limits.result_bytes,
                   at, "Ion timestamp exceeds result budget") { return false; }
            let first_digit = ws.bytes.len;
            if !decimal_digits(data[i..], 8, true, ws, at) { return false; }
            let digits = ws.bytes.len - first_digit;
            let zero = digits == 1 && ws.bytes[first_digit] == '0';
            if !zero && (signed || scale < digits as u64) { return syntax(ws, r, "fractional seconds must be in [0,1)"); }
            if !numeric_space(ws, scale + 1 - digits as u64, at) { return false; }
            let padding = scale as i64 - digits;
            for j in padding + 1 { if !w::work(ws, 1, at) { return false; } ws.bytes.push('0'); }
            var j = digits;
            while j > 0 {
                if !w::work(ws, 1, at) { return false; }
                j--; ws.bytes[first_digit + padding + 1 + j] = ws.bytes[first_digit + j];
            }
            ws.bytes[first_digit] = '.';
            for k in padding { if !w::work(ws, 1, at) { return false; } ws.bytes[first_digit + 1 + k] = '0'; }
        }
    }
    if x.precision >= 5 {
        if x.offset == 0 && !x.unknown { ws.bytes.push('Z'); }
        else {
            ws.bytes.push(if x.unknown || x.offset < 0 { '-' } else { '+' });
            two_digits(ws, abs(x.offset) as u32 / 60);
            ws.bytes.push(':');
            two_digits(ws, abs(x.offset) as u32 % 60);
        }
    }
    return n::admit_bytes(0, (ws.bytes.len - first) as u64, ws, at) &&
        bytes_token(doc, ws, r, start, m::EXTENSION, 6, ws.bytes[first..]);
}
