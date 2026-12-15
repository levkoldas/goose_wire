namespace goose_wire_deflate;
import std;
import binary;
import workspace;
import error;
import deflate_common;

// As in https://github.com/ebiggers/libdeflate/blob/master/lib/deflate_decompress.c
// use a word-sized reservoir; unlike speculative decoders never load padding.
// pos counts bytes fetched; consumed() excludes lookahead even at the last
// short EOB, so an outer framing layer can immediately read its trailer.
struct Reader { pos: i64, output_end: i64, bits: u64 = 0, have: i64 = 0 }
fn consumed(r: const Reader&) -> i64 { r.pos - (r.have >> 3) }
fn offset(r: const Reader&) -> u64 { (r.pos - ((r.have + 7) >> 3)) as u64 }
fn truncated(ws: goose_wire_workspace::DecodeWorkspace&, end: i64) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnexpectedEnd, end as u64, "truncated compressed stream");
}
fn invalid(ws: goose_wire_workspace::DecodeWorkspace&, at: u64, why: const u8[:]) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, at, why);
}
fn refill(input: const u8[:], r: Reader&) {
    if input.len - r.pos >= 4 {
        r.bits |= (binary::u32le(input, r.pos) as u64) << r.have;
        r.pos += 4; r.have += 32;
    } else {
        while r.pos < input.len {
            r.bits |= (input[r.pos] as u64) << r.have;
            r.pos++; r.have += 8;
        }
    }
}
fn take(input: const u8[:], r: Reader&, width: i64) -> i64 {
    if r.have < width {
        refill(input, r);
        if r.have < width { return -1; }
    }
    let v = r.bits & (((1 as u64) << width) - 1);
    r.bits >>= width; r.have -= width;
    return v as i64;
}

