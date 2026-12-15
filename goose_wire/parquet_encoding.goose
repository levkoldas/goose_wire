// https://github.com/apache/parquet-format/blob/master/Encodings.md
// Lemire & Boytsov, https://arxiv.org/abs/1209.2137 (binary-packed frames).
// The hybrid and delta codecs share a little-endian bit reservoir. Widths
// 0 and 64 are explicit cases: a shift by the word size is never needed.
namespace goose_wire_parquet;
namespace w = goose_wire_workspace;
namespace t = goose_wire_thrift;
namespace c = goose_wire_columnar;
import std;
import binary;
import workspace;
import thrift_protocol;
import columnar;
import parquet_metadata;

fn bit_width(n: u64) -> i64 { if n == 0 { 0 } else { 64 - clz(n) } }
fn low_mask(width: i64) -> u64 { if width == 64 { 0xFFFFFFFFFFFFFFFF } else { (1 as u64 << width) - 1 } }
fn scratch(out: u8[>..<]&, n: i64, ws: w::DecodeWorkspace&) -> bool {
    return w::admit_extent(ws, out.len as u64, n as u64, 0x7FFFFFFF, 0, "Parquet page size limit") &&
           w::work(ws, n as u64, 0) && w::reserve(ws, n as u64, 0);
}
fn append(out: u8[>..<]&, bytes: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    if !scratch(out, bytes.len, ws) { return false; }
    var i = 0;
    while i < bytes.len {
        let n = min(256, bytes.len - i);
        out.append(bytes[i..i + n]);
        if !w::cancellation_probe(ws, n as u64, i as u64) { return false; }
        i += n;
    }
    return true;
}
fn little(out: u8[>..<]&, x: u64, n: i64, ws: w::DecodeWorkspace&) -> bool {
    if !scratch(out, n, ws) { return false; }
    for i in n { out.push((x >> (i * 8)) as! u8); }
    return true;
}
fn set32(out: u8[:], at: i64, x: i64) {
    for i in 4 { out[at + i] = (x >> (8 * i)) as! u8; }
}
fn put_varint(out: u8[>..<]&, value: u64, ws: w::DecodeWorkspace&) -> bool {
    var x = value;
    var tmp: u8[..10] = [];
    while x >= 128 { tmp.push((x as! u8) | 128); x >>= 7; }
    tmp.push(x as u8);
    return append(out, tmp, ws);
}
fn zigzag(x: i64) -> u64 {
    let raw = (x as! u64) << 1;
    return if x < 0 { raw ^ 0xFFFFFFFFFFFFFFFF } else { raw };
}
// The caller validates the entire block length once, not on every value.
fn unpack(data: const u8[:], index: i64, width: i64) -> u64 {
    if width == 0 { return 0; }
    let bit = index * width;
    let start = bit >> 3;
    let shift = bit & 7;
    if data.len - start >= 8 {
        var word = binary::u64le(data, start) >> shift;
        if width + shift > 64 { word |= (data[start + 8] as u64) << (64 - shift); }
        return word & low_mask(width);
    }
    var word: u64 = 0;
    for i in ((shift + width + 7) >> 3) { word |= (data[start + i] as u64) << (i * 8); }
    return (word >> shift) & low_mask(width);
}
fn pack<T>(out: u8[>..<]&, values: const T[:], width: i64, count: i64, ws: w::DecodeWorkspace&) -> bool {
    if width == 0 { return true; }
    let bytes = count * width / 8;
    if !scratch(out, bytes, ws) { return false; }
    let end = out.len + bytes;
    var word: u64 = 0;
    var bits = 0;
    for value, i in values {
        let v = value as u64;
        word |= v << bits;
        if bits + width >= 64 {
            for j in 8 { out.push((word >> (j * 8)) as! u8); }
            word = if bits == 0 { 0 } else { v >> (64 - bits) };
            bits -= 64;
        }
        bits += width;
        if i & 255 == 255 && !w::cancellation_probe(ws, 256, i as u64) { return false; }
    }
    while bits > 0 { out.push(word as! u8); word >>= 8; bits -= 8; }
    out.resize(end, 0);
    return true;
}
// Levels must survive until assembly. Dictionary IDs and boolean values
// can instead be consumed one run at a time as their slots are filled.
struct HybridRun {
    first: i64 = 0, end: i64 = 0, packed_at: i64 = -1, repeated: u32 = 0
}
fn read_run(data: const u8[:], at: i64&, width: i64, count: i64, run: HybridRun&, ws: w::DecodeWorkspace&) -> bool {
    var r = t::Reader { ws: ws, at: at, prepaid: true };
    let tag, ok = t::read_varint(data, r, 32);
    if !ok || tag < 2 { return invalid(ws, r.at, "empty Parquet hybrid run"); }
    let packed = tag & 1 != 0;
    let n = (tag >> 1) as i64 * (if packed { 8 } else { 1 });
    let size = if packed { n / 8 * width } else { (width + 7) / 8 };
    // A final packed block may be larger than the last group of eight
    // (DuckDB packs 256 values). Consume the entire block, not its padding.
    if n > 0x7FFFFFFF || (!packed && n > count - run.end) || size > data.len - r.at {
        return invalid(ws, r.at, "invalid Parquet hybrid run extent");
    }
    run.first = run.end;
    run.end += min(n, count - run.first);
    run.packed_at = if packed { r.at } else { -1 };
    if !packed {
        run.repeated = 0;
        for b, i in data[r.at..r.at + size] { run.repeated |= (b as u32) << (8 * i); }
        if run.repeated > low_mask(width) { return invalid(ws, r.at, "RLE value exceeds bit width"); }
    }
    at = r.at + size;
    return true;
}
fn run_value(data: const u8[:], width: i64, run: const HybridRun&, i: i64) -> u32 {
    if run.packed_at < 0 { return run.repeated; }
    return unpack(data[run.packed_at..], i - run.first, width) as u32;
}
fn read_hybrid(data: const u8[:], width: i64, values: u32[:], ws: w::DecodeWorkspace&, implicit_zeros: i64 = 0) -> bool {
    if width < 0 || width > 32 { return invalid(ws, 0, "invalid Parquet hybrid width"); }
    let count = if implicit_zeros == 0 { values.len } else { implicit_zeros };
    if implicit_zeros != 0 && width != 0 { return false; }
    var at = 0;
    var run = HybridRun {};
    while run.end < count {
        if !read_run(data, at, width, count, run, ws) { return false; }
        if implicit_zeros != 0 { continue; }
        if !w::work(ws, (run.end - run.first) as u64, at as u64) { return false; }
        for i in run.first..run.end {
            values[i] = run_value(data, width, run, i);
            if i & 255 == 255 && !w::cancellation_probe(ws, 256, at as u64) { return false; }
        }
    }
    return at == data.len || invalid(ws, at, "trailing Parquet hybrid bytes");
}
fn write_hybrid(out: u8[>..<]&, values: const u32[:], width: i64, prefix: bool, ws: w::DecodeWorkspace&) -> bool {
    let start = out.len;
    if prefix && !little(out, 0, 4, ws) { return false; }
    if !w::work(ws, values.len as u64, 0) { return false; }
    var pos = 0;
    var literal = 0;
    while pos < values.len {
        var end = pos + 1;
        while end < values.len && values[end] == values[pos] {
            end++;
            if end & 255 == 0 && !w::cancellation_probe(ws, 256, end as u64) { return false; }
        }
        if end - pos >= 8 {
            // Only the final literal run may have padding.
            pos += (literal - pos) & 7;
            if pos > literal {
                if !put_varint(out, ((pos - literal) / 4 + 1) as u64, ws) || !pack(out, values[literal..pos], width, pos - literal, ws) { return false; }
            }
            if !put_varint(out, ((end - pos) * 2) as u64, ws) || !little(out, values[pos], (width + 7) / 8, ws) { return false; }
            literal = end;
        }
        pos = end;
        if !w::cancellation_probe(ws, 1, pos as u64) { return false; }
    }
    if literal != pos {
        let groups = (pos - literal + 7) / 8;
        if !put_varint(out, (groups * 2 + 1) as u64, ws) || !pack(out, values[literal..], width, groups * 8, ws) { return false; }
    }
    if prefix { set32(out, start, out.len - start - 4); }
    return true;
}
fn read_levels(data: const u8[:], at: i64&, maximum: i64, length: i64, encoding: i64, values: u32[:], ws: w::DecodeWorkspace&) -> bool {
    if maximum == 0 { return length <= 0; }
    let width = bit_width(maximum as u64);
    if encoding == 4 {
        // Legacy BIT_PACKED is MSB-first, unlike the hybrid bit stream.
        let size = (values.len * width + 7) / 8;
        if size > data.len - at || !w::work(ws, (values.len * width) as u64, at as u64) { return false; }
        var bit = 0;
        for i in values.len {
            var value: u32 = 0;
            for j in width { value = (value << 1) | ((data[at + (bit >> 3)] >> (7 - (bit & 7))) & 1); bit++; }
            values[i] = value;
            if bit & 255 < width && !w::cancellation_probe(ws, 256, at as u64) { return false; }
        }
        at += size;
        return true;
    }
    if encoding != 3 { return invalid(ws, at, "invalid Parquet level encoding"); }
    var n = length;
    if n < 0 {
        if data.len - at < 4 { return false; }
        n = binary::u32le(data, at); at += 4;
    }
    if n > data.len - at || !read_hybrid(data[at..at + n], width, values, ws) { return false; }
    at += n;
    return true;
}
fn signed_word(x: u64, bits: i64) -> i64 { if bits == 32 { x as! i32 } else { x as! i64 } }
fn read_delta(data: const u8[:], r: t::Reader&, bits: i64, values: i64[:]) -> bool {
    let block_size, ok = t::read_varint(data, r, 32);
    let minis, valid = t::read_varint(data, r, 32);
    let total, sized = t::read_varint(data, r, 32);
    let first, started = t::read_integer(data, r, if bits == 32 { t::I32 } else { t::I64 });
    if !ok || !valid || !sized || !started || block_size == 0 || block_size % 128 != 0 || minis == 0 || block_size % minis != 0 ||
       (block_size / minis) % 32 != 0 || total != values.len as u64 { return t::bad(r, "invalid Parquet delta block header"); }
    if total == 0 { return true; }
    let per = (block_size / minis) as i64;
    values[0] = first;
    var pos = 1;
    while pos < values.len {
        let minimum, good = t::read_integer(data, r, if bits == 32 { t::I32 } else { t::I64 });
        if !good || minis > (data.len - r.at) as u64 { return false; }
        let widths = data[r.at..r.at + minis as i64]; r.at += minis as i64;
        for byte in widths {
            if pos == values.len { break; }
            let width = byte as i64;
            let size = per / 8 * width;
            let take = min(per, values.len - pos);
            if width > bits || size > data.len - r.at || !w::work(r.ws, take as u64, r.at as u64) { return false; }
            let packed = data[r.at..r.at + size];
            for i in take {
                let delta = (minimum as! u64) + unpack(packed, i, width);
                values[pos] = signed_word((values[pos - 1] as! u64) + delta, bits);
                pos++;
                if i & 255 == 255 && !w::cancellation_probe(r.ws, 256, r.at as u64) { return false; }
            }
            r.at += size;
        }
    }
    return true;
}
fn write_delta(out: u8[>..<]&, values: const i64[:], bits: i64, ws: w::DecodeWorkspace&) -> bool {
    let first = if values.len == 0 { 0 } else { values[0] };
    if !append(out, "\x80\x01\x04", ws) || !put_varint(out, values.len as u64, ws) || !put_varint(out, zigzag(first), ws) { return false; }
    var base = 1;
    while base < values.len {
        let count = min(128, values.len - base);
        if !w::work(ws, count as u64, 0) { return false; }
        var deltas: u64[128] = [0; 128];
        var minimum: i64 = 0x7FFFFFFFFFFFFFFF;
        for i in count {
            let d = signed_word((values[base + i] as! u64) - (values[base + i - 1] as! u64), bits);
            deltas[i] = d as! u64; minimum = min(d, minimum);
        }
        if !put_varint(out, zigzag(minimum), ws) { return false; }
        var widths: u8[4] = [0; 4];
        for i in count {
            deltas[i] -= minimum as! u64;
            widths[i >> 5] = max(widths[i >> 5], bit_width(deltas[i]) as u8);
        }
        if !append(out, widths, ws) { return false; }
        for width, i in widths {
            if width != 0 && !pack(out, deltas[i * 32..i * 32 + 32], width, 32, ws) { return false; }
        }
        base += count;
    }
    return true;
}
