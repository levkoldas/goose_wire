namespace goose_wire_lz4_xxh32;
import std;
import binary;
import workspace;

// XXH32, seed zero. Four independent lanes per 16-byte stripe; all state
// lives in registers, no message copy or alignment-dependent reads.
// https://github.com/Cyan4973/xxHash/blob/dev/doc/xxhash_spec.md#xxh32-algorithm-description
let P1: u32 = 0x9E3779B1;
let P2: u32 = 0x85EBCA77;
let P3: u32 = 0xC2B2AE3D;
let P4: u32 = 0x27D4EB2F;
let P5: u32 = 0x165667B1;
fn rotate(value: u32, shift: u32) -> u32 { (value << shift) | (value >> (32 - shift)) }
fn round(acc: u32, word: u32) -> u32 { rotate(acc + word * P2, 13) * P1 }
fn hash(data: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, offset: i64) -> u32, bool {
    if !goose_wire_workspace::work(ws, data.len as u64, offset as u64) { return 0, false; }
    var h = P5;
    var pos = 0;
    if data.len >= 16 {
        var a = P1 + P2;
        var b = P2;
        var c: u32 = 0;
        var d: u32 = 0 - P1;
        while data.len - pos >= 16 {
            let n = min(256, data.len - pos) & 0x1F0;
            let stop = pos + n;
            while pos < stop {
                a = round(a, binary::u32le(data, pos));
                b = round(b, binary::u32le(data, pos + 4));
                c = round(c, binary::u32le(data, pos + 8));
                d = round(d, binary::u32le(data, pos + 12));
                pos += 16;
            }
            if !goose_wire_workspace::cancellation_probe(ws, n as u64, offset as u64) { return 0, false; }
        }
        h = rotate(a, 1) + rotate(b, 7) + rotate(c, 12) + rotate(d, 18);
    }
    h += data.len as! u32;
    let remaining = data.len - pos;
    while data.len - pos >= 4 {
        h = rotate(h + binary::u32le(data, pos) * P3, 17) * P4;
        pos += 4;
    }
    for byte in data[pos..] { h = rotate(h + byte * P5, 11) * P1; }
    h = (h ^ (h >> 15)) * P2;
    h = (h ^ (h >> 13)) * P3;
    h ^= h >> 16;
    return h, goose_wire_workspace::cancellation_probe(ws, remaining as u64, offset as u64);
}
