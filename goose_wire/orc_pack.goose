namespace goose_wire_orc;
import std;
import orc_common;
import orc_rle;
import protobuf_wire;
import workspace;
namespace w = goose_wire_workspace;
namespace p = goose_wire_protobuf;

// https://orc.apache.org/specification/ORCv1/#integer-run-length-encoding-version-2
// One bounded packet at a time. Compare encoded sizes, including the gap and
// sign/magnitude overhead, before opting into patched base or variable delta.
fn bits_for(x: u64) -> i64 { if x == 0 { return 1; } return 64 - clz(x); }
fn pack<A>(out: A&, values: const u64[:], width: i64) {
    var left = 8;
    var byte: u64 = 0;
    for value in values {
        var bits = width;
        while bits > 0 {
            let take = min(left, bits);
            bits -= take; left -= take;
            byte |= ((value >> bits) & ((1 as u64 << take) - 1)) << left;
            if left == 0 { out.push(byte as u8); byte = 0; left = 8; }
        }
    }
    if left != 8 { out.push(byte as u8); }
}
fn big_bytes<A>(out: A&, value: u64, bytes: i64) {
    for i in bytes { out.push(((value >> ((bytes - i - 1) * 8)) & 255) as u8); }
}
fn header<A>(out: A&, mode: i64, code: i64, count: i64) {
    out.push((mode | (code << 1) | ((count - 1) >> 8)) as u8);
    out.push(((count - 1) & 255) as u8);
}
fn try_patches<A>(out: A&, values: const i64[:], base: i64, cost: i64) -> bool {
    if values.len < 20 || base == MIN_INT { return false; }
    let magnitude = (if base < 0 { -base } else { base }) as u64;
    let bytes = (bits_for(magnitude) + 8) >> 3;
    var histogram: i64[32] = [0; 32];
    var diffs: u64[512] = [0; 512];
    var largest: u64 = 0;
    for i in values.len {
        let diff, borrow = sub_borrow(values[i] as! u64, base as! u64, 0);
        diffs[i] = diff; largest = max(largest, diff);
        histogram[width_code(bits_for(diff))]++;
    }
    var code = 31;
    var excess = 0;
    while code > 0 && histogram[code] + excess <= values.len / 20 { excess += histogram[code]; code--; }
    if excess == 0 { return false; }
    let width = bit_width(code);
    let pc = width_code(bits_for(largest >> width));
    let pw = bit_width(pc);
    if pw > 56 { return false; }
    var patches: u64[..31] = [];
    var previous = 0;
    var gw = 1;
    for i in values.len {
        let patch = diffs[i] >> width;
        if patch == 0 { continue; }
        var gap = i - previous; previous = i;
        while gap > 255 { patches.push(255 as u64 << pw); gap -= 255; gw = 8; }
        gw = max(gw, bits_for(gap as u64));
        patches.push((gap as u64 << pw) | patch);
    }
    let size = bit_width(width_code(gw + pw));
    if 4 + bytes + ((width * values.len + 7) >> 3) + ((size * patches.len + 7) >> 3) >= cost { return false; }
    header(out, 128, code, values.len);
    out.push((((bytes - 1) << 5) | pc) as u8); out.push((((gw - 1) << 5) | patches.len) as u8);
    let sign: u64 = if base < 0 { 1 as u64 << (bytes * 8 - 1) } else { 0 };
    big_bytes(out, magnitude | sign, bytes);
    pack(out, diffs[..values.len], width); pack(out, patches, size);
    return true;
}
fn encode_v2<A>(out: A&, values: const i64[:], signed: bool) {
    let n = values.len;
    var raw: u64[512] = [0; 512];
    var base = values[0];
    var combined: u64 = 0;
    var first_delta: i64 = 0;
    var fixed = n >= 3;
    var monotone = n >= 4;
    var max_step: u64 = 0;
    for i in n {
        base = min(base, values[i]);
        raw[i] = encode_value(values[i], signed); combined |= raw[i];
        if i == 0 || (!fixed && !monotone) { continue; }
        let step, valid = difference(values[i], values[i-1]);
        if !valid || step == MIN_INT { fixed = false; monotone = false; continue; }
        if i == 1 { first_delta = step; }
        else {
            if step != first_delta { fixed = false; }
            if first_delta == 0 || (first_delta > 0 && step < 0) || (first_delta < 0 && step > 0) { monotone = false; }
            max_step = max(max_step, (if step < 0 { -step } else { step }) as u64);
        }
    }
    if fixed && first_delta == 0 && n <= 10 {
        let bytes = (bits_for(raw[0]) + 7) >> 3;
        out.push((((bytes - 1) << 3) | (n - 3)) as u8); big_bytes(out, raw[0], bytes); return;
    }
    let code = width_code(bits_for(combined));
    let width = bit_width(code);
    let cost = 2 + ((n * width + 7) >> 3);
    if fixed || monotone {
        let dc = if fixed { 0 } else { max(1, width_code(bits_for(max_step))) };
        var head: u8[..22] = [];
        header(head, 192, dc, n); p::append_varint(head, raw[0]); p::append_varint(head, p::zigzag(first_delta));
        if fixed { out.append(head); return; }
        let dw = bit_width(dc);
        if head.len + (((n - 2) * dw + 7) >> 3) < cost {
            out.append(head);
            for i in n - 2 {
                let step = values[i+2] - values[i+1];
                raw[i] = (if step < 0 { -step } else { step }) as u64;
            }
            pack(out, raw[..n-2], dw); return;
        }
    }
    if width > 2 && try_patches(out, values, base, cost) { return; }
    header(out, 64, code, n); pack(out, raw[..n], width);
}
fn small_run(values: const i64[:], start: i64) -> i64, i64 {
    if values.len - start < 3 { return 0, 0; }
    let delta, valid = difference(values[start+1], values[start]);
    if !valid || delta < -128 || delta > 127 { return 0, 0; }
    var count = 2;
    while count < min(130, values.len - start) {
        let step, ok = difference(values[start+count], values[start+count-1]);
        if !ok || step != delta { break; }
        count++;
    }
    return count, delta;
}
fn int_encode(values: const i64[:], signed: bool, v2: bool, out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    if !w::work(ws, values.len as u64, 0) { return false; }
    var at = 0;
    while at < values.len {
        var packet: u8[..4100] = [];
        if v2 {
            let n = min(512, values.len - at);
            encode_v2(packet, values[at..at+n], signed); at += n;
        } else {
            let run, delta = small_run(values, at);
            if run >= 3 {
                packet.push((run - 3) as u8); packet.push((delta as i8) as! u8);
                p::append_varint(packet, encode_value(values[at], signed)); at += run;
            } else {
                let start = at; at++;
                while at < values.len && at - start < 128 {
                    let next, step = small_run(values, at);
                    if next >= 3 { break; }
                    at++;
                }
                packet.push((256 - (at - start)) as u8);
                for v in values[start..at] { p::append_varint(packet, encode_value(v, signed)); }
            }
        }
        if !scratch(out, packet, ws) { return false; }
    }
    return true;
}
