namespace goose_wire_toml_stream;
import std;
import model;
import error;
import workspace;
import tape;
import toml;
import toml_tree;
namespace m = goose_wire_model;
namespace e = goose_wire_error;
namespace w = goose_wire_workspace;
namespace t = goose_wire_tape;
namespace toml = goose_wire_toml;
namespace tree = goose_wire_toml_tree;

// A later header can insert children anywhere, so only publish at EOF. Parse
// completed expressions immediately; the normal profile retains at most one
// unfinished expression in addition to the index and decoded result. Source
// editing explicitly retains the whole original instead of a second buffer.
enum Status { NeedInput, ValueComplete, Error }
struct FeedResult { consumed: u64, status: Status }
struct Framer { quote: u8 = 0, open: u64 = 0 }
root struct Parser {
    state: m::State = m::State.Ready,
    options: toml::Options = toml::Options {},
    limits: m::Limits = m::Limits {},
    workspace_id: u64 = 0, generation: u64 = 0, owner_id: u64 = 0, epoch: u64 = 0,
    name_binding: u64 = 0, name_profile: m::DynamicNameProfile = m::DynamicNameProfile.HostSecret,
    saved: w::Mark = w::Mark { 0, 0, 0, 0, 0, 0, 0, 0 },
    offset: u64 = 0, base: u64 = 0, start: i64 = 0, line: i64 = 0,
    framer: Framer = Framer {},
    index: tree::Tree = tree::Tree {},
    buffer: u8[>..<] = []
}
fn clear(p: Parser&) {
    p.index.nodes.resize(0, tree::Node {});
    p.buffer.resize(0, 0);
    p.start = 0; p.line = 0;
}
fn begin(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, options: toml::Options = toml::Options {}) -> bool {
    if (p.state == m::State.Active || p.state == m::State.Suspended) && (p.workspace_id != ws.identity || p.generation == ws.generation) {
        return w::fail(ws, e::Category.APIState, 0, "TOML parser already active");
    }
    let profile = toml::profile(options);
    let ready = ws.state == m::State.Ready;
    if !w::begin(ws, m::Format.TOML, ws.limits, profile) {
        if ready { t::reset(doc, ws); }
        return false;
    }
    if !t::begin(doc, ws, m::Domain.Wire, profile) { return false; }
    clear(p);
    p.workspace_id = ws.identity; p.generation = ws.generation;
    p.owner_id = doc.identity; p.epoch = doc.epoch;
    p.options = options; p.limits = ws.limits;
    p.name_binding = ws.name_binding; p.name_profile = ws.name_profile;
    p.offset = 0; p.base = 0;
    p.saved = w::mark(ws);
    p.framer = Framer {};
    if !tree::begin(p.index, ws) { p.state = ws.state; return false; }
    p.state = m::State.Active;
    return true;
}
// Physical lines are scanned once, with lookahead bounded by the five-quote
// multiline terminator. This only detects boundaries: the shared grammar is
// always responsible for rejecting malformed strings, headers and comments.
fn line(frame: Framer&, bytes: const u8[:], ws: w::DecodeWorkspace&, origin: u64) -> bool {
    if !w::work(ws, bytes.len as u64, origin) { return false; }
    var pos = 0;
    var probed = 0;
    var multi = frame.quote != 0;
    while pos < bytes.len {
        if pos - probed >= 250 {
            if !w::cancellation_probe(ws, (pos - probed) as u64, origin + pos as u64) { return false; }
            probed = pos;
        }
        let c = bytes[pos];
        pos++;
        if frame.quote != 0 {
            if frame.quote == '"' && c == '\\' && pos < bytes.len { pos++; continue; }
            if c != frame.quote { continue; }
            if multi {
                var count = 1;
                while count < 5 && pos < bytes.len && bytes[pos] == c { pos++; count++; }
                if count < 3 { continue; }
            }
            frame.quote = 0; multi = false;
        } else if c == '#' { break; }
        else if c == '"' || c == '\'' {
            frame.quote = c;
            multi = bytes.len - pos >= 2 && bytes[pos] == c && bytes[pos + 1] == c;
            if multi { pos += 2; }
        } else if c == '[' || c == '{' {
            if !w::admit_depth(ws, frame.open, 1, origin + pos as u64 - 1) { return false; }
            frame.open++;
        } else if (c == ']' || c == '}') && frame.open != 0 { frame.open--; }
    }
    if !multi { frame.quote = 0; }
    return w::cancellation_probe(ws, (pos - probed) as u64, origin + pos as u64);
}
fn append(p: Parser&, part: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    if !w::admit_native_bytes(ws, p.buffer.len as u64, part.len as u64, p.offset) ||
       !w::reserve_component(ws, m::MemoryComponent.ByteSpool, part.len as u64, p.offset) ||
       !w::work(ws, part.len as u64, p.offset) { return false; }
    var pos = 0;
    while pos < part.len {
        let end = pos + min(256, part.len - pos);
        p.buffer.append(part[pos..end]);
        p.offset += (end - pos) as u64;
        if !w::cancellation_probe(ws, (end - pos) as u64, p.offset) { return false; }
        pos = end;
    }
    return true;
}
fn flush(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    if !tree::consume(p.index, p.buffer[p.start..], p.base, doc, ws, p.options.allow_bom) { return false; }
    p.base = p.offset;
    if p.options.preserve_source { p.start = p.buffer.len; }
    else {
        if !w::release_component_scratch(ws, m::MemoryComponent.ByteSpool, p.buffer.len as u64, p.offset) { return false; }
        p.buffer.resize(0, 0);
    }
    p.line = p.start;
    return true;
}
fn consume(p: Parser&, input: const u8[:], final: bool, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    if !w::admit_input(ws, input.len as u64, p.offset) || !w::work(ws, input.len as u64, p.offset) { return false; }
    var first = 0;
    for c, i in input {
        if (i - first) % 256 == 255 && !w::cancellation_probe(ws, 256, p.offset) { return false; }
        if c != '\n' { continue; }
        if !append(p, input[first..i + 1], ws) || !line(p.framer, p.buffer[p.line..], ws, p.base + (p.line - p.start) as u64) { return false; }
        p.line = p.buffer.len;
        if p.framer.open == 0 && p.framer.quote == 0 && !flush(p, doc, ws) { return false; }
        first = i + 1;
    }
    if first < input.len && !append(p, input[first..], ws) { return false; }
    if !final { return true; }
    if p.buffer.len != p.start && !flush(p, doc, ws) { return false; }
    return toml::publish(p.index, p.offset, p.buffer, doc, ws, p.options);
}
fn feed(p: Parser&, input: const u8[:], final: bool, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> FeedResult {
    if p.workspace_id != ws.identity || p.generation != ws.generation || p.owner_id != doc.identity || p.epoch != doc.epoch ||
       p.state == m::State.Ready || ws.retired || doc.retired {
        w::fail(ws, e::Category.APIState, p.offset, "stale TOML parser continuation");
        return FeedResult { 0, Status.Error };
    }
    if p.state == m::State.Failed || p.state == m::State.Cancelled { return FeedResult { 0, Status.Error }; }
    if p.state == m::State.Complete {
        if input.len == 0 && ws.state == p.state && doc.published { return FeedResult { 0, Status.ValueComplete }; }
        w::fail(ws, e::Category.APIState, p.offset, "TOML parser already complete");
        return FeedResult { 0, Status.Error };
    }
    let start = p.offset;
    var ok = false;
    if p.state != ws.state || p.limits != ws.limits || p.name_binding != ws.name_binding || p.name_profile != ws.name_profile ||
       ws.format != m::Format.TOML || doc.format != ws.format || doc.profile != ws.options_id || toml::profile(p.options) != ws.options_id {
        w::fail(ws, e::Category.APIState, start, "TOML operation settings changed");
    } else {
        ws.state = m::State.Active;
        ok = consume(p, input, final, doc, ws);
    }
    if !ok || final {
        clear(p);
        if !w::restore(ws, p.saved) { ok = false; }
        if ok { ws.state = m::State.Complete; }
        else { t::reset(doc, ws); }
        p.epoch = doc.epoch;
    } else { ws.state = m::State.Suspended; }
    p.state = ws.state;
    return FeedResult { p.offset - start, if !ok { Status.Error } else if final { Status.ValueComplete } else { Status.NeedInput } };
}