// A compact first-level table (symbol:12, width:4), with at most 15 bits
// handled by canonical intervals rather than a 32K table per alphabet.
// RFC 1951 §3.2.2, and zlib's completeness rules:
// https://github.com/madler/zlib/blob/develop/inftrees.c
struct Tree {
    fast: u16[512] = [0; 512],
    symbols: u16[288] = [0; 288],
    first: u32[16] = [0; 16],
    count: u32[16] = [0; 16],
    base: u32[16] = [0; 16],
    prefix: i64 = 0,
    mask: u64 = 0,
    longest: i64 = 0
}
enum Alphabet { Literal, Distance, Length }
fn build_tree(t: Tree&, lengths: const u8[:], kind: Alphabet, ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    if !goose_wire_workspace::work(ws, lengths.len as u64 + 16, at) { return false; }
    t.count = [0; 16]; t.longest = 0;
    for width in lengths {
        if width != 0 { t.count[width]++; t.longest = max(t.longest, width); }
    }
    var code: u32 = 0;
    var total: u32 = 0;
    for width in 1..16 {
        t.first[width] = code;
        t.base[width] = total;
        total += t.count[width];
        code += t.count[width];
        if code > ((1 as u32) << width) { return invalid(ws, at, "oversubscribed DEFLATE tree"); }
        code <<= 1;
    }
    if code != 65536 && (kind == Alphabet.Length || t.longest > 1 || (total == 0 && kind != Alphabet.Distance)) {
        return invalid(ws, at, "incomplete DEFLATE tree");
    }
    if !goose_wire_workspace::cancellation_probe(ws, (lengths.len as u64 + 1) / 2, at) { return false; }
    t.prefix = min(t.longest, if kind == Alphabet.Literal { 9 } else { 7 });
    let entries: i64 = 1 << t.prefix;
    t.mask = entries as u64 - 1;
    if !goose_wire_workspace::work(ws, entries as u64, at) { return false; }
    for i in entries { t.fast[i] = 0; }
    var next = t.base;
    for i in lengths.len {
        let width = lengths[i] as i64;
        if width == 0 { continue; }
        let index = next[width]; next[width]++;
        if width <= t.prefix {
            var j = reverse_code(t.first[width] + index - t.base[width], width) as i64;
            while j < entries {
                t.fast[j] = ((i << 4) | width) as u16;
                j += 1 << width;
            }
        } else { t.symbols[index] = i as u16; }
    }
    return goose_wire_workspace::cancellation_probe(ws, (entries as u64 + 3) / 4, at);
}
// Missing bits are zero only for lookup. The selected code's full width
// must be physically present, including on the short-code path.
fn symbol(input: const u8[:], r: Reader&, t: const Tree&) -> i64 {
    if r.have < t.longest { refill(input, r); }
    let hit = t.fast[r.bits & t.mask];
    let width = (hit & 15) as i64;
    if width != 0 {
        if width > r.have { return -1; }
        r.bits >>= width; r.have -= width;
        return hit >> 4;
    }
    let bits = reverse_code(r.bits as! u32, 15);
    for n in t.prefix + 1..t.longest + 1 {
        if n > r.have { return -1; }
        let delta = (bits >> (15 - n)) - t.first[n];
        if delta < t.count[n] {
            r.bits >>= n; r.have -= n;
            return t.symbols[t.base[n] + delta];
        }
    }
    return -2;
}
fn bad_symbol(ws: goose_wire_workspace::DecodeWorkspace&, end: i64, code: i64, at: u64) -> bool {
    if code == -1 { return truncated(ws, end); }
    return invalid(ws, at, "invalid or reserved DEFLATE code");
}
fn dynamic_trees(input: const u8[:], r: Reader&, lit: Tree&, dist: Tree&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let at = offset(r);
    let header = take(input, r, 14);
    if header < 0 { return truncated(ws, input.len); }
    let nl = 257 + (header & 31);
    let nd = 1 + ((header >> 5) & 31);
    let nc = 4 + (header >> 10);
    // HDIST encodes up to 32 entries; codes 30 and 31 may never be used.
    if nl > 286 { return invalid(ws, at, "invalid DEFLATE literal count"); }
    if !goose_wire_workspace::work(ws, (nl + nd + nc) as u64, at) { return false; }
    var pre: u8[19] = [0; 19];
    for i in nc {
        let width = take(input, r, 3);
        if width < 0 { return truncated(ws, input.len); }
        pre[ORDER[i]] = width as u8;
    }
    // Reuse the distance table for the precode. Repeats can span HLIT/HDIST.
    if !build_tree(dist, pre, Alphabet.Length, ws, at) { return false; }
    var lengths: u8[318] = [0; 318];
    var i = 0;
    while i < nl + nd {
        let where = offset(r);
        let code = symbol(input, r, dist);
        if code < 0 { return bad_symbol(ws, input.len, code, where); }
        var count = 1;
        var width = code;
        if code >= 16 {
            if code == 16 && i == 0 { return invalid(ws, where, "DEFLATE repeat without predecessor"); }
            let more = take(input, r, REPEAT_BITS[code - 16]);
            if more < 0 { return truncated(ws, input.len); }
            count = more + (if code == 18 { 11 } else { 3 });
            if count > nl + nd - i { return invalid(ws, where, "DEFLATE repeat overruns alphabet"); }
            width = if code == 16 { lengths[i - 1] } else { 0 };
        }
        for j in count { lengths[i] = width as u8; i++; }
        if !goose_wire_workspace::cancellation_probe(ws, count as u64, where) { return false; }
    }
    if lengths[256] == 0 { return invalid(ws, at, "missing DEFLATE end code"); }
    return build_tree(lit, lengths[..nl], Alphabet.Literal, ws, at) &&
        build_tree(dist, lengths[nl..nl + nd], Alphabet.Distance, ws, at);
}
fn admit_run(r: const Reader&, ws: goose_wire_workspace::DecodeWorkspace&, current: i64, size: i64, at: u64) -> bool {
    if size > r.output_end - current { return invalid(ws, at, "DEFLATE exceeds declared output size"); }
    return admit(ws, current, size, at);
}
fn stored_block(input: const u8[:], r: Reader&, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    r.pos = consumed(r); r.bits = 0; r.have = 0;
    if input.len - r.pos < 4 { return truncated(ws, input.len); }
    let size = binary::u16le(input, r.pos) as i64;
    if size + binary::u16le(input, r.pos + 2) != 65535 {
        return invalid(ws, r.pos as u64, "invalid DEFLATE stored length complement");
    }
    r.pos += 4;
    if input.len - r.pos < size { return truncated(ws, input.len); }
    if !admit_run(r, ws, out.len, size, r.pos as u64) ||
       !append_bytes(out, input[r.pos..r.pos + size], ws, r.pos as u64) { return false; }
    r.pos += size;
    return true;
}
fn coded_block(input: const u8[:], r: Reader&, lit: const Tree&, dist: const Tree&, start: i64, window: i64,
               out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    // Batch literal admissions; never borrow from out across a growing push.
    var literals: u8[..128] = [];
    loop {
        let at = offset(r);
        if !goose_wire_workspace::work(ws, 1, at) { return false; }
        var code = symbol(input, r, lit);
        while code >= 0 && code < 256 {
            literals.push(code as u8);
            if literals.len == 128 { break; }
            code = symbol(input, r, lit);
        }
        if literals.len > 0 {
            if !admit_run(r, ws, out.len, literals.len, at) { return false; }
            out.append(literals);
            if !goose_wire_workspace::cancellation_probe(ws, literals.len as u64, at) { return false; }
            literals.resize(0, 0);
            if code >= 0 && code < 256 { continue; }
        }
        if code == 256 { return goose_wire_workspace::cancellation_probe(ws, 1, at); }
        if code < 0 || code > 285 { return bad_symbol(ws, input.len, code, offset(r)); }
        let extra = take(input, r, LENGTH_BITS[code - 257]);
        if extra < 0 { return truncated(ws, input.len); }
        let length = LENGTH_BASE[code - 257] + extra;
        let where = offset(r);
        let d = symbol(input, r, dist);
        if d < 0 || d > 29 { return bad_symbol(ws, input.len, d, where); }
        let more = take(input, r, DIST_BITS[d]);
        if more < 0 { return truncated(ws, input.len); }
        let distance = DIST_BASE[d] + more;
        if distance > window || distance > out.len - start {
            return invalid(ws, where, "DEFLATE distance outside stream history");
        }
        if !admit_run(r, ws, out.len, length, where) { return false; }
        var left = length;
        while left > 0 {
            let n = min(256, left);
            if distance == 1 {
                let byte = out[out.len - 1]; out.resize(out.len + n, byte);
            } else {
                // Forward expansion is intentional when length > distance.
                for i in n { let byte = out[out.len - distance]; out.push(byte); }
            }
            if !goose_wire_workspace::cancellation_probe(ws, n as u64, where) { return false; }
            left -= n;
        }
    }
}
fn read_blocks(input: const u8[:], pos: i64&, window: i64, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
               output_end: i64) -> bool {
    var r = Reader { pos, output_end };
    var lit = Tree {}; var dist = Tree {};
    var fixed = false;
    let start = out.len;
    loop {
        let at = offset(r);
        if !goose_wire_workspace::work(ws, 1, at) { return false; }
        let header = take(input, r, 3);
        if header < 0 { return truncated(ws, input.len); }
        let kind = header >> 1;
        if kind == 3 { return invalid(ws, at, "reserved DEFLATE block type"); }
        if kind == 0 {
            if !stored_block(input, r, out, ws) { return false; }
        } else {
            if kind == 2 {
                if !dynamic_trees(input, r, lit, dist, ws) { return false; }
                fixed = false;
            } else if !fixed {
                var lengths: u8[320] = [0; 320]; fixed_lengths(lengths);
                if !build_tree(lit, lengths[..288], Alphabet.Literal, ws, at) ||
                   !build_tree(dist, lengths[288..], Alphabet.Distance, ws, at) { return false; }
                fixed = true;
            }
            if !coded_block(input, r, lit, dist, start, window, out, ws) { return false; }
        }
        if !goose_wire_workspace::cancellation_probe(ws, 1, at) { return false; }
        if header & 1 != 0 { pos = consumed(r); return true; }
    }
}
