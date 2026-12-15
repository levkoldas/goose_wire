namespace goose_wire_zstd_entropy;
import std;
import binary;
import workspace;
import error;
import zstd_common;

// https://github.com/facebook/zstd/blob/dev/doc/zstd_compression_format.md#entropy-encoding
// A reverse cursor is relative to a single bounded stream. It never fetches
// guard bytes from the next stream or trusts padding to make a read safe.
fn bit_length(data: const u8[:]) -> i64 {
    if data.len == 0 || data[data.len - 1] == 0 { return -1; }
    return data.len * 8 - 1 - (clz(data[data.len - 1]) - 56);
}
fn field(data: const u8[:], pos: i64, width: i64) -> i64 {
    let i = pos >> 3;
    let shift = pos & 7;
    var x = data[i] as i64;
    if width + shift > 8 { x |= data[i + 1] as i64 << 8; }
    if width + shift > 16 { x |= data[i + 2] as i64 << 16; }
    if width + shift > 24 { x |= data[i + 3] as i64 << 24; }
    if width + shift > 32 { x |= data[i + 4] as i64 << 32; }
    return (x >> shift) & ((1 as i64 << width) - 1);
}
fn take(data: const u8[:], left: i64&, width: i64) -> i64 {
    if left < width { left = -1; return 0; }
    if width == 0 { return 0; }
    left -= width;
    return field(data, left, width);
}

struct Fse {
    log: i64 = -1,
    symbol: u8[512] = [0; 512],
    width: u8[512] = [0; 512],
    base: u16[512] = [0; 512]
}
fn build(t: Fse&, norm: const i16[:], log: i64, ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    t.log = log;
    let size = 1 as i64 << log;
    if !goose_wire_zstd_common::spread(norm, t.symbol[..size], ws, at) ||
       !goose_wire_workspace::work(ws, size as u64, at) { return false; }
    var next: i64[53] = [0; 53];
    for i in norm.len { next[i] = max(norm[i] as i64, 1); }
    for i in size {
        let s = t.symbol[i];
        let n = next[s]; next[s]++;
        let width = log - (63 - clz(n as u64));
        t.width[i] = width as u8;
        t.base[i] = ((n << width) - size) as u16;
        if (i & 255) == 255 && !goose_wire_workspace::cancellation_probe(ws, 256, at) { return false; }
    }
    return goose_wire_workspace::cancellation_probe(ws, (size & 255) as u64, at);
}
fn advance(t: const Fse&, state: i64, data: const u8[:], left: i64&) -> i64 {
    return t.base[state] + take(data, left, t.width[state]);
}

// Truncated binary: values below cut use one fewer bit. Each explicit
// probability consumes at least one bit and zero runs cannot cross maxSym.
fn distribution(data: const u8[:], max_log: i64, norm: i16[:]) -> i64, i64 {
    if data.len == 0 { return 0, 0; }
    let log = 5 + (data[0] & 15) as i64;
    if log > max_log { return 0, 0; }
    var left = 1 as i64 << log;
    var pos: i64 = 4;
    var sym: i64 = 0;
    var used: i64 = 0;
    while left > 0 {
        if sym >= norm.len { return 0, 0; }
        let low = 63 - clz((left + 1) as u64);
        let cut = (2 as i64 << low) - left - 2;
        if data.len * 8 - pos < low { return 0, 0; }
        var value = field(data, pos, low); pos += low;
        if value >= cut {
            if pos >= data.len * 8 { return 0, 0; }
            if field(data, pos, 1) != 0 { value += (1 as i64 << low) - cut; }
            pos++;
        }
        let n = value - 1;
        norm[sym] = n as i16; sym++;
        if n == 0 {
            while true {
                if data.len * 8 - pos < 2 { return 0, 0; }
                let run = field(data, pos, 2); pos += 2;
                sym += run;
                if sym >= norm.len { return 0, 0; }
                if run != 3 { break; }
            }
        } else {
            used++; left -= max(1, n);
        }
    }
    if used < 2 { return 0, 0; }
    return log, (pos + 7) >> 3;
}
fn custom(t: Fse&, data: const u8[:], p: i64&, max_log: i64, count: i64,
          ws: goose_wire_workspace::DecodeWorkspace&, origin: u64) -> bool {
    let at = origin + p as u64;
    if !goose_wire_workspace::work(ws, count as u64, at) { return false; }
    var norm: i16[53] = [0; 53];
    let log, n = distribution(data[p..], max_log, norm[..count]);
    if n == 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, at, "invalid Zstd FSE distribution"); }
    p += n;
    return build(t, norm[..count], log, ws, at);
}
fn table(t: Fse&, data: const u8[:], p: i64&, mode: i64, defaults: const i16[:], log: i64,
         ws: goose_wire_workspace::DecodeWorkspace&, origin: u64) -> bool {
    let at = origin + p as u64;
    let count = if log == 5 { 32 } else { defaults.len };
    if mode == 0 { return build(t, defaults, log, ws, at); }
    if mode == 1 {
        if p >= data.len || data[p] >= count {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, at, "invalid Zstd RLE symbol");
        }
        t.log = 0; t.symbol[0] = data[p]; t.width[0] = 0; t.base[0] = 0; p++;
        return true;
    }
    if mode == 2 { return custom(t, data, p, log + 3, count, ws, origin); }
    return t.log >= 0 || goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, at, "Zstd repeat table has no predecessor");
}

