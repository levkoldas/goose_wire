namespace goose_wire_xml;
import number;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace t = goose_wire_tape;

// Explicit typed interchange. Ordinary XML is NEVER heuristically converted
// into a map (which would lose mixed content, order, and repeated elements).
// Generated codecs can write their Model directly, then use parse_model for
// the inverse. Namespaced element names identify domains and integer widths;
// unsigned bit limbs preserve float payloads, discriminants and 128-bit values.
// Binary values, identifiers and XML-forbidden text use XSD hexBinary:
// https://www.w3.org/TR/xmlschema11-2/#hexBinary
let MODEL_URI = "urn:goose:wire:model:1";
let MODEL_TAGS: const u8[:][37] = ["", "bool", "i8", "i16", "i32", "i64", "i128", "u8", "u16", "u32", "u64", "u128",
    "f32", "f64", "char", "text", "bytes", "none", "some", "unit", "unit-struct", "newtype", "sequence", "tuple",
    "tuple-struct", "map", "struct", "variant-unit", "variant-newtype", "variant-tuple", "variant-struct", "null",
    "decimal", "tag", "simple", "extension", "f16"];
fn xml_text(s: const u8[:], ws: WS&) -> bool {
    var i: i64 = 0;
    while i < s.len {
        if !w::work(ws, 1, i as u64) { return false; }
        let cp, next, ok = goose_wire_unicode::scan_scalar(s, i);
        if !ok || !xml_char(cp) { return false; }
        i = next;
    }
    return true;
}
fn number_field(v: Writer&, name: const u8[:], value: u64) {
    v.prefix.push(' '); v.prefix.append(name); v.prefix.append("=\""); format(v.prefix, value); v.prefix.push('"');
}
fn model_fragment(v: Writer&, doc: Doc&, ws: WS&) -> bool {
    if v.phase == 0 && ws.frames.len > 0 {
        let f = ws.frames[ws.frames.len - 1];
        if f.token == v.i {
            v.prefix.append("</"); v.prefix.append(MODEL_TAGS[f.kind]); v.prefix.push('>');
            ws.frames.pop(); return w::release_scratch(ws, 30, 0);
        }
    }
    if v.i == v.end { v.done = true; return true; }
    let token = doc.tokens[v.i]; let k = token.kind;
    if k == 0 || k > m::F16 || token.next <= v.i || token.next > v.end {
        return w::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "invalid XML model value");
    }
    if v.phase == 0 {
        v.prefix.push('<'); v.prefix.append(MODEL_TAGS[k]);
        if v.i == v.root { v.prefix.append(" xmlns=\""); v.prefix.append(MODEL_URI); v.prefix.push('"'); }
        if !t::text_kind(k) {
            if token.a != 0 { number_field(v, "a", token.a); }
            if token.b != 0 { number_field(v, "b", token.b); }
        }
        if !m::compound(k) && token.c != 0 { number_field(v, "c", token.c); }
        if token.flags != 0 { number_field(v, "flags", token.flags); }
        let ann, present = t::annotation(Ref { doc, doc.epoch, v.i }, ws);
        if present {
            number_field(v, "field", ann.field_id);
            v.prefix.append(" type=\""); v.suffix.push('"'); v.phase = 1;
            return run(v, m::Token { kind: m::TEXT, a: ann.type_offset, b: ann.type_length }, Escape.Hex, ws);
        }
    } else if v.phase == 1 {
        let ann, present = t::annotation(Ref { doc, doc.epoch, v.i }, ws);
        if !present { return w::fail(ws, goose_wire_error::Category.APIState, 0, "model annotation disappeared"); }
        v.prefix.append(" variant=\""); v.suffix.push('"'); v.phase = 2;
        return run(v, m::Token { kind: m::TEXT, a: ann.variant_offset, b: ann.variant_length }, Escape.Hex, ws);
    }
    v.phase = 0; v.i++;
    if m::compound(k) {
        let limit = if m::associative(k) { ws.limits.members } else { ws.limits.elements };
        if token.c > limit { return w::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "model container limit exceeded"); }
        v.prefix.push('>'); return w::push_frame(ws, w::Frame { kind: k, token: token.next }, 0);
    }
    if !t::text_kind(k) { v.prefix.append("/>"); return true; }
    if k == m::DECIMAL && !goose_wire_number::admit_bytes(0, token.b, ws, 0) { return false; }
    let hex = k == m::BYTES || k == m::EXTENSION || !xml_text(data(doc, v.i as i64 - 1), ws);
    if ws.error.category != goose_wire_error::Category.None { return false; }
    if hex { v.prefix.append(" hex=\"1\""); }
    v.prefix.push('>'); v.suffix.append("</"); v.suffix.append(MODEL_TAGS[k]); v.suffix.push('>');
    return run(v, token, if hex { Escape.Hex } else { Escape.Text }, ws);
}
fn unsigned_field(s: const u8[:], limit: u64) -> u64, bool {
    if s.len == 0 || s.len > 20 { return 0, false; }
    var n: u64 = 0;
    for b in s {
        if b < '0' || b > '9' || n > (limit - (b - '0') as u64) / 10 { return 0, false; }
        n = n * 10 + (b - '0') as u64;
    }
    return n, true;
}
fn unhex(s: const u8[:], doc: Doc&, ws: WS&, text: bool) -> bool {
    if s.len % 2 != 0 { return false; }
    var decoded: u8[..128] = []; var i: i64 = 0;
    while i < s.len {
        let a = goose_wire_adapters::hex_digit(s[i], goose_wire_adapters::HexCase.CaseInsensitive);
        let b = goose_wire_adapters::hex_digit(s[i + 1], goose_wire_adapters::HexCase.CaseInsensitive);
        if a > 15 || b > 15 { return false; }
        decoded.push(a * 16 + b); i += 2;
        if decoded.len == 128 || i == s.len {
            if !t::append_bytes(doc, ws, decoded, 0, text) { return false; }
            decoded.resize(0, 0);
        }
    }
    return true;
}
fn model_token(xml: Doc&, pos: i64&, doc: Doc&, ws: WS&) -> bool {
    let element = xml.tokens[pos];
    if element.flags != ELEMENT { return false; }
    let prefix, name, uri, named = expanded_name(Ref { xml, xml.epoch, pos as u32 });
    if !named || uri != MODEL_URI { return false; }
    var k: u8 = 0;
    for label, i in MODEL_TAGS { if label == name { k = i as u8; break; } }
    if k == 0 || !t::admit_token_count(doc.tokens.len as u64, 1, ws, 0) { return false; }
    let index = doc.tokens.len as u32;
    var token = m::Token { kind: k, next: index + 1 };
    var ann = t::Annotation { index }; var metadata: u8 = 0; var hex = false;
    pos += 3;
    for j in element.a as i64 {
        if !w::work(ws, 1, 0) { return false; }
        let key = data(xml, pos + 1); let value = data(xml, pos + 3); pos += 4;
        if ns_decl(key) { continue; }
        if key == "hex" { if !t::text_kind(k) || value != "1" { return false; } hex = true; continue; }
        if key == "type" || key == "variant" {
            let at = doc.bytes.len as u64;
            if !unhex(value, doc, ws, false) { return false; }
            if key == "type" { metadata |= 1; ann.type_offset = at; ann.type_length = doc.bytes.len as u64 - at; }
            else { metadata |= 2; ann.variant_offset = at; ann.variant_length = doc.bytes.len as u64 - at; }
            continue;
        }
        let n, valid = unsigned_field(value, 0xFFFFFFFFFFFFFFFF);
        if !valid { return false; }
        if key == "a" && !t::text_kind(k) { token.a = n; }
        else if key == "b" && !t::text_kind(k) { token.b = n; }
        else if key == "c" && !m::compound(k) { token.c = n; }
        else if key == "flags" && n <= 255 { token.flags = n as u8; }
        else if key == "field" && n <= 0xFFFFFFFF { metadata |= 4; ann.field_id = n as u32; }
        else { return false; }
    }
    if metadata != 0 && metadata != 7 { return false; }
    if t::text_kind(k) {
        token.a = doc.bytes.len as u64;
        if pos < element.next as i64 {
            if xml.tokens[pos].flags != TEXT { return false; }
            let s = data(xml, pos); pos++;
            if hex { if !unhex(s, doc, ws, k == m::TEXT) { return false; } }
            else if !t::append_bytes(doc, ws, s, 0, k == m::TEXT) { return false; }
        }
        token.b = doc.bytes.len as u64 - token.a;
    }
    if !m::compound(k) && pos != element.next as i64 { return false; }
    if !t::append(doc, ws, token) || metadata != 0 && !t::annotate(doc, ws, ann) { return false; }
    if ws.frames.len != 0 { doc.tokens[ws.frames[ws.frames.len - 1].token].c++; }
    if m::compound(k) { return w::push_frame(ws, w::Frame { kind: k, token: index, position: element.next }, 0); }
    return true;
}
fn decode_model(xml: Doc&, doc: Doc&, ws: WS&) -> bool {
    var pos: i64 = 1;
    while pos < xml.tokens.len {
        if !w::work(ws, 1, 0) { return false; }
        if ws.frames.len == 0 && xml.tokens[pos].flags != ELEMENT {
            if xml.tokens[pos].flags == DOCTYPE { return false; }
            pos = xml.tokens[pos].next as i64; continue;
        }
        if !model_token(xml, pos, doc, ws) { return false; }
        while ws.frames.len != 0 {
            let f = ws.frames[ws.frames.len - 1];
            if pos as u64 != f.position { break; }
            if m::associative(f.kind) {
                if doc.tokens[f.token].c % 2 != 0 { return false; }
                doc.tokens[f.token].c /= 2;
                if !w::admit_extent(ws, 0, doc.tokens[f.token].c, ws.limits.members, 0, "model member limit exceeded") { return false; }
            }
            doc.tokens[f.token].next = doc.tokens.len as u32;
            ws.frames.pop(); if !w::release_scratch(ws, 30, 0) { return false; }
        }
    }
    return ws.frames.len == 0 && t::finalize(doc, ws);
}
fn parse_model(input: const u8[:], doc: Doc&, ws: WS&) -> bool {
    var xml = Doc {}; var p = Parser {};
    let ready = ws.state == m::State.Ready;
    if !begin(p, xml, ws, Options { dtd: DTDPolicy.Forbid }, true) {
        if ready && !t::reset(doc, ws) { return false; }
        return false;
    }
    if !t::begin(doc, ws, m::Domain.Model, 2) { return abandon(p, xml, ws); }
    let result = feed(p, input, true, xml, ws);
    if result.status != Status.ValueComplete { return false; }
    ws.state = m::State.Active;
    let ok = decode_model(xml, doc, ws);
    if !t::reset(xml, ws) || !w::restore(ws, p.binding.saved) { return false; }
    if !ok {
        if !t::reset(doc, ws) { return false; }
        return w::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "invalid typed XML model document");
    }
    ws.state = m::State.Complete; return true;
}
