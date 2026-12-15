namespace goose_wire_lz4;
import std;
import binary;
import workspace;
import error;
import snappy_lz;
import lz4_xxh32;

// https://github.com/lz4/lz4/blob/dev/doc/lz4_Block_format.md
// https://github.com/lz4/lz4/blob/dev/doc/lz4_Frame_format.md
// Raw means exactly a block, without a size prefix. New frames use 64 KiB
// independent blocks, content size, and both block and content checksums.
fn compress(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return goose_wire_snappy_lz::run(input, out, ws, false, encode);
}
fn compress_frame(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return goose_wire_snappy_lz::run(input, out, ws, true, encode);
}
// max_output bounds decoded suffix bytes across all blocks and frames.
struct Decode {
    framed: bool, supplied: bool = false, dictionary: const u8[:] = "", id: u32 = 0,
    max_output: i64 = 0x7FFFFFFFFFFFFFFF
}
fn decompress(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
              max_output: i64 = 0x7FFFFFFFFFFFFFFF) -> bool {
    return goose_wire_snappy_lz::run(input, out, ws, Decode { framed: false, max_output: max_output }, decode);
}
fn decompress_frame(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
                    max_output: i64 = 0x7FFFFFFFFFFFFFFF) -> bool {
    return goose_wire_snappy_lz::run(input, out, ws, Decode { framed: true, max_output: max_output }, decode);
}
// A dictionary is an out-of-band prefix, never taken from caller output.
// An explicit frame Dict-ID must agree with the supplied dictionary's ID.
fn decompress_with_dictionary(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
                              dictionary: const u8[:]) -> bool {
    return goose_wire_snappy_lz::run(input, out, ws, Decode { false, true, dictionary }, decode);
}
fn decompress_frame_with_dictionary(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
                                    dictionary: const u8[:], id: u32) -> bool {
    return goose_wire_snappy_lz::run(input, out, ws, Decode { true, true, dictionary, id }, decode);
}
fn extra_bytes(value: i64) -> i64 {
    if value < 15 { return 0; }
    return 1 + (value - 15) / 255;
}
fn extra(value: i64, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, at: i64) -> bool {
    if value < 15 { return true; }
    let remainder = value - 15;
    var count = extra_bytes(value) - 1;
    if !goose_wire_snappy_lz::space(ws, out.len, count + 1, at) { return false; }
    while count > 0 {
        let n = min(256, count);
        out.resize(out.len + n, 255);
        if !goose_wire_workspace::cancellation_probe(ws, n as u64, at as u64) { return false; }
        count -= n;
    }
    out.push((remainder % 255) as u8);
    return true;
}
fn encode_block(input: const u8[:], out: u8[>..<]&, table: goose_wire_snappy_lz::Table,
                ws: goose_wire_workspace::DecodeWorkspace&, base: i64, framed: bool) -> bool {
    let start = out.len;
    var anchor = 0;
    while true {
        // End-of-block rules: at least 12 bytes from final match start to
        // block end, and at least 5 literal bytes after the final match.
        let hit, ok = goose_wire_snappy_lz::find(input, anchor, input.len - 12, input.len - 5, table, ws, base);
        if !ok { return false; }
        let literals = hit.start - anchor;
        let code = if hit.distance == 0 { 0 } else { hit.end - hit.start - 4 };
        // A frame can store the source verbatim. Do not copy an expanded
        // candidate into the spool only to discard it (or exceed scratch).
        if framed {
            let offset_bytes = if hit.distance == 0 { 0 } else { 2 + extra_bytes(code) };
            if 1 + literals + extra_bytes(literals) + offset_bytes >= input.len - (out.len - start) {
                return goose_wire_snappy_lz::stored(input, out, start, ws, base);
            }
        }
        if !goose_wire_snappy_lz::space(ws, out.len, 1, base + anchor) { return false; }
        out.push(((min(literals, 15) << 4) | min(code, 15)) as u8);
        if !extra(literals, out, ws, base + anchor) ||
           !goose_wire_snappy_lz::literal(input[anchor..hit.start], out, ws, base + anchor) { return false; }
        if hit.distance == 0 { break; }
        if !goose_wire_snappy_lz::space(ws, out.len, 2, base + hit.start) { return false; }
        out.push(hit.distance as! u8);
        out.push((hit.distance >> 8) as u8);
        if !extra(code, out, ws, base + hit.start) { return false; }
        anchor = hit.end;
    }
    return true;
}
fn encode_frame(input: const u8[:], out: u8[>..<]&, table: goose_wire_snappy_lz::Table,
                ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let header = out.len;
    if !goose_wire_snappy_lz::space(ws, header, 15, 0) { return false; }
    out.append("\x04\x22\x4D\x18\x7C\x40");
    for i in 8 { out.push((input.len >> (8 * i)) as! u8); }
    let hc, valid = goose_wire_lz4_xxh32::hash(out[header + 4..], ws, 0);
    if !valid { return false; }
    out.push((hc >> 8) as! u8);
    var pos = 0;
    while pos < input.len {
        let n = min(65536, input.len - pos);
        let data = input[pos..pos + n];
        if !goose_wire_snappy_lz::space(ws, out.len, 4, pos) { return false; }
        out.resize(out.len + 4, 0);
        let start = out.len;
        if !encode_block(data, out, table, ws, pos, true) { return false; }
        let flags: u32 = if out.len - start == n { 0x80000000 } else { 0 };
        goose_wire_snappy_lz::patch32(out, start - 4, flags | (out.len - start) as u32);
        let block_hash, ok = goose_wire_lz4_xxh32::hash(out[start..], ws, pos);
        if !ok || !goose_wire_snappy_lz::space(ws, out.len, 4, pos) { return false; }
        for i in 4 { out.push((block_hash >> (i * 8)) as! u8); }
        pos += n;
    }
    let checksum, hashed = goose_wire_lz4_xxh32::hash(input, ws, 0);
    if !hashed || !goose_wire_snappy_lz::space(ws, out.len, 8, input.len) { return false; }
    out.resize(out.len + 4, 0);
    for i in 4 { out.push((checksum >> (i * 8)) as! u8); }
    return true;
}
fn encode(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, framed: bool) -> bool {
    var table = goose_wire_snappy_lz::Table { base: ws.indices.len };
    if input.len >= 13 && !goose_wire_snappy_lz::init(table, input.len, ws) { return false; }
    let ok = if framed { encode_frame(input, out, table, ws) } else { encode_block(input, out, table, ws, 0, false) };
    return ok && goose_wire_snappy_lz::release(table, ws);
}

