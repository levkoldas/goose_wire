import std;
import model;
import error;
import workspace;
import lz4;

fn begin(ws: goose_wire_workspace::DecodeWorkspace&) {
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, ws.limits, 0));
}
fn reject(input: const u8[:], framed: bool = false, max_output: i64 = 0x7FFFFFFFFFFFFFFF) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    begin(ws);
    var out: u8[>..<] = []; out.append("prefix");
    assert(goose_wire_workspace::reserve(ws, 7, 0));
    if framed { assert(!goose_wire_lz4::decompress_frame(input, out, ws, max_output)); }
    else { assert(!goose_wire_lz4::decompress(input, out, ws, max_output)); }
    assert(ws.error.category != goose_wire_error::Category.None && ws.error.offset <= input.len as u64);
    assert(ws.state == goose_wire_model::State.Failed && out == "prefix");
    assert(ws.accounting.scratch_bytes == 7 && ws.accounting.scratch_components.byte_spool == 0);
    assert(ws.accounting.peak_scratch_bytes <= 7 + max_output as u64);
}
fn roundtrip(input: const u8[:], repetitive: bool) {
    for framed in [false, true] {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        ws.limits.input_bytes = 0; ws.limits.output_bytes = 0; begin(ws);
        assert(goose_wire_workspace::reserve(ws, 4, 0)); ws.indices.push(5);
        let saved = goose_wire_workspace::mark(ws);
        var bytes: u8[>..<] = []; bytes.push(42);
        if framed { assert(goose_wire_lz4::compress_frame(input, bytes, ws)); }
        else { assert(goose_wire_lz4::compress(input, bytes, ws)); }
        if repetitive { assert(bytes.len < input.len / 10); }
        assert(bytes[0] == 42 && ws.indices.len == 1 && ws.indices[0] == 5);
        assert(ws.accounting.scratch_bytes == 4 + (bytes.len - 1) as u64);
        var plain: u8[>..<] = []; plain.push(1);
        if framed { assert(goose_wire_lz4::decompress_frame(bytes[1..], plain, ws, input.len)); }
        else { assert(goose_wire_lz4::decompress(bytes[1..], plain, ws, input.len)); }
        assert(plain[0] == 1 && plain[1..] == input && ws.state == goose_wire_model::State.Active);
        assert(ws.accounting.scratch_bytes == 4 + (bytes.len - 1 + input.len) as u64);
        assert(ws.accounting.input_bytes == 0 && ws.accounting.output_bytes == 0);
        assert(goose_wire_workspace::restore(ws, saved) && ws.accounting.scratch_bytes == 4);
    }
}
fn main() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    begin(ws);
    var out: u8[>..<] = [];
    // liblz4 (via python-lz4) compressed frame, including size and both checksums.
    let frame = "\x04\x22\x4D\x18\x7C\x40\x30\x00\x00\x00\x00\x00\x00\x00\xCF\x0D\x00\x00\x00\x3Fabc\x03\x00\x15\x50bcabc\x90\xE0\x57\x98\x00\x00\x00\x00\x91\x93\x30\xA8";
    assert(goose_wire_lz4::decompress_frame(frame, out, ws));
    assert(out == "abcabcabcabcabcabcabcabcabcabcabcabcabcabcabcabc");
    reject(frame, true, 47);
    reject(frame[19..32], false, 42);
    for n in frame.len { reject(frame[..n], true); }
    var corrupt: u8[>..<] = []; corrupt.append(frame);
    for i in [4, 5, 14, 20, 32, 40] { corrupt[i] ^= 1; reject(corrupt, true); corrupt[i] ^= 1; }
    // Linked block using a stored prefix, empty stored block and skippable frame.
    let linked = "\x04\x22\x4D\x18\x40\x40\xC0\x03\x00\x00\x80abc\x00\x00\x00\x80\x09\x00\x00\x00\x03\x03\x00\x50abcde\x00\x00\x00\x00";
    var joined: u8[>..<] = []; joined.append(linked);
    joined.append("\x5F\x2A\x4D\x18\x02\x00\x00\x00xx"); joined.append(linked);
    assert(goose_wire_lz4::decompress_frame(joined, out, ws));
    assert(out[48..] == "abcabcabcaabcdeabcabcabcaabcde");
    // Linked frames omit the size. The outer bound spans the skippable
    // frame and must cover both the stored prefix and the overlapping run.
    reject(joined, true, 17);
    reject(joined, true, 24);
    joined[4] = 0x60; joined[6] = 0x82; reject(joined, true);
    let dict_frame = "\x04\x22\x4D\x18\x61\x40\x07\x00\x00\x00\xE3\x09\x00\x00\x00\x03\x03\x00\x50abcde\x00\x00\x00\x00";
    reject(dict_frame, true);
    assert(goose_wire_lz4::decompress_frame_with_dictionary(dict_frame, out, ws, "abc", 7));
    assert(goose_wire_lz4::decompress_with_dictionary("\x03\x03\x00\x50abcde", out, ws, "abc"));
    assert(out[78..] == "abcabcaabcdeabcabcaabcde");
    assert(goose_wire_lz4::decompress("\x3Fabc", out, ws) && out[102..] == "abc");
    reject(""); reject("\xF0\xFF"); reject("\x03\x03\x00\x50abcde"); reject("\x10a\x01");
    reject("\x13a\x00\x00\x50abcde"); reject("\x1Fa\x01\x00\xFF"); reject("\x13a\x01\x00");
    reject("\x10a\x01\x00\x50abcde"); reject("\x18a\x01\x00\x40abcd");
    reject("\x50\x2A\x4D\x18\xFF\xFF\xFF\xFF", true);
    reject("\x04\x22\x4D\x18\x60\x40\x82\x01\x00\x01\x80", true);
    reject("\x04\x22\x4D\x18\x68\x40\x0C\x00\x00\x00\x00\x00\x00\x00\x5D\x00\x00\x00\x00", true);
    var bomb: u8[>..<] = []; bomb.append("\x04\x22\x4D\x18\x60\x40\x82\x0C\x01\x00\x00\x1Fa\x01\x00");
    bomb.resize(11 + 4 + 257, 255); bomb.append("\x00\x50abcde\x00\x00\x00\x00"); reject(bomb, true);
    roundtrip("", false); roundtrip("123456789012", false); roundtrip("aaaaaaaaaaaaa", false);
    var data: u8[>..<] = [];
    for i in 22000 { data.append("abcd1234"); }
    roundtrip(data, true);
    var seed: u32 = 123;
    for i in data.len { seed = seed * 1664525 + 1013904223; data[i] = (seed >> 24) as u8; }
    roundtrip(data, false);
    // Budget just the 16 KiB index and stored frame. A speculative
    // all-literal token would add over 250 unnecessary length bytes.
    assert(goose_wire_workspace::reset(ws)); ws.limits.scratch_bytes = 16384 + 31 + 65536; begin(ws);
    var stored: u8[>..<] = [];
    assert(goose_wire_lz4::compress_frame(data[..65536], stored, ws));
    assert(stored[18] == 128 && stored[19..19 + 65536] == data[..65536]);
    assert(goose_wire_workspace::reset(ws)); ws.limits.scratch_bytes = 47; begin(ws);
    let start = out.len;
    assert(!goose_wire_lz4::decompress_frame(frame, out, ws));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && out.len == start && ws.accounting.scratch_bytes == 0);
    assert(goose_wire_workspace::reset(ws)); ws.limits = goose_wire_model::Limits {};
    assert(goose_wire_workspace::configure_test_cancellation(ws, 5000)); begin(ws);
    assert(!goose_wire_lz4::compress_frame(data, out, ws));
    assert(ws.state == goose_wire_model::State.Cancelled && ws.indices.len == 0 && out.len == start && ws.accounting.scratch_bytes == 0);
    print("LZ4 raw, framed, dictionary, checksums and rollback checks passed");
}
