namespace goose_wire_ion;
import std;
import model;
import workspace;
import error;
import tape;
import unicode;
import ion_types;
import ion_symbols;
import ion_value;
import ion_text;
import ion_binary;
import ion_charset;
import ion_framer;
import ion_output;
import ion_write_binary;
import ion_write_text;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace e = goose_wire_error;
namespace t = goose_wire_tape;
namespace u = goose_wire_unicode;

// A datagram is a sequence on the tape but has no enclosing Ion container.
// The pull API below instead retains only the current top-level value and
// symbol context. Each call invalidates the previous document epoch.
enum Step { NeedInput, Value, End, Failed }
fn initialize(input: const u8[:], ws: w::DecodeWorkspace&, r: Reader&) -> bool {
    r.bin = r.options.encoding == Encoding.Binary || r.options.encoding == Encoding.Auto && begins(input, r, BVM);
    if r.bin {
        if !begins(input, r, BVM) { return syntax(ws, r, "Ion binary requires the 1.0 version marker"); }
        r.pos += 4;
    } else {
        if !u::validate_text(input, ws) { return false; }
        if begins(input, r, "\xef\xbb\xbf") { r.pos += 3; }
    }
    return true;
}
fn next_item(input: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, symbols: Parser&, r: Reader&) -> Step {
    loop {
        if !r.bin && !gap(input, ws, r) { return Step.Failed; }
        if r.pos == input.len { return Step.End; }
        if r.bin && begins(input, r, BVM) {
            if !w::work(ws, 4, r.pos as u64) || !clear_table(ws, symbols, r) { return Step.Failed; }
            r.pos += 4; continue;
        }
        let first = doc.tokens.len;
        let bytes = doc.bytes.len;
        let ok = if r.bin { binary_value(input, doc, ws, symbols, r) } else { text_value(input, doc, ws, symbols, r) };
        if !ok { return Step.Failed; }
        if doc.tokens.len == first { continue; }
        if !process_system(input, doc, ws, symbols, r, first, bytes) { return Step.Failed; }
        if doc.tokens.len != first { return Step.Value; }
    }
}
fn publish(source_length: u64, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    doc.source_length = source_length;
    doc.validation_flags = t::VALID_SYNTAX;
    return t::finalize(doc, ws);
}
fn parse_all(input: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, symbols: Parser&, r: Reader&, many: bool) -> bool {
    if !initialize(input, ws, r) { return false; }
    if many && !add(doc, ws, r, m::Token { kind: m::SEQUENCE, flags: DATAGRAM }, 0) { return false; }
    var count: u64 = 0;
    loop {
        let step = next_item(input, doc, ws, symbols, r);
        if step == Step.Failed { return false; }
        if step == Step.End { break; }
        if !many && count != 0 { return syntax(ws, r, "expected one Ion value; use parse_stream for a datagram"); }
        if many && !w::admit_extent(ws, count, 1, ws.limits.elements, r.pos as u64, "Ion datagram value limit exceeded") { return false; }
        count++;
    }
    if many {
        doc.tokens[0].c = count; doc.tokens[0].next = doc.tokens.len as u32;
        if !t::close_span(doc, ws, 0, r.pos as u64) { return false; }
    } else if count == 0 { return short_input(ws, r); }
    return true;
}
fn decode(input: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, options: Options, many: bool) -> bool {
    if !w::begin(ws, m::Format.Ion, ws.limits, 0) || !t::begin(doc, ws, m::Domain.Wire, 0) { return false; }
    let saved = w::mark(ws);
    var symbols = Parser {};
    var r = Reader { options };
    let length = input.len as u64;
    var parsed = w::admit_input(ws, length, 0) && w::work(ws, length, 0);
    if parsed {
        let width = if options.encoding == Encoding.Binary { 1 } else { text_width(input) };
        if width == 1 { parsed = parse_all(input, doc, ws, symbols, r, many); }
        else {
            parsed = wide_text(input, width, symbols, ws);
            if parsed {
                parsed = parse_all(symbols.text, doc, ws, symbols, r, many);
                if !parsed && ws.error.offset < symbols.positions.len as u64 {
                    ws.error.offset = symbols.positions[ws.error.offset as i64];
                }
                if parsed { parsed = map_spans(doc, ws, symbols.positions, 0); }
            }
        }
    }
    if !w::restore(ws, saved) || !parsed || !publish(length, doc, ws) { t::reset(doc, ws); return false; }
    ws.state = m::State.Complete;
    return true;
}
fn parse_document(input: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    return decode(input, doc, ws, options, false);
}
fn parse_stream(input: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    return decode(input, doc, ws, options, true);
}

