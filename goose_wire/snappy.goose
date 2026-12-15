namespace goose_wire_snappy;
import std;
import binary;
import workspace;
import error;
import snappy_crc;
import snappy_lz;

// https://github.com/google/snappy/blob/main/format_description.txt
// https://github.com/google/snappy/blob/main/framing_format.txt
// The raw block includes its varint length; framed chunks are independent.
fn compress(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return goose_wire_snappy_lz::run(input, out, ws, false, encode);
}
fn compress_frame(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return goose_wire_snappy_lz::run(input, out, ws, true, encode);
}
// The enclosing format can bound the appended suffix independently of
// scratch space and of the stream's own size declarations.
struct Decode { framed: bool, max_output: i64 }
fn decompress(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
              max_output: i64 = 0x7FFFFFFFFFFFFFFF) -> bool {
    return goose_wire_snappy_lz::run(input, out, ws, Decode { false, max_output }, decode);
}
fn decompress_frame(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
                    max_output: i64 = 0x7FFFFFFFFFFFFFFF) -> bool {
    return goose_wire_snappy_lz::run(input, out, ws, Decode { true, max_output }, decode);
}
fn literal_header(length: i64) -> i64 {
    if length == 0 { return 0; }
    if length <= 60 { return 1; }
    return 2 + (ilog2(length - 1) >> 3);
}
fn emit_literal(data: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, base: i64) -> bool {
    if data.len == 0 { return true; }
    let size = data.len - 1;
    if size < 60 {
        if !goose_wire_snappy_lz::space(ws, out.len, 1, base) { return false; }
        out.push((size << 2) as u8);
    } else {
        let width = literal_header(data.len) - 1;
        if !goose_wire_snappy_lz::space(ws, out.len, 1 + width, base) { return false; }
        out.push(((59 + width) << 2) as u8);
        for i in width { out.push((size >> (i * 8)) as! u8); }
    }
    return goose_wire_snappy_lz::literal(data, out, ws, base);
}
fn emit_copy(distance: i64, length: i64, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, at: i64) -> bool {
    // Split a 65..67 tail at 60 so the final 4..7 bytes fit a short copy.
    // https://github.com/google/snappy/blob/main/snappy.cc (EmitCopy)
    var left = length;
    while left > 0 {
        let n = if left > 64 && left < 68 { 60 } else { min(left, 64) };
        if distance < 2048 && n <= 11 {
            if !goose_wire_snappy_lz::space(ws, out.len, 2, at) { return false; }
            out.push((((distance >> 8) << 5) | ((n - 4) << 2) | 1) as u8);
            out.push(distance as! u8);
        } else {
            if !goose_wire_snappy_lz::space(ws, out.len, 3, at) { return false; }
            out.push((((n - 1) << 2) | 2) as u8);
            out.push(distance as! u8);
            out.push((distance >> 8) as u8);
        }
        left -= n;
        if !goose_wire_workspace::cancellation_probe(ws, n as u64, at as u64) { return false; }
    }
    return true;
}
fn encode_block(input: const u8[:], out: u8[>..<]&, table: goose_wire_snappy_lz::Table,
                ws: goose_wire_workspace::DecodeWorkspace&, base: i64, framed: bool) -> bool {
    let start = out.len;
    var size = input.len;
    var header: u8[..5] = [];
    while size >= 128 { header.push(((size & 127) | 128) as u8); size >>= 7; }
    header.push(size as u8);
    if !goose_wire_snappy_lz::literal(header, out, ws, base) { return false; }
    var anchor = 0;
    loop {
        let hit, ok = goose_wire_snappy_lz::find(input, anchor, input.len - 4, input.len, table, ws, base);
        if !ok { return false; }
        let length = hit.end - hit.start;
        if framed {
            // At most three bytes per 64-byte copy. The final copy can
            // save one byte, including the 65..67 split in emit_copy.
            let literals = hit.start - anchor;
            var copies = 3 * ((length + 63) / 64);
            if length > 0 && hit.distance < 2048 && (length - 1) % 64 < 11 { copies--; }
            if literal_header(literals) + literals + copies >= input.len - (out.len - start) {
                return goose_wire_snappy_lz::stored(input, out, start, ws, base);
            }
        }
        if !emit_literal(input[anchor..hit.start], out, ws, base + anchor) { return false; }
        if hit.distance == 0 { return true; }
        if !emit_copy(hit.distance, length, out, ws, base + hit.start) { return false; }
        anchor = hit.end;
    }
}
fn encode(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, framed: bool) -> bool {
    if !framed && input.len > 0xFFFFFFFF {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "Snappy block length exceeds u32");
    }
    var table = goose_wire_snappy_lz::Table { base: ws.indices.len };
    if input.len >= 5 && !goose_wire_snappy_lz::init(table, input.len, ws) { return false; }
    if !framed {
        if !encode_block(input, out, table, ws, 0, false) { return false; }
    } else {
        if !goose_wire_snappy_lz::literal("\xFF\x06\x00\x00sNaPpY", out, ws, 0) { return false; }
        var pos = 0;
        while pos < input.len {
            let n = min(65536, input.len - pos);
            let chunk = input[pos..pos + n];
            let checksum, ok = goose_wire_snappy_crc::masked(chunk, ws, pos);
            let header = out.len;
            if !ok || !goose_wire_snappy_lz::space(ws, header, 8, pos) { return false; }
            out.resize(header + 8, 0);
            goose_wire_snappy_lz::patch32(out, header + 4, checksum);
            let start = out.len;
            if n < 5 {
                if !goose_wire_snappy_lz::literal(chunk, out, ws, pos) { return false; }
            } else if !encode_block(chunk, out, table, ws, pos, true) { return false; }
            let kind: u32 = if out.len - start == n { 1 } else { 0 };
            goose_wire_snappy_lz::patch32(out, header, ((out.len - start + 4) as u32 << 8) | kind);
            pos += n;
        }
    }
    return goose_wire_snappy_lz::release(table, ws);
}
fn decode_block(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
                base: i64, max_size: i64) -> bool {
    let floor = out.len;
    var pos = 0;
    var left = 0;
    while true {
        if pos == input.len { return goose_wire_snappy_lz::truncated(ws, base + pos); }
        let byte = input[pos];
        if pos == 4 && byte > 15 { return goose_wire_snappy_lz::invalid(ws, base + pos, "Snappy length exceeds u32"); }
        left |= ((byte & 127) as i64) << (7 * pos);
        pos++;
        if byte < 128 { break; }
    }
    if left > max_size { return goose_wire_snappy_lz::invalid(ws, base, "Snappy block exceeds declared output size"); }
    // Never resize from an untrusted preamble. Charge only validated runs.
    while pos < input.len {
        let at = base + pos;
        let tag = input[pos] as i64;
        pos++;
        let kind = tag & 3;
        var count = (tag >> 2) + 1;
        if kind == 0 {
            if count > 60 {
                let width = count - 60;
                if width > input.len - pos { return goose_wire_snappy_lz::truncated(ws, base + input.len); }
                count = 1;
                for i in width { count += input[pos + i] as i64 << (8 * i); }
                pos += width;
            }
            if count > left { return goose_wire_snappy_lz::invalid(ws, at, "Snappy literal exceeds declared size"); }
            if count > input.len - pos { return goose_wire_snappy_lz::truncated(ws, base + input.len); }
            if !goose_wire_snappy_lz::literal(input[pos..pos + count], out, ws, base + pos) { return false; }
            pos += count;
        } else {
            let width = 1 << (kind - 1);
            if width > input.len - pos { return goose_wire_snappy_lz::truncated(ws, base + input.len); }
            var distance = 0;
            if kind == 1 {
                count = 4 + ((tag >> 2) & 7);
                distance = ((tag & 224) << 3) | input[pos];
            } else if kind == 2 { distance = binary::u16le(input, pos); }
            else { distance = binary::u32le(input, pos); }
            if count > left { return goose_wire_snappy_lz::invalid(ws, at, "Snappy copy exceeds declared size"); }
            if !goose_wire_snappy_lz::expand(out, floor, distance, count, ws, base + pos) { return false; }
            pos += width;
        }
        left -= count;
    }
    if left != 0 { return goose_wire_snappy_lz::truncated(ws, base + pos); }
    return true;
}
fn decode(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, options: Decode) -> bool {
    if !options.framed { return decode_block(input, out, ws, 0, options.max_output); }
    if options.max_output < 0 { return goose_wire_snappy_lz::invalid(ws, 0, "negative Snappy output bound"); }
    let initial = out.len;
    var pos = 0;
    if input.len == 0 { return goose_wire_snappy_lz::truncated(ws, 0); }
    while pos < input.len {
        if input.len - pos < 4 { return goose_wire_snappy_lz::truncated(ws, input.len); }
        let kind = input[pos];
        let n = (binary::u32le(input, pos) >> 8) as i64;
        if pos == 0 && kind != 255 { return goose_wire_snappy_lz::invalid(ws, pos, "missing Snappy stream identifier"); }
        pos += 4;
        if n > input.len - pos { return goose_wire_snappy_lz::truncated(ws, input.len); }
        let end = pos + n;
        if kind == 255 {
            if n != 6 || input[pos..end] != "sNaPpY" { return goose_wire_snappy_lz::invalid(ws, pos, "invalid Snappy identifier"); }
        } else if kind < 2 {
            if n < 4 { return goose_wire_snappy_lz::invalid(ws, pos, "missing Snappy checksum"); }
            let start = out.len;
            let limit = min(65536, options.max_output - (start - initial));
            let data = input[pos + 4..end];
            if kind == 0 {
                if !decode_block(data, out, ws, pos + 4, limit) { return false; }
            } else {
                if data.len > limit { return goose_wire_snappy_lz::invalid(ws, pos, "Snappy stored chunk exceeds output size"); }
                if !goose_wire_snappy_lz::literal(data, out, ws, pos + 4) { return false; }
            }
            let checksum, ok = goose_wire_snappy_crc::masked(out[start..], ws, pos);
            if !ok { return false; }
            if checksum != binary::u32le(input, pos) { return goose_wire_snappy_lz::invalid(ws, pos, "Snappy CRC32C mismatch"); }
        } else if kind < 128 {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability,
                (pos - 4) as u64, "reserved unskippable Snappy chunk");
        }
        if !goose_wire_workspace::cancellation_probe(ws, 1, pos as u64) { return false; }
        pos = end;
    }
    return true;
}
