import std;
import model;
import workspace;
import error;
import deflate;
namespace d = goose_wire_deflate;
namespace w = goose_wire_workspace;
namespace m = goose_wire_model;
namespace e = goose_wire_error;

fn begin(ws: w::DecodeWorkspace&) {
    assert(w::begin(ws, m::Format.Avro, ws.limits, 0));
}
fn reject(data: const u8[:], kind: d::Wrapper, category: e::Category = e::Category.Syntax,
          max_output: i64 = 0x7FFFFFFFFFFFFFFF) {
    var ws = w::DecodeWorkspace {}; begin(ws);
    assert(w::reserve(ws, 3, 0));
    var out: u8[>..<] = []; out.append("old");
    let used, ok = d::decompress(data, out, ws, kind, max_output);
    assert(!ok && used == 0 && out == "old");
    assert(ws.error.category == category && ws.error.offset <= data.len as u64);
    assert(ws.accounting.scratch_bytes == 3 && ws.accounting.scratch_components.byte_spool == 0);
    assert(ws.accounting.peak_scratch_bytes <= 3 + max_output as u64);
}
fn check(data: const u8[:], plain: const u8[:], kind: d::Wrapper) {
    var ws = w::DecodeWorkspace {}; begin(ws);
    var out: u8[>..<] = []; out.append("old");
    var input: u8[>..<] = []; input.append(data); input.append("suffix");
    let used, ok = d::decompress(input, out, ws, kind, plain.len);
    assert(ok && used == data.len as u64 && out[..3] == "old" && out[3..] == plain);
    assert(ws.state == m::State.Active && ws.accounting.scratch_bytes == plain.len as u64);
    assert(ws.accounting.input_bytes == 0 && ws.accounting.output_bytes == 0);
}
fn roundtrip(input: const u8[:], kind: d::Wrapper, bound: i64) {
    var ws = w::DecodeWorkspace {}; begin(ws);
    var wire: u8[>..<] = []; wire.append("prefix");
    let saved = w::mark(ws);
    assert(d::compress(input, wire, ws, kind));
    assert(wire[..6] == "prefix" && wire.len - 6 <= bound);
    assert(ws.accounting.scratch_bytes == (wire.len - 6) as u64);
    assert(ws.accounting.scratch_components.byte_spool == ws.accounting.scratch_bytes);
    assert(ws.accounting.input_bytes == 0 && ws.accounting.output_bytes == 0);
    check(wire[6..], input, kind);
    assert(w::restore(ws, saved) && ws.accounting.scratch_bytes == 0);
}
fn corrupt() {
    let raw = d::Wrapper.Raw;
    // Includes the code tree boundary cases in Mark Adler's infcover:
    // https://github.com/madler/zlib/blob/develop/test/infcover.c
    reject("\x07", raw);
    reject("\x01\0\0\0\0", raw);
    reject("\x01\x02\0\xfd\xffA", raw, e::Category.UnexpectedEnd);
    reject("\x03", raw, e::Category.UnexpectedEnd);
    reject("\xfc\0\0", raw);
    reject("\x04\0\xfe\xff", raw);
    reject("\x04\0\x24\x49\0", raw);
    reject("\x04\0\x24\xe9\xff\xff", raw);
    reject("\x04\0\x24\xe9\xff\x6d", raw);
    reject("\x04\x80\x49\x92\x24\x49\x92\x24\x71\xff\xff\x93\x11\0", raw);
    reject("\x04\x80\x49\x92\x24\x49\x92\x24\x0f\xb4\xff\xff\xc3\x84", raw);
    reject("\x02\x7e\xff\xff", raw);
    reject("\x1b\x07\0\0\0", raw);
    // A prefix already in out must not satisfy a distance-one match.
    reject("\x03\x02\0", raw);
    reject("\x78\x9d\x03\0\0\0\0\x01", d::Wrapper.Zlib);
    reject("\x78\x9c\x03\0\0\0\0\x02", d::Wrapper.Zlib);
    reject("\x78\x20\0\0\0\0", d::Wrapper.Zlib, e::Category.UnsupportedCapability);
    reject("\x1f\x8b\x08\x20\0\0\0\0\0\0", d::Wrapper.Gzip);
    reject("\x1f\x8b\x08\x08\0\0\0\0\0\0a", d::Wrapper.Gzip, e::Category.UnexpectedEnd);
}
fn wrappers() {
    let data = "\x1f\x8b\x08\x1f\0\0\0\0\0\xff\x05\0XY\x01\0Ua\0b\0\0\x62\xcb\x48\xcd\xc9\xc9\x57\x28\xcf\x2f\xca\x49\x01\0\x85\x11\x4a\x0d\x0b\0\0\0";
    check(data, "hello world", d::Wrapper.Gzip);
    check("\x78\x9c\xcb\x48\xcd\xc9\xc9\x57\x28\xcf\x2f\xca\x49\x01\0\x1a\x0b\x04\x5d", "hello world", d::Wrapper.Zlib);
    for i in data.len { reject(data[..i], d::Wrapper.Gzip, e::Category.UnexpectedEnd); }
    var members: u8[>..<] = []; members.append(data); members.append(data);
    check(members, "hello worldhello world", d::Wrapper.Gzip);
    reject(members, d::Wrapper.Gzip, e::Category.Syntax, 21);
    let locations: i64[3] = [21, data.len - 8, data.len - 4];
    for i in locations {
        members[data.len + i] ^= 1;
        reject(members, d::Wrapper.Gzip);
        members[data.len + i] ^= 1;
    }
}
fn limits() {
    let data = "\xed\xc0\x01\x01\0\0\0\x40\x20\xff\x57\x1b\x42\x2c\x4f";
    // Bound stored data, literal batches, and overlapping matches before
    // admitting their output, even when the scratch budget is much larger.
    reject("\x01\x03\0\xfc\xffabc", d::Wrapper.Raw, e::Category.Syntax, 2);
    reject("\x4b\x04\0", d::Wrapper.Raw, e::Category.Syntax, 0);
    reject(data, d::Wrapper.Raw, e::Category.Syntax, 515);
    var ws = w::DecodeWorkspace {}; ws.limits.scratch_bytes = 516; begin(ws);
    var out: u8[>..<] = []; out.append("p");
    let n, ok = d::inflate(data, out, ws);
    assert(ok && n == data.len as u64 && out.len == 517 && d::crc32(out[1..]) == 0xac727b17);
    let during_checksum = ws.accounting.cancellation_probe_work + 257;
    out.resize(1, 0);
    assert(w::reset(ws)); ws.limits.scratch_bytes = 515; begin(ws);
    let used, accepted = d::inflate(data, out, ws);
    assert(!accepted && used == 0 && out == "p" && ws.error.category == e::Category.LimitExceeded);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.peak_scratch_bytes > 0);
    assert(w::reset(ws)); ws.limits = m::Limits {}; ws.limits.work = 10; begin(ws);
    assert(!d::gzip("repeated repeated", out, ws) && out == "p" && ws.error.category == e::Category.LimitExceeded);
    assert(ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws)); ws.limits = m::Limits {};
    assert(w::configure_test_cancellation(ws, 256)); begin(ws);
    let cancelled, done = d::inflate(data, out, ws);
    assert(!done && cancelled == 0 && out == "p" && ws.error.category == e::Category.Cancelled);
    assert(ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws)); assert(w::configure_test_cancellation(ws, 4)); begin(ws);
    assert(!d::gzip("aaaaaa", out, ws) && out == "p" && ws.error.category == e::Category.Cancelled);
    assert(ws.accounting.scratch_bytes == 0);
    // Header strings are bounded by the work budget even without FHCRC.
    var member: u8[>..<] = []; member.append("\x1f\x8b\x08\x18\0\0\0\0\0\xff");
    member.resize(4096, 'a');
    assert(w::reset(ws)); ws.limits.work = 512; begin(ws);
    let consumed, parsed = d::gunzip(member, out, ws);
    assert(!parsed && consumed == 0 && out == "p" && ws.error.category == e::Category.LimitExceeded);
    // A cancellation during CRC verification points into the compressed
    // member, not hundreds of bytes beyond its trailer.
    member.resize(10, 0); member[3] = 0;
    member.append(data); member.append("\x17\x7b\x72\xac\x04\x02\0\0");
    assert(w::reset(ws)); ws.limits = m::Limits {};
    assert(w::configure_test_cancellation(ws, during_checksum)); begin(ws);
    let read, valid = d::gunzip(member, out, ws);
    assert(!valid && read == 0 && out == "p" && ws.error.category == e::Category.Cancelled);
    assert(ws.error.offset == (member.len - 8) as u64 && ws.accounting.scratch_bytes == 0);
}
fn main() {
    assert(d::crc32("123456789") == 0xcbf43926 && d::adler32("123456789") == 0x091e01de);
    assert(d::crc32("56789", d::crc32("1234")) == 0xcbf43926);
    assert(d::adler32("56789", d::adler32("1234")) == 0x091e01de);
    check("\x03\xfc", "", d::Wrapper.Raw);
    check("\x00\x03\0\xfc\xffabc\x03\0", "abc", d::Wrapper.Raw);
    check("\x05\xe0\x81\x91\x24\xcb\xb2\x2c\x49\xe2\x0f\x2e\x8b\x9a\x47\x56\x9f\xfb\xfe\xec\xd2\xff\x1f", "", d::Wrapper.Raw);
    corrupt(); wrappers(); limits();
    roundtrip("", d::Wrapper.Raw, 2);
    roundtrip("abc", d::Wrapper.Gzip, 23);
    roundtrip("hello world", d::Wrapper.Zlib, 19);
    var repeated: u8[>..<] = [];
    for i in 5000 { repeated.append("the same row of data.\n"); }
    roundtrip(repeated, d::Wrapper.Raw, 512);
    var noise: u8[>..<] = [];
    var state: u32 = 0x13579BDF;
    for i in 65535 { state ^= state << 13; state ^= state >> 17; state ^= state << 5; noise.push(state as! u8); }
    roundtrip(noise, d::Wrapper.Raw, 65540);
    for c in noise[32767..65535] { repeated.push(c); }
    roundtrip(repeated, d::Wrapper.Gzip, 34000);
    print("DEFLATE, gzip, zlib, checksums and rollback checks passed");
}
