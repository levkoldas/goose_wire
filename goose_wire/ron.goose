namespace goose_wire_ron;
import std;
import model;
import error;
import workspace;
import tape;
import unicode;
import number;
import descriptor;
import ron_parse;
import ron_write;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace e = goose_wire_error;
namespace t = goose_wire_tape;
namespace d = goose_wire_descriptor;

// https://docs.rs/crate/ron/0.12.3/source/docs/grammar.md
// A word needs one punctuation token of lookahead (Foo, Foo(...), foo:).
// Keep positions in the current chunk and spool only across chunk boundaries;
// skipped comments and whitespace are never retained. Raw delimiter matching
// counts consecutive '#' after a quote, without rescanning candidate suffixes.
fn whitespace(cp: u32) -> bool {
    return cp >= 9 && cp <= 13 || cp == 32 || cp == 0x85 || cp == 0x200E || cp == 0x200F || cp == 0x2028 || cp == 0x2029;
}
fn stash(r: Reader, ws: w::DecodeWorkspace&, pending: u8[>..<]&, input: const u8[:], base: u64) -> bool {
    if r.p.end <= base || r.p.start == r.p.end { return true; }
    var i = (max(r.p.start, base) - base) as i64;
    let end = (r.p.end - base) as i64;
    // A numeric word can still turn into a compact range. Even then it
    // holds at most two numbers and "..="; don't spool an unbounded digit
    // stream waiting for punctuation before enforcing the numeric limit.
    let first = if pending.len == 0 { input[i] } else { pending[0] };
    if first >= '0' && first <= '9' || first == '+' || first == '-' || first == '.' {
        let limit = min(ws.limits.numeric_bytes, goose_wire_number::MAX_NUMERIC_BYTES);
        if r.p.end - r.p.start > limit * 2 + 3 {
            return w::fail(ws, e::Category.LimitExceeded, r.p.start, "RON numeric word exceeds limit");
        }
    }
    if !w::admit_native_bytes(ws, pending.len as u64, (end - i) as u64, r.p.start) { return false; }
    while i < end {
        let next = i + min(256, end - i);
        let amount = (next - i) as u64;
        if !w::work(ws, amount, base + i as u64) ||
           !w::reserve_component(ws, m::MemoryComponent.ByteSpool, amount, base + i as u64) { return false; }
        pending.append(input[i..next]); i = next;
        if !w::cancellation_probe(ws, amount, base + i as u64) { return false; }
    }
    return true;
}
fn dispatch(r: Reader, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, pending: u8[>..<]&, input: const u8[:], base: u64, at: u64, c: u8) -> bool {
    var accepted = false;
    if r.p.start == r.p.end { accepted = event(r, doc, ws, "", c, at); }
    else if r.p.start >= base {
        accepted = event(r, doc, ws, input[((r.p.start - base) as i64)..((r.p.end - base) as i64)], c, at);
    } else {
        if !stash(r, ws, pending, input, base) { return false; }
        let size = pending.len as u64;
        accepted = event(r, doc, ws, pending, c, at);
        if !accepted { return false; }
        pending.resize(0, 0);
        if !w::release_component_scratch(ws, m::MemoryComponent.ByteSpool, size, at) { return false; }
    }
    r.p.start = 0; r.p.end = 0; r.p.previous = 0; r.p.hashes = 0;
    return accepted;
}
fn consume(r: Reader, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, pending: u8[>..<]&, input: const u8[:], base: u64, cp: u32, at: u64, end: u64) -> bool {
    let c = if cp < 128 { cp as u8 } else { 255 as u8 };
    let p .= r.p;
    if p.comment != 0 {
        if p.comment == 1 {
            if c == '/' { p.comment = 2; }
            else if c == '*' { p.comment = 3; p.nested = 1; }
            else { return syntax(ws, at - 1, "expected RON comment"); }
            p.previous = 0;
        } else if p.comment == 2 {
            if c == '\n' { p.comment = 0; }
        } else if p.previous == '/' && c == '*' {
            p.nested++; p.previous = 0;
        } else if p.previous == '*' && c == '/' {
            p.nested--; p.previous = 0;
            if p.nested == 0 { p.comment = 0; }
        } else { p.previous = c; }
        return true;
    }
    if p.quote != 0 {
        p.end = end;
        if p.raw {
            if c == '"' { p.matching = 1; }
            else if p.matching > 0 && c == '#' { p.matching++; }
            else { p.matching = 0; }
            if p.matching > p.hashes { p.quote = 0; p.matching = 0; }
        } else if p.escaped { p.escaped = false; }
        else if c == '\\' { p.escaped = true; }
        else if c == p.quote { p.quote = 0; }
        if p.quote == 0 { p.previous = if c == 39 { 39 } else { '"' }; }
        return true;
    }
    if whitespace(cp) { return true; }
    if c == '/' { p.comment = 1; return true; }
    let empty = p.start == p.end;
    if c == '(' || c == ')' || c == '[' || c == ']' || c == '{' || c == '}' || c == ':' || c == ',' || c == '!' ||
       c == '#' && empty || c == '=' && p.previous != '.' {
        return dispatch(r, doc, ws, pending, input, base, at, c);
    }
    if empty { p.start = at; }
    else if p.end != at || p.previous == '"' || p.previous == 39 && c != '.' {
        return syntax(ws, at, "expected RON separator");
    }
    if c == '"' || c == 39 {
        if !empty && !(c == '"' && (p.previous == 'r' || p.previous == 'b' || p.previous == '#')) &&
           !(c == 39 && p.previous == 'b') { return syntax(ws, at, "unexpected RON quote"); }
        p.quote = c; p.raw = c == '"' && (p.previous == 'r' || p.previous == '#');
    } else if c == '#' { p.hashes++; }
    p.previous = c; p.end = end;
    return true;
}
fn scan(r: Reader, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, pending: u8[>..<]&, input: const u8[:], final: bool) -> bool {
    let base = r.p.offset;
    if !w::admit_input(ws, input.len as u64, ws.limits.input_bytes) ||
       !w::work(ws, input.len as u64, base) { return false; }
    var i = 0;
    var last = 0;
    while i < input.len {
        let at = base + i as u64;
        if r.p.utf8.len != 0 || input[i] >= 128 && input.len - i < 4 {
            let start = at - r.p.utf8.len as u64;
            if r.p.utf8.len == 0 { r.p.utf8.push(input[i]); i++; }
            let lead = r.p.utf8[0];
            let count = if lead < 0xC2 || lead > 0xF4 { 1 } else if lead < 0xE0 { 2 } else if lead < 0xF0 { 3 } else { 4 };
            while i < input.len && r.p.utf8.len < count { r.p.utf8.push(input[i]); i++; }
            if r.p.utf8.len < count { break; }
            let cp, next, valid = goose_wire_unicode::scan_scalar(r.p.utf8, 0);
            if !valid { return w::fail(ws, e::Category.InvalidText, start, "invalid RON UTF-8"); }
            if !consume(r, doc, ws, pending, input, base, cp, start, base + i as u64) { return false; }
            if start < base && r.p.end > base && !stash_prefix(r, ws, pending, start, base) { return false; }
            r.p.utf8.resize(0, 0);
        } else {
            let cp, next, valid = goose_wire_unicode::scan_scalar(input, i);
            if !valid { return w::fail(ws, e::Category.InvalidText, at, "invalid RON UTF-8"); }
            if !consume(r, doc, ws, pending, input, base, cp, at, base + next as u64) { return false; }
            i = next;
        }
        r.p.offset = base + i as u64;
        if i - last >= 128 {
            if !w::cancellation_probe(ws, (i - last) as u64, r.p.offset) { return false; }
            last = i;
        }
    }
    r.p.offset = base + i as u64;
    if !w::cancellation_probe(ws, (i - last) as u64, r.p.offset) { return false; }
    if !final { return stash(r, ws, pending, input, base); }
    if r.p.utf8.len != 0 || r.p.quote != 0 || r.p.comment == 1 || r.p.comment == 3 {
        return w::fail(ws, e::Category.UnexpectedEnd, r.p.offset, "unfinished RON literal, comment or UTF-8 scalar");
    }
    if !dispatch(r, doc, ws, pending, input, base, r.p.offset, 0) { return false; }
    if r.p.attribute != 0 || ws.frames.len != 0 || doc.tokens.len == 0 {
        return w::fail(ws, e::Category.UnexpectedEnd, r.p.offset, "incomplete RON document");
    }
    doc.source_length = r.p.offset;
    doc.validation_flags = t::VALID_SYNTAX;
    return w::restore(ws, r.p.saved) && t::finalize(doc, ws);
}
fn stash_prefix(r: Reader, ws: w::DecodeWorkspace&, pending: u8[>..<]&, start: u64, base: u64) -> bool {
    let n = base - start;
    if !w::admit_native_bytes(ws, pending.len as u64, n, start) ||
       !w::reserve_component(ws, m::MemoryComponent.ByteSpool, n, start) { return false; }
    pending.append(r.p.utf8[..(n as i64)]);
    return true;
}
fn begin(parser: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    let p .= parser.progress;
    if p.state != m::State.Ready { return w::fail(ws, e::Category.APIState, 0, "RON parser is not ready"); }
    if !start_operation(ws, options) || !t::begin(doc, ws, m::Domain.Wire, options.extensions) { return false; }
    p.state = m::State.Active; p.saved = w::mark(ws); p.limits = ws.limits;
    p.workspace_id = ws.identity; p.generation = ws.generation; p.owner_id = doc.identity;
    p.epoch = doc.epoch; p.options_id = ws.options_id;
    p.name_binding = ws.name_binding; p.name_profile = ws.name_profile;
    return true;
}
fn bound(p: Progress&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    return p.workspace_id == ws.identity && p.generation == ws.generation && p.owner_id == doc.identity &&
           p.epoch == doc.epoch && ws.format == m::Format.RON && ws.limits == p.limits && ws.options_id == p.options_id &&
           ws.name_profile == p.name_profile && ws.name_binding == p.name_binding;
}
fn abandon(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    p.progress.state = ws.state;
    p.pending.resize(0, 0);
    if !w::restore(ws, p.progress.saved) || !t::reset(doc, ws) { return false; }
    p.progress.epoch = doc.epoch;
    return false;
}
fn stale(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    let saved .= p.progress;
    w::fail(ws, e::Category.APIState, saved.offset, "RON owner or operation changed");
    if saved.state == m::State.Active && saved.workspace_id == ws.identity && saved.generation == ws.generation &&
       saved.owner_id == doc.identity && saved.epoch == doc.epoch && !doc.published {
        return abandon(p, doc, ws);
    }
    return false;
}
fn cancel(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    if !bound(p.progress, doc, ws) || p.progress.state != m::State.Active {
        return stale(p, doc, ws);
    }
    w::fail(ws, e::Category.Cancelled, p.progress.offset, "RON parsing cancelled");
    return abandon(p, doc, ws);
}
fn advance(p: Parser&, input: const u8[:], final: bool, graph: d::DescriptorGraph&,
           doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> FeedResult {
    let r = Reader { p.progress, graph };
    let before = r.p.offset;
    if !bound(r.p, doc, ws) {
        stale(p, doc, ws);
        return FeedResult { 0, Status.Error };
    }
    if r.p.state == m::State.Complete { return FeedResult { 0, Status.ValueComplete }; }
    if r.p.state != m::State.Active { return FeedResult { 0, Status.Error }; }
    if r.p.root_type != DYNAMIC && p.descriptor .!= graph {
        w::fail(ws, e::Category.APIState, before, "RON descriptor changed during stream");
        abandon(p, doc, ws);
        return FeedResult { 0, Status.Error };
    }
    if ws.state != m::State.Active || !scan(r, doc, ws, p.pending, input, final) {
        if ws.error.category == e::Category.None { w::fail(ws, e::Category.APIState, before, "RON parser is inactive"); }
        abandon(p, doc, ws);
        return FeedResult { r.p.offset - before, Status.Error };
    }
    if !final { return FeedResult { input.len as u64, Status.NeedInput }; }
    r.p.state = m::State.Complete; ws.state = m::State.Complete; r.p.epoch = doc.epoch;
    return FeedResult { input.len as u64, Status.ValueComplete };
}
fn feed(p: Parser&, input: const u8[:], final: bool, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> FeedResult {
    var graph = d::DescriptorGraph {};
    return advance(p, input, final, graph, doc, ws);
}
fn parse_document(input: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    var p = Parser {};
    if !begin(p, doc, ws, options) { return false; }
    let result = feed(p, input, true, doc, ws);
    return result.status == Status.ValueComplete;
}
// Without a target, X and X(...) are observations of named syntax, never
// guessed application enum variants. Supply the descriptor for Serde's choice
// of unit/tuple/struct/newtype, numeric width, variant identity and elisions.
// As for Postcard, the caller owns the graph and keeps it immutable until
// the terminal feed. A different graph cannot resume the operation.
fn begin(p: Parser&, graph: d::DescriptorGraph&, root_type: u32,
         doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if !begin(p, doc, ws, options) { return false; }
    if root_type >= graph.types.len || root_type == DYNAMIC || !d::validate(graph, ws) {
        w::fail(ws, e::Category.APIState, 0, "invalid RON root descriptor");
        return abandon(p, doc, ws);
    }
    p.progress.root_type = root_type;
    p.descriptor .= graph;
    return true;
}
fn feed(p: Parser&, input: const u8[:], final: bool, graph: d::DescriptorGraph&,
        doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> FeedResult {
    return advance(p, input, final, graph, doc, ws);
}
fn parse_typed(input: const u8[:], graph: d::DescriptorGraph&, root_type: u32,
               doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    var p = Parser {};
    if !begin(p, graph, root_type, doc, ws, options) { return false; }
    let result = feed(p, input, true, graph, doc, ws);
    return result.status == Status.ValueComplete;
}
