// https://capnproto.org/encoding#serialization-over-a-stream
// https://github.com/capnproto/capnproto/blob/master/c++/src/capnp/serialize-packed.c++
namespace goose_wire_capnproto;
import std;
import binary;
import model;
import workspace;
import error;

struct Options {
    packed: bool = false,
    raw: bool = false, // unframed single segment (e.g. a signature preimage)
    max_segments: u32 = 511,
    traversal_words: u64 = 8388608,
    nesting_limit: u32 = 64,
    // Capability tables are out-of-band. Set their actual size when known.
    capability_count: u64 = 0x100000000,
    segment_words: u32 = 0x1FFFFFFF,
    double_far: bool = false
}
struct Segment { start: i64, end: i64 }
fn invalid(ws: goose_wire_workspace::DecodeWorkspace&, at: i64, detail: const u8[:]) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, max(0, at) as u64, detail);
}
fn misuse(ws: goose_wire_workspace::DecodeWorkspace&, detail: const u8[:]) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, detail);
}
fn mismatch(ws: goose_wire_workspace::DecodeWorkspace&, detail: const u8[:]) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, detail);
}
fn limited(ws: goose_wire_workspace::DecodeWorkspace&, at: i64, detail: const u8[:]) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, max(0, at) as u64, detail);
}
fn truncated(ws: goose_wire_workspace::DecodeWorkspace&, at: i64) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnexpectedEnd, at as u64, "incomplete Cap'n Proto message");
}
fn step(ws: goose_wire_workspace::DecodeWorkspace&, at: i64, amount: u64 = 1) -> bool {
    return goose_wire_workspace::work(ws, amount, max(0, at) as u64) &&
        goose_wire_workspace::cancellation_probe(ws, amount, max(0, at) as u64);
}
fn valid_options(ws: goose_wire_workspace::DecodeWorkspace&, options: Options) -> bool {
    if options.max_segments == 0 || options.segment_words == 0 || options.segment_words > 0x1FFFFFFF ||
       options.capability_count > 0x100000000 {
        return misuse(ws, "invalid segment or capability limits");
    }
    return step(ws, 0);
}
fn start_operation(ws: goose_wire_workspace::DecodeWorkspace&, options: Options) -> bool {
    return goose_wire_workspace::begin(ws, goose_wire_model::Format.CapnProto, ws.limits, 0) && valid_options(ws, options);
}
fn header_bytes(count: u32) -> i64 { (count as i64 / 2 + 1) * 8 }
fn header(data: const u8[:], options: Options, ws: goose_wire_workspace::DecodeWorkspace&) -> u32, bool {
    if data.len < 8 { return 0, truncated(ws, data.len); }
    let n = binary::u32le(data, 0);
    if n >= options.max_segments { return 0, limited(ws, 0, "too many message segments"); }
    if binary::u32le(data, 4) == 0 { return 0, invalid(ws, 4, "missing root pointer"); }
    return n + 1, true;
}
fn segment_end(data: const u8[:], i: i64, start: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> i64, bool {
    let at = 4 + i * 4;
    if !step(ws, at) { return 0, false; }
    let n = binary::u32le(data, at);
    if n > 0x1FFFFFFF || !goose_wire_model::within(start as u64, n as u64 * 8, 0x7FFFFFFFFFFFFFFF) {
        return 0, limited(ws, at, "segment exceeds addressable word range");
    }
    return start + n as i64 * 8, true;
}

// Incremental unpacker. At most one partial word and one run count are held
// outside the admitted contiguous image. No feed slice survives the call.
enum Status { NeedInput, ValueComplete, Error }
struct FeedResult { consumed: u64, status: Status }
enum Phase { Tag, Content, Count, Literal }
root struct Stream {
    bytes: u8[>..] = [],
    options: Options = Options {}, bound_options: Options = Options {},
    owner: u64 = 0, generation: u64 = 0,
    limits: goose_wire_model::Limits = goose_wire_model::Limits {},
    phase: Phase = Phase.Tag, tag: u8 = 0, remaining: u8 = 0,
    word: u64 = 0, shift: u32 = 0, literal: u32 = 0,
    segments: u32 = 0, expected: i64 = 0,
    complete: bool = false
}
fn begin(stream: Stream&, ws: goose_wire_workspace::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if !start_operation(ws, options) { return false; }
    init_stream(stream, ws, options);
    return true;
}
fn init_stream(stream: Stream&, ws: goose_wire_workspace::DecodeWorkspace&, options: Options) {
    stream.bytes.resize(0, 0);
    stream.options = options;
    stream.bound_options = options;
    stream.owner = ws.identity;
    stream.generation = ws.generation;
    stream.limits = ws.limits;
    stream.phase = if options.packed { Phase.Tag } else { Phase.Literal };
    stream.literal = 0; stream.word = 0; stream.shift = 0;
    stream.segments = 0; stream.expected = 0; stream.complete = false;
}
fn store_le(data: u8[:], at: i64, value: u64, size: i64 = 8) {
    for i in size { data[at + i] = (value >> (8 * i)) as! u8; }
}
fn receive_word(s: Stream&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let at = s.bytes.len;
    if s.expected != 0 && at >= s.expected { return invalid(ws, at, "packed run crosses message boundary"); }
    if s.options.raw && at / 8 >= 0x1FFFFFFF { return limited(ws, at, "raw segment too large"); }
    if !goose_wire_workspace::admit_native_bytes(ws, at as u64, 8, at as u64) ||
       !step(ws, at, 8) || !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.ByteSpool, 8, at as u64) { return false; }
    binary::write_u64le(s.bytes, s.word);
    s.word = 0; s.shift = 0;
    if s.options.raw || s.expected != 0 { return true; }
    if at == 0 {
        let n, ok = header(s.bytes, s.options, ws);
        if !ok { return false; }
        s.segments = n;
    }
    if s.bytes.len == header_bytes(s.segments) {
        var end = s.bytes.len;
        for i in s.segments as i64 {
            let next, ok = segment_end(s.bytes, i, end, ws);
            if !ok { return false; }
            end = next;
        }
        if end as u64 > ws.limits.scratch_bytes { return limited(ws, at, "message exceeds unpacked storage budget"); }
        s.expected = end;
    }
    return true;
}
fn receive_byte(s: Stream&, c: u8, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if s.phase == Phase.Tag {
        s.tag = c; s.remaining = c;
        s.phase = if c == 0 { Phase.Count } else { Phase.Content };
    } else if s.phase == Phase.Count {
        s.phase = Phase.Tag;
        if s.tag == 0 {
            for i in (c as i64 + 1) { if !receive_word(s, ws) { return false; } }
        } else if c != 0 {
            if s.expected != 0 && c as i64 * 8 > s.expected - s.bytes.len {
                return invalid(ws, s.bytes.len, "packed literal crosses message boundary");
            }
            s.literal = c; s.phase = Phase.Literal;
        }
    } else if s.phase == Phase.Content {
        while s.remaining & 1 == 0 { s.remaining >>= 1; s.shift += 8; }
        s.word |= c as u64 << s.shift;
        s.remaining >>= 1; s.shift += 8;
        if s.remaining == 0 {
            if !receive_word(s, ws) { return false; }
            s.phase = if s.tag == 255 { Phase.Count } else { Phase.Tag };
        }
    } else {
        s.word |= c as u64 << s.shift;
        s.shift += 8;
        if s.shift == 64 {
            if !receive_word(s, ws) { return false; }
            if s.options.packed {
                s.literal--;
                if s.literal == 0 { s.phase = Phase.Tag; }
            }
        }
    }
    return true;
}
fn discard(s: Stream&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if s.owner != ws.identity || s.generation != ws.generation { return misuse(ws, "stale Cap'n Proto stream"); }
    let size = s.bytes.len as u64;
    s.bytes.resize(0, 0); s.complete = false; s.owner = 0;
    return goose_wire_workspace::release_component_scratch(ws, goose_wire_model::MemoryComponent.ByteSpool, size, 0);
}
fn cancel(s: Stream&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if s.owner != ws.identity || s.generation != ws.generation ||
       (ws.state != goose_wire_model::State.Active && ws.state != goose_wire_model::State.Suspended) {
        return misuse(ws, "invalid Cap'n Proto stream cancellation");
    }
    if !discard(s, ws) { return false; }
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.Cancelled, ws.accounting.input_bytes, "stream cancelled");
}
fn feed(s: Stream&, input: const u8[:], final: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> FeedResult {
    if s.owner != ws.identity || s.generation != ws.generation ||
       (ws.state != goose_wire_model::State.Active && ws.state != goose_wire_model::State.Suspended) {
        misuse(ws, "invalid Cap'n Proto stream continuation");
        return FeedResult { 0, Status.Error };
    }
    if s.limits != ws.limits || s.options != s.bound_options {
        misuse(ws, "Cap'n Proto stream limits or options changed during decoding");
        discard(s, ws);
        return FeedResult { 0, Status.Error };
    }
    ws.state = goose_wire_model::State.Active;
    var consumed: u64 = 0;
    for c in input {
        if !goose_wire_workspace::admit_input(ws, 1, ws.accounting.input_bytes) { break; }
        consumed++;
        if !receive_byte(s, c, ws) { break; }
        if s.expected != 0 && s.bytes.len == s.expected && (!s.options.packed || s.phase == Phase.Tag) { s.complete = true; break; }
    }
    if ws.error.category == goose_wire_error::Category.None && step(ws, s.bytes.len) {
        if final && s.options.raw && s.bytes.len != 0 && s.shift == 0 && (!s.options.packed || s.phase == Phase.Tag) { s.complete = true; }
        if s.complete {
            ws.state = goose_wire_model::State.Complete;
            return FeedResult { consumed, Status.ValueComplete };
        }
        if !final {
            ws.state = goose_wire_model::State.Suspended;
            return FeedResult { consumed, Status.NeedInput };
        }
        truncated(ws, ws.accounting.input_bytes as i64);
    }
    discard(s, ws);
    return FeedResult { consumed, Status.Error };
}
fn unpack(s: Stream&, input: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, options: Options) -> bool {
    if !begin(s, ws, options) { return false; }
    return unpack_frame(s, input, ws);
}
fn unpack_frame(s: Stream&, input: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let result = feed(s, input, true, ws);
    if result.status != Status.ValueComplete { return false; }
    if result.consumed != input.len as u64 {
        discard(s, ws);
        return invalid(ws, result.consumed as i64, "trailing bytes after message");
    }
    return true;
}
fn emit(out: u8[>..<]&, data: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::admit_native_bytes(ws, out.len as u64, data.len as u64, out.len as u64) ||
       !goose_wire_workspace::admit_output(ws, data.len as u64, out.len as u64) ||
       !goose_wire_workspace::reserve_result(ws, data.len as u64, out.len as u64) { return false; }
    var at: i64 = 0;
    while at < data.len {
        let end = at + min(data.len - at, 256);
        out.append(data[at..end]);
        if !goose_wire_workspace::cancellation_probe(ws, (end - at) as u64, out.len as u64) { return false; }
        at = end;
    }
    return true;
}
// Runs stop at segment/table boundaries to interoperate with PackedInputStream
// callers reading these blocks independently. A literal run tolerates one zero
// per word; two or more zeros make another bitmap profitable.
fn emit_block(out: u8[>..<]&, data: const u8[:], packed: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !packed { return emit(out, data, ws); }
    if data.len % 8 != 0 { return misuse(ws, "packing requires whole words"); }
    var at: i64 = 0;
    while at < data.len {
        if !step(ws, at, 8) { return false; }
        var chunk: u8[..10] = [0];
        for i in 8 {
            let c = data[at + i];
            if c != 0 { chunk[0] |= 1 as u8 << i; chunk.push(c); }
        }
        at += 8;
        let start = at;
        if chunk[0] == 0 || chunk[0] == 255 {
            while at < data.len && at - start < 2040 {
                if !step(ws, at, 8) { return false; }
                if chunk[0] == 0 {
                    if binary::u64le(data, at) != 0 { break; }
                } else {
                    var zeros = 0;
                    for c in data[at..at + 8] { if c == 0 { zeros++; } }
                    if zeros >= 2 { break; }
                }
                at += 8;
            }
            chunk.push(((at - start) / 8) as u8);
        }
        if !emit(out, chunk, ws) || (chunk[0] == 255 && at > start && !emit(out, data[start..at], ws)) { return false; }
    }
    return true;
}
