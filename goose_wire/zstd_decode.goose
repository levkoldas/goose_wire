namespace goose_wire_zstd_decode;
import std;
import binary;
import workspace;
import error;
import model;
import zstd_common;
import zstd_entropy;

// RFC 8878 §§3.1-3.2. The destination itself is the sliding window. Neither
// a declared content size nor a window descriptor causes an allocation.
// https://www.rfc-editor.org/rfc/rfc8878.html#section-3
struct Frame {
    start: i64,
    window: u64,
    offsets: goose_wire_zstd_common::History = goose_wire_zstd_common::History {},
    ll: goose_wire_zstd_entropy::Fse = goose_wire_zstd_entropy::Fse {},
    ml: goose_wire_zstd_entropy::Fse = goose_wire_zstd_entropy::Fse {},
    of: goose_wire_zstd_entropy::Fse = goose_wire_zstd_entropy::Fse {},
    huff: goose_wire_zstd_entropy::Huffman = goose_wire_zstd_entropy::Huffman {}
}
fn invalid(ws: goose_wire_workspace::DecodeWorkspace&, at: u64, message: const u8[:]) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, at, message);
}
fn truncated(ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnexpectedEnd, at, "truncated Zstd frame");
}
fn little(data: const u8[:], p: i64, n: i64) -> u64 {
    var x: u64 = 0;
    for i in n { x |= data[p + i] as u64 << (8 * i); }
    return x;
}
fn repeat(out: u8[>..<]&, n: i64, byte: u8, ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    if !goose_wire_zstd_common::admit(ws, out.len, n, at) { return false; }
    var left = n;
    while left > 0 {
        let chunk = min(left, 256);
        out.resize(out.len + chunk, byte);
        if !goose_wire_workspace::cancellation_probe(ws, chunk as u64, at) { return false; }
        left -= chunk;
    }
    return true;
}
fn backref(out: u8[>..<]&, n: i64, d: i64, ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    if d == 1 { return repeat(out, n, out[out.len - 1], ws, at); }
    if !goose_wire_zstd_common::admit(ws, out.len, n, at) { return false; }
    // Forward copy intentionally permits an overlapping match. No slice
    // borrowed from out survives a growth operation.
    for i in n {
        let value = out[out.len - d]; out.push(value);
        if (i & 255) == 255 && !goose_wire_workspace::cancellation_probe(ws, 256, at) { return false; }
    }
    return goose_wire_workspace::cancellation_probe(ws, (n & 255) as u64, at);
}
fn emit(lit: const u8[:], rle: bool, start: i64, n: i64, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    if n == 0 { return true; }
    if rle { return repeat(out, n, lit[0], ws, at); }
    return goose_wire_zstd_common::copy_bytes(lit[start..start + n], out, ws, at);
}
fn sequences(f: Frame&, data: const u8[:], lit: const u8[:], rle: bool, n: i64, limit: i64,
             out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    if data.len == 0 { return truncated(ws, at); }
    var p: i64 = 1;
    var count = data[0] as i64;
    if count == 255 {
        if data.len < 3 { return truncated(ws, at + 1); }
        count = 0x7F00 + binary::u16le(data, 1) as i64; p = 3;
    } else if count >= 128 {
        if data.len < 2 { return truncated(ws, at + 1); }
        count = ((count - 128) << 8) + data[1]; p = 2;
    }
    if count == 0 {
        if p != data.len { return invalid(ws, at + p as u64, "extra bytes after empty Zstd sequence section"); }
        return emit(lit, rle, 0, n, out, ws, at);
    }
    if count > (limit - n) / 3 { return invalid(ws, at, "too many Zstd sequences for block"); }
    if p >= data.len { return truncated(ws, at + p as u64); }
    let mode = data[p] as i64;
    if (mode & 3) != 0 { return invalid(ws, at + p as u64, "reserved Zstd sequence mode bits"); }
    p++;
    if !goose_wire_zstd_entropy::table(f.ll, data, p, mode >> 6, goose_wire_zstd_common::LL_NORM, 6, ws, at) ||
       !goose_wire_zstd_entropy::table(f.of, data, p, (mode >> 4) & 3, goose_wire_zstd_common::OF_NORM, 5, ws, at) ||
       !goose_wire_zstd_entropy::table(f.ml, data, p, (mode >> 2) & 3, goose_wire_zstd_common::ML_NORM, 6, ws, at) { return false; }
    let origin = at + p as u64;
    if !goose_wire_workspace::work(ws, count as u64, origin) { return false; }
    let bits = data[p..];
    var left = goose_wire_zstd_entropy::bit_length(bits);
    var ls = goose_wire_zstd_entropy::take(bits, left, f.ll.log);
    var os = goose_wire_zstd_entropy::take(bits, left, f.of.log);
    var ms = goose_wire_zstd_entropy::take(bits, left, f.ml.log);
    var cursor: i64 = 0;
    var remaining = limit - n;
    for i in count {
        let lc = f.ll.symbol[ls]; let mc = f.ml.symbol[ms]; let oc = f.of.symbol[os] as i64;
        let value = (1 as i64 << oc) + goose_wire_zstd_entropy::take(bits, left, oc);
        let match_len = goose_wire_zstd_common::ML_BASE[mc] + goose_wire_zstd_entropy::take(bits, left, goose_wire_zstd_common::ML_BITS[mc]);
        let literal_len = goose_wire_zstd_common::LL_BASE[lc] + goose_wire_zstd_entropy::take(bits, left, goose_wire_zstd_common::LL_BITS[lc]);
        if i + 1 < count {
            ls = goose_wire_zstd_entropy::advance(f.ll, ls, bits, left);
            ms = goose_wire_zstd_entropy::advance(f.ml, ms, bits, left);
            os = goose_wire_zstd_entropy::advance(f.of, os, bits, left);
        }
        if left < 0 { return invalid(ws, origin, "short Zstd sequence bitstream"); }
        let pos = origin + (left >> 3) as u64;
        if literal_len > n - cursor || match_len > remaining { return invalid(ws, pos, "Zstd sequence exceeds block or literal extent"); }
        let d = goose_wire_zstd_common::distance(f.offsets, value, literal_len == 0);
        if d <= 0 || d as u64 > f.window || d - literal_len > out.len - f.start {
            return invalid(ws, pos, "Zstd match outside frame history");
        }
        if !emit(lit, rle, cursor, literal_len, out, ws, pos) || !backref(out, match_len, d, ws, pos) ||
           !goose_wire_workspace::cancellation_probe(ws, 1, pos) { return false; }
        cursor += literal_len; remaining -= match_len;
    }
    if left != 0 { return invalid(ws, origin, "unused Zstd sequence bits"); }
    return emit(lit, rle, cursor, n - cursor, out, ws, at);
}
fn compressed(f: Frame&, data: const u8[:], limit: i64, scratch: u8[>..<]&, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    if data.len == 0 { return truncated(ws, at); }
    let kind = data[0] & 3;
    let tag = (data[0] >> 2) & 3;
    if kind < 2 {
        let width = if tag == 1 { 2 } else if tag == 3 { 3 } else { 1 };
        if width > data.len { return truncated(ws, at); }
        let n = little(data, 0, width) as i64 >> (if width == 1 { 3 } else { 4 });
        if n > limit { return invalid(ws, at, "Zstd literals exceed block size"); }
        let end = width + (if kind == 0 { n } else { 1 });
        if end > data.len { return truncated(ws, at + width as u64); }
        return sequences(f, data[end..], data[width..end], kind == 1, n, limit, out, ws, at + end as u64);
    }
    let width = 3 + max(0, tag as i64 - 1);
    if width > data.len { return truncated(ws, at); }
    let bits = width * 4 - 2;
    let header = little(data, 0, width) as i64 >> 4;
    let n = header & ((1 as i64 << bits) - 1);
    let size = header >> bits;
    if n > limit || size == 0 { return invalid(ws, at, "invalid Zstd literal section size"); }
    if size > data.len - width { return truncated(ws, at + width as u64); }
    let end = width + size;
    // Both legal encodings of zero sequences leave the Huffman literals
    // in output order. Decode directly, including for treeless blocks.
    let commands = data[end..];
    if commands == "\0" || commands == "\x80\0" {
        return goose_wire_zstd_common::admit(ws, out.len, n, at) &&
            goose_wire_zstd_entropy::literals(f.huff, data[width..end], kind == 2, tag != 0, n, out, ws, at + width as u64);
    }
    if !goose_wire_zstd_common::admit(ws, 0, n, at) ||
       !goose_wire_zstd_entropy::literals(f.huff, data[width..end], kind == 2, tag != 0, n, scratch, ws, at + width as u64) ||
       !sequences(f, commands, scratch, false, n, limit, out, ws, at + end as u64) { return false; }
    scratch.resize(0, 0);
    return goose_wire_workspace::release_component_scratch(ws, goose_wire_model::MemoryComponent.ByteSpool, n as u64, at);
}
fn frame(input: const u8[:], p: i64&, f: Frame&, scratch: u8[>..<]&, out: u8[>..<]&,
         ws: goose_wire_workspace::DecodeWorkspace&, max_output: i64) -> bool {
    if p >= input.len { return truncated(ws, p as u64); }
    let desc = input[p];
    if (desc & 8) != 0 { return invalid(ws, p as u64, "reserved Zstd frame bit"); }
    p++;
    let single = (desc & 32) != 0;
    var window: u64 = 0;
    if !single {
        if p == input.len { return truncated(ws, p as u64); }
        let base = 1 as u64 << (10 + (input[p] >> 3));
        window = base + (base >> 3) * (input[p] & 7); p++;
    }
    let dict = if (desc & 3) == 3 { 4 } else { (desc & 3) as i64 };
    let width = if !single && desc < 64 { 0 } else { 1 as i64 << (desc >> 6) };
    if input.len - p < dict + width { return truncated(ws, p as u64); }
    if little(input, p, dict) != 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, p as u64, "Zstd frame requires an external dictionary");
    }
    p += dict;
    var size = little(input, p, width);
    if width == 2 { size += 256; }
    if size > 0xFFFFFFFFFFFFFFFD { return invalid(ws, p as u64, "reserved Zstd frame size"); }
    if width != 0 && !goose_wire_workspace::admit_native_bytes(ws, out.len as u64, size, p as u64) { return false; }
    if size > max_output as u64 { return invalid(ws, p as u64, "Zstd frame exceeds declared output size"); }
    let frame_limit = if width != 0 { size as i64 } else { max_output };
    if single { window = size; }
    p += width;
    let maximum = min(window, goose_wire_zstd_common::BLOCK as u64) as i64;
    // Reuse the buffers but never the history: even back-to-back empty
    // frames cost constant header work rather than clearing 10 KiB each.
    f.start = out.len; f.window = window;
    f.offsets = goose_wire_zstd_common::History {};
    f.ll.log = -1; f.of.log = -1; f.ml.log = -1; f.huff.depth = 0;
    // Three FSE tables plus one Huffman lookup, reserved once per frame.
    let table_bytes = storage_size(f.ll) + storage_size(f.ml) + storage_size(f.of) + storage_size(f.huff);
    var tables = false;
    while true {
        let at = p as u64;
        if !goose_wire_workspace::work(ws, 1, at) { return false; }
        if input.len - p < 3 { return truncated(ws, at); }
        let header = little(input, p, 3) as i64; p += 3;
        let kind = (header >> 1) & 3;
        let n = header >> 3;
        // RLE has a one-byte payload even when the repeat count is zero.
        // Both the stored and regenerated extents must fit the window.
        let stored = if kind == 1 { 1 } else { n };
        if kind == 3 || stored > maximum { return invalid(ws, at, "invalid Zstd block type or size"); }
        if stored > input.len - p { return truncated(ws, p as u64); }
        let limit = min(maximum, frame_limit - (out.len - f.start));
        if kind != 2 && n > limit { return invalid(ws, at, "Zstd block exceeds declared content size"); }
        if kind == 0 {
            if !goose_wire_zstd_common::copy_bytes(input[p..p + n], out, ws, at) { return false; }
        } else if kind == 1 {
            if !repeat(out, n, input[p], ws, at) { return false; }
        } else {
            if !tables && !goose_wire_workspace::reserve(ws, table_bytes, at) { return false; }
            tables = true;
            if !compressed(f, input[p..p + n], limit, scratch, out, ws, p as u64) { return false; }
        }
        p += stored;
        if !goose_wire_workspace::cancellation_probe(ws, 1, at) { return false; }
        if (header & 1) != 0 { break; }
    }
    if tables && !goose_wire_workspace::release_scratch(ws, table_bytes, p as u64) { return false; }
    if width != 0 && size != (out.len - f.start) as u64 { return invalid(ws, p as u64, "Zstd frame content size mismatch"); }
    if (desc & 4) != 0 {
        if input.len - p < 4 { return truncated(ws, p as u64); }
        let sum, ok = goose_wire_zstd_common::checksum(out[f.start..], ws, p as u64);
        if !ok { return false; }
        if binary::u32le(input, p) != sum { return invalid(ws, p as u64, "Zstd content checksum mismatch"); }
        p += 4;
    }
    return true;
}
fn frames(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, max_output: i64) -> bool {
    if max_output < 0 { return invalid(ws, 0, "negative Zstd output bound"); }
    let start = out.len;
    var p: i64 = 0;
    if input.len == 0 { return truncated(ws, 0); }
    var f = Frame { start: 0, window: 0 };
    var scratch: u8[>..<] = [];
    while p < input.len {
        let at = p as u64;
        if !goose_wire_workspace::work(ws, 1, at) { return false; }
        if input.len - p < 4 { return truncated(ws, at); }
        let magic = binary::u32le(input, p); p += 4;
        if magic == goose_wire_zstd_common::MAGIC {
            if !frame(input, p, f, scratch, out, ws, max_output - (out.len - start)) { return false; }
        } else if (magic & 0xFFFFFFF0) == 0x184D2A50 {
            if input.len - p < 4 { return truncated(ws, p as u64); }
            let n = binary::u32le(input, p) as i64; p += 4;
            if n > input.len - p { return truncated(ws, p as u64); }
            p += n;
        } else { return invalid(ws, at, "invalid Zstd magic"); }
        if !goose_wire_workspace::cancellation_probe(ws, 1, at) { return false; }
    }
    return true;
}
