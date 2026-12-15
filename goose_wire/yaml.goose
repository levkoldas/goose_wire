// YAML 1.2.2 §9.2 https://yaml.org/spec/1.2.2/#92-streams
// A document marker is forbidden at the start of a content line even inside
// quoted or block scalars. Scan those boundaries incrementally, then compose
// one complete document. A split marker needs at most four code units of
// lookahead. No caller slice survives feed, and no partial tree is published.
namespace goose_wire_yaml;
import std;
import model;
import workspace;
import error;
import tape;
import yaml_lex;
import yaml_input;
import yaml_project;
import yaml_emit;

enum Status { NeedInput, Document, End, Error }
struct FeedResult { consumed: u64, status: Status }
root struct Stream {
    options: Options = Options {},
    buffer: u8[>..<] = [], carry: u8[..16] = [],
    enc: Encoding = Encoding.UTF8, detected: bool = false,
    position: i64 = 0, line: i64 = 0, content: bool = false,
    ignore: bool = false, suffix: bool = false,
    suspended: bool = false, done: bool = false,
    generation: u64 = 0, workspace: u64 = 0, owner: u64 = 0, epoch: u64 = 0,
    limits: goose_wire_model::Limits = goose_wire_model::Limits {},
    saved: goose_wire_workspace::Mark = goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 },
    active: Options = Options {}, base: u64 = 0
}
fn scan_frame(stream: Stream&, final: bool) -> i64 {
    let s = stream.buffer[..];
    if !stream.detected {
        if s.len < 4 && !final { return -1; }
        stream.enc = encoding(s); stream.detected = true;
    }
    let step = unit_size(stream.enc);
    while s.len - stream.position >= step {
        let i = stream.position;
        let c = unit(s, i, stream.enc);
        if i == stream.line {
            if c == 0xFEFF { stream.position += step; stream.line = stream.position; continue; }
            if step == 1 && c == 0xEF {
                if s.len - i < 3 && !final { return -1; }
                if s.len - i >= 3 && s[i+1] == 0xBB && s[i+2] == 0xBF { stream.position += 3; stream.line = stream.position; continue; }
            }
        }
        if i == stream.line && (c == '-' || c == '.') {
            if s.len - i < 4 * step && !final { return -1; }
            if s.len - i >= 3 * step && unit(s, i+step, stream.enc) == c && unit(s, i+2*step, stream.enc) == c {
                let next: u32 = if s.len-i >= 4*step { unit(s, i+3*step, stream.enc) } else { 0 };
                if next == 0 || next == 32 || next == 9 || next == 10 || next == 13 {
                    if c == '-' && stream.content { return i; }
                    if c == '.' { stream.suffix = stream.content; stream.ignore = true; }
                    else { stream.content = true; }
                    stream.position += 3 * step;
                    continue;
                }
            }
        }
        stream.position += step;
        if c == 10 || c == 13 {
            if stream.suffix { return stream.position; }
            stream.line = stream.position; stream.ignore = false;
        } else if !stream.ignore {
            if c == '#' || c == '%' && i == stream.line { stream.ignore = true; }
            else if c != 9 && c != 32 { stream.content = true; }
        }
    }
    return if final { s.len } else { -1 };
}
fn stage(stream: Stream&, ws: goose_wire_workspace::DecodeWorkspace&, amount: u64, input: bool) -> bool {
    let pos = stream.buffer.len as u64;
    return goose_wire_workspace::admit_native_bytes(ws, pos, amount, pos) &&
        (!input || goose_wire_workspace::admit_input(ws, amount, pos)) &&
        goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.ByteSpool, amount, pos);
}
fn stop_stream(stream: Stream&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, consumed: i64) -> FeedResult {
    stream.done = true; stream.suspended = false; stream.buffer.resize(0, 0);
    end_parse(doc, ws, stream.saved, false);
    return FeedResult { consumed as u64, Status.Error };
}
// Pass a ready workspace for the first call and again after each Document.
// After NeedInput, resume with the same suspended workspace and owner. Consume
// exactly result.consumed bytes from the supplied chunk, including lookahead.
// Pass final=true again with the remainder (possibly empty) until End.
fn feed(stream: Stream&, chunk: const u8[:], final: bool, doc: goose_wire_tape::DocumentOwner&,
        ws: goose_wire_workspace::DecodeWorkspace&) -> FeedResult {
    if stream.done || stream.suspended && (stream.workspace != ws.identity || stream.generation != ws.generation ||
       stream.owner != doc.identity || stream.epoch != doc.epoch || ws.format != goose_wire_model::Format.YAML) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "stale or finished YAML stream");
        return FeedResult { 0, Status.Error };
    }
    if stream.suspended {
        if stream.limits != ws.limits || stream.active != stream.options {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "YAML stream settings changed during a document");
            return stop_stream(stream, doc, ws, 0);
        }
        if !goose_wire_workspace::resume(ws, stream.generation, 1) { return FeedResult { 0, Status.Error }; }
        stream.suspended = false;
    } else {
        if !start_document(doc, ws) { return FeedResult { 0, Status.Error }; }
        stream.workspace = ws.identity; stream.generation = ws.generation; stream.owner = doc.identity; stream.epoch = doc.epoch;
        stream.saved = goose_wire_workspace::mark(ws); stream.active = stream.options;
        stream.limits = ws.limits;
        if stream.carry.len > 0 {
            if !stage(stream, ws, stream.carry.len as u64, false) { return stop_stream(stream, doc, ws, 0); }
            stream.buffer.append(stream.carry); stream.carry.resize(0, 0);
        }
    }
    if !goose_wire_workspace::work(ws, 1, stream.buffer.len as u64) { return stop_stream(stream, doc, ws, 0); }
    var i = 0;
    var cut = scan_frame(stream, final && chunk.len == 0);
    while i < chunk.len && cut < 0 {
        if !stage(stream, ws, 1, true) { return stop_stream(stream, doc, ws, i); }
        stream.buffer.push(chunk[i]); i++;
        if !goose_wire_workspace::cancellation_probe(ws, 1, stream.buffer.len as u64) { return stop_stream(stream, doc, ws, i); }
        cut = scan_frame(stream, final && i == chunk.len);
    }
    if cut < 0 {
        stream.suspended = true; ws.state = goose_wire_model::State.Suspended;
        return FeedResult { i as u64, Status.NeedInput };
    }
    if !goose_wire_workspace::admit_extent(ws, stream.base, cut as u64, 0xFFFFFFFFFFFFFFFF, 0, "YAML stream offset overflow") { return stop_stream(stream, doc, ws, i); }
    doc.source_base = stream.base;
    let ok = parse_one(stream.buffer[..cut], doc, ws, stream.active, true, stream.enc);
    if !ok { return stop_stream(stream, doc, ws, i); }
    stream.base += cut as u64;
    stream.carry.append(stream.buffer[cut..]); stream.buffer.resize(0, 0);
    stream.position = 0; stream.line = 0; stream.content = false; stream.suffix = false; stream.ignore = false;
    if !end_parse(doc, ws, stream.saved, true) { stream.done = true; return FeedResult { i as u64, Status.Error }; }
    if !doc.published { stream.done = true; return FeedResult { i as u64, Status.End }; }
    return FeedResult { i as u64, Status.Document };
}
