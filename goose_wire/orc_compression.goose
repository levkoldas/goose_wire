namespace goose_wire_orc;
import std;
import workspace;
import model;
import orc_common;
import snappy;
import deflate;
import zstd;
import lz4;
namespace w = goose_wire_workspace;

// https://orc.apache.org/specification/ORCv1/#compression
// ZLIB names a *raw* DEFLATE payload. Snappy and LZ4 use raw blocks too;
// the three-byte ORC envelope is the only layer shared across codecs.
struct Codec { kind: u8 = 0, block_size: i64 = 262144 }
fn codec_ok(codec: Codec, ws: w::DecodeWorkspace&) -> bool {
    if codec.kind == NONE { return true; }
    if codec.kind != SNAPPY && codec.kind != ZLIB && codec.kind != LZ4 && codec.kind != ZSTD {
        return unsupported(ws, "unsupported ORC compression kind");
    }
    return (codec.block_size > 0 && codec.block_size <= 0x7FFFFF) || bad(ws, 0, "invalid ORC compression block size");
}
fn compress_chunk(bytes: const u8[:], codec: Codec, encoded: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    if codec.kind == SNAPPY { return goose_wire_snappy::compress(bytes, encoded, ws); }
    if codec.kind == ZLIB { return goose_wire_deflate::deflate(bytes, encoded, ws); }
    if codec.kind == LZ4 { return goose_wire_lz4::compress(bytes, encoded, ws); }
    return goose_wire_zstd::compress(bytes, encoded, ws);
}
fn decompress_chunk(bytes: const u8[:], codec: Codec, out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    if codec.kind == SNAPPY { return goose_wire_snappy::decompress(bytes, out, ws, codec.block_size); }
    if codec.kind == ZLIB {
        let n, ok = goose_wire_deflate::inflate(bytes, out, ws, codec.block_size);
        return ok && (n == bytes.len as u64 || bad(ws, 0, "trailing ORC deflate bytes"));
    }
    if codec.kind == LZ4 { return goose_wire_lz4::decompress(bytes, out, ws, codec.block_size); }
    return goose_wire_zstd::decompress(bytes, out, ws, codec.block_size);
}
fn send_block(out: u8[>..<]&, bytes: const u8[:], temporary: bool, ws: w::DecodeWorkspace&) -> bool {
    if temporary { return scratch(out, bytes, ws); }
    return emit(out, bytes, ws);
}
fn encode_stream(out: u8[>..<]&, bytes: const u8[:], codec: Codec, temporary: bool, ws: w::DecodeWorkspace&) -> bool {
    if codec.kind == NONE { return send_block(out, bytes, temporary, ws); }
    var at = 0;
    var encoded: u8[>..<] = [];
    while at < bytes.len {
        let n = min(bytes.len - at, codec.block_size);
        let chunk = bytes[at..at+n];
        encoded.resize(0, 0);
        if n > 3 && !compress_chunk(chunk, codec, encoded, ws) { return false; }
        let stored = n <= 3 || encoded.len >= n;
        let size = if stored { n } else { encoded.len };
        let bits = size * 2 + (if stored { 1 } else { 0 });
        let header: u8[3] = [bits as! u8, (bits >> 8) as! u8, (bits >> 16) as u8];
        if !send_block(out, header, temporary, ws) { return false; }
        if stored { if !send_block(out, chunk, temporary, ws) { return false; } }
        else if !send_block(out, encoded, temporary, ws) { return false; }
        if !w::release_component_scratch(ws, goose_wire_model::MemoryComponent.ByteSpool, encoded.len as u64, at as u64) { return false; }
        at += n;
    }
    return true;
}
fn expand_stream(bytes: const u8[:], codec: Codec, out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    if codec.kind == NONE { return scratch(out, bytes, ws); }
    var at = 0;
    while at < bytes.len {
        if bytes.len - at < 3 { return bad(ws, at, "truncated ORC compression header"); }
        let bits = bytes[at] | (bytes[at+1] as i64 << 8) | (bytes[at+2] as i64 << 16);
        at += 3;
        let n = bits >> 1;
        if n > bytes.len - at || n > codec.block_size || n == 0 { return bad(ws, at, "invalid ORC block length"); }
        let chunk = bytes[at..at+n];
        if (bits & 1) != 0 { if !scratch(out, chunk, ws) { return false; } }
        else if !decompress_chunk(chunk, codec, out, ws) { return false; }
        at += n;
    }
    return true;
}