fn append_value(root: t::ValueRef, out: u8[>..<]&, ws: w::DecodeWorkspace&, options: Options, record: bool) -> bool {
    let item, ok = t::read(root, ws);
    if !ok { return false; }
    if record && root.owner.format == m::Format.Ion && item.flags == DATAGRAM {
        return w::fail(ws, e::Category.TypeMismatch, root.index, "expected a single Ion stream value");
    }
    let saved = w::mark(ws);
    let start = out.len;
    let result_mark = ws.accounting.result_bytes;
    var plan = Plan {};
    var x = Writer { root.owner, ws, out, plan, root.index, item.next,
        root.owner.format == m::Format.Ion, options.encoding == Encoding.Binary, options.imports };
    let written = prepare(x) && (if x.bin { write_binary(x, !record) } else { write_text(x) && (!record || put(x, 10)) });
    if !w::restore(ws, saved) || !written {
        out.resize(start, 0);
        w::release_result(ws, ws.accounting.result_bytes - result_mark, 0);
        return false;
    }
    return true;
}
fn write_value(root: t::ValueRef, out: u8[>..<]&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if !w::begin(ws, m::Format.Ion, ws.limits, 0) || !append_value(root, out, ws, options, false) { return false; }
    ws.state = m::State.Complete;
    return true;
}

// Each successful write_next is one atomic record. The caller may drain
// out after any call. Output, result, element and work budgets are cumulative.
// Binary uses one BVM; fresh local symbol tables replace, never append to,
// previous tables. No record retains a reference to its source document.
root struct StreamWriter {
    options: Options = Options {}, limits: m::Limits = m::Limits {},
    binding: StreamBinding = StreamBinding {},
    identity: u64 = m::issue_identity(), workspace: u64 = 0,
    generation: u64 = 0, count: u64 = 0, active: bool = false
}
fn begin_writer(stream: StreamWriter&, out: u8[>..<]&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if stream.active || stream.identity == 0 { return w::fail(ws, e::Category.APIState, 0, "invalid Ion stream writer"); }
    if !w::begin(ws, m::Format.Ion, ws.limits, stream.identity) { return false; }
    if options.encoding == Encoding.Binary {
        if !w::admit_native_bytes(ws, out.len as u64, 4, 0) || !w::admit_output(ws, 4, 0) || !w::reserve_result(ws, 4, 0) { return false; }
        out.append(BVM);
    }
    stream.options = options; stream.limits = ws.limits;
    stream.binding = stream_binding(ws, options.encoding);
    stream.workspace = ws.identity; stream.generation = ws.generation;
    stream.count = 0; stream.active = true; ws.state = m::State.Suspended;
    return true;
}
fn resume_writer(stream: StreamWriter&, ws: w::DecodeWorkspace&) -> bool {
    if !stream.active || ws.identity != stream.workspace {
        return w::fail(ws, e::Category.APIState, 0, "stale Ion writer binding");
    }
    stream.active = false;
    if ws.format != m::Format.Ion || ws.limits != stream.limits || stream.binding != stream_binding(ws, stream.options.encoding) {
        return w::fail(ws, e::Category.APIState, 0, "Ion writer binding changed");
    }
    return w::resume(ws, stream.generation, stream.identity);
}
fn write_next(stream: StreamWriter&, root: t::ValueRef, out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    if !resume_writer(stream, ws) || !w::admit_extent(ws, stream.count, 1, ws.limits.elements, stream.count,
       "Ion stream value limit exceeded") || !append_value(root, out, ws, stream.options, true) { return false; }
    stream.count++; stream.active = true; ws.state = m::State.Suspended;
    return true;
}
fn finish_writer(stream: StreamWriter&, ws: w::DecodeWorkspace&) -> bool {
    if !resume_writer(stream, ws) || !w::work(ws, 1, stream.count) { return false; }
    ws.state = m::State.Complete;
    return true;
}

