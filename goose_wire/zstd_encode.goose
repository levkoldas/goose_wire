namespace goose_wire_zstd_encode;
import std;
import binary;
import workspace;
import model;
import zstd_common;
import zstd_codes;

// Single-candidate, multiplicative 4-byte hash match finder. Check the
// candidate bytes before extending, keep history across block boundaries,
// and never chase a collision chain. Related fast-mode design:
// https://github.com/facebook/zstd/blob/dev/lib/compress/zstd_fast.c
let WINDOW: i64 = 1048576;
struct Sequence { ll: u32, ml: u32, value: u32 }
root struct Parser {
    shift: i64,
    index: u32[>..<] = [],
    sequences: Sequence[>..<] = [],
    literals: u8[>..<] = [],
    offsets: goose_wire_zstd_common::History = goose_wire_zstd_common::History {}
}
fn hash(word: u32, shift: i64) -> u32 { (word * 2654435761) >> shift }
fn offset_value(h: goose_wire_zstd_common::History&, d: i64, empty: bool) -> i64 {
    var value = d + 3;
    if !empty && h.first == d { value = 1; }
    else if h.second == d { value = if empty { 1 } else { 2 }; }
    else if h.third == d { value = if empty { 2 } else { 3 }; }
    else if empty && h.first - 1 == d { value = 3; }
    goose_wire_zstd_common::distance(h, value, empty);
    return value;
}
fn parse(c: Parser&, data: const u8[:], start: i64, end: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    // Initialize lazily: tiny and entirely RLE pages need no index.
    if c.index.len == 0 {
        let slots = 1 as i64 << (32 - c.shift);
        if !goose_wire_workspace::reserve_array(ws, slots as u64, 4, start as u64) ||
           !goose_wire_workspace::work(ws, slots as u64, start as u64) { return false; }
        while c.index.len < slots {
            let count = min(256, slots - c.index.len);
            c.index.resize(c.index.len + count, 0);
            if !goose_wire_workspace::cancellation_probe(ws, count as u64, start as u64) { return false; }
        }
    }
    if !goose_wire_workspace::work(ws, (end - start) as u64, start as u64) { return false; }
    var p = start;
    var anchor = p;
    var completed = p;
    while end - p >= 4 {
        let word = binary::u32le(data, p);
        let slot = hash(word, c.shift);
        let d = ((p as! u32) - c.index[slot]) as i64;
        c.index[slot] = p as! u32;
        if d == 0 || d > min(p, WINDOW) || word != binary::u32le(data, p - d) {
            p++;
        } else {
            let ll = p - anchor;
            let begin = p;
            p += 4;
            // Compare whole words only within this block. Keep enough
            // probe headroom for the four-byte prefix and one more word.
            while end - p >= 8 {
                let diff = binary::u64le(data, p) ^ binary::u64le(data, p - d);
                if diff != 0 { p += ctz(diff) >> 3; break; }
                p += 8;
                if p - completed >= 240 {
                    if !goose_wire_workspace::cancellation_probe(ws, (p - completed) as u64, p as u64) { return false; }
                    completed = p;
                }
            }
            while p < end && data[p] == data[p - d] { p++; }
            if !goose_wire_workspace::reserve(ws, storage_size(Sequence { 0, 0, 0 }), begin as u64) { return false; }
            let v = offset_value(c.offsets, d, ll == 0);
            c.sequences.push(Sequence { ll as u32, (p - begin) as u32, v as u32 });
            if ll > 0 && !goose_wire_zstd_common::copy_bytes(data[anchor..begin], c.literals, ws, anchor as u64) { return false; }
            anchor = p;
            if end - p >= 2 {
                let prev = hash(binary::u32le(data, p - 2), c.shift);
                c.index[prev] = (p - 2) as! u32;
            }
        }
        if p - completed >= 240 {
            if !goose_wire_workspace::cancellation_probe(ws, (p - completed) as u64, p as u64) { return false; }
            completed = p;
        }
    }
    if !goose_wire_workspace::cancellation_probe(ws, (end - completed) as u64, end as u64) { return false; }
    return c.sequences.len == 0 || anchor == end || goose_wire_zstd_common::copy_bytes(data[anchor..end], c.literals, ws, anchor as u64);
}
fn ll_code(n: i64) -> i64 {
    if n < 16 { return n; }
    if n < 24 { return 16 + ((n - 16) >> 1); }
    if n < 32 { return 20 + ((n - 24) >> 2); }
    if n < 48 { return 22 + ((n - 32) >> 3); }
    if n < 64 { return 24; }
    return 19 + 63 - clz(n as u64);
}
fn ml_code(n: i64) -> i64 {
    let x = n - 3;
    if x < 32 { return x; }
    if x < 64 { return 16 + ll_code(x - 16); }
    if x < 96 { return 40 + ((x - 64) >> 4); }
    if x < 128 { return 42; }
    return 36 + 63 - clz(x as u64);
}
// https://github.com/facebook/zstd/blob/dev/doc/zstd_compression_format.md#decoding-sequences
// Encode sequences backwards. Transition fields are OF, ML, LL; the final
// state fields are ML, OF, LL. No transition follows the last sequence.
fn sequences(seq: const Sequence[:], b: goose_wire_zstd_codes::Writer&, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    let n = seq.len;
    if n < 128 { goose_wire_zstd_codes::put(b, out, n, 8); }
    else if n < 0x7F00 {
        goose_wire_zstd_codes::put(b, out, 128 + (n >> 8), 8);
        goose_wire_zstd_codes::put(b, out, n, 8);
    } else {
        goose_wire_zstd_codes::put(b, out, 255, 8);
        goose_wire_zstd_codes::put(b, out, n - 0x7F00, 16);
    }
    if n == 0 || out.len == b.end { return true; }
    let table_bytes = 3 * storage_size(goose_wire_zstd_codes::Table {}) + (36 + 53 + 21) * 8;
    if !goose_wire_workspace::reserve(ws, table_bytes, at) { return false; }
    if !goose_wire_workspace::work(ws, n as u64 * 2, at) { return false; }
    var ll_hist: i64[36] = [0; 36];
    var ml_hist: i64[53] = [0; 53];
    var of_hist: i64[21] = [0; 21];
    for i in n {
        ll_hist[ll_code(seq[i].ll)]++;
        ml_hist[ml_code(seq[i].ml)]++;
        of_hist[63 - clz(seq[i].value)]++;
        if (i & 255) == 255 && !goose_wire_workspace::cancellation_probe(ws, 256, at) { return false; }
    }
    if !goose_wire_workspace::cancellation_probe(ws, (n & 255) as u64, at) { return false; }
    var ll = goose_wire_zstd_codes::Table {};
    var ml = goose_wire_zstd_codes::Table {};
    var of = goose_wire_zstd_codes::Table {};
    let mode = out.len;
    out.push(0);
    let l = goose_wire_zstd_codes::choose(ll, ll_hist, n, goose_wire_zstd_common::LL_NORM, 6, b, out, ws, at);
    if l < 0 { return false; }
    let o = goose_wire_zstd_codes::choose(of, of_hist, n, goose_wire_zstd_common::OF_NORM, 5, b, out, ws, at);
    if o < 0 { return false; }
    let m = goose_wire_zstd_codes::choose(ml, ml_hist, n, goose_wire_zstd_common::ML_NORM, 6, b, out, ws, at);
    if m < 0 { return false; }
    out[mode] = ((l << 6) | (o << 4) | (m << 2)) as u8;
    var ls: i64 = -1;
    var ms: i64 = -1;
    var os: i64 = -1;
    var i = n;
    while i > 0 {
        i--; let s = seq[i];
        let lc = ll_code(s.ll);
        let mc = ml_code(s.ml);
        let oc = 63 - clz(s.value);
        goose_wire_zstd_codes::encode(of, os, oc, b, out);
        goose_wire_zstd_codes::encode(ml, ms, mc, b, out);
        goose_wire_zstd_codes::encode(ll, ls, lc, b, out);
        goose_wire_zstd_codes::put(b, out, s.ll - goose_wire_zstd_common::LL_BASE[lc], goose_wire_zstd_common::LL_BITS[lc]);
        goose_wire_zstd_codes::put(b, out, s.ml - goose_wire_zstd_common::ML_BASE[mc], goose_wire_zstd_common::ML_BITS[mc]);
        goose_wire_zstd_codes::put(b, out, s.value, oc);
        if ((n - i) & 255) == 0 && !goose_wire_workspace::cancellation_probe(ws, 256, at) { return false; }
    }
    goose_wire_zstd_codes::put(b, out, ms, ml.log);
    goose_wire_zstd_codes::put(b, out, os, of.log);
    goose_wire_zstd_codes::put(b, out, ls, ll.log);
    goose_wire_zstd_codes::flush(b, out, true);
    return goose_wire_workspace::release_scratch(ws, table_bytes, at) &&
        goose_wire_workspace::cancellation_probe(ws, (n & 255) as u64, at);
}
fn write_block(c: Parser&, data: const u8[:], start: i64, end: i64, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let at = start as u64;
    let n = end - start;
    let last = if end == data.len { 1 } else { 0 };
    let header = out.len;
    if !goose_wire_zstd_common::admit(ws, header, 3, at) { return false; }
    out.resize(header + 3, 0);
    var run = n >= 2 && data[start] == data[start + 1] && data[start] == data[end - 1];
    if run {
        if !goose_wire_workspace::work(ws, n as u64, at) { return false; }
        var p = start;
        while p < end && data[p] == data[start] {
            p++;
            if ((p - start) & 255) == 0 && !goose_wire_workspace::cancellation_probe(ws, 256, p as u64) { return false; }
        }
        if !goose_wire_workspace::cancellation_probe(ws, ((p - start) & 255) as u64, at) { return false; }
        run = p == end;
    }
    if run {
        if !goose_wire_zstd_common::admit(ws, out.len, 1, at) { return false; }
        out.push(data[start]);
        goose_wire_zstd_codes::patch(out, header, (n << 3) | 2 | last, 3);
        return goose_wire_workspace::cancellation_probe(ws, 4, at);
    }
    let body = out.len;
    if !goose_wire_zstd_common::admit(ws, body, n, at) { return false; }
    if n >= 12 {
        let prior = c.offsets;
        if !parse(c, data, start, end, ws) { return false; }
        var b = goose_wire_zstd_codes::Writer { end: body + n };
        if c.sequences.len == 0 {
            if !goose_wire_zstd_codes::literals(data[start..end], b, out, ws, at) { return false; }
        } else if !goose_wire_zstd_codes::literals(c.literals, b, out, ws, at) { return false; }
        if out.len > body && out.len < b.end && !sequences(c.sequences, b, out, ws, at) { return false; }
        if !goose_wire_workspace::release_component_scratch(ws, goose_wire_model::MemoryComponent.ByteSpool, c.literals.len as u64, at) ||
           !goose_wire_workspace::release_scratch(ws, c.sequences.len as u64 * storage_size(Sequence { 0, 0, 0 }), at) { return false; }
        c.literals.resize(0, 0); c.sequences.resize(0, Sequence { 0, 0, 0 });
        if out.len > body && out.len < b.end {
            goose_wire_zstd_codes::patch(out, header, ((out.len - body) << 3) | 4 | last, 3);
            return goose_wire_workspace::release_component_scratch(ws, goose_wire_model::MemoryComponent.ByteSpool, (b.end - out.len) as u64, at) &&
                goose_wire_workspace::cancellation_probe(ws, 3, at);
        }
        c.offsets = prior; out.resize(body, 0);
    }
    goose_wire_zstd_codes::patch(out, header, (n << 3) | last, 3);
    var p = start;
    while p < end {
        let size = min(256, end - p);
        out.append(data[p..p + size]); p += size;
        if !goose_wire_workspace::cancellation_probe(ws, size as u64, p as u64) { return false; }
    }
    return goose_wire_workspace::cancellation_probe(ws, 3, at);
}
fn frame(data: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let n = data.len;
    let flag = if n < 256 { 0 } else if n < 65792 { 1 } else if n <= 0xFFFFFFFF { 2 } else { 3 };
    let single = n <= WINDOW;
    let width = 1 as i64 << flag;
    let size = width + (if single { 5 } else { 6 });
    if !goose_wire_zstd_common::admit(ws, out.len, size, 0) { return false; }
    for i in 4 { out.push((goose_wire_zstd_common::MAGIC >> (i * 8)) as! u8); }
    out.push(((flag << 6) | (if single { 36 } else { 4 })) as u8);
    if !single { out.push(80); }
    let stored = if flag == 1 { n - 256 } else { n };
    for i in width { out.push((stored >> (8 * i)) as! u8); }
    if !goose_wire_workspace::cancellation_probe(ws, size as u64, 0) { return false; }
    let log = min(16, 64 - clz(max(n, 1) as u64));
    var c = Parser { shift: 32 - log };
    var start: i64 = 0;
    while true {
        let end = start + min(goose_wire_zstd_common::BLOCK, n - start);
        if !write_block(c, data, start, end, out, ws) { return false; }
        if end == n { break; }
        start = end;
    }
    if !goose_wire_workspace::release_scratch(ws, c.index.len as u64 * 4, n as u64) { return false; }
    let sum, ok = goose_wire_zstd_common::checksum(data, ws, n as u64);
    if !ok || !goose_wire_zstd_common::admit(ws, out.len, 4, n as u64) { return false; }
    for i in 4 { out.push((sum >> (i * 8)) as! u8); }
    return goose_wire_workspace::cancellation_probe(ws, 4, n as u64);
}
