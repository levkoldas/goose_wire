// NDJSON 1.0 §§3.1–3.2: https://github.com/ndjson/ndjson-spec
// Unlike the retained-slice JSON Lines framing API, feed consumes disjoint
// chunks. No row buffer: the same RFC 8259 grammar consumes each payload once.
namespace goose_wire_ndjson;
import std;
import model;
import workspace;
import tape;
import error;
import json_format;
import json_dialect_common;
namespace m = goose_wire_model;
namespace j = goose_wire_json;
namespace t = goose_wire_tape;
namespace w = goose_wire_workspace;
namespace e = goose_wire_error;

struct Options {
    skip_empty: bool = false,
    allow_unterminated: bool = false,
    crlf: bool = false,
    record_bytes: u64 = 67108864
}
enum Status { NeedInput, Record, End, Error }
struct FeedResult { consumed: u64, status: Status, count: u64 }
struct Parser {
    core: j::Parser = j::Parser {},
    options: Options = Options {},
    configured: Options = Options {},
    line: u64 = 1,
    start: u64 = 0,
    count: u64 = 0,
    pending_cr: bool = false,
    record: bool = false,
    collect: bool = false,
    final_remaining: i64 = -1,
    ended: bool = false
}
let scan_stops = byte_set("\r\n}");
fn begin(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, options: Options = Options {}, collect: bool = false) -> bool {
    let ready = ws.state == m::State.Ready;
    if !j::begin(p.core, doc, ws) {
        if ready && doc.published { t::reset(doc, ws); }
        return false;
    }
    ws.format = m::Format.NDJSON;
    doc.format = ws.format;
    p.options = options;
    p.configured = options;
    p.line = 1;
    p.start = 0;
    p.count = 0;
    p.pending_cr = false;
    p.record = false;
    p.collect = collect;
    p.final_remaining = -1;
    p.ended = false;
    if collect {
        p.core.embedding_depth = 1;
        return w::admit_depth(ws, 0, 1, 0) && t::append_span(doc, ws, m::Token { kind: m::SEQUENCE }, 0, 0);
    }
    return true;
}
fn close_record(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    if p.core.offset == p.start {
        return p.options.skip_empty || w::fail(ws, e::Category.Syntax, p.start, "empty NDJSON line");
    }
    if p.core.mode != 0 && !j::finish_token(p.core, doc, ws) { return false; }
    if !p.core.root_complete { return j::fail(p.core, doc, ws, e::Category.UnexpectedEnd, "unfinished NDJSON record"); }
    if !p.collect && !j::publish(p.core, doc, ws) { return false; }
    p.count++;
    if p.collect {
        p.core.root_complete = false;
        doc.tokens[0].c = p.count;
    } else {
        p.record = true;
    }
    return true;
}
fn finish_stream(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> Status {
    if p.pending_cr {
        w::fail(ws, e::Category.UnexpectedEnd, ws.accounting.input_bytes, "missing LF after CR");
        return Status.Error;
    }
    if p.core.offset > p.start {
        if !p.options.allow_unterminated {
            w::fail(ws, e::Category.UnexpectedEnd, p.core.offset, "missing final NDJSON newline");
            return Status.Error;
        }
        if !close_record(p, doc, ws) { return Status.Error; }
        p.start = p.core.offset;
        if p.record { return Status.Record; }
    }
    if p.collect {
        doc.tokens[0].next = doc.tokens.len as u32;
        if !t::close_span(doc, ws, 0, p.core.offset) || !j::publish(p.core, doc, ws) { return Status.Error; }
    }
    p.ended = true;
    ws.state = m::State.Complete;
    return Status.End;
}
fn scan(p: Parser&, input: const u8[:], final: bool, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> Status {
    var at = 0;
    while at < input.len {
        if !p.pending_cr {
            // Don't let framing prepayment mask a JSON error or move a
            // budget failure. Each byte costs at most framing + JSON + four decoded
            // bytes, except '}' which can trigger an object-wide name check.
            // End the batch there, even if the brace turns out to be quoted.
            let room = (ws.limits.work - ws.accounting.work) / 6;
            let end = at + min(max(1, min(room, 256)) as i64, input.len - at);
            let hit = find_any(input[at..end], scan_stops);
            let delimiter = hit >= 0 && input[at + hit] != '}';
            let count = if hit < 0 { end - at } else if delimiter { hit } else { hit + 1 };
            if count != 0 {
                // Empty lines do not consume an element. Reject an excess row
                // at its first payload byte, before building a partial record.
                if p.core.offset == p.start &&
                   !w::admit_extent(ws, p.count, 1, ws.limits.elements, p.start, "NDJSON record count exceeded") { return Status.Error; }
                let remaining = p.options.record_bytes - (p.core.offset - p.start);
                let n = min(count as u64, remaining);
                if !w::work(ws, n, p.core.offset) || j::feed_active(p.core, input[at..at + n as i64], false, doc, ws).status == j::Status.Error {
                    return Status.Error;
                }
                ws.state = m::State.Active;
                if n < count as u64 {
                    w::fail(ws, e::Category.LimitExceeded, p.core.offset, "NDJSON record exceeds size limit");
                    return Status.Error;
                }
                at += count;
            }
            if !delimiter { continue; }
        }
        let c = input[at];
        if p.pending_cr && c != '\n' {
            w::fail(ws, e::Category.Syntax, p.core.offset, "bare CR in NDJSON stream");
            return Status.Error;
        }
        let offset = ws.accounting.input_bytes;
        if !w::work(ws, 1, offset) || !w::admit_input(ws, 1, offset) { return Status.Error; }
        at++;
        if !w::cancellation_probe(ws, 1, ws.accounting.input_bytes) { return Status.Error; }
        if c == '\r' { p.pending_cr = true; continue; }
        if !close_record(p, doc, ws) { return Status.Error; }
        p.core.offset += if p.pending_cr { 2 } else { 1 };
        p.start = p.core.offset;
        p.pending_cr = false;
        p.line++;
        if p.record { return Status.Record; }
    }
    if final { return finish_stream(p, doc, ws); }
    ws.state = m::State.Suspended;
    return Status.NeedInput;
}
// Record publishes exactly one value, valid until the next feed. Advance by
// consumed and pass the suffix (possibly empty) again, even on a final chunk.
fn feed(p: Parser&, input: const u8[:], final: bool, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> FeedResult {
    let failed = FeedResult { 0, Status.Error, p.count };
    if !p.core.started || p.core.workspace_id != ws.identity || p.core.owner_id != doc.identity ||
       p.core.epoch != doc.epoch || p.core.generation != ws.generation {
        w::fail(ws, e::Category.APIState, p.core.offset, "stale NDJSON continuation");
        return failed;
    }
    if p.core.options_id != ws.options_id || p.core.scanner != p.core.selected_scanner ||
       p.options != p.configured || p.collect != (p.core.embedding_depth == 1) || p.core.limits != ws.limits ||
       p.core.name_profile != ws.name_profile || p.core.name_binding != ws.name_binding || ws.format != m::Format.NDJSON ||
       p.core.offset + (if p.pending_cr { 1 } else { 0 }) != ws.accounting.input_bytes {
        w::fail(ws, e::Category.APIState, p.core.offset, "stale NDJSON continuation");
        if !p.ended { j::discard_dialect(p.core, doc, ws); }
        return failed;
    }
    if ws.state == m::State.Failed || ws.state == m::State.Cancelled { return failed; }
    if p.ended {
        if input.len == 0 { return FeedResult { 0, Status.End, p.count }; }
        w::fail(ws, e::Category.APIState, p.core.offset, "input after end of NDJSON stream");
        return failed;
    }
    // Ending a non-collecting stream with an empty chunk advances neither
    // the byte offset nor the document epoch. Reject pre-End copies too.
    if !p.record && ws.state == m::State.Complete {
        w::fail(ws, e::Category.APIState, p.core.offset, "stale NDJSON continuation");
        return failed;
    }
    if p.record {
        if !t::begin(doc, ws, m::Domain.Wire, 1) { return failed; }
        p.core.epoch = doc.epoch;
        p.core.done = false;
        p.core.root_complete = false;
        p.record = false;
    }
    ws.state = m::State.Active;
    let before = ws.accounting.input_bytes;
    // A final chunk can deliver several Records. Remember its boundary,
    // not the slice: callers may split the unconsumed suffix again.
    if p.final_remaining >= 0 && (input.len > p.final_remaining || final && input.len != p.final_remaining) {
        w::fail(ws, e::Category.APIState, before, "NDJSON final chunk boundary changed");
        j::discard_dialect(p.core, doc, ws);
        return failed;
    }
    if final { p.final_remaining = input.len; }
    let status = if w::work(ws, 0, before) { scan(p, input, input.len == p.final_remaining, doc, ws) } else { Status.Error };
    let consumed = ws.accounting.input_bytes - before;
    if status == Status.Error { j::discard_dialect(p.core, doc, ws); }
    else if p.final_remaining >= 0 { p.final_remaining -= consumed as i64; }
    return FeedResult { consumed, status, p.count };
}
fn parse_document(input: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    var p = Parser {};
    return begin(p, doc, ws, options, true) && feed(p, input, true, doc, ws).status == Status.End;
}
fn write_line(value: t::ValueRef, sink: j::DialectOutput&, ws: w::DecodeWorkspace&, options: Options, embedding_depth: u32) -> bool {
    let cap = ws.limits.output_bytes;
    let start = ws.accounting.output_bytes;
    ws.limits.output_bytes = start + min(cap - start, options.record_bytes);
    let ok = j::write_walk(value, sink, ws, j::WriteOptions {}, embedding_depth);
    ws.limits.output_bytes = cap;
    return ok && j::emit(sink, if options.crlf { "\r\n" } else { "\n" }, ws);
}
fn write(root: t::ValueRef, out: u8[>..<]&, ws: w::DecodeWorkspace&, options: Options, single: bool) -> bool {
    if !w::begin(ws, m::Format.NDJSON, ws.limits, 2) { return false; }
    let prefix = out.len;
    let saved = w::mark(ws);
    let initial = ws.accounting.result_bytes;
    var sink = j::DialectOutput { out };
    let token, valid = t::read(root, ws);
    var ok = valid && w::work(ws, 1, 0);
    if ok && !single && token.kind != m::SEQUENCE && token.kind != m::TUPLE && token.kind != m::TUPLE_STRUCT {
        ok = w::fail(ws, e::Category.TypeMismatch, 0, "NDJSON requires a sequence of records");
    }
    let count: u64 = if single { 1 } else { token.c };
    if ok { ok = w::admit_extent(ws, 0, count, ws.limits.elements, 0, "NDJSON record count exceeded"); }
    // write_value mirrors the collected sequence; write_record mirrors the
    // incremental reader, which publishes each record without a wrapper.
    let embedding_depth: u32 = if single { 0 } else { 1 };
    if ok && !single {
        ok = w::admit_depth(ws, 0, embedding_depth, 0);
        if ok { ws.accounting.max_depth = max(ws.accounting.max_depth, embedding_depth); }
    }
    var index = if single { root.index } else { root.index + 1 };
    var row: u64 = 0;
    while ok && row < count {
        let value = t::ValueRef { root.owner, root.epoch, index };
        ok = write_line(value, sink, ws, options, embedding_depth);
        if !ok { j::write_error_path(root.owner, ws); break; }
        index = root.owner.tokens[index].next;
        row++;
    }
    if !w::restore(ws, saved) || !ok {
        out.resize(prefix, 0);
        w::release_result(ws, ws.accounting.result_bytes - initial, 0);
        return false;
    }
    ws.state = m::State.Complete;
    return true;
}
fn write_record(value: t::ValueRef, out: u8[>..<]&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    return write(value, out, ws, options, true);
}
fn write_value(root: t::ValueRef, out: u8[>..<]&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    return write(root, out, ws, options, false);
}
