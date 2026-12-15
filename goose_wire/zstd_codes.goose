namespace goose_wire_zstd_codes;
import std;
import workspace;
import zstd_common;

// Forward bit writer for reverse-decoded streams. The block owner has
// reserved through end. Reaching end makes the raw block at least as good.
struct Writer { end: i64, bits: u64 = 0, used: i64 = 0 }
fn put(b: Writer&, out: u8[>..<]&, value: i64, width: i64) {
    b.bits |= ((value as u64) & ((1 as u64 << width) - 1)) << b.used;
    b.used += width;
    while b.used >= 8 {
        if out.len < b.end { out.push(b.bits as! u8); }
        b.bits >>= 8; b.used -= 8;
    }
}
fn flush(b: Writer&, out: u8[>..<]&, marker: bool) {
    if marker { put(b, out, 1, 1); }
    if b.used > 0 && out.len < b.end { out.push(b.bits as u8); }
    b.bits = 0; b.used = 0;
}
fn patch(out: u8[>..<]&, p: i64, word: i64, n: i64) {
    for i in n { out[p + i] = (word >> (i * 8)) as! u8; }
}

// Invert the state permutation using a single sorted row list and the
// start/frequency of each symbol, not a symbol x state product table.
// https://github.com/Cyan4973/FiniteStateEntropy/blob/dev/lib/fse.h
struct Table {
    log: i64 = 0,
    rows: u16[256] = [0; 256],
    first: u16[53] = [0; 53],
    freq: u16[53] = [0; 53]
}
fn prepare(t: Table&, norm: const i16[:], log: i64, ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    t.log = log;
    let size = 1 as i64 << log;
    var symbols: u8[256] = [0; 256];
    if !goose_wire_zstd_common::spread(norm, symbols[..size], ws, at) ||
       !goose_wire_workspace::work(ws, size as u64, at) { return false; }
    var pos: u16 = 0;
    for i in norm.len {
        t.first[i] = pos;
        t.freq[i] = if norm[i] < 0 { 1 } else { norm[i] as u16 };
        pos += t.freq[i];
    }
    var next = t.first;
    for i in size {
        let s = symbols[i];
        t.rows[next[s]] = i as u16; next[s]++;
    }
    return goose_wire_workspace::cancellation_probe(ws, size as u64, at);
}
fn encode(t: const Table&, state: i64&, s: i64, b: Writer&, out: u8[>..<]&) {
    if t.log == 0 { state = 0; return; }
    let start = t.first[s] as i64;
    if state < 0 { state = t.rows[start]; return; }
    let freq = t.freq[s] as i64;
    let target = (1 as i64 << t.log) + state;
    var width = t.log - (63 - clz(freq as u64));
    if (target >> width) < freq { width--; }
    put(b, out, state, width);
    state = t.rows[start + (target >> width) - freq];
}
// Reserve one state for each represented symbol, then apportion the rest
// by rounded cumulative counts. Encode the normalized distribution using
// the forward truncated-binary code in RFC 8878 §4.1.1.
fn custom(t: Table&, hist: const i64[:], total: i64, distinct: i64, log: i64,
          b: Writer&, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    var norm: i16[53] = [0; 53];
    let size = 1 as i64 << log;
    var sum: i64 = 0;
    var target: i64 = 0;
    for i in hist.len {
        if hist[i] == 0 { continue; }
        sum += hist[i];
        let cumulative = (sum * (size - distinct) + total / 2) / total;
        norm[i] = (1 + cumulative - target) as i16;
        target = cumulative;
    }
    put(b, out, log - 5, 4);
    var left = size;
    var i: i64 = 0;
    while left > 0 {
        let low = 63 - clz((left + 1) as u64);
        let cut = (2 as i64 << low) - left - 2;
        let n = norm[i] as i64; i++;
        let v = n + 1;
        if v < cut { put(b, out, v, low); }
        else if v < (1 as i64 << low) { put(b, out, v, low + 1); }
        else { put(b, out, v + cut, low + 1); }
        left -= n;
        if n == 0 {
            var run: i64 = 0;
            while norm[i] == 0 { run++; i++; }
            while run >= 3 { put(b, out, 3, 2); run -= 3; }
            put(b, out, run, 2);
        }
    }
    flush(b, out, false);
    return prepare(t, norm[..hist.len], log, ws, at);
}
fn choose(t: Table&, hist: const i64[:], total: i64, defaults: const i16[:], log: i64,
          b: Writer&, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> i64 {
    var distinct: i64 = 0;
    var symbol: i64 = 0;
    for i in hist.len { if hist[i] != 0 { distinct++; symbol = i; } }
    if distinct == 1 && total >= 3 {
        t.log = 0; put(b, out, symbol, 8); return 1;
    }
    if total >= 96 {
        if !custom(t, hist, total, distinct, min(8, 63 - clz(total as u64)), b, out, ws, at) { return -1; }
        return 2;
    }
    if !prepare(t, defaults, log, ws, at) { return -1; }
    return 0;
}

// Canonical Huffman construction: sorting the leaves once lets two FIFO
// queues replace repeated heap updates. Rescale monotonically if necessary
// to enforce Zstd's 11-bit maximum; eventually all leaves have weight one.
// https://github.com/facebook/zstd/blob/dev/doc/zstd_compression_format.md#huffman-coding
struct Prefix { width: u8[256] = [0; 256], code: u16[256] = [0; 256] }
fn lengths(h: Prefix&, hist: const i64[:], ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> i64 {
    var leaf: u32[..256] = [];
    for i in hist.len { if hist[i] != 0 { leaf.push(((hist[i] << 8) | i) as u32); } }
    let n = leaf.len;
    if !goose_wire_workspace::work(ws, n as u64, at) { return 0; }
    sort(leaf[..]);
    if !goose_wire_workspace::cancellation_probe(ws, n as u64, at) { return 0; }
    var freq: u32[511] = [0; 511];
    var parent: u16[511] = [0; 511];
    var depth: u8[511] = [0; 511];
    var scale: i64 = 0;
    var longest: i64 = 12;
    while longest > 11 {
        if !goose_wire_workspace::work(ws, n as u64 * 4, at) { return 0; }
        for i in n { freq[i] = 1 + (((leaf[i] >> 8) - 1) >> scale); }
        if !goose_wire_workspace::cancellation_probe(ws, n as u64, at) { return 0; }
        var a: i64 = 0;
        var b = n;
        for i in n - 1 {
            let dest = n + i; freq[dest] = 0;
            for j in 2 {
                var pick = b;
                if a < n && (b == dest || freq[a] <= freq[b]) { pick = a; a++; }
                else { b++; }
                parent[pick] = dest as u16; freq[dest] += freq[pick];
            }
        }
        if !goose_wire_workspace::cancellation_probe(ws, n as u64, at) { return 0; }
        var i = 2 * n - 2;
        while i > n { i--; depth[i] = depth[parent[i]] + 1; }
        if !goose_wire_workspace::cancellation_probe(ws, n as u64, at) { return 0; }
        longest = 0;
        for k in n {
            let width = depth[parent[k]] + 1;
            h.width[leaf[k] & 255] = width;
            longest = max(longest, width);
        }
        if !goose_wire_workspace::cancellation_probe(ws, n as u64, at) { return 0; }
        scale++;
    }
    return longest;
}
fn write_tree(h: Prefix&, longest: i64, last: i64, b: Writer&, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    if !goose_wire_workspace::work(ws, (last + 1) as u64 * 3, at) { return false; }
    var weights: u8[256] = [0; 256];
    var hist: i64[12] = [0; 12];
    var next: i64[12] = [0; 12];
    var distinct: i64 = 0;
    for i in last + 1 {
        let width = h.width[i] as i64;
        if width != 0 { weights[i] = (longest + 1 - width) as u8; next[width]++; }
        if i < last {
            if hist[weights[i]] == 0 { distinct++; }
            hist[weights[i]]++;
        }
    }
    if !goose_wire_workspace::cancellation_probe(ws, (last + 1) as u64, at) { return false; }
    var code: i64 = 0;
    for j in longest {
        let i = longest - j;
        let count = next[i]; next[i] = code; code = (code + count) >> 1;
    }
    for i in last + 1 {
        let width = h.width[i]; h.code[i] = next[width] as u16; next[width]++;
    }
    if !goose_wire_workspace::cancellation_probe(ws, (last + 1) as u64, at) { return false; }
    let start = out.len;
    if distinct > 1 && last >= 10 {
        put(b, out, 0, 8);
        var t = Table {};
        if !custom(t, hist, last, distinct, 5, b, out, ws, at) { return false; }
        var states: i64[2] = [-1,-1];
        var i = last;
        while i > 0 { i--; encode(t, states[i & 1], weights[i], b, out); }
        if !goose_wire_workspace::cancellation_probe(ws, last as u64, at) { return false; }
        put(b, out, states[1], t.log); put(b, out, states[0], t.log); flush(b, out, true);
        if out.len == b.end { return true; }
        let n = out.len - start - 1;
        if n <= 127 && (last > 128 || n < (last + 1) / 2) { out[start] = n as u8; return true; }
        out.resize(start, 0);
    }
    if last > 128 { return true; }
    put(b, out, last + 127, 8);
    for i in (last + 1) / 2 { put(b, out, ((weights[2 * i] as i64) << 4) | weights[2 * i + 1], 8); }
    return true;
}
fn huffman(data: const u8[:], hist: const i64[:], last: i64, b: Writer&, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    var h = Prefix {};
    let longest = lengths(h, hist, ws, at);
    if longest == 0 { return false; }
    let n = data.len;
    let start = out.len;
    let tag = if n < 1024 { 0 } else if n < 16384 { 2 } else { 3 };
    let width = if tag == 0 { 3 } else { tag + 2 };
    out.resize(start + width, 0);
    if !write_tree(h, longest, last, b, out, ws, at) { return false; }
    let jump = out.len;
    let streams = if tag == 0 { 1 } else { 4 };
    let chunk = (n + streams - 1) / streams;
    if jump == start + width || b.end - jump < 10 { out.resize(start, 0); return true; }
    if streams == 4 { out.resize(jump + 6, 0); }
    if !goose_wire_workspace::work(ws, n as u64, at) { return false; }
    for i in streams {
        let base = out.len;
        var p = min(n, (i + 1) * chunk);
        let low = i * chunk;
        while p > low {
            let count = min(256, p - low);
            for j in count {
                p--; let s = data[p];
                put(b, out, h.code[s], h.width[s]);
            }
            if !goose_wire_workspace::cancellation_probe(ws, count as u64, at) { return false; }
        }
        flush(b, out, true);
        if i + 1 < streams { patch(out, jump + 2 * i, out.len - base, 2); }
    }
    if out.len - start >= n { out.resize(start, 0); return true; }
    let size = out.len - start - width;
    patch(out, start, 2 | (tag << 2) | (n << 4) | (size << (width * 4 + 2)), width);
    return true;
}
fn literals(data: const u8[:], b: Writer&, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    let n = data.len;
    var rle = false;
    if n >= 16 {
        if !goose_wire_workspace::work(ws, n as u64, at) { return false; }
        var hist: i64[256] = [0; 256];
        var last: i64 = 0;
        var high: i64 = 0;
        for i in n {
            let s = data[i]; hist[s]++;
            last = max(last, s); high = max(high, hist[s]);
            if (i & 255) == 255 && !goose_wire_workspace::cancellation_probe(ws, 256, at) { return false; }
        }
        if !goose_wire_workspace::cancellation_probe(ws, (n & 255) as u64, at) { return false; }
        rle = high == n;
        if !rle && n >= 64 && high * 128 > n {
            // The two-queue builder's peak consists of the prefix book,
            // the sorted leaf queue and one frequency/parent/depth per node.
            let bytes = storage_size(Prefix {}) + 256 * 4 + 511 * (4 + 2 + 1);
            if !goose_wire_workspace::reserve(ws, bytes, at) { return false; }
            let start = out.len;
            if !huffman(data, hist, last, b, out, ws, at) { return false; }
            if !goose_wire_workspace::release_scratch(ws, bytes, at) { return false; }
            if out.len > start { return true; }
        }
    }
    // A raw literal-only block cannot beat its raw frame-block form.
    // Leave it to the caller rather than appending the same bytes twice.
    if !rle && n == b.end - out.len { return true; }
    let kind = if rle { 1 } else { 0 };
    if n < 32 { put(b, out, (n << 3) | kind, 8); }
    else if n < 4096 { put(b, out, (n << 4) | 4 | kind, 16); }
    else { put(b, out, (n << 4) | 12 | kind, 24); }
    if rle { put(b, out, data[0], 8); return true; }
    var p: i64 = 0;
    while p < n && out.len < b.end {
        let size = min(min(256, n - p), b.end - out.len);
        out.append(data[p..p + size]); p += size;
        if !goose_wire_workspace::cancellation_probe(ws, size as u64, at) { return false; }
    }
    return true;
}
