namespace goose_wire_toml_scalar;
import std;
import binary;
import model;
import error;
import workspace;
import tape;
import adapters;
import number;

// https://toml.io/en/v1.1.0#offset-date-time and the following three types.
// A TOML EXTENSION's flags identify its temporal domain; its owned byte span
// keeps the exact fraction, offset spelling, delimiter and optional seconds.
let LOCAL_DATE: u8 = 1;
let LOCAL_TIME: u8 = 2;
let LOCAL_DATETIME: u8 = 3;
let OFFSET_DATETIME: u8 = 4;
enum DateKind { LocalDate, LocalTime, LocalDateTime, OffsetDateTime }
struct DateTime {
    kind: DateKind = DateKind.LocalTime,
    year: u32 = 0, month: u32 = 0, day: u32 = 0,
    hour: u32 = 0, minute: u32 = 0, second: u32 = 0,
    has_seconds: bool = false,
    fraction_start: i64 = 0, fraction_end: i64 = 0,
    offset_minutes: i32 = 0,
    offset_status: goose_wire_adapters::OffsetStatus = goose_wire_adapters::OffsetStatus.Unknown
}
fn tag(kind: DateKind) -> u8 {
    match kind {
        LocalDate => LOCAL_DATE, LocalTime => LOCAL_TIME,
        LocalDateTime => LOCAL_DATETIME, OffsetDateTime => OFFSET_DATETIME,
    }
}
// https://www.rfc-editor.org/rfc/rfc3339#section-5.7
// https://data.iana.org/time-zones/tzdb/leapseconds (IERS Bulletin C).
// Local times have no UTC date. For a local date-time require a possible
// offset, not an assumed system timezone. The latest possible UTC minute
// is 23:59 on the same day, the earliest 23:59 on the preceding day.
fn leap_second(value: DateTime) -> bool {
    if value.kind == DateKind.LocalTime { return true; }
    let minutes = (value.hour * 60 + value.minute) as i32;
    let utc = minutes - value.offset_minutes;
    let local = value.kind == DateKind.LocalDateTime;
    let same_day = (local || utc == 1439) && value.day == goose_wire_adapters::month_days(value.year, value.month);
    let prior_day = ((local && minutes < 1439) || utc == -1) && value.day == 1;
    if !same_day && !prior_day { return false; }
    var month = value.year * 100 + value.month;
    if prior_day {
        if value.year == 0 && value.month == 1 { return false; }
        month -= if value.month == 1 { 89 } else { 1 };
    }
    for insertion in [197206, 197212, 197312, 197412, 197512, 197612, 197712,
                      197812, 197912, 198106, 198206, 198306, 198506, 198712,
                      198912, 199012, 199206, 199306, 199406, 199512, 199706,
                      199812, 200512, 200812, 201206, 201506, 201612] {
        if month == insertion as u32 { return true; }
    }
    return false;
}
fn temporal(text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> DateTime, bool {
    var result = DateTime {};
    if !goose_wire_workspace::admit_extent(ws, 0, text.len as u64, ws.limits.string_bytes, offset, "TOML temporal length exceeded") ||
       !goose_wire_workspace::work(ws, text.len as u64, offset) { return result, false; }
    var pos = 0;
    if text.len >= 5 && text[4] == '-' {
        let year, y = goose_wire_adapters::timestamp_number(text, 0, 4);
        let month, m = goose_wire_adapters::timestamp_number(text, 5, 2);
        let day, d = goose_wire_adapters::timestamp_number(text, 8, 2);
        if !y || !m || !d || text[7] != '-' || month == 0 || month > 12 || day == 0 || day > goose_wire_adapters::month_days(year, month) {
            return result, goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, offset, "invalid TOML calendar date");
        }
        result.year = year; result.month = month; result.day = day;
        if text.len == 10 { result.kind = DateKind.LocalDate; return result, true; }
        if text[10] != 'T' && text[10] != 't' && text[10] != ' ' {
            return result, goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, offset + 10, "expected TOML time delimiter");
        }
        result.kind = DateKind.LocalDateTime;
        pos = 11;
    }
    let hour, h = goose_wire_adapters::timestamp_number(text, pos, 2);
    let minute, n = goose_wire_adapters::timestamp_number(text, pos + 3, 2);
    if !h || !n || text[pos + 2] != ':' || hour > 23 || minute > 59 {
        return result, goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, offset + pos as u64, "invalid TOML hour or minute");
    }
    result.hour = hour; result.minute = minute;
    pos += 5;
    if pos < text.len && text[pos] == ':' {
        let second, s = goose_wire_adapters::timestamp_number(text, pos + 1, 2);
        if !s || second > 60 {
            return result, goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, offset + pos as u64, "invalid TOML seconds");
        }
        result.has_seconds = true;
        result.second = second;
        pos += 3;
        if pos < text.len && text[pos] == '.' {
            pos++;
            let first = pos;
            while pos < text.len && ascii::is_digit(text[pos]) {
                pos++;
                if (pos - first) % 256 == 0 && !goose_wire_workspace::cancellation_probe(ws, 256, offset + pos as u64) { return result, false; }
            }
            if pos == first {
                return result, goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, offset + pos as u64, "empty TOML time fraction");
            }
            result.fraction_start = first;
            result.fraction_end = pos;
        }
    }
    if pos < text.len {
        if result.kind == DateKind.LocalTime {
            return result, goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, offset + pos as u64, "unexpected suffix on local time");
        }
        result.kind = DateKind.OffsetDateTime;
        if text.len - pos == 1 && (text[pos] == 'Z' || text[pos] == 'z') {
            result.offset_status = goose_wire_adapters::OffsetStatus.UTC;
        } else if text.len - pos == 6 && (text[pos] == '+' || text[pos] == '-') && text[pos + 3] == ':' {
            let hours, oh = goose_wire_adapters::timestamp_number(text, pos + 1, 2);
            let minutes, om = goose_wire_adapters::timestamp_number(text, pos + 4, 2);
            if !oh || !om || hours > 23 || minutes > 59 {
                return result, goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, offset + pos as u64, "invalid TOML UTC offset");
            }
            let amount = (hours * 60 + minutes) as i32;
            result.offset_minutes = if text[pos] == '-' { -amount } else { amount };
            if amount != 0 || text[pos] == '+' { result.offset_status = goose_wire_adapters::OffsetStatus.Known; }
        } else {
            return result, goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, offset + pos as u64, "expected Z or signed HH:MM offset");
        }
    }
    if result.second == 60 && !leap_second(result) {
        return result, goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, offset, "invalid TOML leap second");
    }
    return result, true;
}
fn date_time(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> DateTime, bool {
    let token, ok = goose_wire_tape::read(value, ws);
    if !ok { return DateTime {}, false; }
    if token.kind != goose_wire_model::EXTENSION || value.owner.format != goose_wire_model::Format.TOML {
        return DateTime {}, goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "expected a TOML date or time");
    }
    let text, found = goose_wire_tape::bytes(value, ws);
    if !found { return DateTime {}, false; }
    let result, valid = temporal(text, ws, 0);
    if valid && tag(result.kind) != token.flags {
        return DateTime {}, goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "TOML date/time tag mismatch");
    }
    return result, valid;
}

