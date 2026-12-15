namespace goose_wire_orc;
import std;
import orc_common;
import workspace;
import protobuf_wire;
namespace w = goose_wire_workspace;
namespace p = goose_wire_protobuf;

// https://orc.apache.org/specification/ORCv1/#run-length-encoding
// Decoders consume the complete stream, not just a prefix producing n values.
fn rle_error(ws: w::DecodeWorkspace&, at: i64) -> bool { bad(ws, at, "invalid ORC RLE run or stream length") }
fn byte_decode(data: const u8[:], n: i64, out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    if n < 0 { return rle_error(ws,0); }
    if !w::reserve(ws, n as u64, 0) || !w::work(ws, n as u64, 0) { return false; }
    var at = 0;
    while at < data.len {
        let head = data[at] as i64; at++;
        let count = if head < 128 { head + 3 } else { 256 - head };
        if count > n - out.len || at == data.len { return rle_error(ws, at); }
        if head < 128 { out.resize(out.len + count, data[at]); at++; }
        else {
            if count > data.len - at { return rle_error(ws, at); }
            out.append(data[at..at + count]); at += count;
        }
        if !w::cancellation_probe(ws, count as u64, at as u64) { return false; }
    }
    return out.len == n || rle_error(ws, at);
}
fn msb_bit(bytes: const u8[:], row: i64) -> bool { (bytes[row >> 3] & (128 as u8 >> (row & 7))) != 0 }
fn push_msb(out: u8[>..<]&, row: i64, value: bool) {
    if (row & 7) == 0 { out.push(0); }
    if value { out[row >> 3] |= 128 as u8 >> (row & 7); }
}
fn byte_encode(data: const u8[:], out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    var at = 0;
    while at < data.len {
        var buf: u8[..129] = [];
        let start = at;
        while at < data.len && at - start < 128 {
            if data.len - at >= 3 && data[at] == data[at+1] && data[at] == data[at+2] { break; }
            at++;
        }
        if at == start {
            at += 3;
            while at < data.len && at - start < 130 && data[at] == data[start] { at++; }
            buf.push((at - start - 3) as u8); buf.push(data[start]);
        } else { buf.push((256 - (at - start)) as u8); buf.append(data[start..at]); }
        if !w::work(ws, (at - start) as u64, start as u64) || !scratch(out, buf, ws) { return false; }
    }
    return true;
}
fn bit_width(code: i64) -> i64 {
    if code < 24 { return code + 1; }
    if code < 28 { return 26 + 2 * (code - 24); }
    return 40 + 8 * (code - 28);
}
fn width_code(width: i64) -> i64 {
    if width <= 24 { return max(0, width - 1); }
    if width <= 32 { return 24 + ((width - 25) >> 1); }
    return 28 + ((width - 33) >> 3);
}
fn unpack(data: const u8[:], at: i64&, width: i64, values: u64[:], ws: w::DecodeWorkspace&) -> bool {
    let need = (width * values.len + 7) >> 3;
    if need > data.len - at || !w::work(ws, need as u64, at as u64) { return rle_error(ws, at); }
    var left = 0;
    for i in values.len {
        var value: u64 = 0;
        var bits = width;
        while bits > 0 {
            if left == 0 { left = 8; at++; }
            let take = min(bits, left);
            left -= take; bits -= take;
            value = (value << take) | (((data[at - 1] as u64) >> left) & ((1 as u64 << take) - 1));
        }
        values[i] = value;
        if (i & 31) == 31 && !w::cancellation_probe(ws, 256, at as u64) { return false; }
    }
    return true;
}
fn decode_value(bits: u64, signed: bool) -> i64 { if signed { return p::unzigzag(bits); } return bits as! i64; }
fn encode_value(value: i64, signed: bool) -> u64 { if signed { return p::zigzag(value); } return value as! u64; }
fn big_value(data: const u8[:], at: i64&, width: i64, ws: w::DecodeWorkspace&) -> u64, bool {
    if width > data.len - at { return 0, rle_error(ws, at); }
    var bits: u64 = 0;
    for i in width { bits = (bits << 8) | data[at]; at++; }
    return bits, true;
}
fn delta_run(data: const u8[:], at: i64&, count: i64, code: i64, signed: bool, out: i64[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    let first, ok = p::consume_varint(data, at, ws);
    if !ok { return false; }
    let raw, valid = p::consume_varint(data, at, ws);
    if !valid { return false; }
    let delta = p::unzigzag(raw);
    var value = decode_value(first, signed);
    out.push(value);
    if code == 0 {
        for i in count - 1 {
            let next, fits = checked_sum(value, delta);
            if !fits { return rle_error(ws, at); }
            value = next; out.push(value);
        }
        return true;
    }
    if count < 2 || delta == 0 { return rle_error(ws, at); }
    let second, fits = checked_sum(value, delta);
    if !fits { return rle_error(ws, at); }
    value = second; out.push(value);
    var diffs: u64[512];
    if !unpack(data, at, bit_width(code), diffs[..count-2], ws) { return false; }
    // Only the first delta is signed. Later magnitudes can span the
    // entire signed domain, so step in unsigned, sign-biased order.
    // https://orc.apache.org/specification/ORCv1/#delta
    let sign: u64 = 0x8000000000000000;
    var rank = (value as! u64) ^ sign;
    for bits in diffs[..count-2] {
        if delta < 0 {
            if bits > rank { return rle_error(ws, at); }
            rank -= bits;
        } else {
            if bits > ~rank { return rle_error(ws, at); }
            rank += bits;
        }
        out.push((rank ^ sign) as! i64);
    }
    return true;
}
fn patched_run(data: const u8[:], at: i64&, width: i64, values: u64[:], out: i64[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    if data.len - at < 2 { return rle_error(ws, at); }
    let bytes = (data[at] >> 5) as i64 + 1;
    let pw = bit_width(data[at] & 31);
    let gap_width = (data[at + 1] >> 5) as i64 + 1;
    let count = (data[at + 1] & 31) as i64;
    at += 2;
    if pw + gap_width > 64 || width == 64 || count == 0 { return rle_error(ws, at); }
    let raw, ok = big_value(data, at, bytes, ws);
    if !ok { return false; }
    let sign = 1 as u64 << (bytes * 8 - 1);
    let base = if raw >= sign { -((raw - sign) as i64) } else { raw as i64 };
    var patches: u64[31];
    if !unpack(data, at, width, values, ws) || !unpack(data, at, bit_width(width_code(pw + gap_width)), patches[..count], ws) { return false; }
    var index = 0;
    for i in count {
        let gap = (patches[i] >> pw) as i64;
        let patch = patches[i] & ((1 as u64 << pw) - 1);
        if gap >= (1 << gap_width) || gap >= values.len - index || (i > 0 && gap == 0) { return rle_error(ws, at); }
        index += gap;
        if patch == 0 {
            if gap != 255 || i + 1 == count { return rle_error(ws, at); }
        } else {
            if (patch >> (64 - width)) != 0 { return rle_error(ws, at); }
            values[index] |= patch << width;
        }
    }
    for v in values {
        let bits, carry = add_carry(v, base as! u64, 0);
        if (bits ^ 0x8000000000000000) < ((base as! u64) ^ 0x8000000000000000) { return rle_error(ws, at); }
        out.push(bits as! i64);
    }
    return true;
}
fn run_v2(data: const u8[:], at: i64&, room: i64, signed: bool, out: i64[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    let head = data[at] as i64; at++;
    if head < 64 {
        let count = (head & 7) + 3;
        if count > room { return rle_error(ws, at); }
        let value, ok = big_value(data, at, (head >> 3) + 1, ws);
        if !ok { return false; }
        out.resize(out.len + count, decode_value(value, signed));
        return true;
    }
    if at == data.len { return rle_error(ws, at); }
    let count = ((head & 1) << 8) + data[at] + 1; at++;
    let code = (head >> 1) & 31;
    if count > room { return rle_error(ws, at); }
    if head >= 192 { return delta_run(data, at, count, code, signed, out, ws); }
    var values: u64[512];
    if head >= 128 { return patched_run(data, at, bit_width(code), values[..count], out, ws); }
    if !unpack(data, at, bit_width(code), values[..count], ws) { return false; }
    for v in values[..count] { out.push(decode_value(v, signed)); }
    return true;
}
fn run_v1(data: const u8[:], at: i64&, room: i64, signed: bool, out: i64[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    let head = data[at] as i64; at++;
    let count = if head < 128 { head + 3 } else { 256 - head };
    if count > room || at == data.len { return rle_error(ws, at); }
    var delta: i64 = 0;
    if head < 128 { delta = data[at] as! i8; at++; }
    var value: i64 = 0;
    for i in count {
        if i == 0 || head >= 128 {
            let raw, ok = p::consume_varint(data, at, ws);
            if !ok { return false; }
            value = decode_value(raw, signed);
        } else {
            let next, ok = checked_sum(value, delta);
            if !ok { return rle_error(ws, at); }
            value = next;
        }
        out.push(value);
    }
    return true;
}
fn int_decode(data: const u8[:], n: i64, signed: bool, v2: bool, out: i64[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    if n < 0 { return rle_error(ws,0); }
    if !w::reserve_array(ws, n as u64, 8, 0) || !w::work(ws, n as u64, 0) { return false; }
    var at = 0;
    while at < data.len {
        if v2 { if !run_v2(data, at, n - out.len, signed, out, ws) { return false; } }
        else if !run_v1(data, at, n - out.len, signed, out, ws) { return false; }
        if !w::cancellation_probe(ws, 1, at as u64) { return false; }
    }
    return out.len == n || rle_error(ws, at);
}