fn length(input: const u8[:], pos: i64&, nibble: i64, available: i64,
          ws: goose_wire_workspace::DecodeWorkspace&, base: i64) -> i64, bool {
    if nibble > available { return 0, goose_wire_snappy_lz::invalid(ws, base + pos, "LZ4 run exceeds block size"); }
    if nibble < 15 { return nibble, true; }
    var size = nibble;
    var steps: u64 = 0;
    while pos < input.len {
        let more: i64 = input[pos];
        if more > available - size { return 0, goose_wire_snappy_lz::invalid(ws, base + pos, "LZ4 run exceeds block size"); }
        size += more;
        pos++; steps++;
        if steps == 256 {
            if !goose_wire_workspace::cancellation_probe(ws, steps, (base + pos) as u64) { return 0, false; }
            steps = 0;
        }
        if more != 255 { return size, true; }
    }
    return 0, goose_wire_snappy_lz::truncated(ws, base + pos);
}
fn decode_block(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
                base: i64, floor: i64, limit: i64, dictionary: const u8[:]) -> bool {
    var pos = 0;
    var left = limit;
    var last_match = -1;
    while pos < input.len {
        let token: i64 = input[pos];
        pos++;
        let n, valid = length(input, pos, token >> 4, left, ws, base);
        if !valid { return false; }
        if n > input.len - pos { return goose_wire_snappy_lz::truncated(ws, base + input.len); }
        if !goose_wire_snappy_lz::literal(input[pos..pos + n], out, ws, base + pos) { return false; }
        pos += n;
        left -= n;
        if pos == input.len {
            // The low nibble of the final literal-only token is unused.
            if last_match >= 0 && (n < 5 || out.len - last_match < 12) {
                return goose_wire_snappy_lz::invalid(ws, base + pos, "invalid LZ4 final sequence");
            }
            return true;
        }
        if input.len - pos < 2 { return goose_wire_snappy_lz::truncated(ws, base + input.len); }
        let distance = binary::u16le(input, pos);
        let at = base + pos;
        pos += 2;
        let code, ok = length(input, pos, token & 15, left - 4, ws, base);
        if !ok { return false; }
        last_match = out.len;
        if !goose_wire_snappy_lz::expand(out, floor, distance, code + 4, ws, at, dictionary) { return false; }
        left -= code + 4;
    }
    return goose_wire_snappy_lz::truncated(ws, base + pos);
}
fn verify(data: const u8[:], input: const u8[:], pos: i64&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if input.len - pos < 4 { return goose_wire_snappy_lz::truncated(ws, input.len); }
    let checksum, ok = goose_wire_lz4_xxh32::hash(data, ws, pos);
    if !ok { return false; }
    if checksum != binary::u32le(input, pos) { return goose_wire_snappy_lz::invalid(ws, pos, "LZ4 XXH32 mismatch"); }
    pos += 4;
    return true;
}
fn read_frame(input: const u8[:], pos: i64&, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
              options: Decode, max_output: i64 = 0x7FFFFFFFFFFFFFFF) -> bool {
    if input.len - pos < 3 { return goose_wire_snappy_lz::truncated(ws, input.len); }
    let descriptor = pos;
    let flags = input[pos];
    let bd = input[pos + 1];
    if (flags & 0xC2) != 0x40 { return goose_wire_snappy_lz::invalid(ws, pos, "invalid LZ4 version or flags"); }
    if (bd & 0x8F) != 0 || bd < 0x40 { return goose_wire_snappy_lz::invalid(ws, pos + 1, "invalid LZ4 block descriptor"); }
    let maximum = 1 << (8 + (bd >> 4) * 2);
    pos += 2;
    let sized = (flags & 8) != 0;
    var uncompressed: u64 = 0;
    if sized {
        if input.len - pos < 8 { return goose_wire_snappy_lz::truncated(ws, input.len); }
        uncompressed = binary::u64le(input, pos);
        pos += 8;
    }
    let identified = (flags & 1) != 0;
    if identified {
        if input.len - pos < 4 { return goose_wire_snappy_lz::truncated(ws, input.len); }
        pos += 4;
    }
    if pos == input.len { return goose_wire_snappy_lz::truncated(ws, pos); }
    let checksum, ok = goose_wire_lz4_xxh32::hash(input[descriptor..pos], ws, descriptor);
    if !ok { return false; }
    if input[pos] != (checksum >> 8) as! u8 { return goose_wire_snappy_lz::invalid(ws, pos, "LZ4 header checksum mismatch"); }
    if max_output < 0 || (sized && uncompressed > max_output as u64) {
        return goose_wire_snappy_lz::invalid(ws, descriptor, "LZ4 frame exceeds declared output size");
    }
    let frame_limit = if sized { uncompressed as i64 } else { max_output };
    if identified && (!options.supplied || options.id != binary::u32le(input, pos - 4)) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability,
            (pos - 4) as u64, "required LZ4 dictionary ID not supplied");
    }
    pos++;
    let start = out.len;
    while true {
        if input.len - pos < 4 { return goose_wire_snappy_lz::truncated(ws, input.len); }
        let size_field = binary::u32le(input, pos);
        pos += 4;
        if size_field == 0 { break; }
        let stored = (size_field & 0x80000000) != 0;
        let n: i64 = size_field & 0x7FFFFFFF;
        if n > maximum { return goose_wire_snappy_lz::invalid(ws, pos - 4, "oversized LZ4 data block"); }
        if n > input.len - pos { return goose_wire_snappy_lz::truncated(ws, input.len); }
        let base = pos;
        let data = input[pos..pos + n];
        pos += n;
        if (flags & 16) != 0 && !verify(data, input, pos, ws) { return false; }
        let limit = min(maximum, frame_limit - (out.len - start));
        if stored {
            if n > limit { return goose_wire_snappy_lz::invalid(ws, base, "LZ4 block exceeds content size"); }
            if !goose_wire_snappy_lz::literal(data, out, ws, base) { return false; }
        } else {
            let floor = if (flags & 32) != 0 { out.len } else { start };
            if !decode_block(data, out, ws, base, floor, limit, options.dictionary) { return false; }
        }
        if !goose_wire_workspace::cancellation_probe(ws, 1, base as u64) { return false; }
    }
    if sized && (out.len - start) as u64 != uncompressed {
        return goose_wire_snappy_lz::invalid(ws, pos - 4, "LZ4 content size mismatch");
    }
    return (flags & 4) == 0 || verify(out[start..], input, pos, ws);
}
fn decode(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, options: Decode) -> bool {
    if options.max_output < 0 { return goose_wire_snappy_lz::invalid(ws, 0, "negative LZ4 output bound"); }
    if !options.framed { return decode_block(input, out, ws, 0, out.len, options.max_output, options.dictionary); }
    let start = out.len;
    if input.len == 0 { return goose_wire_snappy_lz::truncated(ws, 0); }
    var pos = 0;
    while pos < input.len {
        if input.len - pos < 4 { return goose_wire_snappy_lz::truncated(ws, input.len); }
        let magic = binary::u32le(input, pos);
        pos += 4;
        if magic == 0x184D2204 {
            if !read_frame(input, pos, out, ws, options, options.max_output - (out.len - start)) { return false; }
        } else if (magic & 0xFFFFFFF0) == 0x184D2A50 {
            if input.len - pos < 4 { return goose_wire_snappy_lz::truncated(ws, input.len); }
            let skip = binary::u32le(input, pos);
            pos += 4;
            if skip > input.len - pos { return goose_wire_snappy_lz::truncated(ws, input.len); }
            pos += skip;
        } else { return goose_wire_snappy_lz::invalid(ws, pos - 4, "invalid LZ4 frame magic"); }
        if !goose_wire_workspace::cancellation_probe(ws, 1, pos as u64) { return false; }
    }
    return true;
}
