// Block codecs for callers already inside a workspace operation. Input and
// output must be disjoint. Each decoder returns the exact prefix consumed,
// or zero on failure. Only successful output remains charged to scratch.
// max_output is the enclosing format's uncompressed suffix bound, shared
// across all members. It does not include the caller's existing prefix.
namespace goose_wire_deflate;
import std;
import binary;
import model;
import workspace;
import error;
import deflate_common;
import deflate_decode;
import deflate_encode;

// RFC 1952 Appendix 8, reflected IEEE polynomial, complemented seed/result.
// https://www.rfc-editor.org/rfc/rfc1952#section-8
fn make_crc_table() -> u32[256] {
    var table: u32[256] = [0; 256];
    for i in 256 {
        var c = i as u32;
        for j in 8 { c = (c >> 1) ^ (if c & 1 != 0 { 0xEDB88320 } else { 0 }); }
        table[i] = c;
    }
    return table;
}
let CRC_TABLE: u32[256] = make_crc_table();
fn crc32(input: const u8[:], seed: u32 = 0) -> u32 {
    var c = ~seed;
    for byte in input { c = CRC_TABLE[(c ^ byte) & 255] ^ (c >> 8); }
    return ~c;
}
// RFC 1950 §2.2 https://www.rfc-editor.org/rfc/rfc1950#section-2.2
// Delay modulus to the largest safe u32 batch per zlib's NMAX bound:
// https://github.com/madler/zlib/blob/develop/adler32.c
fn adler32(input: const u8[:], seed: u32 = 1) -> u32 {
    var a = seed & 65535; var b = seed >> 16;
    var i = 0;
    while i < input.len {
        let end = i + min(input.len - i, 5552);
        for byte in input[i..end] { a += byte; b += a; }
        a %= 65521; b %= 65521; i = end;
    }
    return a | (b << 16);
}
fn checked_sum(input: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, at: u64, crc: bool,
               trailer: bool = false) -> u32, bool {
    if !trailer && !goose_wire_workspace::admit_extent(ws, at, input.len as u64, 0xFFFFFFFFFFFFFFFF, at, "checksum offset overflow") { return 0, false; }
    if !goose_wire_workspace::work(ws, input.len as u64, at) { return 0, false; }
    var sum: u32 = if crc { 0 } else { 1 };
    var i = 0;
    while i < input.len {
        let n = min(256, input.len - i);
        let part = input[i..i + n];
        sum = if crc { crc32(part, sum) } else { adler32(part, sum) };
        // Decompressed offsets do not identify bytes in the wire input.
        let offset = if trailer { at } else { at + i as u64 };
        if !goose_wire_workspace::cancellation_probe(ws, n as u64, offset) { return 0, false; }
        i += n;
    }
    return sum, true;
}
fn checked_crc32(input: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, offset: u64 = 0) -> u32, bool {
    return checked_sum(input, ws, offset, true);
}
fn checked_adler32(input: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, offset: u64 = 0) -> u32, bool {
    return checked_sum(input, ws, offset, false);
}

enum Wrapper { Raw, Zlib, Gzip }
fn compress(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, kind: Wrapper) -> bool {
    if !active(ws) { return false; }
    let start = out.len;
    let saved = goose_wire_workspace::mark(ws);
    if kind != Wrapper.Raw {
        let header: u8[10] = [31,139,8,0,0,0,0,0,0,255];
        let size = if kind == Wrapper.Gzip { 10 } else { 2 };
        if !admit(ws, out.len, size, 0) { return rollback(ws, saved, out, start); }
        if kind == Wrapper.Gzip { out.append(header); }
        else { out.append("\x78\x9c"); }
    }
    if !write_blocks(input, out, ws) { return rollback(ws, saved, out, start); }
    if kind != Wrapper.Raw {
        let sum, ok = checked_sum(input, ws, 0, kind == Wrapper.Gzip);
        let size = if kind == Wrapper.Gzip { 8 } else { 4 };
        if !ok || !admit(ws, out.len, size, input.len as u64) { return rollback(ws, saved, out, start); }
        if kind == Wrapper.Gzip {
            for i in 4 { out.push((sum >> (i * 8)) as! u8); }
            for i in 4 { out.push((input.len >> (i * 8)) as! u8); }
        } else {
            for i in 4 { out.push((sum >> (24 - i * 8)) as! u8); }
        }
    }
    if !goose_wire_workspace::cancellation_probe(ws, 1, input.len as u64) { return rollback(ws, saved, out, start); }
    return true;
}
fn deflate(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return compress(input, out, ws, Wrapper.Raw);
}
fn gzip(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return compress(input, out, ws, Wrapper.Gzip);
}
fn zlib(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return compress(input, out, ws, Wrapper.Zlib);
}

