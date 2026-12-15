namespace goose_wire_xml;
import adapters;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace t = goose_wire_tape;

// Pull serializer. A fragment is a fixed-size prefix/suffix around a slice of
// the immutable input tape. Even a single very large text or attribute node
// can be written one byte at a time, with no escaped-string spool.
enum Escape { Raw, Text, Attribute, Hex }
struct Writer {
    binding: Binding = Binding {}, identity: u64 = 0, version: u64 = 0,
    root: u32 = 0, i: u32 = 0, end: u32 = 0, phase: u8 = 0,
    model: bool = false, done: bool = false, encoding: Encoding = Encoding.UTF8,
    prefix: u8[..192] = [], suffix: u8[..16] = [], pos: i64 = 0,
    at: i64 = 0, stop: i64 = 0, escape: Escape = Escape.Raw,
    encoded: u8[..16] = [], index: i64 = 0
}
fn write_begin(v: Writer&, root: Ref, ws: WS&, options: Options = Options {}) -> bool {
    if !w::begin(ws, m::Format.XML, ws.limits, 1) { return false; }
    let token, ok = t::read(root, ws);
    if !ok { return false; }
    let native = xml_ref(root);
    if native && (token.flags != DOCUMENT || root.index != 0) {
        return w::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "XML serialization requires a document, not a detached node");
    }
    if token.next as i64 > root.owner.tokens.len || token.next <= root.index {
        return w::fail(ws, goose_wire_error::Category.InvalidLength, 0, "invalid XML serialization root");
    }
    v = Writer { binding: binding(root.owner, ws, options), identity: m::issue_identity(),
        root: root.index, i: root.index, end: token.next, model: !native };
    if v.identity == 0 { return w::fail(ws, goose_wire_error::Category.APIState, 0, "XML output identity exhausted"); }
    ws.output_cursor_identity = v.identity; ws.output_cursor_version = 0;
    if native {
        v.i++;
        if token.b == 1 { v.encoded.append([239, 187, 191]); }
        if token.b == 2 { v.encoding = Encoding.Little; v.encoded.append([255, 254]); }
        if token.b == 3 { v.encoding = Encoding.Big; v.encoded.append([254, 255]); }
        if token.c > ws.limits.elements || root.owner.max_depth > ws.limits.depth {
            return w::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "XML output document limit exceeded");
        }
    }
    return true;
}
fn run(v: Writer&, token: m::Token, escape: Escape, ws: WS&) -> bool {
    if token.b > ws.limits.string_bytes { return w::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "XML output string limit exceeded"); }
    v.at = token.a as i64; v.stop = (token.a + token.b) as i64; v.escape = escape; return true;
}
fn xml_fragment(v: Writer&, doc: Doc&, ws: WS&) -> bool {
    if v.phase == 0 && ws.frames.len > 0 {
        let frame = ws.frames[ws.frames.len - 1];
        if frame.state == 0 && v.i == frame.token + 3 + doc.tokens[frame.token].a as u32 * 4 {
            if v.i != doc.tokens[frame.token].next {
                ws.frames[ws.frames.len - 1].state = 1; v.prefix.push('>'); return true;
            }
            v.prefix.append("/>"); ws.frames.pop(); return w::release_scratch(ws, 30, 0);
        }
        if v.i == doc.tokens[frame.token].next {
            v.prefix.append("</"); v.suffix.push('>'); ws.frames.pop();
            return w::release_scratch(ws, 30, 0) && run(v, doc.tokens[frame.token + 1], Escape.Raw, ws);
        }
    }
    if v.i == v.end { v.done = true; return true; }
    let i = v.i; let token = doc.tokens[i]; let flag = token.flags;
    if flag == ELEMENT {
        if token.a > ws.limits.members || token.c - 2 - token.a > ws.limits.elements {
            return w::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "XML output element limit exceeded");
        }
        v.prefix.push('<'); v.i += 3;
        return w::push_frame(ws, w::Frame { token: i }, 0) && run(v, doc.tokens[i + 1], Escape.Raw, ws);
    }
    if flag == ATTRIBUTE {
        if v.phase == 0 {
            v.phase = 1; v.prefix.push(' '); v.suffix.append("=\"");
            return run(v, doc.tokens[i + 1], Escape.Raw, ws);
        }
        v.phase = 0; v.i = token.next; v.suffix.push('"');
        return run(v, doc.tokens[i + 3], Escape.Attribute, ws);
    }
    if flag == DECLARATION {
        if v.phase == 0 { v.prefix.append("<?xml version=\""); v.phase = 1; return run(v, doc.tokens[i + 1], Escape.Raw, ws); }
        if v.phase == 1 && doc.tokens[i + 2].b != 0 {
            v.prefix.append("\" encoding=\""); v.phase = 2; return run(v, doc.tokens[i + 2], Escape.Raw, ws);
        }
        v.i = token.next; v.phase = 0; v.suffix.append("\"?>");
        if doc.tokens[i + 3].b == 0 { return true; }
        v.prefix.append("\" standalone=\""); return run(v, doc.tokens[i + 3], Escape.Raw, ws);
    }
    if flag == PI {
        if v.phase == 0 { v.phase = 1; v.prefix.append("<?"); return run(v, doc.tokens[i + 1], Escape.Raw, ws); }
        v.phase = 0; v.i = token.next;
        if doc.tokens[i + 2].b != 0 { v.prefix.push(' '); }
        v.suffix.append("?>"); return run(v, doc.tokens[i + 2], Escape.Raw, ws);
    }
    v.i = token.next;
    if flag == DEFAULT_ATTRIBUTE { return true; }
    if flag == ENTITY {
        v.prefix.push('&'); v.suffix.push(';'); return run(v, doc.tokens[i + 1], Escape.Raw, ws);
    }
    if flag == DOCTYPE {
        if v.binding.options.dtd == DTDPolicy.Forbid || token.c != 0 && v.binding.options.dtd != DTDPolicy.AllowExternalDeclarations {
            return w::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "XML DTD prohibited by output policy");
        }
    } else if flag == TEXT { return run(v, token, Escape.Text, ws); }
    else if flag == CDATA { v.prefix.append("<![CDATA["); v.suffix.append("]]>"); }
    else if flag == COMMENT { v.prefix.append("<!--"); v.suffix.append("-->"); }
    else { return w::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "unknown XML tape node"); }
    return run(v, token, Escape.Raw, ws);
}
fn unit(v: Writer&, cp: u32) {
    let low = (cp & 255) as u8; let high = (cp >> 8) as u8;
    if v.encoding == Encoding.Big { v.encoded.push(high); v.encoded.push(low); }
    else { v.encoded.push(low); v.encoded.push(high); }
}
fn encode_cp(v: Writer&, cp: u32) {
    if v.encoding == Encoding.UTF8 { goose_wire_unicode::append_scalar(v.encoded, cp); }
    else if cp < 65536 { unit(v, cp); }
    else { unit(v, 0xD800 + ((cp - 65536) >> 10)); unit(v, 0xDC00 + ((cp - 65536) & 1023)); }
}
fn literal(v: Writer&, s: const u8[:]) { for b in s { encode_cp(v, b); } }
fn encode_next(v: Writer&, doc: Doc&, ws: WS&) -> bool {
    v.encoded.resize(0, 0); v.index = 0;
    loop {
        if v.pos < v.prefix.len { encode_cp(v, v.prefix[v.pos]); v.pos++; return true; }
        if v.at < v.stop {
            if v.escape == Escape.Hex {
                let b = doc.bytes[v.at]; v.at++;
                encode_cp(v, goose_wire_adapters::hex_symbol(b >> 4)); encode_cp(v, goose_wire_adapters::hex_symbol(b & 15));
                return true;
            }
            let cp, next, valid = goose_wire_unicode::scan_scalar(doc.bytes[..v.stop], v.at);
            if !valid || !xml_char(cp) { return w::fail(ws, goose_wire_error::Category.InvalidText, v.at as u64, "invalid XML output character"); }
            v.at = next;
            if v.escape == Escape.Raw { encode_cp(v, cp); }
            else if cp == '&' { literal(v, "&amp;"); }
            else if cp == '<' { literal(v, "&lt;"); }
            else if cp == '>' { literal(v, "&gt;"); }
            else if cp == 13 { literal(v, "&#xD;"); }
            else if v.escape == Escape.Attribute && cp == '"' { literal(v, "&quot;"); }
            else if v.escape == Escape.Attribute && cp == 9 { literal(v, "&#x9;"); }
            else if v.escape == Escape.Attribute && cp == 10 { literal(v, "&#xA;"); }
            else { encode_cp(v, cp); }
            return true;
        }
        if v.pos - v.prefix.len < v.suffix.len { encode_cp(v, v.suffix[v.pos - v.prefix.len]); v.pos++; return true; }
        v.prefix.resize(0, 0); v.suffix.resize(0, 0); v.pos = 0;
        if !w::work(ws, 1, 0) { return false; }
        if v.model { if !model_fragment(v, doc, ws) { return false; } }
        else if !xml_fragment(v, doc, ws) { return false; }
        if v.done { return true; }
    }
}
fn output_run(v: const Writer&, doc: Doc&, budget: u64) -> i64 {
    if v.pos != v.prefix.len || v.encoding != Encoding.UTF8 || v.escape == Escape.Hex { return 0; }
    let end = v.at + min((v.stop - v.at) as u64, min(128, budget)) as i64;
    var i = v.at;
    while i < end {
        let c = doc.bytes[i];
        if c >= 128 || !xml_char(c) || v.escape != Escape.Raw && (c == '<' || c == '>' || c == '&' || c == 13) ||
            v.escape == Escape.Attribute && (c == '"' || c == 9 || c == 10) { break; }
        i++;
    }
    return i - v.at;
}
fn output_bytes(bytes: const u8[:], out: u8[>..<]&, ws: WS&) -> bool {
    let n = bytes.len as u64;
    if !w::admit_native_bytes(ws, out.len as u64, n, 0) || !w::admit_output(ws, n, 0) ||
        !w::reserve_result(ws, n, 0) { return false; }
    out.append(bytes);
    return w::cancellation_probe(ws, n, 0);
}
// Each successful pull appends at most capacity bytes. On error the current
// append is rolled back. Retain previous chunks privately until done when a
// downstream sink needs whole-document atomicity, or use write_value below.
fn pull(v: Writer&, root: Ref, out: u8[>..<]&, capacity: u64, ws: WS&) -> bool {
    if !matches(v.binding, root.owner, ws) || !t::valid(root) || root.index != v.root ||
        v.version != ws.output_cursor_version || v.identity != ws.output_cursor_identity || v.identity == 0 {
        w::fail(ws, goose_wire_error::Category.APIState, 0, "stale XML output cursor");
        if v.identity != 0 && v.identity == ws.output_cursor_identity && v.version == ws.output_cursor_version &&
           v.binding.workspace == ws.identity && v.binding.generation == ws.generation { w::restore(ws, v.binding.saved); }
        return false;
    }
    if v.done && ws.state == m::State.Complete { return true; }
    if ws.state == m::State.Suspended && !w::resume(ws, v.binding.generation, 1) { return false; }
    if ws.state != m::State.Active || capacity == 0 || v.version == 0xFFFFFFFFFFFFFFFF {
        if !w::restore(ws, v.binding.saved) { return false; }
        return w::fail(ws, goose_wire_error::Category.APIState, 0, "XML pull requires active output and positive capacity");
    }
    let start = out.len;
    var ok = w::work(ws, 0, 0);
    while ok && (out.len - start) as u64 < capacity {
        if v.index == v.encoded.len {
            let count = output_run(v, root.owner, capacity - (out.len - start) as u64);
            if count > 0 {
                ok = output_bytes(root.owner.bytes[v.at..(v.at + count)], out, ws);
                v.at += count; continue;
            }
            ok = encode_next(v, root.owner, ws);
            if !ok || v.done { break; }
        }
        let n = min((v.encoded.len - v.index) as u64, capacity - (out.len - start) as u64);
        ok = output_bytes(v.encoded[v.index..(v.index + n as i64)], out, ws);
        v.index += n as i64;
    }
    if !ok || v.done { if !w::restore(ws, v.binding.saved) { ok = false; } }
    if !ok {
        let appended = (out.len - start) as u64;
        out.resize(start, 0);
        if !w::release_result(ws, appended, 0) { return false; }
        return false;
    }
    v.version++; ws.output_cursor_version = v.version;
    ws.state = if v.done { m::State.Complete } else { m::State.Suspended };
    return true;
}
fn write_value(root: Ref, out: u8[>..<]&, ws: WS&, options: Options = Options {}) -> bool {
    var v = Writer {};
    return write_begin(v, root, ws, options) && pull(v, root, out, 0xFFFFFFFFFFFFFFFF, ws);
}
fn write_document(doc: Doc&, out: u8[>..<]&, ws: WS&, options: Options = Options {}) -> bool {
    return write_value(t::root(doc), out, ws, options);
}
