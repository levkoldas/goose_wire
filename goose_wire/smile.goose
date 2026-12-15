namespace goose_wire_smile;
import std;
import smile_common;
import smile_read;
import smile_write;
import model;
import tape;
import workspace;
import error;
import number;
namespace m = goose_wire_model;
namespace t = goose_wire_tape;
namespace w = goose_wire_workspace;
namespace e = goose_wire_error;

// The tape's DECIMAL spelling is exact, including trailing coefficient zeros,
// so generic consumers can read arbitrary precision numbers. Native consumers
// can also distinguish BigInteger from BigDecimal at scale zero. The returned
// coefficient is a signed decimal integer borrowed from the published tape.
// Returns coefficient, is_decimal, scale, success (in write_big input order).
fn read_big(value: t::ValueRef, ws: w::DecodeWorkspace&) -> const u8[:], bool, i32, bool {
    let token, valid = t::read(value, ws);
    if !valid { return "", false, 0, false; }
    if value.owner.format != m::Format.Smile || token.kind != m::DECIMAL || (token.flags != BIG_INTEGER && token.flags != BIG_DECIMAL) {
        return "", false, 0, w::fail(ws, e::Category.TypeMismatch, 0, "expected Smile BigInteger or BigDecimal");
    }
    let text = value.owner.bytes[(token.a as i64)..((token.a + token.b) as i64)];
    var end = text.len;
    if token.c != 0 {
        while end > 0 && text[end - 1] != 'e' { end--; }
        if end == 0 { return "", false, 0, w::fail(ws, e::Category.InvalidLength, 0, "missing Smile decimal exponent"); }
        end--;
    }
    return text[..end], token.flags == BIG_DECIMAL, (token.c as! i64) as i32, true;
}
fn write_big(raw: const u8[:], decimal: bool, scale: i32, out: u8[>..<]&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if !w::begin(ws, m::Format.Smile, ws.limits, profile(options)) { return false; }
    if !decimal && scale != 0 { return w::fail(ws, e::Category.TypeMismatch, 0, "BigInteger cannot have a scale"); }
    if !goose_wire_number::admit_bytes(0, raw.len as u64, ws, 0) { return false; }
    for byte, i in raw {
        if !w::work(ws, 1, i as u64) { return false; }
        if !(i == 0 && byte == '-') && !ascii::is_digit(byte) { return w::fail(ws, e::Category.Syntax, i as u64, "Smile coefficient must be integral"); }
    }
    let saved = w::mark(ws);
    if scale != 0 {
        var exponent: u8[..16] = [];
        format(exponent, -(scale as i64));
        if !goose_wire_number::admit_bytes(raw.len as u64, exponent.len as u64 + 1, ws, 0) { return false; }
    }
    let start = out.len;
    let result = ws.accounting.result_bytes;
    var writer = Output { out, ws };
    let kind = if decimal { BIG_DECIMAL } else { BIG_INTEGER };
    var ok = write_header(writer, options) && write_decimal(writer, raw, kind, scale);
    if ok && options.end_marker { ok = one(writer, 0xFF); }
    if !w::restore(ws, saved) || !ok {
        out.resize(start, 0);
        if !w::release_result(ws, ws.accounting.result_bytes - result, 0) { return false; }
        return false;
    }
    ws.state = m::State.Complete;
    return true;
}