// Only separated float spellings need a scratch copy. The package's shared
// Eisel-Lemire path and exact ties-to-even fallback do the actual conversion.
// https://arxiv.org/abs/2101.11408
fn float_bits(text: const u8[:], separators: i64, ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> u64, bool {
    if separators == 0 {
        let value, ok = goose_wire_number::parse_f64(text, ws, offset);
        return binary::bits_of_f64(value), ok;
    }
    let length = (text.len - separators) as u64;
    if !goose_wire_workspace::admit_native_bytes(ws, ws.bytes.len as u64, length, offset) ||
       !goose_wire_workspace::reserve(ws, length, offset) ||
       !goose_wire_workspace::work(ws, text.len as u64, offset) { return 0, false; }
    let start = ws.bytes.len;
    for byte, i in text {
        if byte != '_' { ws.bytes.push(byte); }
        if i % 256 == 255 && !goose_wire_workspace::cancellation_probe(ws, 256, offset + i as u64) { return 0, false; }
    }
    let value, ok = goose_wire_number::parse_f64(ws.bytes[start..], ws, offset);
    ws.bytes.resize(start, 0);
    if !goose_wire_workspace::release_scratch(ws, length, offset) { return 0, false; }
    return binary::bits_of_f64(value), ok;
}
fn numeric(text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> goose_wire_model::Token, bool {
    var token = goose_wire_model::Token { goose_wire_model::I64 };
    if !goose_wire_number::admit_bytes(0, text.len as u64, ws, offset) ||
       !goose_wire_workspace::work(ws, text.len as u64, offset) { return token, false; }
    var first = 0;
    let negative = text.len > 0 && text[0] == '-';
    if negative || (text.len > 0 && text[0] == '+') { first++; }
    let body = text[first..];
    if body == "inf" || body == "nan" {
        token.kind = goose_wire_model::F64;
        token.a = if body == "inf" { 0x7FF0000000000000 } else { 0x7FF8000000000000 };
        if negative { token.a |= 0x8000000000000000; }
        return token, true;
    }
    var radix: u64 = 10;
    if first == 0 && text.len >= 2 && text[0] == '0' {
        if text[1] == 'x' { radix = 16; }
        else if text[1] == 'o' { radix = 8; }
        else if text[1] == 'b' { radix = 2; }
        if radix != 10 { first = 2; }
    }
    if first == text.len || goose_wire_adapters::hex_digit(text[first], goose_wire_adapters::HexCase.CaseInsensitive) >= radix {
        return token, goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, offset, "expected TOML number or literal");
    }
    let bound: u64 = if negative { 0x8000000000000000 } else { 0x7FFFFFFFFFFFFFFF };
    let cutoff = bound / radix;
    let last_digit = bound % radix;
    var magnitude: u64 = 0;
    var overflow = false;
    var floating = false;
    var separators = 0;
    var digit = false;
    for i in first..text.len {
        if (i - first) % 256 == 255 && !goose_wire_workspace::cancellation_probe(ws, 256, offset + i as u64) { return token, false; }
        let c = text[i];
        let d = goose_wire_adapters::hex_digit(c, goose_wire_adapters::HexCase.CaseInsensitive) as u64;
        if d < radix {
            if !floating {
                if radix == 10 && i != first && text[first] == '0' {
                    return token, goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, offset + i as u64, "leading zero in TOML decimal");
                }
                if magnitude > cutoff || (magnitude == cutoff && d > last_digit) { overflow = true; }
                else { magnitude = magnitude * radix + d; }
            }
            digit = true;
        } else if c == '_' && digit && i + 1 < text.len &&
                  goose_wire_adapters::hex_digit(text[i + 1], goose_wire_adapters::HexCase.CaseInsensitive) < radix {
            separators++; digit = false;
        } else if radix == 10 && (c == '.' || c == 'e' || c == 'E' || (floating && (c == '+' || c == '-'))) {
            floating = true; digit = false;
        } else {
            return token, goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, offset + i as u64, "invalid TOML numeric character");
        }
    }
    if floating {
        let start = if negative { 0 } else { first };
        let bits, ok = float_bits(text[start..], separators, ws, offset);
        token.kind = goose_wire_model::F64;
        token.a = bits;
        return token, ok;
    }
    if overflow { return token, goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, offset, "TOML integer exceeds signed 64 bits"); }
    if negative && magnitude != 0 { token.a = ~(magnitude - 1); token.b = 0xFFFFFFFFFFFFFFFF; }
    else { token.a = magnitude; }
    return token, true;
}