// RFC 1952 §2.3.1 https://www.rfc-editor.org/rfc/rfc1952#section-2.3.1
fn gzip_header(input: const u8[:], pos: i64&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let start = pos;
    if input.len - pos < 10 { return truncated(ws, input.len); }
    if binary::u16be(input, pos) != 0x1F8B { return invalid(ws, pos as u64, "invalid gzip signature"); }
    if input[pos + 2] != 8 { return invalid(ws, pos as u64 + 2, "invalid gzip method"); }
    let flags = input[pos + 3];
    if flags & 224 != 0 { return invalid(ws, pos as u64 + 3, "reserved gzip flags"); }
    pos += 10;
    if flags & 4 != 0 {
        if input.len - pos < 2 { return truncated(ws, input.len); }
        let size = binary::u16le(input, pos) as i64; pos += 2;
        if size > input.len - pos { return truncated(ws, input.len); }
        pos += size;
    }
    for field in 2 {
        if flags & (8 << field) == 0 { continue; }
        loop {
            if pos == input.len { return truncated(ws, input.len); }
            let left = ws.limits.work - min(ws.limits.work, ws.accounting.work);
            let stop = pos + min(min(left, 256) as i64, input.len - pos);
            var end = pos;
            while end < stop && input[end] != 0 { end++; }
            let found = end < stop;
            if found { end++; }
            let scanned = max(1, end - pos) as u64;
            if !goose_wire_workspace::work(ws, scanned, pos as u64) ||
               !goose_wire_workspace::cancellation_probe(ws, scanned, pos as u64) { return false; }
            pos = end;
            if found { break; }
        }
    }
    if flags & 2 != 0 {
        if input.len - pos < 2 { return truncated(ws, input.len); }
        let sum, ok = checked_crc32(input[start..pos], ws, start as u64);
        if !ok { return false; }
        if binary::u16le(input, pos) != sum as! u16 { return invalid(ws, pos as u64, "gzip header CRC mismatch"); }
        pos += 2;
    }
    return true;
}
fn read_member(input: const u8[:], pos: i64&, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
               kind: Wrapper, output_end: i64) -> bool {
    let start = out.len;
    var window = 32768;
    if kind == Wrapper.Gzip {
        if !gzip_header(input, pos, ws) { return false; }
    } else if kind == Wrapper.Zlib {
        // RFC 1950 §2.3: enclosing formats do not specify preset dictionaries.
        if input.len < 2 { return truncated(ws, input.len); }
        if input[0] & 15 != 8 || input[0] >> 4 > 7 { return invalid(ws, 0, "invalid zlib method or window"); }
        if binary::u16be(input, 0) % 31 != 0 { return invalid(ws, 1, "invalid zlib header check"); }
        if input[1] & 32 != 0 {
            if input.len < 6 { return truncated(ws, input.len); }
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 2, "zlib preset dictionary not provided");
        }
        window = 256 << (input[0] >> 4);
        pos = 2;
    }
    if !read_blocks(input, pos, window, out, ws, output_end) { return false; }
    if kind == Wrapper.Raw { return true; }
    let trailer = if kind == Wrapper.Gzip { 8 } else { 4 };
    if input.len - pos < trailer { return truncated(ws, input.len); }
    let sum, ok = checked_sum(out[start..], ws, pos as u64, kind == Wrapper.Gzip, true);
    if !ok { return false; }
    if kind == Wrapper.Gzip {
        if binary::u32le(input, pos) != sum { return invalid(ws, pos as u64, "gzip CRC mismatch"); }
        if binary::u32le(input, pos + 4) != (out.len - start) as! u32 { return invalid(ws, pos as u64 + 4, "gzip size mismatch"); }
    } else if binary::u32be(input, pos) != sum { return invalid(ws, pos as u64, "zlib Adler-32 mismatch"); }
    pos += trailer;
    return true;
}
fn decompress(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
              kind: Wrapper, max_output: i64 = 0x7FFFFFFFFFFFFFFF) -> u64, bool {
    if !active(ws) { return 0, false; }
    if max_output < 0 { return 0, invalid(ws, 0, "negative DEFLATE output bound"); }
    let saved = goose_wire_workspace::mark(ws);
    let start = out.len;
    let output_end = start + min(max_output, 0x7FFFFFFFFFFFFFFF - start);
    var pos = 0;
    // https://github.com/apache/parquet-format/blob/master/Compression.md#gzip
    // Accept concatenated members, with fresh history and CRC for each one.
    loop {
        if !read_member(input, pos, out, ws, kind, output_end) { return 0, rollback(ws, saved, out, start); }
        if kind != Wrapper.Gzip || input.len - pos < 2 || binary::u16be(input, pos) != 0x1F8B { break; }
    }
    return pos as u64, true;
}
fn inflate(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
           max_output: i64 = 0x7FFFFFFFFFFFFFFF) -> u64, bool {
    return decompress(input, out, ws, Wrapper.Raw, max_output);
}
fn gunzip(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
          max_output: i64 = 0x7FFFFFFFFFFFFFFF) -> u64, bool {
    return decompress(input, out, ws, Wrapper.Gzip, max_output);
}
fn unzlib(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> u64, bool {
    return decompress(input, out, ws, Wrapper.Zlib);
}
