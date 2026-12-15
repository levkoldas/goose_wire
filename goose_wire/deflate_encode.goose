namespace goose_wire_deflate;
import std;
import workspace;
import deflate_common;
import deflate_match;

// Huffman construction: sorted leaves and a second monotone queue of
// internal sums. As in libdeflate, retain parent links only for internal
// nodes, then split leaves top-down, splitting the deepest available shorter
// leaf instead if the depth limit would be exceeded. This preserves Kraft
// equality without recursion. Assign longest lengths to lightest symbols.
// https://github.com/ebiggers/libdeflate/blob/master/lib/deflate_compress.c
fn make_lengths(freq: const u32[:], widths: u8[:], limit: i64) {
    var keys: u32[..286] = [];
    for i in freq.len {
        if freq[i] != 0 { keys.push((freq[i] << 9) | i as u32); }
    }
    if keys.len == 0 { widths[0] = 1; return; }
    if keys.len == 1 { widths[keys[0] & 511] = 1; return; }
    sort(keys[..]);
    var nodes: u32[285] = [0; 285];
    var leaf = 0;
    var branch = 0;
    for i in keys.len - 1 {
        var sum: u32 = 0;
        for child in 2 {
            if branch == i || (leaf < keys.len && (keys[leaf] >> 9) <= nodes[branch]) {
                sum += keys[leaf] >> 9; leaf++;
            } else {
                sum += nodes[branch]; nodes[branch] = i as u32; branch++;
            }
        }
        nodes[i] = sum;
    }
    var leaves: i64[16] = [0; 16];
    leaves[1] = 2;
    var node = keys.len - 2;
    nodes[node] = 0;
    while node > 0 {
        node--;
        nodes[node] = nodes[nodes[node]] + 1;
        var depth = min(limit - 1, nodes[node]);
        while leaves[depth] == 0 { depth--; }
        leaves[depth]--; leaves[depth + 1] += 2;
    }
    var i = 0;
    var depth = limit;
    while depth > 0 {
        for j in leaves[depth] { widths[keys[i] & 511] = depth as u8; i++; }
        depth--;
    }
}
fn canonical(widths: const u8[:], codes: u16[:]) {
    var next: u32[16] = [0; 16];
    for n in widths { if n > 0 { next[n]++; } }
    var code: u32 = 0;
    for i in 1..16 {
        let count = next[i]; next[i] = code;
        code = (code + count) << 1;
    }
    for i in widths.len {
        let n = widths[i];
        if n != 0 { codes[i] = reverse_code(next[n], n) as u16; next[n]++; }
    }
}
struct Book {
    widths: u8[320] = [0; 320],
    codes: u16[320] = [0; 320]
}
fn book_init(book: Book&) {
    canonical(book.widths[..288], book.codes[..288]);
    canonical(book.widths[288..], book.codes[288..]);
}
struct Run { code: u8, extra: u8 }
struct Header {
    runs: Run[..316] = [],
    widths: u8[19] = [0; 19],
    codes: u16[19] = [0; 19],
    nl: i64 = 286, nd: i64 = 30, nc: i64 = 19
}
fn encode_runs(widths: const u8[:], h: Header&, freq: u32[:]) -> i64 {
    var i = 0;
    var bits = 0;
    while i < widths.len {
        let value = widths[i];
        var stop = i + 1;
        while stop < widths.len && widths[stop] == value { stop++; }
        var n = stop - i;
        if value != 0 {
            h.runs.push(Run { value, 0 }); freq[value]++; n--;
        }
        while n >= 3 {
            var code = 16;
            var count = min(n, 6);
            if value == 0 {
                if n >= 11 { code = 18; count = min(n, 138); }
                else { code = 17; count = n; }
            }
            let extra = count - (if code == 18 { 11 } else { 3 });
            h.runs.push(Run { code as u8, extra as u8 }); freq[code]++;
            bits += REPEAT_BITS[code - 16];
            n -= count;
        }
        for j in n { h.runs.push(Run { value, 0 }); freq[value]++; }
        i = stop;
    }
    return bits;
}
fn weighted(freq: const u32[:], widths: const u8[:]) -> i64 {
    var bits = 0;
    for i in freq.len { bits += freq[i] as i64 * widths[i]; }
    return bits;
}
fn body_bits(freq: const Frequencies&, b: const Book&) -> i64 {
    return 3 + freq.extra + weighted(freq.lit, b.widths[..286]) + weighted(freq.dist, b.widths[288..318]);
}
fn plan_dynamic(freq: const Frequencies&, h: Header&, b: Book&, ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> i64 {
    if !goose_wire_workspace::work(ws, 316 * 4, at) { return -1; }
    make_lengths(freq.lit, b.widths[..286], 15);
    if !goose_wire_workspace::cancellation_probe(ws, 143, at) { return -1; }
    make_lengths(freq.dist, b.widths[288..318], 15);
    while h.nl > 257 && b.widths[h.nl - 1] == 0 { h.nl--; }
    while h.nd > 1 && b.widths[288 + h.nd - 1] == 0 { h.nd--; }
    var counts: u32[19] = [0; 19];
    // Separate runs cost at most an extra run at the alphabet boundary.
    let lbits = encode_runs(b.widths[..h.nl], h, counts);
    let dbits = encode_runs(b.widths[288..288 + h.nd], h, counts);
    make_lengths(counts, h.widths, 7);
    while h.nc > 4 && h.widths[ORDER[h.nc - 1]] == 0 { h.nc--; }
    if !goose_wire_workspace::cancellation_probe(ws, ((h.nl + h.nd + 1) / 2) as u64, at) { return -1; }
    return body_bits(freq, b) + 14 + 3 * h.nc + weighted(counts, h.widths) + lbits + dbits;
}

// Every block is sized in bits before reserving its output. At most seven
// bits are pending between calls; the final flush is included in that size.
struct Writer { bits: u32 = 0, have: i64 = 0 }
fn put(w: Writer&, out: u8[>..<]&, value: i64, width: i64) {
    w.bits |= (value as u32) << w.have;
    w.have += width;
    while w.have >= 8 { out.push(w.bits as! u8); w.bits >>= 8; w.have -= 8; }
}
fn align(w: Writer&, out: u8[>..<]&) {
    if w.have != 0 { out.push(w.bits as u8); w.bits = 0; w.have = 0; }
}
fn put_header(w: Writer&, out: u8[>..<]&, h: Header&) {
    canonical(h.widths, h.codes);
    put(w, out, h.nl - 257, 5); put(w, out, h.nd - 1, 5); put(w, out, h.nc - 4, 4);
    for i in h.nc { put(w, out, h.widths[ORDER[i]], 3); }
    for r in h.runs {
        put(w, out, h.codes[r.code], h.widths[r.code]);
        if r.code >= 16 { put(w, out, r.extra, REPEAT_BITS[r.code - 16]); }
    }
}
fn put_code(w: Writer&, out: u8[>..<]&, b: const Book&, i: i64) {
    put(w, out, b.codes[i], b.widths[i]);
}
fn put_body(w: Writer&, out: u8[>..<]&, b: const Book&, data: const u8[:], matches: const Match[:],
            ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    var pos = 0;
    var sent: u64 = 0;
    for i in matches.len + 1 {
        let stop = if i == matches.len { data.len } else { matches[i].pos as i64 };
        while pos < stop {
            put_code(w, out, b, data[pos]); pos++; sent++;
            if sent == 256 {
                if !goose_wire_workspace::cancellation_probe(ws, sent, at + pos as u64) { return false; }
                sent = 0;
            }
        }
        if i == matches.len { break; }
        let m = matches[i];
        put_code(w, out, b, 257 + m.lc as i64);
        put(w, out, m.length as i64 - LENGTH_BASE[m.lc], LENGTH_BITS[m.lc]);
        put_code(w, out, b, 288 + m.dc as i64);
        put(w, out, m.distance as i64 - DIST_BASE[m.dc], DIST_BITS[m.dc]);
        pos += m.length; sent++;
        if sent == 256 {
            if !goose_wire_workspace::cancellation_probe(ws, sent, at + pos as u64) { return false; }
            sent = 0;
        }
    }
    put_code(w, out, b, 256);
    return goose_wire_workspace::cancellation_probe(ws, sent + 1, at + pos as u64);
}
fn write_block(w: Writer&, out: u8[>..<]&, data: const u8[:], last: bool, fixed: const Book&,
               freq: const Frequencies&, matches: const Match[:], ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    let final = if last { 1 } else { 0 };
    let stored = ((w.have + 3 + 7) >> 3) + 4 + data.len;
    let fixed_cost = body_bits(freq, fixed);
    var cost = fixed_cost;
    var h = Header {};
    var dynamic = Book {};
    // A dynamic header alone needs at least 29 bits. For tiny blocks skip
    // building three alphabets; stored and fixed are always candidates.
    if data.len >= 48 && cost > 29 {
        let bits = plan_dynamic(freq, h, dynamic, ws, at);
        if bits < 0 { return false; }
        cost = min(bits, cost);
    }
    let bytes = (w.have + cost + 7 * final) >> 3;
    if stored * 8 <= w.have + cost {
        if !admit(ws, out.len, stored, at) { return false; }
        put(w, out, final, 3); align(w, out);
        put(w, out, data.len, 16);
        put(w, out, 65535 - data.len, 16);
        return append_bytes(out, data, ws, at);
    }
    if !admit(ws, out.len, bytes, at) { return false; }
    if cost == fixed_cost {
        put(w, out, 2 + final, 3);
        if !put_body(w, out, fixed, data, matches, ws, at) { return false; }
    } else {
        put(w, out, 4 + final, 3); put_header(w, out, h);
        book_init(dynamic);
        if !goose_wire_workspace::cancellation_probe(ws, 160, at) ||
           !put_body(w, out, dynamic, data, matches, ws, at) { return false; }
    }
    if last { align(w, out); }
    return true;
}
fn write_blocks(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var f = Finder {};
    if !init_finder(f, input.len, ws) { return false; }
    var w = Writer {};
    var fixed = Book {};
    fixed_lengths(fixed.widths); book_init(fixed);
    var matches: Match[>..<] = [];
    var start = 0;
    loop {
        let end = start + min(65535, input.len - start);
        var freq = Frequencies {};
        if !parse_block(input, start, end, f, freq, matches, ws) ||
           !write_block(w, out, input[start..end], end == input.len, fixed, freq, matches, ws, start as u64) { return false; }
        if matches.len != 0 {
            let size = matches.len as u64 * storage_size(matches[0]);
            matches.resize(0, Match { 0, 0, 0, 0, 0 });
            if !goose_wire_workspace::release_scratch(ws, size, start as u64) { return false; }
        }
        start = end;
        if start == input.len { break; }
    }
    return goose_wire_workspace::release_scratch(ws, (f.heads.len * 8 + f.back.len * 2) as u64, 0);
}
