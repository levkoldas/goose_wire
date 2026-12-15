import std;
import model;
import error;
import workspace;
import snappy;

fn begin(ws: goose_wire_workspace::DecodeWorkspace&) {
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, ws.limits, 0));
}
fn reject(input: const u8[:], framed: bool = false, max_output: i64 = 0x7FFFFFFFFFFFFFFF) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    begin(ws);
    var out: u8[>..<] = []; out.append("prefix");
    assert(goose_wire_workspace::reserve(ws, 7, 0));
    if framed { assert(!goose_wire_snappy::decompress_frame(input, out, ws, max_output)); }
    else { assert(!goose_wire_snappy::decompress(input, out, ws, max_output)); }
    assert(ws.error.category != goose_wire_error::Category.None && ws.error.offset <= input.len as u64);
    assert(ws.state == goose_wire_model::State.Failed && out == "prefix");
    assert(ws.accounting.scratch_bytes == 7 && ws.accounting.scratch_components.byte_spool == 0);
    assert(ws.accounting.peak_scratch_bytes <= 7 + max_output as u64);
}
fn roundtrip(input: const u8[:], repetitive: bool) {
    for framed in [false, true] {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        ws.limits.input_bytes = 0; ws.limits.output_bytes = 0; begin(ws);
        assert(goose_wire_workspace::reserve(ws, 4, 0)); ws.indices.push(777);
        let saved = goose_wire_workspace::mark(ws);
        var bytes: u8[>..<] = []; bytes.push(42);
        if framed { assert(goose_wire_snappy::compress_frame(input, bytes, ws)); }
        else { assert(goose_wire_snappy::compress(input, bytes, ws)); }
        // Exclude the caller prefix and the fixed 10+8 byte stream/chunk headers.
        let payload = bytes.len - (if framed { 19 } else { 1 });
        if repetitive { assert(payload < input.len / 5); }
        assert(bytes[0] == 42 && ws.indices.len == 1 && ws.indices[0] == 777);
        assert(ws.accounting.scratch_bytes == 4 + (bytes.len - 1) as u64);
        var plain: u8[>..<] = []; plain.push(1);
        if framed { assert(goose_wire_snappy::decompress_frame(bytes[1..], plain, ws, input.len)); }
        else { assert(goose_wire_snappy::decompress(bytes[1..], plain, ws, input.len)); }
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
    // Independent python-snappy/cramjam blocks and framed CRC32C vectors.
    let frame = "\xFF\x06\x00\x00sNaPpY\x00\x0C\x00\x00\xD5\x85\x32\xE3\x30\x08abc\xB2\x03\x00";
    var joined: u8[>..<] = []; joined.append(frame);
    joined.append("\x80\x00\x00\x00\xFE\x02\x00\x00xx");
    joined.append("\xFF\x06\x00\x00sNaPpY\x01\x07\x00\x00\x6E\x57\xF1\x21abc");
    assert(goose_wire_snappy::decompress_frame(joined, out, ws));
    assert(out == "abcabcabcabcabcabcabcabcabcabcabcabcabcabcabcabcabc");
    reject(frame[18..], false, 47);
    reject(joined, true, 47);
    reject(joined, true, 50);
    joined[joined.len - 1] = 'd'; reject(joined, true);
    assert(goose_wire_snappy::decompress("\x07\x08xab\x01\x02", out, ws));
    assert(out[51..] == "xababab");
    // COPY_4 can reach beyond a 64 KiB encoder window; long literal width 3.
    var far: u8[>..<] = []; far.append("\x85\x80\x04\xF8\x00\x00\x01abc");
    far.resize(7 + 65537, 'd'); far.append("\x0F\x01\x00\x01\x00");
    assert(goose_wire_snappy::decompress(far, out, ws) && out[out.len - 4..] == "abcd");
    for n in frame.len { if n != 10 { reject(frame[..n], true); } }
    reject("\xFF\x06\x00\x00sNaPpY\x02\x00\x00\x00", true);
    reject("\xFF\x06\x00\x00sNaPpY\x00\x07\x00\x00xxxx\x81\x80\x04", true);
    reject("\xFF\x06\x00\x00sNaPpY\xFF\x06\x00\x00sNaPPY", true);
    reject("\x80\x00\x00\x00", true);
    reject(""); reject("\xFF\xFF\xFF\xFF\x10"); reject("\x80\x80\x80\x80\x80\x00");
    reject("\x01\xFC\xFF\xFF\xFF\xFF"); reject("\x03\xF4\xFF"); reject("\x01\x00ab");
    reject("\x05\x00a\x01\x00"); reject("\x04\x01\x01"); reject("\x01\x03\x00\x00\x00");
    reject("\x04\x00a\x01\x01"); reject("\x00\x00a");
    roundtrip("", false); roundtrip("abcd", false); roundtrip("aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa", true);
    var data: u8[>..<] = [];
    for i in 22000 { data.append("abcd1234"); }
    roundtrip(data, true);
    var seed: u32 = 123;
    for i in data.len { seed = seed * 1664525 + 1013904223; data[i] = (seed >> 24) as u8; }
    roundtrip(data, false);
    // One full stored chunk plus the 16 KiB hash table fits exactly.
    // A speculative literal block would also need its varint and tag.
    assert(goose_wire_workspace::reset(ws)); ws.limits.scratch_bytes = 16384 + 18 + 65536; begin(ws);
    var stored: u8[>..<] = [];
    assert(goose_wire_snappy::compress_frame(data[..65536], stored, ws));
    assert(stored[10] == 1 && stored[18..] == data[..65536]);
    assert(goose_wire_workspace::reset(ws)); ws.limits.scratch_bytes = 47; begin(ws);
    let start = out.len;
    assert(!goose_wire_snappy::decompress_frame(frame, out, ws));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && out.len == start && ws.accounting.scratch_bytes == 0);
    assert(goose_wire_workspace::reset(ws)); ws.limits = goose_wire_model::Limits {};
    assert(goose_wire_workspace::configure_test_cancellation(ws, 5000)); begin(ws);
    assert(!goose_wire_snappy::compress_frame(data, out, ws));
    assert(ws.state == goose_wire_model::State.Cancelled && ws.indices.len == 0 && out.len == start && ws.accounting.scratch_bytes == 0);
    print("Snappy raw, framed, CRC32C and rollback checks passed");
}
