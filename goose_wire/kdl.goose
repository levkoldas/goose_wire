// KDL 2.0, https://kdl.dev/spec/#section-4. Incremental scalar scanner.
// Normally retain at most one unfinished lexeme and three bytes of a split
// scalar. Options.preserve_source additionally retains the original for edits.
namespace goose_wire_kdl;
import std;
import model;
import error;
import workspace;
import tape;
import unicode;
import kdl_scalar;
import kdl_parser;
import kdl_writer;
import kdl_view;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace t = goose_wire_tape;
namespace e = goose_wire_error;
namespace u = goose_wire_unicode;

fn spool(bytes: const u8[:], ws: w::DecodeWorkspace&, at: u64) -> bool {
    if bytes.len == 0 { return true; }
    if !w::admit_native_bytes(ws, ws.bytes.len as u64, bytes.len as u64, at) ||
       !w::reserve_component(ws, m::MemoryComponent.ByteSpool, bytes.len as u64, at) { return false; }
    var pos: i64 = 0;
    while pos < bytes.len {
        let size = min(256, bytes.len - pos);
        if !w::work(ws, size as u64, at + pos as u64) { return false; }
        ws.bytes.append(bytes[pos..pos + size]);
        pos += size;
        if !w::cancellation_probe(ws, size as u64, at + pos as u64) { return false; }
    }
    return true;
}
fn lexeme(p: Parser&, chunk: const u8[:], base: u64, end: i64, string: bool,
          doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    p.lex = Lex.Idle;
    if p.start >= base { return scalar(p, chunk[((p.start - base) as i64)..end], string, doc, ws); }
    if p.preserve {
        let first = p.saved.bytes + p.start as i64;
        let last = p.saved.bytes + base as i64 + end;
        return scalar(p, ws.bytes[first..last], string, doc, ws);
    }
    if !spool(chunk[..end], ws, base) || !scalar(p, ws.bytes[p.saved.bytes..], string, doc, ws) { return false; }
    let size = (ws.bytes.len - p.saved.bytes) as u64;
    ws.bytes.resize(p.saved.bytes, 0);
    return w::release_component_scratch(ws, m::MemoryComponent.ByteSpool, size, p.start);
}
fn collecting(lex: Lex) -> bool {
    lex == Lex.Hash || lex == Lex.Word || lex == Lex.Open || lex == Lex.Body || lex == Lex.RawEnd
}
fn scan(p: Parser&, chunk: const u8[:], final: bool, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    let base = p.offset;
    var i: i64 = 0;
    var checked: i64 = 0;
    while i < chunk.len {
        let at = base + i as u64;
        // Input work is prepaid once per chunk. Leave space for a four-byte
        // scalar straddling the next cancellation boundary.
        if i - checked >= 253 {
            if !w::cancellation_probe(ws, (i - checked) as u64, at) { return false; }
            checked = i;
        }
        let c, next, ok = u::scan_scalar(chunk, i);
        if !ok {
            let b = chunk[i];
            let width = if b >= 0xC2 && b <= 0xDF { 2 } else if b >= 0xE0 && b <= 0xEF { 3 }
                else if b >= 0xF0 && b <= 0xF4 { 4 } else { 1 };
            if !final && width > chunk.len - i { p.partial.append(chunk[i..]); break; }
            return w::fail(ws, e::Category.InvalidText, at, "invalid UTF-8 in KDL");
        }
        if forbidden(c) {
            if c == 0xFEFF && at == 0 { i = next; continue; }
            return syntax(ws, at, "forbidden literal code point");
        }
        if p.cr { p.cr = false; if c == 10 { i = next; continue; } }
        if p.lex == Lex.Block {
            if p.previous == '/' && c == '*' {
                if !w::admit_depth(ws, p.comments, 1, at) { return false; }
                p.comments++; p.previous = 0;
            } else if p.previous == '*' && c == '/' {
                p.comments--; p.previous = 0;
                if p.comments == 0 { p.lex = Lex.Idle; p.separated = true; }
            } else { p.previous = c; }
            i = next; continue;
        }
        if p.lex == Lex.Line {
            if !newline(c) { i = next; continue; }
            p.lex = Lex.Idle;
        }
        if p.lex == Lex.Slash {
            if c == '*' {
                if !w::admit_depth(ws, 0, 1, at) { return false; }
                p.lex = Lex.Block; p.comments = 1; p.previous = 0;
            } else if c == '/' { p.lex = Lex.Line; }
            else if c == '-' && !p.continued {
                p.lex = Lex.Idle;
                if !punct(p, '/', at - 1, doc, ws) { return false; }
            } else { return syntax(ws, at - 1, "unexpected slash"); }
            i = next; continue;
        }
        if p.lex == Lex.Hash {
            if c == '#' { p.hashes++; i = next; continue; }
            if c == '"' { p.lex = Lex.Open; p.quotes = 1; i = next; continue; }
            if p.hashes != 1 { return syntax(ws, at, "expected raw string delimiter"); }
            p.lex = Lex.Word;
        }
        if p.lex == Lex.Word {
            if identifier_char(c) { i = next; continue; }
            if !lexeme(p, chunk, base, i, false, doc, ws) { return false; }
        }
        // Two opening quotes are ambiguous until we see the next scalar.
        if p.lex == Lex.Open {
            if c == '"' {
                p.quotes++;
                if p.quotes == 3 { p.multi = true; p.lex = Lex.Body; p.quotes = 0; }
                i = next; continue;
            }
            if p.quotes == 2 {
                if p.hashes == 0 {
                    if !lexeme(p, chunk, base, i, true, doc, ws) { return false; }
                } else { p.lex = Lex.RawEnd; p.matched = 0; }
            } else { p.lex = Lex.Body; p.quotes = 0; }
        }
        if p.lex == Lex.RawEnd {
            if c == '#' {
                p.matched++;
                if p.matched == p.hashes && !lexeme(p, chunk, base, next, true, doc, ws) { return false; }
                i = next; continue;
            }
            p.lex = Lex.Body;
            p.quotes = if p.multi && p.matched == 0 { 2 } else { 0 };
        }
        if p.lex == Lex.Body {
            if p.escaped { p.escaped = false; }
            else if c == '\\' && p.hashes == 0 { p.escaped = true; p.quotes = 0; }
            else if c == '"' {
                p.quotes++;
                if !p.multi || p.quotes == 3 {
                    if p.hashes == 0 {
                        if !lexeme(p, chunk, base, next, true, doc, ws) { return false; }
                    } else { p.lex = Lex.RawEnd; p.matched = 0; }
                }
            } else { p.quotes = 0; }
            i = next; continue;
        }
        if space(c) { p.separated = true; }
        else if c == '/' { p.lex = Lex.Slash; }
        else if newline(c) {
            p.cr = c == 13;
            if p.continued { p.continued = false; p.separated = true; }
            else if !punct(p, c, at, doc, ws) { return false; }
        } else if p.continued { return syntax(ws, at, "line continuation requires newline"); }
        else if c == '\\' { p.continued = true; }
        else if c == '#' || c == '"' || identifier_char(c) {
            p.start = at; p.multi = false; p.hashes = 0;
            if c == '#' { p.lex = Lex.Hash; p.hashes = 1; }
            else if c == '"' { p.lex = Lex.Open; p.quotes = 1; }
            else { p.lex = Lex.Word; }
        } else if !punct(p, c, at, doc, ws) { return false; }
        i = next;
    }
    p.offset += i as u64;
    if !w::cancellation_probe(ws, (i - checked) as u64, p.offset) { return false; }
    if final {
        if p.lex == Lex.Word || (p.lex == Lex.Open && p.quotes == 2 && p.hashes == 0) {
            if !lexeme(p, chunk, base, i, p.lex == Lex.Open, doc, ws) { return false; }
        } else if p.lex != Lex.Idle && p.lex != Lex.Line {
            return w::fail(ws, e::Category.UnexpectedEnd, p.offset, "incomplete KDL token");
        }
        return punct(p, 0, p.offset, doc, ws);
    }
    if collecting(p.lex) && !p.preserve {
        let begin = max(base, p.start);
        return spool(chunk[((begin - base) as i64)..i], ws, begin);
    }
    return true;
}
fn chunks(p: Parser&, input: const u8[:], final: bool, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    if !w::admit_input(ws, input.len as u64, ws.accounting.input_bytes) || !w::work(ws, input.len as u64, p.offset) { return false; }
    var start: i64 = 0;
    if p.partial.len != 0 {
        let b = p.partial[0];
        let width: i64 = if b < 0xE0 { 2 } else if b < 0xF0 { 3 } else { 4 };
        start = min(width - p.partial.len, input.len);
        p.partial.append(input[..start]);
        if p.partial.len < width && !final { return true; }
        let bytes = p.partial;
        p.partial.resize(0, 0);
        if !scan(p, bytes, final && start == input.len, doc, ws) { return false; }
        if start == input.len { return true; }
    }
    return scan(p, input[start..], final, doc, ws);
}
fn rollback(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    p.state = ws.state;
    let cleaned = t::truncate(doc, ws, 0, 0, 0);
    let restored = w::restore(ws, p.saved);
    doc.source_length = 0;
    return cleaned && restored;
}
fn initialize(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, storage: t::Storage) -> bool {
    if !t::begin(doc, ws, m::Domain.Wire, ws.options_id, storage) { return false; }
    p = Parser { state: m::State.Active, saved: w::mark(ws), generation: ws.generation, epoch: doc.epoch,
        workspace_id: ws.identity, owner_id: doc.identity, limits: ws.limits, preserve: ws.options_id == PRESERVED };
    if !open_group(LIST, false, 0, doc, ws) { rollback(p, doc, ws); return false; }
    return true;
}
fn bound(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    return p.state == m::State.Active && (ws.state == m::State.Active || ws.state == m::State.Suspended) &&
        p.workspace_id == ws.identity && p.owner_id == doc.identity && p.generation == ws.generation && p.epoch == doc.epoch;
}
fn cancel(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    if !bound(p, doc, ws) { return w::fail(ws, e::Category.APIState, p.offset, "invalid KDL parser cancellation"); }
    w::fail(ws, e::Category.Cancelled, p.offset, "KDL input cancelled");
    rollback(p, doc, ws);
    return false;
}
fn start_input(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, options: Options) -> bool {
    let ready = ws.state == m::State.Ready;
    if w::begin(ws, m::Format.KDL, ws.limits, if options.preserve_source { PRESERVED } else { 2 }) { return true; }
    if ready { t::reset(doc, ws); }
    return false;
}
fn begin(p: Parser&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    return start_input(doc, ws, options) && initialize(p, doc, ws, t::Storage.Result);
}
fn consume(p: Parser&, input: const u8[:], final: bool, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    let capture = p.preserve && (!final || ws.accounting.input_bytes != 0);
    if capture && (!w::admit_extent(ws, ws.accounting.input_bytes, input.len as u64, ws.limits.input_bytes,
        p.offset, "KDL input exceeds limit") || !spool(input, ws, ws.accounting.input_bytes)) { return false; }
    if !chunks(p, input, final, doc, ws) { return false; }
    if !final { return true; }
    if capture {
        if !t::append_bytes(doc, ws, ws.bytes[p.saved.bytes..], 0) || !w::restore(ws, p.saved) { return false; }
    } else if p.preserve && !t::append_bytes(doc, ws, input, 0) { return false; }
    return t::finalize(doc, ws);
}
fn feed(p: Parser&, input: const u8[:], final: bool, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> FeedResult {
    if p.state == m::State.Complete && ws.state == m::State.Complete && p.workspace_id == ws.identity &&
       p.generation == ws.generation && p.owner_id == doc.identity && p.epoch == doc.epoch && doc.published {
        return FeedResult { 0, Status.ValueComplete };
    }
    if !bound(p, doc, ws) {
        w::fail(ws, e::Category.APIState, p.offset, "KDL parser binding changed");
        return FeedResult { 0, Status.Error };
    }
    if ws.format != m::Format.KDL || p.limits != ws.limits || ws.options_id != doc.profile ||
       p.preserve != (ws.options_id == PRESERVED) || p.offset != ws.accounting.input_bytes - p.partial.len as u64 {
        w::fail(ws, e::Category.APIState, p.offset, "KDL parser options changed");
        rollback(p, doc, ws);
        return FeedResult { 0, Status.Error };
    }
    ws.state = m::State.Active;
    let before = ws.accounting.input_bytes;
    if !consume(p, input, final, doc, ws) {
        rollback(p, doc, ws);
        let used = min(ws.accounting.input_bytes, max(ws.error.offset, before));
        return FeedResult { used - before, Status.Error };
    }
    if !final { ws.state = m::State.Suspended; return FeedResult { input.len as u64, Status.NeedInput }; }
    p.epoch = doc.epoch;
    doc.validation_flags |= t::VALID_SYNTAX;
    p.state = m::State.Complete; ws.state = m::State.Complete;
    return FeedResult { input.len as u64, Status.ValueComplete };
}
fn parse_document(input: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    var p = Parser {};
    return begin(p, doc, ws, options) && feed(p, input, true, doc, ws).status == Status.ValueComplete;
}
// JSON-in-KDL 4.0.0: https://github.com/kdl-org/kdl/blob/main/JSON-IN-KDL.md
// Only the two node annotations disambiguate shapes. In particular, a
// property named "-" makes an object, but all-dash children imply an array.
fn jik_kind(native: t::DocumentOwner&, node: u32, end: u32, count: u64,
            annotation: i64&, ws: w::DecodeWorkspace&) -> u8, bool {
    let at = native.spans[node].start;
    while annotation < native.annotations.len && native.annotations[annotation].token < node {
        if !w::work(ws, 1, at) { return 0, false; }
        annotation++;
    }
    if annotation < native.annotations.len && native.annotations[annotation].token == node {
        let tag = native.annotations[annotation];
        annotation++;
        let name = native.bytes[(tag.type_offset as i64)..((tag.type_offset + tag.type_length) as i64)];
        if name == "object" { return m::MAP, true; }
        if name == "array" { return m::SEQUENCE, true; }
    }
    let first = node + 2;
    if first < end {
        if native.tokens[first].flags == KEY { return m::MAP, true; }
        if first + 1 == end && count == 0 { return native.tokens[first].kind, true; }
        return m::SEQUENCE, true;
    }
    if count == 0 { return 0, syntax(ws, at, "empty JiK node requires (object) or (array)"); }
    var child = end + 1;
    while child < native.tokens[node].next {
        if !w::work(ws, 1, native.spans[child].start) { return 0, false; }
        if data(native, native.tokens[child + 1]) != "-" { return m::MAP, true; }
        child = native.tokens[child].next;
    }
    return m::SEQUENCE, true;
}
// Keep the parser's exact decimal spelling and the writer's KDL non-finite
// float payloads. Only projected strings and numbers outlive the native tape.
fn jik_scalar(native: t::DocumentOwner&, index: u32, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    var tok = native.tokens[index];
    let span = native.spans[index];
    if tok.kind == m::TEXT || tok.kind == m::DECIMAL {
        let start = doc.bytes.len;
        if !t::append_bytes(doc, ws, data(native, tok), span.start, tok.kind == m::TEXT) { return false; }
        tok.a = start as u64;
    }
    tok.flags = 0;
    tok.next = doc.tokens.len as u32 + 1;
    return t::append(doc, ws, tok, span);
}
// Traverse native nodes in preorder. Each frame binds a source subtree end
// to the projected container whose next link is completed on leaving it.
fn project_jik(native: t::DocumentOwner&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    if native.tokens[0].c != 1 {
        let at = if native.tokens[0].c == 0 { native.source_length } else { native.spans[native.tokens[1].next].start };
        return syntax(ws, at, "JiK requires exactly one root node");
    }
    var node: u32 = 1;
    var annotation: i64 = 0;
    while node < native.tokens.len {
        let source = native.tokens[node];
        let span = native.spans[node];
        if !w::work(ws, 1, span.start) { return false; }
        if ws.frames.len != 0 {
            if ws.frames[ws.frames.len - 1].kind == m::MAP {
                if !jik_scalar(native, node + 1, doc, ws) { return false; }
            } else if data(native, native.tokens[node + 1]) != "-" {
                return syntax(ws, native.spans[node + 1].start, "JiK array children must be named '-'");
            }
        }
        let end = if source.a == 0 { source.next } else { node + source.a as u32 };
        let count = if source.a == 0 { 0 } else { native.tokens[end].c };
        let kind, valid = jik_kind(native, node, end, count, annotation, ws);
        if !valid { return false; }
        var entry = node + 2;
        if kind == m::MAP || kind == m::SEQUENCE {
            let object = kind == m::MAP;
            let entries = (end - entry) as u64 / (if object { 2 } else { 1 });
            if !w::admit_extent(ws, entries, count, if object { ws.limits.members } else { ws.limits.elements },
                                span.start, "too many JiK members or elements") ||
               !w::push_frame(ws, w::Frame { kind: kind, token: doc.tokens.len as u32, position: source.next }, span.start) ||
               !t::append(doc, ws, m::Token { kind: kind, c: entries + count }, span) { return false; }
            while entry < end {
                if (native.tokens[entry].flags == KEY) != object {
                    return syntax(ws, native.spans[entry].start, "JiK objects require properties and arrays require arguments");
                }
                if object {
                    if !jik_scalar(native, entry, doc, ws) { return false; }
                    entry++;
                }
                if !jik_scalar(native, entry, doc, ws) { return false; }
                entry++;
            }
        } else if !jik_scalar(native, entry, doc, ws) { return false; }
        node = if count == 0 { source.next } else { end + 1 };
        while ws.frames.len != 0 && ws.frames[ws.frames.len - 1].position == node {
            let frame = ws.frames[ws.frames.len - 1];
            doc.tokens[frame.token].next = doc.tokens.len as u32;
            if frame.kind == m::MAP && doc.tokens[frame.token].c > 1 && !unique_keys(doc, frame.token, ws) {
                if ws.error.category == e::Category.DuplicateField { ws.error.offset = doc.spans[ws.error.token].start; }
                return false;
            }
            ws.frames.pop();
            if !w::release_scratch(ws, 30, span.end) { return false; }
        }
    }
    return true;
}
fn parse_model(input: const u8[:], doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if !start_input(doc, ws, options) || !t::begin(doc, ws, m::Domain.Model, ws.options_id) { return false; }
    let saved = w::mark(ws);
    var native = t::DocumentOwner {};
    var parser = Parser {};
    // Consume the whole grammar once, but publish only the projected tape.
    let projected = initialize(parser, native, ws, t::Storage.Scratch) &&
        chunks(parser, input, true, native, ws) && project_jik(native, doc, ws);
    let released = t::reset(native, ws);
    let restored = w::restore(ws, saved);
    doc.source_length = input.len as u64;
    if !projected || !released || !restored || (options.preserve_source && !t::append_bytes(doc, ws, input, 0)) ||
       !t::finalize(doc, ws) {
        t::reset(doc, ws);
        return false;
    }
    doc.model_human_readable = true;
    doc.validation_flags |= t::VALID_SYNTAX | t::VALID_DUPLICATE_KEYS;
    ws.state = m::State.Complete;
    return true;
}

// Unlike a mutable formatted tree (https://docs.rs/kdl/latest/kdl/struct.KdlDocument.html),
// original offsets remain stable across all edits in the batch.
// Fill the gaps between ordered, nonoverlapping edits from the untouched
// source. Edit replaces a single literal (keeping its annotation and trivia);
// Change inserts, deletes or replaces arbitrary ranges, including comments
// and slashdashed material. Validate the complete candidate before publishing.
struct Edit { target: t::ValueRef, replacement: t::ValueRef }
struct Change { start: u64, end: u64, replacement: const u8[:] }
fn gap(source: const u8[:], previous: u64, start: u64, end: u64, out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    if previous > start || start > end || end > source.len as u64 {
        return w::fail(ws, e::Category.InvalidLength, start, "unordered, overlapping or out-of-range KDL edit");
    }
    return emit(out, source[(previous as i64)..(start as i64)], ws);
}
fn validate_edit(root: t::ValueRef, candidate: const u8[:], literals: bool, ws: w::DecodeWorkspace&) -> bool {
    var checked = t::DocumentOwner {};
    var parser = Parser {};
    var ok = initialize(parser, checked, ws, t::Storage.Scratch) && consume(parser, candidate, true, checked, ws);
    if ok && root.owner.domain == m::Domain.Model {
        var projected = t::DocumentOwner {};
        ok = t::begin(projected, ws, m::Domain.Model, ws.options_id, t::Storage.Scratch) &&
            project_jik(checked, projected, ws);
        // JiK 4: renaming the sole child of an implicit object to "-"
        // removes its key and turns the object into an array. A literal
        // edit cannot otherwise add or remove tokens; use Change to reshape.
        if ok && literals && projected.tokens.len != root.owner.tokens.len {
            ok = w::fail(ws, e::Category.TypeMismatch, 0, "literal edit changes JiK object into array");
        }
        if !t::reset(projected, ws) { ok = false; }
    }
    return t::reset(checked, ws) && ok;
}
fn apply(source: const u8[:], root: t::ValueRef, changes: const Change[:], out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    let start = out.len;
    var previous: u64 = 0;
    for change in changes {
        if !w::work(ws, 1, change.start) || !gap(source, previous, change.start, change.end, out, ws) ||
           !emit(out, change.replacement, ws) { return false; }
        previous = change.end;
    }
    return emit(out, source[(previous as i64)..], ws) && validate_edit(root, out[start..], false, ws);
}
fn apply(source: const u8[:], root: t::ValueRef, edits: const Edit[:], out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    let start = out.len;
    var previous: u64 = 0;
    for edit in edits {
        let target, ok = t::read(edit.target, ws);
        if !ok { return false; }
        if edit.target.owner.identity != root.owner.identity || edit.target.epoch != root.epoch || m::compound(target.kind) {
            return w::fail(ws, e::Category.APIState, previous, "KDL edit requires a scalar target in the source document");
        }
        let span, found = t::span(edit.target, ws);
        let value, valid = t::read(edit.replacement, ws);
        if !valid || !found || !gap(source, previous, span.start, span.end, out, ws) ||
           !literal(edit.replacement.owner, edit.replacement.index, out, ws) { return false; }
        previous = span.end;
    }
    return emit(out, source[(previous as i64)..], ws) && validate_edit(root, out[start..], true, ws);
}
fn write_edited<T>(root: t::ValueRef, edits: const T[:], out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    if !w::begin(ws, m::Format.KDL, ws.limits, 2) { return false; }
    let saved = w::mark(ws);
    let baseline = ws.accounting.result_bytes;
    let start = out.len;
    let source, found = original(root, ws);
    let ok = found && apply(source, root, edits, out, ws);
    return finish_output(start, saved, baseline, ok, out, ws);
}
