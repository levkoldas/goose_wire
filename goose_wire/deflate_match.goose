namespace goose_wire_deflate;
import std;
import binary;
import workspace;
import deflate_common;

// RFC 1951 §4 (hash chains and lazy matches),
// https://www.rfc-editor.org/rfc/rfc1951#section-4 and
// https://github.com/ebiggers/libdeflate/blob/master/lib/hc_matchfinder.h
// One multiplicative hash of three bytes, nearest first. A ring of u16
// backward deltas keeps links to the entire 32K history even across blocks;
// absolute heads don't need renormalizing. Search caps bound collision work.
root struct Finder {
    heads: i64[>..<] = [],
    back: u16[>..<] = [],
    shift: i64 = 0
}
fn init_finder(f: Finder&, size: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if size < 4 { return true; }
    let bits = min(15, ilog2(size - 1) + 1);
    let buckets: i64 = 1 << bits;
    let slots = min(size, 32768);
    f.shift = 32 - bits;
    if !goose_wire_workspace::reserve(ws, (buckets * 8 + slots * 2) as u64, 0) ||
       !goose_wire_workspace::work(ws, (buckets + slots) as u64, 0) { return false; }
    while f.heads.len < buckets {
        let n = min(256, buckets - f.heads.len);
        f.heads.resize(f.heads.len + n, -1);
        if !goose_wire_workspace::cancellation_probe(ws, n as u64, 0) { return false; }
    }
    while f.back.len < slots {
        let n = min(256, slots - f.back.len);
        f.back.resize(f.back.len + n, 0);
        if !goose_wire_workspace::cancellation_probe(ws, n as u64, 0) { return false; }
    }
    return true;
}
fn bucket(f: const Finder&, input: const u8[:], pos: i64) -> i64 {
    let word: u32 = binary::u16le(input, pos) | (input[pos + 2] as u32 << 16);
    return (word * 0x9E3779B1) >> f.shift;
}
fn insert(f: Finder&, input: const u8[:], pos: i64) {
    let index = bucket(f, input, pos);
    let prev = f.heads[index];
    f.heads[index] = pos;
    f.back[pos & 32767] = if prev < 0 || pos - prev > 32768 { 0 } else { (pos - prev) as u16 };
}
fn match_size(input: const u8[:], a: i64, b: i64, limit: i64) -> i64 {
    var n = 0;
    while n + 8 <= limit {
        let diff = binary::u64le(input, a + n) ^ binary::u64le(input, b + n);
        if diff != 0 { return n + (ctz(diff) >> 3); }
        n += 8;
    }
    while n < limit && input[a + n] == input[b + n] { n++; }
    return n;
}
struct Hit { length: i64 = 0, distance: i64 = 0 }
fn longest(f: const Finder&, input: const u8[:], pos: i64, end: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> Hit, bool {
    let limit = min(258, end - pos);
    var best = Hit {};
    if limit < 3 || f.heads.len == 0 { return best, true; }
    var prev = f.heads[bucket(f, input, pos)];
    let oldest = max(0, pos - 32768);
    var tries = 0;
    while prev >= oldest && tries < 48 {
        // Prepay a group of four candidates. Each costs at most 32 word
        // comparisons and a seven-byte tail, even on adversarial chains.
        if tries & 3 == 0 && !goose_wire_workspace::work(ws, 4, pos as u64) { return best, false; }
        tries++;
        if input[prev + best.length] == input[pos + best.length] &&
           binary::u16le(input, prev) == binary::u16le(input, pos) {
            let n = match_size(input, prev, pos, limit);
            if n > best.length && (n >= 4 || (n == 3 && pos - prev <= 4096)) {
                best = Hit { n, pos - prev };
                if n == limit || n >= 128 { break; }
            }
        }
        let delta = f.back[prev & 32767] as i64;
        if delta == 0 { break; }
        prev -= delta;
    }
    if tries != 0 && !goose_wire_workspace::cancellation_probe(ws, tries as u64, pos as u64) { return best, false; }
    return best, true;
}

// Only matches need storage: literal spans are borrowed from the block.
struct Match { pos: u16, length: u16, distance: u16, lc: u8, dc: u8 }
struct Frequencies {
    lit: u32[286] = [0; 286],
    dist: u32[30] = [0; 30],
    extra: i64 = 0
}
fn length_code(n: i64) -> i64 {
    if n <= 10 { return n - 3; }
    if n == 258 { return 28; }
    let extra = ilog2(n - 3) - 2;
    return 4 * (extra + 1) + (((n - 3) >> extra) & 3);
}
fn distance_code(d: i64) -> i64 {
    if d <= 4 { return d - 1; }
    let extra = ilog2(d - 1) - 1;
    return 2 * (extra + 1) + (((d - 1) >> extra) & 1);
}
fn parse_block(input: const u8[:], start: i64, end: i64, f: Finder&, freq: Frequencies&,
               matches: Match[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::work(ws, (end - start) as u64, start as u64) { return false; }
    freq.lit[256] = 1;
    var pos = start;
    var pending = Hit {};
    var probed = start;
    while pos < end {
        var hit = pending;
        pending = Hit {};
        if hit.length == 0 {
            let found, ok = longest(f, input, pos, end, ws);
            if !ok { return false; }
            hit = found;
        }
        if input.len - pos >= 3 && f.heads.len != 0 { insert(f, input, pos); }
        if hit.length != 0 && hit.length < 64 && hit.length < end - pos - 1 {
            let next, ok = longest(f, input, pos + 1, end, ws);
            if !ok { return false; }
            if next.length > hit.length {
                pending = next;
                hit = Hit {};
            }
        }
        if hit.length == 0 {
            freq.lit[input[pos]]++; pos++;
        } else {
            let lc = length_code(hit.length);
            let dc = distance_code(hit.distance);
            let m = Match { (pos - start) as u16, hit.length as u16, hit.distance as u16, lc as u8, dc as u8 };
            if !goose_wire_workspace::reserve(ws, storage_size(m), pos as u64) { return false; }
            matches.push(m);
            freq.lit[257 + lc]++; freq.dist[dc]++;
            freq.extra += LENGTH_BITS[lc] as i64 + DIST_BITS[dc];
            let stop = pos + hit.length;
            pos++;
            while pos < stop {
                if pos - probed == 256 {
                    if !goose_wire_workspace::cancellation_probe(ws, 256, probed as u64) { return false; }
                    probed = pos;
                }
                if input.len - pos >= 3 { insert(f, input, pos); }
                pos++;
            }
        }
        if pos - probed == 256 {
            if !goose_wire_workspace::cancellation_probe(ws, 256, probed as u64) { return false; }
            probed = pos;
        }
    }
    return goose_wire_workspace::cancellation_probe(ws, (end - probed) as u64, probed as u64);
}
