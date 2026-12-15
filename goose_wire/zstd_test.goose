import std;
import workspace;
import model;
import error;
import zstd;

fn start(ws: goose_wire_workspace::DecodeWorkspace&) {
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Parquet, goose_wire_model::Limits {}, 0));
}
fn round_trip(input: const u8[:], smaller: bool) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    start(ws);
    let saved = goose_wire_workspace::mark(ws);
    var encoded: u8[>..<] = [9,8];
    var decoded: u8[>..<] = [1];
    assert(goose_wire_zstd::compress(input, encoded, ws));
    assert(!smaller || encoded.len - 2 < input.len);
    assert(encoded[0] == 9 && encoded[1] == 8);
    assert(ws.accounting.scratch_bytes == (encoded.len - 2) as u64);
    if !goose_wire_zstd::decompress(encoded[2..], decoded, ws, input.len) { print(ws.error.offset, ws.error.detail); assert(false); }
    assert(decoded[0] == 1 && decoded[1..] == input);
    assert(ws.accounting.scratch_bytes == (encoded.len - 2 + input.len) as u64);
    assert(ws.accounting.scratch_components.byte_spool == ws.accounting.scratch_bytes);
    assert(ws.accounting.input_bytes == 0 && ws.accounting.output_bytes == 0 && ws.state == goose_wire_model::State.Active);
    assert(goose_wire_workspace::restore(ws, saved));
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.work > 0);
}
fn reject(input: const u8[:]) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    start(ws);
    assert(goose_wire_workspace::reserve(ws, 19, 0));
    var out: u8[>..<] = [99,98,97];
    assert(!goose_wire_zstd::decompress(input, out, ws));
    assert(out[..] == "cba" && ws.accounting.scratch_bytes == 19 && ws.accounting.scratch_components.byte_spool == 0);
    assert(ws.state == goose_wire_model::State.Failed && ws.error.offset <= input.len as u64);
}
fn failure_boundaries(input: const u8[:], encode: bool) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var out: u8[>..<] = [99,98,97];
    assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.Observe));
    start(ws);
    let success = if encode { goose_wire_zstd::compress(input, out, ws) } else { goose_wire_zstd::decompress(input, out, ws) };
    assert(success);
    let admissions = ws.test_failure_plan.admissions;
    let peak = ws.accounting.peak_scratch_bytes;
    let work = ws.accounting.work;
    out.resize(3, 0);
    // Include late checks after partial appends, FSE construction, and
    // checksum validation, without assuming any fixed admission order.
    for i in 2..(admissions as i64 + 1) {
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.FailAt, i as u64));
        start(ws);
        let ok = if encode { goose_wire_zstd::compress(input, out, ws) } else { goose_wire_zstd::decompress(input, out, ws) };
        assert(!ok && ws.test_failure_plan.fired && ws.error.category == goose_wire_error::Category.LimitExceeded);
        assert(out[..] == "cba" && ws.accounting.scratch_bytes == 0 && ws.accounting.scratch_components.byte_spool == 0);
    }
    for i in 3 {
        assert(goose_wire_workspace::reset(ws));
        if i == 0 { assert(goose_wire_workspace::configure_test_cancellation(ws, 8)); }
        start(ws);
        if i == 1 { ws.limits.scratch_bytes = peak - 1; }
        if i == 2 { ws.limits.work = work - 1; }
        let ok = if encode { goose_wire_zstd::compress(input, out, ws) } else { goose_wire_zstd::decompress(input, out, ws) };
        assert(!ok && out[..] == "cba" && ws.accounting.scratch_bytes == 0);
        if i == 0 { assert(ws.error.category == goose_wire_error::Category.Cancelled); }
        else { assert(ws.error.category == goose_wire_error::Category.LimitExceeded); }
    }
}
fn reuse() {
    // Hand-built blocks checked with upstream `zstd -d`: RLE tables
    // followed by repeat mode, then a new frame with a treeless block.
    let rle: u8[31] = [40,181,47,253,0,0,92,0,0,32,97,98,99,100,1,84,4,1,1,2,
        69,0,0,32,101,102,103,104,1,252,2];
    let huff: u8[26] = [40,181,47,253,0,0,68,0,0,130,0,1,128,16,85,1,0,
        53,0,0,131,128,0,170,1,0];
    var ws = goose_wire_workspace::DecodeWorkspace {};
    start(ws);
    var out: u8[>..<] = [];
    assert(goose_wire_zstd::decompress(rle, out, ws));
    assert(out[..] == "abcdabcdefghhhhh");
    // Like the preceding frame, these two Huffman-only blocks require
    // tables and 16 output bytes, but no duplicate literal staging area.
    let budget = ws.limits.scratch_bytes;
    ws.limits.scratch_bytes = ws.accounting.peak_scratch_bytes + 16;
    assert(goose_wire_zstd::decompress(huff, out, ws));
    ws.limits.scratch_bytes = budget;
    let expected: u8[16] = [0,1,0,1,0,1,0,1,1,0,1,0,1,0,1,0];
    assert(out[16..] == expected);
    // With no literals, repeat values 1, 2, 3 instead mean second,
    // third, first-minus-one. This crosses raw/compressed boundaries.
    let rep: u8[42] = [40,181,47,253,0,0,64,0,0,97,98,99,100,101,102,103,104,
        60,0,0,0,1,84,0,0,1,1,44,0,0,0,1,220,1,2,37,0,0,0,1,252,3];
    assert(goose_wire_zstd::decompress(rep, out, ws));
    assert(out[32..] == "abcdefghefghefghfghe");
    reject([40,181,47,253,0,0,61,0,0,0,1,84,0,1,1,3]);
    var missing: u8[>..<] = [];
    missing.append(rle[..6]); missing.append(rle[20..]); reject(missing);
    missing.resize(6, 0); missing.append(huff[17..]); reject(missing);
    var joined: u8[>..<] = [];
    joined.append(huff); joined.append(missing); reject(joined);
    joined.resize(0, 0); joined.append(rle); joined.append(rle[..6]); joined.append(rle[20..]); reject(joined);
    var bad = huff; bad[13] = 32; reject(bad);
    bad = huff; bad[15] = 0; reject(bad);
    var malformed = rle; malformed[17] = 32; reject(malformed);
    malformed = rle; malformed[15] |= 1; reject(malformed);
}
fn output_bounds() {
    // Unknown frame size, 128 KiB window, a full-size RLE block in four bytes.
    let run: u8[10] = [40,181,47,253,0,56,3,0,16,65];
    var ws = goose_wire_workspace::DecodeWorkspace {};
    start(ws);
    var out: u8[>..<] = [42];
    assert(!goose_wire_zstd::decompress(run, out, ws, 131071));
    assert(ws.error.category == goose_wire_error::Category.Syntax && out.len == 1 && ws.accounting.peak_scratch_bytes == 0);
    assert(goose_wire_workspace::reset(ws)); start(ws);
    assert(goose_wire_zstd::decompress(run, out, ws, 131072));
    assert(out.len == 131073 && out[0] == 42 && out[131072] == 65);
    // A size-bearing frame prefix consumes part of the same suffix budget.
    var joined: u8[>..<] = [40,181,47,253,32,1,9,0,0,66];
    joined.append(run);
    assert(goose_wire_workspace::reset(ws)); start(ws);
    assert(!goose_wire_zstd::decompress(joined, out, ws, 131072));
    assert(ws.error.category == goose_wire_error::Category.Syntax && out.len == 131073);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.peak_scratch_bytes == 1);
}
fn main() {
    // zstd 1.6.0 CLI -3, checksummed, unknown size, repeated offset codes.
    let wire: u8[49] = [40,181,47,253,4,88,37,1,0,152,99,111,108,117,109,110,
        58,48,48,49,47,50,49,50,49,50,49,50,47,7,0,96,11,216,7,54,3,91,192,62,176,153,139,50,7,154,217,209,76];
    let plain = "column:001/column:002/column:001/column:002/column:001/column:002/column:001/column:002/";
    reuse();
    output_bounds();
    failure_boundaries(plain, true);
    failure_boundaries(wire, false);
    var ws = goose_wire_workspace::DecodeWorkspace {};
    start(ws);
    var out: u8[>..<] = [];
    var frames: u8[>..<] = [];
    frames.append(wire); frames.append([95,42,77,24,3,0,0,0,1,2,3]); frames.append(wire);
    if !goose_wire_zstd::decompress(frames, out, ws) { print(ws.error.offset, ws.error.detail); assert(false); }
    assert(out[..plain.len] == plain && out[plain.len..] == plain);
    assert(!goose_wire_zstd::decompress(frames, out, ws, plain.len * 2 - 1));
    assert(ws.error.category == goose_wire_error::Category.Syntax && out.len == plain.len * 2);
    for i in wire.len { reject(wire[..i]); }
    frames[frames.len - 1] ^= 1; reject(frames);
    reject([40,181,47,253,32,0,7,0,0]);
    // A zero-size single segment has a zero-byte block maximum. Even an
    // empty RLE run has a stored byte, unlike an empty raw block.
    reject([40,181,47,253,32,0,3,0,0,7]);
    reject([40,181,47,253,32,3,17,0,0,1,2]);
    reject([40,181,47,253,33,0,42,1,0,0]);
    reject([40,181,47,253,40,0,1,0,0]);
    reject([80,42,77,24,255,255,255,255]);
    reject([40,181,47,253,224,255,255,255,255,255,255,255,255,1,0,0]);
    reject([40,181,47,253,0,0,61,0,0,0,1,128,15,1,0,1]);
    reject([40,181,47,253,0,0,61,0,0,0,1,84,0,2,1,4]);
    round_trip("", false);
    round_trip("tiny", false);
    round_trip(plain, true);
    var data: u8[>..<] = [];
    data.resize(131073, 45); round_trip(data, true);
    data.resize(0, 0);
    for i in 6000 { data.append("column "); data.push((i % 251) as u8); data.append(" has a repeated suffix. "); }
    round_trip(data, true);
    print("Zstandard page codec checks passed");
}