// `feed` accepts disjoint chunks. Advance by `consumed` even on Value, then
// call again (including with an empty final chunk) to drain lookahead. An
// epoch is live until the next feed. Keep one incomplete top-level value,
// one read-ahead block and (for wide text) at most one split code point.
struct FeedResult { consumed: i64, step: Step }
fn begin(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if p.state == m::State.Suspended || p.state == m::State.Active {
        return w::fail(ws, e::Category.APIState, 0, "Ion stream is active");
    }
    if !w::begin(ws, m::Format.Ion, ws.limits, 0) || !t::begin(doc, ws, m::Domain.Wire, 0) { return false; }
    p.saved = w::mark(ws);
    p.reader = Reader { options }; p.framer = Framer {};
    p.width = 0; p.origin = 0; p.limits = ws.limits;
    p.binding = stream_binding(ws, options.encoding);
    p.head = 0; p.ended = false;
    p.workspace = ws.identity; p.generation = ws.generation;
    p.owner = doc.identity; p.epoch = doc.epoch; p.state = m::State.Active;
    return true;
}
fn release_stream(p: Parser&, ws: w::DecodeWorkspace&) -> bool {
    p.buffer.resize(0, 0); p.text.resize(0, 0); p.positions.resize(0, 0);
    return clear_table(ws, p, p.reader) && w::restore(ws, p.saved);
}
fn discard(p: Parser&, bytes: i64, ws: w::DecodeWorkspace&) -> bool {
    p.head += bytes;
    p.framer = Framer {};
    if p.width != 1 {
        p.origin = p.positions[p.head];
        return w::release_scratch(ws, bytes as u64 * 9, p.origin);
    }
    p.origin += bytes as u64;
    return w::release_component_scratch(ws, m::MemoryComponent.ByteSpool, bytes as u64, p.origin);
}
// Compact once per refill, never once per scalar. The incomplete suffix
// following one or more consumed frames is <= one read-ahead block.
fn compact(p: Parser&, ws: w::DecodeWorkspace&) -> bool {
    if p.head == 0 { return true; }
    let left = (if p.width == 1 { p.buffer.len } else { p.text.len }) - p.head;
    for i in left {
        if !w::work(ws, 1, p.origin) { return false; }
        if p.width == 1 { p.buffer[i] = p.buffer[p.head + i]; }
        else { p.text[i] = p.text[p.head+i]; p.positions[i] = p.positions[p.head+i]; }
    }
    if p.width == 1 { p.buffer.resize(left, 0); }
    else {
        p.positions[left] = p.positions[p.head + left];
        p.positions.resize(left + 1, 0); p.text.resize(left, 0);
    }
    p.head = 0;
    return true;
}
fn framed_item(data: const u8[:], positions: const u64[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&,
               symbols: Parser&, r: Reader&, origin: u64) -> Step {
    r.pos = 0;
    var step = Step.Failed;
    if r.bin || positions.len != 0 || u::validate_text(data, ws) { step = next_item(data, doc, ws, symbols, r); }
    if step == Step.Failed {
        let offset = min(ws.error.offset, data.len as u64);
        ws.error.offset = if positions.len == 0 { origin + offset } else { positions[offset as i64] };
    }
    if step == Step.Value && !map_spans(doc, ws, positions, origin) { return Step.Failed; }
    return step;
}
fn poll(p: Parser&, input: const u8[:], final: bool, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, used: i64&) -> Step {
    loop {
        let eof = final && used == input.len;
        // An ASCII opener followed by a nonzero octet excludes wide text,
        // all BOMs and the binary version marker, even on a two-byte feed.
        if p.width == 0 && (p.buffer.len >= 4 || eof ||
           p.buffer.len >= 2 && p.buffer[0] > 0 && p.buffer[0] < 128 && p.buffer[1] != 0) {
            let encoding = p.reader.options.encoding;
            p.width = if encoding == Encoding.Binary { 1 } else { text_width(p.buffer) };
            p.reader.bin = encoding == Encoding.Binary || encoding == Encoding.Auto && begins(p.buffer, p.reader, BVM);
            if p.reader.bin && !begins(p.buffer, p.reader, BVM) {
                syntax(ws, p.reader, "Ion binary requires a version marker"); return Step.Failed;
            }
            if !p.reader.bin && begins(p.buffer, p.reader, "\xef\xbb\xbf") && !discard(p, 3, ws) { return Step.Failed; }
        }
        let wide = p.width != 0 && p.width != 1;
        if wide {
            if !transcode(p, ws, eof) { return Step.Failed; }
            if p.origin == 0 && begins(p.text, p.reader, "\xef\xbb\xbf") && !discard(p, 3, ws) { return Step.Failed; }
        }
        let pending = if wide { p.text[p.head..] } else { p.buffer[p.head..] };
        if p.width != 0 && pending.len != 0 {
            // A top-level whitespace prefix is complete on its own. Never
            // retain it until the next value, even across many refills.
            if !p.reader.bin && p.framer.pos == 0 && white(pending[0]) {
                var skip = 1;
                while skip < pending.len && white(pending[skip]) { skip++; }
                if !w::work(ws, skip as u64, p.origin) || !discard(p, skip, ws) { return Step.Failed; }
                continue;
            }
            let stop = if p.reader.bin { binary_boundary(pending, p.framer, eof, ws, p.origin) }
                else { text_boundary(pending, p.framer, eof, ws, p.origin) };
            if stop < 0 { return Step.Failed; }
            if stop > 0 {
                let positions = if wide { p.positions[p.head..] } else { p.positions[..0] };
                let step = framed_item(pending[..stop], positions, doc, ws, p, p.reader, p.origin);
                if step == Step.Failed || !discard(p, p.reader.pos, ws) { return Step.Failed; }
                if step == Step.Value { return Step.Value; }
                continue;
            }
        }
        if eof { return Step.End; }
        if used == input.len { return Step.NeedInput; }
        if !compact(p, ws) { return Step.Failed; }
        let size = min(256, input.len - used);
        let amount = size as u64;
        let offset = ws.accounting.input_bytes;
        if !w::admit_input(ws, amount, offset) || !w::work(ws, amount, offset) ||
           !w::admit_native_bytes(ws, p.buffer.len as u64, amount, offset) ||
           !w::reserve_component(ws, m::MemoryComponent.ByteSpool, amount, offset) { return Step.Failed; }
        p.buffer.append(input[used..used+size]); used += size;
        if !w::cancellation_probe(ws, amount, offset) { return Step.Failed; }
    }
}
fn feed(p: Parser&, input: const u8[:], final: bool, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> FeedResult {
    if p.workspace != ws.identity || p.generation != ws.generation || p.owner != doc.identity || p.epoch != doc.epoch ||
       p.state != m::State.Active && p.state != m::State.Suspended {
        w::fail(ws, e::Category.APIState, p.origin, "stale Ion stream binding"); return FeedResult { 0, Step.Failed };
    }
    var used = 0;
    var step = Step.Failed;
    if ws.state != p.state || ws.limits != p.limits || ws.format != m::Format.Ion || ws.options_id != 0 ||
       p.binding != stream_binding(ws, p.reader.options.encoding) {
        w::fail(ws, e::Category.APIState, p.origin, "Ion stream binding changed");
    } else if p.ended && (!final || input.len != 0) {
        w::fail(ws, e::Category.APIState, p.origin, "data after end of Ion stream");
    } else if (ws.state != m::State.Suspended || w::resume(ws, p.generation, 0)) &&
       (!doc.published || t::begin(doc, ws, m::Domain.Wire, 0)) && w::work(ws, 1, p.origin) {
        step = poll(p, input, final, doc, ws, used);
        p.ended = final && used == input.len;
    }
    if step == Step.Value {
        if !w::admit_extent(ws, p.reader.count, 1, ws.limits.elements, p.origin, "Ion stream value limit exceeded") ||
           !publish(p.origin, doc, ws) { step = Step.Failed; }
        else { p.reader.count++; }
    }
    if step == Step.Failed || step == Step.End {
        if !release_stream(p, ws) { step = Step.Failed; }
        if step == Step.End { ws.state = m::State.Complete; }
        else { t::reset(doc, ws); }
    } else { ws.state = m::State.Suspended; }
    p.state = ws.state; p.epoch = doc.epoch;
    return FeedResult { used, step };
}
