namespace goose_wire_avro;
import std;
import model;
import error;
import workspace;
import tape;
import avro_schema;
import avro_binary;
import avro_encode;
import avro_decode;
import avro_ocf;
import avro_logical;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace e = goose_wire_error;
namespace t = goose_wire_tape;

// Arbitrary-chunk OCF ingress. Prefix framing scans only counts and lengths;
// the shared block reader validates actual contents exactly once. No replay
// on short reads. At most one incomplete header/block is retained between feeds.
// read_header/read_block also support independent transactional block delivery.
enum Status { NeedInput, ValueComplete, Error }
struct FeedResult { consumed: u64, status: Status }
enum Phase { Magic, Metadata, Size, KeyLength, ValueLength, HeaderSync, Count, BlockLength, BlockData, Done }
root struct Parser {
    header: u64 = 0, writer: u64 = 0, reader: u64 = 0, frame: u8[>..<] = [],
    unwrap: bool = false, phase: Phase = Phase.Magic, remaining: i64 = 4,
    entries: i64 = 0, items: u64 = 0, prefix: u8[..10] = [],
    metadata: u64 = 0, same: bool = false,
    workspace: u64 = 0, generation: u64 = 0, owner: u64 = 0, epoch: u64 = 0,
    limits: m::Limits = m::Limits {}, saved: w::Mark = w::Mark { 0, 0, 0, 0, 0, 0, 0, 0 }
}
fn begin(p: Parser&, h: Header&, writer: Schema&, reader: Schema&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, unwrap_nullable: bool = false) -> bool {
    if !w::begin(ws, m::Format.Avro, ws.limits, 1) || !t::begin(doc, ws, m::Domain.Wire, 1) { return false; }
    if p.workspace != 0 { return w::fail(ws, e::Category.APIState, 0, "OCF requires a fresh parser"); }
    if writer.identity != reader.identity && !ready(reader, ws) { return false; }
    clear_schema(writer); clear_header(h);
    p.header = h.identity; p.writer = writer.identity; p.reader = reader.identity; p.unwrap = unwrap_nullable;
    p.workspace = ws.identity; p.generation = ws.generation; p.owner = doc.identity; p.epoch = doc.epoch; p.limits = ws.limits;
    p.saved = w::mark(ws);
    if !record_start(doc, m::SEQUENCE, 0, ws) { assert(t::reset(doc, ws)); return false; }
    return true;
}
fn begin(p: Parser&, h: Header&, writer: Schema&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, unwrap_nullable: bool = false) -> bool {
    return begin(p, h, writer, writer, doc, ws, unwrap_nullable);
}
fn stage(p: Parser&, n: i64, ws: w::DecodeWorkspace&) -> bool {
    if p.phase == Phase.Metadata {
        if n == -9223372036854775807 - 1 { return w::fail(ws, e::Category.Range, 0, "metadata count overflow"); }
        if n == 0 { p.phase = Phase.HeaderSync; p.remaining = 16; return true; }
        p.entries = if n < 0 { -n } else { n };
        if !w::admit_extent(ws, p.metadata, p.entries as u64, ws.limits.members, 0, "metadata count limit") { return false; }
        p.metadata += p.entries as u64;
        p.phase = if n < 0 { Phase.Size } else { Phase.KeyLength };
    } else if p.phase == Phase.Count {
        if n <= 0 { return w::fail(ws, e::Category.InvalidLength, 0, "nonpositive Avro block count"); }
        if !w::admit_extent(ws, p.items, n as u64, ws.limits.elements, 0, "OCF object limit") { return false; }
        p.phase = Phase.BlockLength;
    } else {
        if n < 0 { return w::fail(ws, e::Category.InvalidLength, 0, "negative OCF length"); }
        if p.phase == Phase.Size { p.phase = Phase.KeyLength; }
        else if p.phase == Phase.BlockLength {
            if !w::admit_native_bytes(ws, n as u64, 16, 0) { return false; }
            p.phase = Phase.BlockData; p.remaining = n + 16;
        } else {
            if !w::admit_extent(ws, 0, n as u64, ws.limits.string_bytes, 0, "OCF metadata string limit") { return false; }
            p.remaining = n;
            if p.phase == Phase.KeyLength { p.phase = Phase.ValueLength; }
            else { p.entries--; p.phase = if p.entries == 0 { Phase.Metadata } else { Phase.KeyLength }; }
        }
    }
    return true;
}
fn framed(p: Parser&, h: Header&, writer: Schema&, reader: Schema&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    if p.phase == Phase.Magic {
        if p.frame != "Obj\x01" { return w::fail(ws, e::Category.Syntax, 0, "invalid OCF magic"); }
        p.phase = Phase.Metadata; return true;
    }
    if p.phase != Phase.HeaderSync && p.phase != Phase.BlockData { return true; }
    var at: i64 = 0;
    if p.phase == Phase.HeaderSync {
        if !parse_header(p.frame, at, h, writer, ws) { return false; }
        p.same = same_projection(writer, reader, ws);
        if ws.error.category != e::Category.None { return false; }
    } else if !parse_batch(p.frame, at, ws.accounting.input_bytes, h, writer, reader, p.same, p.unwrap, p.items, doc, ws) { return false; }
    if at != p.frame.len { return w::fail(ws, e::Category.InvalidLength, at as u64, "incomplete OCF frame"); }
    if !w::release_component_scratch(ws, m::MemoryComponent.ByteSpool, p.frame.len as u64, 0) { return false; }
    p.frame.resize(0, 0); p.phase = Phase.Count;
    return true;
}
fn feed(p: Parser&, chunk: const u8[:], final: bool, h: Header&, writer: Schema&, reader: Schema&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> FeedResult {
    if p.workspace != ws.identity || p.generation != ws.generation || p.owner != doc.identity || p.epoch != doc.epoch || p.limits != ws.limits ||
       p.header != h.identity || p.writer != writer.identity || p.reader != reader.identity ||
       p.phase == Phase.Done || doc.published || (ws.state != m::State.Active && ws.state != m::State.Suspended) {
        w::fail(ws, e::Category.APIState, 0, "stale Avro OCF continuation"); return FeedResult { 0, Status.Error };
    }
    ws.state = m::State.Active;
    defer {
        if ws.state == m::State.Failed || ws.state == m::State.Cancelled {
            p.phase = Phase.Done; p.frame.resize(0, 0); assert(t::reset(doc, ws)); abandon_header(h, writer, ws); assert(w::restore(ws, p.saved));
        }
    }
    if !w::admit_extent(ws, ws.accounting.input_bytes, p.frame.len as u64 + chunk.len as u64, ws.limits.input_bytes, 0, "OCF input limit") { return FeedResult { 0, Status.Error }; }
    var i: i64 = 0;
    while i < chunk.len {
        let take = if p.remaining == 0 { 1 } else { min(p.remaining, chunk.len - i) };
        if !w::reserve_component(ws, m::MemoryComponent.ByteSpool, take as u64, i as u64) || !copy_chunks(p.frame, chunk[i..i + take], ws) { return FeedResult { i as u64, Status.Error }; }
        i += take;
        if p.remaining > 0 {
            p.remaining -= take;
            if p.remaining == 0 && !framed(p, h, writer, reader, doc, ws) { return FeedResult { i as u64, Status.Error }; }
        } else {
            let c = chunk[i - 1]; p.prefix.push(c);
            if c < 128 || p.prefix.len == 10 {
                var pos: i64 = 0;
                let n, ok = get_long(p.prefix, pos, ws);
                if !ok || !stage(p, n, ws) { return FeedResult { i as u64, Status.Error }; }
                p.prefix.resize(0, 0);
            }
        }
    }
    if !final { ws.state = m::State.Suspended; return FeedResult { i as u64, Status.NeedInput }; }
    if p.phase != Phase.Count || p.frame.len != 0 {
        w::fail(ws, e::Category.UnexpectedEnd, ws.accounting.input_bytes + p.frame.len as u64, "unfinished OCF frame");
        return FeedResult { i as u64, Status.Error };
    }
    let length = ws.accounting.input_bytes;
    if !close(doc, 0, p.items, length, ws) || !publish(doc, length, ws) { return FeedResult { i as u64, Status.Error }; }
    p.phase = Phase.Done;
    return FeedResult { i as u64, Status.ValueComplete };
}
fn feed(p: Parser&, chunk: const u8[:], final: bool, h: Header&, writer: Schema&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> FeedResult {
    return feed(p, chunk, final, h, writer, writer, doc, ws);
}
