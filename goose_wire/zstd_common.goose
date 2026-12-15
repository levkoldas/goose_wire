namespace goose_wire_zstd_common;
import std;
import binary;
import model;
import workspace;

// RFC 8878 §§3.1.1.3, 4.1 and the maintained format specification:
// https://www.rfc-editor.org/rfc/rfc8878.html
// https://github.com/facebook/zstd/blob/dev/doc/zstd_compression_format.md
let MAGIC: u32 = 0xFD2FB528;
let BLOCK: i64 = 131072;
let LL_BASE: i64[36] = [0,1,2,3,4,5,6,7,8,9,10,11,12,13,14,15,
    16,18,20,22,24,28,32,40,48,64,128,256,512,1024,2048,4096,8192,16384,32768,65536];
let LL_BITS: i64[36] = [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1,1,1,1,2,2,3,3,4,6,7,8,9,10,11,12,13,14,15,16];
let ML_BASE: i64[53] = [3,4,5,6,7,8,9,10,11,12,13,14,15,16,17,18,
    19,20,21,22,23,24,25,26,27,28,29,30,31,32,33,34,35,37,39,41,43,47,51,59,
    67,83,99,131,259,515,1027,2051,4099,8195,16387,32771,65539];
let ML_BITS: i64[53] = [0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,
    1,1,1,1,2,2,3,3,4,4,5,7,8,9,10,11,12,13,14,15,16];
let LL_NORM: i16[36] = [4,3,2,2,2,2,2,2,2,2,2,2,2,1,1,1,2,2,2,2,2,2,2,2,2,3,2,1,1,1,1,1,-1,-1,-1,-1];
let ML_NORM: i16[53] = [1,4,3,2,2,2,2,2,2,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,
    1,1,1,1,1,1,1,1,1,1,1,1,1,1,-1,-1,-1,-1,-1,-1,-1];
let OF_NORM: i16[29] = [1,1,1,1,1,1,2,2,2,1,1,1,1,1,1,1,1,1,1,1,1,1,1,1,-1,-1,-1,-1,-1];

struct History { first: i64 = 1, second: i64 = 4, third: i64 = 8 }
fn distance(h: History&, value: i64, empty: bool) -> i64 {
    var d = value - 3;
    if value <= 3 {
        let code = value + (if empty { 1 } else { 0 });
        if code == 1 { return h.first; }
        if code == 2 {
            d = h.second; h.second = h.first; h.first = d;
            return d;
        }
        d = if code == 3 { h.third } else { h.first - 1 };
    }
    h.third = h.second; h.second = h.first; h.first = d;
    return d;
}

// Both directions use the very same state permutation. -1 is a singleton
// placed at the high end, not interchangeable with a normalized count of 1.
fn spread(norm: const i16[:], symbols: u8[:], ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    let size = symbols.len;
    if !goose_wire_workspace::work(ws, size as u64, at) { return false; }
    var high = size;
    for i in norm.len {
        if norm[i] == -1 { high--; symbols[high] = i as u8; }
    }
    let step = (size >> 1) + (size >> 3) + 3;
    var pos: i64 = 0;
    var pending: u64 = 0;
    for i in norm.len {
        var n = norm[i];
        while n > 0 {
            if pos < high { symbols[pos] = i as u8; n--; }
            pos = (pos + step) & (size - 1);
            pending++;
            if pending == 256 {
                if !goose_wire_workspace::cancellation_probe(ws, pending, at) { return false; }
                pending = 0;
            }
        }
    }
    return goose_wire_workspace::cancellation_probe(ws, pending, at);
}

fn admit(ws: goose_wire_workspace::DecodeWorkspace&, length: i64, n: i64, at: u64) -> bool {
    return goose_wire_workspace::admit_native_bytes(ws, length as u64, n as u64, at) &&
        goose_wire_workspace::work(ws, n as u64, at) &&
        goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.ByteSpool, n as u64, at);
}
fn copy_bytes(data: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    if !admit(ws, out.len, data.len, at) { return false; }
    var i: i64 = 0;
    while i < data.len {
        let n = min(data.len - i, 256);
        out.append(data[i..i + n]);
        if !goose_wire_workspace::cancellation_probe(ws, n as u64, at) { return false; }
        i += n;
    }
    return true;
}

// XXH64, seed 0, low 32 bits. No frame-sized staging or unaligned loads.
// https://github.com/Cyan4973/xxHash/blob/dev/doc/xxhash_spec.md#xxh64-algorithm-description
let P1: u64 = 0x9E3779B185EBCA87;
let P2: u64 = 0xC2B2AE3D27D4EB4F;
let P3: u64 = 0x165667B19E3779F9;
let P4: u64 = 0x85EBCA77C2B2AE63;
let P5: u64 = 0x27D4EB2F165667C5;
fn rot(x: u64, n: i64) -> u64 { (x << n) | (x >> (64 - n)) }
fn lane(x: u64, y: u64) -> u64 { rot(x + y * P2, 31) * P1 }
fn merge(x: u64, y: u64) -> u64 { (x ^ lane(0, y)) * P1 + P4 }
fn checksum(data: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> u32, bool {
    if !goose_wire_workspace::work(ws, data.len as u64 + 1, at) { return 0, false; }
    var i: i64 = 0;
    var h = P5;
    if data.len >= 32 {
        var a = P1 + P2;
        var b = P2;
        var c: u64 = 0;
        var d: u64 = 0 - P1;
        while data.len - i >= 32 {
            a = lane(a, binary::u64le(data, i)); b = lane(b, binary::u64le(data, i + 8));
            c = lane(c, binary::u64le(data, i + 16)); d = lane(d, binary::u64le(data, i + 24));
            i += 32;
            if (i & 255) == 0 && !goose_wire_workspace::cancellation_probe(ws, 256, at) { return 0, false; }
        }
        h = rot(a, 1) + rot(b, 7) + rot(c, 12) + rot(d, 18);
        h = merge(merge(merge(merge(h, a), b), c), d);
    }
    h += data.len as u64;
    while data.len - i >= 8 { h = rot(h ^ lane(0, binary::u64le(data, i)), 27) * P1 + P4; i += 8; }
    if data.len - i >= 4 { h = rot(h ^ (binary::u32le(data, i) * P1), 23) * P2 + P3; i += 4; }
    while i < data.len { h = rot(h ^ (data[i] * P5), 11) * P1; i++; }
    h = (h ^ (h >> 33)) * P2;
    h = (h ^ (h >> 29)) * P3;
    return (h ^ (h >> 32)) as! u32, goose_wire_workspace::cancellation_probe(ws, (data.len & 255) as u64 + 1, at);
}