struct Huffman {
    depth: i64 = 0,
    symbol: u8[2048] = [0; 2048],
    width: u8[2048] = [0; 2048]
}
fn weights(data: const u8[:], list: u8[:], ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> i64 {
    var t = Fse {};
    var p: i64 = 0;
    if !custom(t, data, p, 6, 12, ws, at) { return 0; }
    let bits = data[p..];
    var left = bit_length(bits);
    var first = take(bits, left, t.log);
    var second = take(bits, left, t.log);
    if left < 0 { return 0; }
    var n: i64 = 0;
    // The initial states are mandatory. The first transition past bit zero
    // terminates the stream; both final states each contribute one symbol.
    while n < 254 {
        list[n] = t.symbol[first]; n++;
        if left < t.width[first] { list[n] = t.symbol[second]; return n + 1; }
        let next = advance(t, first, bits, left);
        first = second; second = next;
    }
    return 0;
}
fn tree(h: Huffman&, data: const u8[:], size: i64&, ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    if !goose_wire_workspace::work(ws, 256, at) { return false; }
    var list: u8[256] = [0; 256];
    let header = data[0] as i64;
    var count = header - 127;
    size = 1 + (if header < 128 { header } else { (count + 1) / 2 });
    if size > data.len { return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnexpectedEnd, at, "truncated Zstd Huffman tree"); }
    if header < 128 {
        let bytes = storage_size(Fse {});
        if !goose_wire_workspace::reserve(ws, bytes, at) { return false; }
        count = weights(data[1..size], list, ws, at + 1);
        if !goose_wire_workspace::release_scratch(ws, bytes, at) ||
           !goose_wire_workspace::cancellation_probe(ws, count as u64, at) { return false; }
    }
    else {
        for i in count { list[i] = (data[1 + i / 2] >> (4 - (i & 1) * 4)) & 15; }
    }
    var total: i64 = 0;
    var rank: i64[12] = [0; 12];
    for i in count {
        let w = list[i] as i64;
        if w > 11 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, at, "invalid Zstd Huffman weight"); }
        if w > 0 { total += 1 as i64 << (w - 1); rank[w]++; }
    }
    if total == 0 || total >= 2048 || rank[1] == 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, at, "invalid Zstd Huffman depth");
    }
    h.depth = 64 - clz(total as u64);
    let entries = 1 as i64 << h.depth;
    let rest = entries - total;
    if (rest & (rest - 1)) != 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, at, "incomplete Zstd Huffman tree"); }
    let last = 64 - clz(rest as u64);
    list[count] = last as u8; rank[last]++;
    if !goose_wire_workspace::cancellation_probe(ws, 256, at) ||
       !goose_wire_workspace::work(ws, entries as u64, at) { return false; }
    // Each prefix owns a contiguous range in an 11-bit (at most) lookup.
    var next: i64 = 0;
    for i in h.depth {
        let n = rank[i + 1]; rank[i + 1] = next; next += n << i;
    }
    var pending: u64 = 0;
    for s in count + 1 {
        let w = list[s] as i64;
        if w == 0 { continue; }
        let n = 1 as i64 << (w - 1);
        for j in n {
            let k = rank[w] + j;
            h.symbol[k] = s as u8; h.width[k] = (h.depth + 1 - w) as u8;
            pending++;
            if pending == 256 {
                if !goose_wire_workspace::cancellation_probe(ws, pending, at) { return false; }
                pending = 0;
            }
        }
        rank[w] += n;
    }
    return goose_wire_workspace::cancellation_probe(ws, pending, at);
}
fn stream(h: const Huffman&, data: const u8[:], n: i64, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    var left = bit_length(data);
    for i in n {
        if left <= 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, at, "truncated Zstd literal stream"); }
        let width = min(h.depth, left);
        let idx = field(data, left - width, width) << (h.depth - width);
        left -= h.width[idx];
        out.push(h.symbol[idx]);
        if (i & 255) == 255 && !goose_wire_workspace::cancellation_probe(ws, 256, at) { return false; }
    }
    if left != 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, at, "invalid Zstd literal stream length"); }
    return goose_wire_workspace::cancellation_probe(ws, (n & 255) as u64, at);
}
fn literals(h: Huffman&, data: const u8[:], fresh: bool, four: bool, n: i64,
            out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    var p: i64 = 0;
    if fresh && !tree(h, data, p, ws, at) { return false; }
    if h.depth == 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, at, "missing Zstd Huffman table"); }
    if !four { return stream(h, data[p..], n, out, ws, at + p as u64); }
    if n < 6 || data.len - p < 10 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, at, "short Zstd four-stream section"); }
    let jump = p; p += 6;
    let part = (n + 3) / 4;
    for j in 3 {
        let size = binary::u16le(data, jump + 2 * j) as i64;
        if size == 0 || size >= data.len - p { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, at + jump as u64, "bad Zstd jump table"); }
        if !stream(h, data[p..p + size], part, out, ws, at + p as u64) { return false; }
        p += size;
    }
    return stream(h, data[p..], n - 3 * part, out, ws, at + p as u64);
}
