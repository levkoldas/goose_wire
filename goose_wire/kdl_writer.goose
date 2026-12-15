namespace goose_wire_kdl;
import std;
import binary;
import model;
import error;
import workspace;
import tape;
import number;
import integer;
import unicode;
import name_index;
import stream;
import kdl_parser;
import kdl_view;
import kdl_scalar;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace t = goose_wire_tape;
namespace n = goose_wire_number;
namespace u = goose_wire_unicode;
namespace e = goose_wire_error;
namespace s = goose_wire_stream;

fn emit(out: u8[>..<]&, text: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    let at = ws.accounting.output_bytes;
    let count = text.len as u64;
    if !w::admit_native_bytes(ws, out.len as u64, count, at) || !w::admit_output(ws, count, at) { return false; }
    if ws.output_is_scratch {
        if !w::reserve_component(ws, m::MemoryComponent.ByteSpool, count, at) { return false; }
    } else if !w::reserve_result(ws, count, at) { return false; }
    var i: i64 = 0;
    while i < text.len {
        let size = min(256, text.len - i);
        out.append(text[i..i + size]);
        i += size;
        if !w::cancellation_probe(ws, size as u64, at + i as u64) { return false; }
    }
    return true;
}
fn spelling(out: u8[>..<]&, text: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    let at = ws.accounting.output_bytes;
    if !w::admit_extent(ws, 0, text.len as u64, ws.limits.string_bytes, at, "KDL text exceeds limit") { return false; }
    var i: i64 = 0;
    if text.len != 0 && !reserved(text) && !number_start(text) {
        while i < text.len {
            if !w::work(ws, 1, at) { return false; }
            let c, next, valid = u::scan_scalar(text, i);
            if !valid { return w::fail(ws, e::Category.InvalidText, at, "invalid KDL string"); }
            if forbidden(c) || !identifier_char(c) { break; }
            i = next;
        }
        if i == text.len { return emit(out, text, ws); }
    }
    if !emit(out, "\"", ws) { return false; }
    var run: i64 = 0;
    while i < text.len {
        if !w::work(ws, 1, at) { return false; }
        let c, next, valid = u::scan_scalar(text, i);
        if !valid { return w::fail(ws, e::Category.InvalidText, at, "invalid KDL string"); }
        if forbidden(c) || newline(c) || c == '"' || c == '\\' || c == 9 {
            if i > run && !emit(out, text[run..i], ws) { return false; }
            var esc: u8[..10] = [];
            esc.push('\\');
            if c == '"' || c == '\\' { esc.push(c as u8); }
            else if c == 8 { esc.push('b'); }
            else if c == 9 { esc.push('t'); }
            else if c == 10 { esc.push('n'); }
            else if c == 12 { esc.push('f'); }
            else if c == 13 { esc.push('r'); }
            else {
                esc.append("u{");
                var shift = 20;
                while shift > 0 && (c >> shift) == 0 { shift -= 4; }
                while shift >= 0 { esc.push("0123456789abcdef"[(c >> shift) & 15]); shift -= 4; }
                esc.push('}');
            }
            if !emit(out, esc, ws) { return false; }
            run = next;
        }
        i = next;
    }
    return (run == text.len || emit(out, text[run..], ws)) && emit(out, "\"", ws);
}
fn data(doc: t::DocumentOwner&, tok: m::Token) -> const u8[:] {
    return doc.bytes[(tok.a as i64)..((tok.a + tok.b) as i64)];
}
fn tag(doc: t::DocumentOwner&, index: u32, out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    if doc.annotations.len == 0 { return true; }
    let annotation, found = t::annotation(t::ValueRef { doc, doc.epoch, index }, ws);
    if !found { return ws.error.category == e::Category.None; }
    let name = doc.bytes[(annotation.type_offset as i64)..((annotation.type_offset + annotation.type_length) as i64)];
    return emit(out, "(", ws) && spelling(out, name, ws) && emit(out, ")", ws);
}
fn literal(doc: t::DocumentOwner&, index: u32, out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    let tok = doc.tokens[index];
    let kind = tok.kind;
    if kind == m::TEXT { return spelling(out, data(doc, tok), ws); }
    if kind == m::CHAR {
        var bytes: u8[..4] = [];
        return u::append_scalar(bytes, tok.a as u32) && spelling(out, bytes, ws);
    }
    if kind == m::BOOL { return emit(out, if tok.a == 0 { "#false" } else { "#true" }, ws); }
    if kind == m::NULL || kind == m::NONE || kind == m::UNIT || kind == m::UNIT_STRUCT { return emit(out, "#null", ws); }
    let at = ws.accounting.output_bytes;
    if kind == m::DECIMAL { return n::admit_bytes(0, tok.b, ws, at) && emit(out, data(doc, tok), ws); }
    var buf: u8[..48] = [];
    if kind >= m::I8 && kind <= m::I128 { goose_wire_integer::append_decimal(buf, goose_wire_integer::Int128 { tok.a, tok.b }); }
    else if kind >= m::U8 && kind <= m::U128 { goose_wire_integer::append_decimal(buf, goose_wire_integer::UInt128 { tok.a, tok.b }); }
    else if kind == m::F16 || kind == m::F32 || kind == m::F64 {
        if !w::work(ws, 64, at) { return false; }
        if kind == m::F64 {
            if !n::append_f64(buf, binary::f64_of_bits(tok.a)) {
                if tok.a & 0xFFFFFFFFFFFFF != 0 { return keyword_number("#nan", out, ws); }
                return keyword_number(if tok.a >> 63 == 0 { "#inf" } else { "#-inf" }, out, ws);
            }
        } else {
            let f = if kind == m::F16 { n::widen_half(tok.a as u16) } else { binary::f32_of_bits(tok.a as u32) };
            if !n::append_f32(buf, f) {
                let bits = binary::bits_of_f32(f);
                if bits & 0x7FFFFF != 0 { return keyword_number("#nan", out, ws); }
                return keyword_number(if bits >> 31 == 0 { "#inf" } else { "#-inf" }, out, ws);
            }
        }
    } else { return w::fail(ws, e::Category.UnsupportedCapability, at, "not a KDL scalar"); }
    return n::admit_bytes(0, buf.len as u64, ws, at) && emit(out, buf, ws);
}
fn keyword_number(text: const u8[:], out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    return n::admit_bytes(0, text.len as u64, ws, ws.accounting.output_bytes) && emit(out, text, ws);
}
fn indent(out: u8[>..<]&, width: u8, depth: i64, ws: w::DecodeWorkspace&) -> bool {
    var size = width * depth;
    let spaces = "                                                                ";
    while size > 0 {
        let amount = min(size, spaces.len);
        if !emit(out, spaces[..amount], ws) { return false; }
        size -= amount;
    }
    return true;
}
struct Walk {
    at: u32 = 0, end: u32 = 0, base: i64 = 0, native: bool = false,
    options: Options = Options {}, source_pos: i64 = 0
}
fn writer_profile(options: Options) -> u64 {
    return if options.preserve_source { PRESERVED } else { options.indent };
}
fn prepare(walk: Walk&, root: t::ValueRef, options: Options, ws: w::DecodeWorkspace&) -> bool {
    let tok, ok = t::read(root, ws);
    if !ok || !w::work(ws, 1, 0) { return false; }
    let native = root.owner.format == m::Format.KDL && root.owner.domain == m::Domain.Wire && tok.kind == m::SEQUENCE;
    walk = Walk { at: root.index, end: tok.next, base: ws.frames.len, native: native, options: options };
    if options.preserve_source {
        let source, found = original(root, ws);
        if !found || !w::admit_input(ws, source.len as u64, 0) { return false; }
        walk.source_pos = root.owner.bytes.len - source.len;
        if source.len == 0 { walk.at = walk.end; }
        return true;
    }
    if !w::admit_depth(ws, 0, 1, 0) { return false; }
    if native && tok.flags == LIST {
        if !w::admit_extent(ws, 0, tok.c, ws.limits.elements, 0, "too many KDL nodes") { return false; }
        walk.at++;
    } else if !w::admit_extent(ws, 0, 1, ws.limits.elements, 0, "KDL root node exceeds element limit") { return false; }
    return true;
}
fn open_children(walk: Walk&, tok: m::Token, out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    // Each visible indentation level represents two tape containers:
    // a list and its node. Even an explicit empty block adds a list.
    let depth = (ws.frames.len - walk.base) as u64;
    if !w::admit_depth(ws, 2 * depth, 3, ws.accounting.output_bytes) { return false; }
    walk.at++;
    if tok.c == 0 { return emit(out, " {}\n", ws); }
    return w::push_frame(ws, w::Frame { kind: tok.kind, token: tok.next }, ws.accounting.output_bytes) && emit(out, " {\n", ws);
}
fn node(walk: Walk&, doc: t::DocumentOwner&, out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    let item = doc.tokens[walk.at];
    if item.kind != m::SEQUENCE || item.flags != NODE || item.c == 0 || doc.tokens[walk.at + 1].kind != m::TEXT {
        return w::fail(ws, e::Category.TypeMismatch, ws.accounting.output_bytes, "expected KDL node");
    }
    if !tag(doc, walk.at, out, ws) || !literal(doc, walk.at + 1, out, ws) { return false; }
    walk.at += 2;
    var args: u64 = 0;
    var props: u64 = 0;
    while walk.at < item.next {
        let tok = doc.tokens[walk.at];
        let at = ws.accounting.output_bytes;
        if tok.kind == m::SEQUENCE {
            if tok.flags != LIST || tok.next != item.next { return w::fail(ws, e::Category.TypeMismatch, at, "expected final KDL child list"); }
            return w::admit_extent(ws, 0, tok.c, ws.limits.elements, at, "too many KDL nodes") && open_children(walk, tok, out, ws);
        }
        if !emit(out, " ", ws) { return false; }
        if tok.flags == KEY {
            if tok.kind != m::TEXT || walk.at + 1 == item.next { return w::fail(ws, e::Category.TypeMismatch, at, "invalid KDL property"); }
            if !w::admit_extent(ws, props, 1, ws.limits.members, at, "too many KDL properties") ||
               !literal(doc, walk.at, out, ws) || !emit(out, "=", ws) { return false; }
            props++; walk.at++;
        } else {
            if !w::admit_extent(ws, args, 1, ws.limits.elements, at, "too many KDL arguments") { return false; }
            args++;
        }
        if !tag(doc, walk.at, out, ws) || !literal(doc, walk.at, out, ws) { return false; }
        walk.at++;
    }
    return emit(out, "\n", ws);
}
// For non-KDL Model/Wire data use JSON-in-KDL 4.0.0. Explicit (object)
// and (array) disambiguate empty containers and a sole key named "-".
// https://github.com/kdl-org/kdl/blob/main/JSON-IN-KDL.md
fn unique_keys(doc: t::DocumentOwner&, index: u32, ws: w::DecodeWorkspace&) -> bool {
    let saved = w::mark(ws);
    let end = doc.tokens[index].next;
    var i = index + 1;
    while i < end {
        if doc.tokens[i].kind != m::TEXT { return w::fail(ws, e::Category.TypeMismatch, ws.accounting.output_bytes, "JiK keys require text"); }
        if !w::reserve_component(ws, m::MemoryComponent.DuplicateIndexes, 4, ws.accounting.output_bytes) { return false; }
        ws.indices.push(i);
        i = doc.tokens[i + 1].next;
    }
    return goose_wire_name_index::check(doc, ws, saved.indices, ws.indices.len, ws.accounting.output_bytes) && w::restore(ws, saved);
}
fn jik(walk: Walk&, doc: t::DocumentOwner&, out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    let at = ws.accounting.output_bytes;
    let named = ws.frames.len > walk.base && m::associative(ws.frames[ws.frames.len - 1].kind);
    let key = walk.at;
    if named { walk.at++; }
    let start = walk.at;
    var tok = doc.tokens[walk.at];
    while tok.kind == m::SOME || tok.kind == m::NEWTYPE {
        if !w::work(ws, 1, at) { return false; }
        walk.at++; tok = doc.tokens[walk.at];
    }
    let map = tok.kind == m::MAP || tok.kind == m::STRUCT;
    let array = tok.kind == m::SEQUENCE || tok.kind == m::TUPLE || tok.kind == m::TUPLE_STRUCT;
    if !w::admit_depth(ws, (ws.frames.len - walk.base) as u64, (walk.at - start) as u64 + (if map || array { 1 } else { 0 }), at) { return false; }
    // JiK's synthesized type annotations and node names are KDL strings
    // too. The reader charges their decoded lengths, excluding delimiters.
    if map || array {
        let annotation = if map { "(object)" } else { "(array)" };
        if !w::admit_extent(ws, 0, (annotation.len - 2) as u64, ws.limits.string_bytes, at, "JiK annotation exceeds string limit") ||
           !w::admit_extent(ws, 0, tok.c, ws.limits.elements, at, "too many KDL child nodes") ||
           map && (!w::admit_extent(ws, 0, tok.c, ws.limits.members, at, "too many JiK keys") || !unique_keys(doc, walk.at, ws)) ||
           !emit(out, annotation, ws) { return false; }
    }
    if named { if !literal(doc, key, out, ws) { return false; } }
    else if !w::admit_extent(ws, 0, 1, ws.limits.string_bytes, at, "JiK node name exceeds string limit") || !emit(out, "-", ws) { return false; }
    if map || array { return open_children(walk, tok, out, ws); }
    if !emit(out, " ", ws) { return false; }
    if doc.format == m::Format.KDL && !tag(doc, walk.at, out, ws) { return false; }
    if !literal(doc, walk.at, out, ws) { return false; }
    walk.at++;
    return emit(out, "\n", ws);
}
fn done(walk: Walk&, ws: w::DecodeWorkspace&) -> bool { walk.at == walk.end && ws.frames.len == walk.base }
fn step(walk: Walk&, doc: t::DocumentOwner&, out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    if walk.options.preserve_source {
        let end = walk.source_pos + min(256, doc.bytes.len - walk.source_pos);
        if !emit(out, doc.bytes[walk.source_pos..end], ws) { return false; }
        walk.source_pos = end;
        if end == doc.bytes.len { walk.at = walk.end; }
        return true;
    }
    let depth = ws.frames.len - walk.base;
    if depth != 0 && ws.frames[ws.frames.len - 1].token == walk.at {
        ws.frames.pop();
        return w::release_scratch(ws, 30, ws.accounting.output_bytes) && indent(out, walk.options.indent, depth - 1, ws) && emit(out, "}\n", ws);
    }
    if !w::admit_depth(ws, 2 * depth as u64, 2, ws.accounting.output_bytes) { return false; }
    if !indent(out, walk.options.indent, depth, ws) { return false; }
    return if walk.native { node(walk, doc, out, ws) } else { jik(walk, doc, out, ws) };
}
fn finish_output(start: i64, saved: w::Mark, baseline: u64, ok: bool, out: u8[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    if !w::restore(ws, saved) || !ok {
        out.resize(start, 0);
        w::release_result(ws, ws.accounting.result_bytes - baseline, 0);
        return false;
    }
    ws.state = m::State.Complete;
    return true;
}
fn write_value(root: t::ValueRef, out: u8[>..<]&, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if !w::begin(ws, m::Format.KDL, ws.limits, writer_profile(options)) { return false; }
    let saved = w::mark(ws);
    let baseline = ws.accounting.result_bytes;
    let start = out.len;
    var walk = Walk {};
    var ok = prepare(walk, root, options, ws);
    while ok && !done(walk, ws) { ok = step(walk, root.owner, out, ws); }
    return finish_output(start, saved, baseline, ok, out, ws);
}

// One logical line per drain buffer. No stack recursion and no restart on
// backpressure, even when the sink splits an escape or a multibyte scalar.
root struct Writer {
    walk: Walk = Walk {}, progress: s::DrainState = s::DrainState {},
    pending: u8[>..<] = [], owner_id: u64 = 0, epoch: u64 = 0,
    saved: w::Mark = w::Mark { 0, 0, 0, 0, 0, 0, 0, 0 }
}
fn begin_write(writer: Writer&, root: t::ValueRef, ws: w::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if !w::begin(ws, m::Format.KDL, ws.limits, writer_profile(options)) || !s::reset(writer.progress, ws) ||
       !prepare(writer.walk, root, options, ws) || !s::bind(writer.progress, ws) { return false; }
    writer.pending.resize(0, 0); writer.saved = w::mark(ws);
    writer.owner_id = root.owner.identity; writer.epoch = root.epoch;
    return true;
}
fn drain<S, F>(writer: Writer&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, sink: s::SinkLease<S>&) -> s::DrainStatus {
    loop {
        if writer.owner_id != doc.identity || !doc.published || writer.epoch != doc.epoch ||
           writer_profile(writer.walk.options) != ws.options_id || !s::matches(writer.progress, ws, sink) {
            w::fail(ws, e::Category.APIState, writer.progress.bytes_written, "stale KDL output continuation");
            if writer.progress.workspace_id == ws.identity && writer.progress.workspace_generation == ws.generation &&
               !ws.output_polling {
                writer.pending.resize(0, 0); writer.progress.state = ws.state;
                w::restore(ws, writer.saved);
            }
            return s::DrainStatus.Error;
        }
        if writer.pending.len == 0 && !done(writer.walk, ws) {
            ws.output_is_scratch = true;
            let ok = step(writer.walk, doc, writer.pending, ws);
            ws.output_is_scratch = false;
            if !ok {
                writer.pending.resize(0, 0); writer.progress.state = ws.state;
                w::restore(ws, writer.saved);
                return s::DrainStatus.Error;
            }
        }
        let final = done(writer.walk, ws);
        let status = s::poll(writer.progress, writer.pending[..], final, ws, sink, F);
        if status == s::DrainStatus.NeedOutput { return status; }
        if !w::release_component_scratch(ws, m::MemoryComponent.ByteSpool, writer.pending.len as u64, 0) { return s::DrainStatus.Error; }
        writer.pending.resize(0, 0); writer.progress.position = 0; writer.progress.length = 0;
        if status == s::DrainStatus.Error || final {
            if !w::restore(ws, writer.saved) { return s::DrainStatus.Error; }
            return status;
        }
    }
}
fn cancel(writer: Writer&, ws: w::DecodeWorkspace&) -> bool {
    if writer.progress.workspace_id != ws.identity || writer.progress.workspace_generation != ws.generation ||
       (writer.progress.state != m::State.Active && writer.progress.state != m::State.Suspended) || ws.output_polling {
        return w::fail(ws, e::Category.APIState, 0, "invalid KDL writer cancellation");
    }
    s::cancel(writer.progress, ws);
    writer.pending.resize(0, 0);
    w::restore(ws, writer.saved);
    return false;
}
