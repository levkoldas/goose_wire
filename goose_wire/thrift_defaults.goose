namespace goose_wire_thrift;
namespace w = goose_wire_workspace;
namespace m = goose_wire_model;
namespace e = goose_wire_error;
namespace a = goose_wire_tape;
import std;
import binary;
import model;
import workspace;
import error;
import tape;
import number;
import thrift_codec;

// IDL defaults are projections, not wire occurrences. Materializing one into
// its own owner must never turn an absent optional field into an isset field.
// https://thrift.apache.org/docs/idl#semantics-of-default-values
fn find_constant(s: Schema&, name: const u8[:], scope: Span, ws: w::DecodeWorkspace&) -> i64, bool {
    var dot: i64 = 0;
    while dot < name.len && name[dot] != '.' { if !w::work(ws, 1, 0) { return RAW, false; } dot++; }
    for f, i in s.constants {
        if !w::key_work(ws, name.len as u64 + 1, 0) { return RAW, false; }
        let module = spelling(s, s.types[f.type_id].scope);
        if dot == name.len {
            if module == spelling(s, scope) && spelling(s, f.name) == name { return i, true; }
        } else if module == name[..dot] && spelling(s, f.name) == name[dot + 1..] { return i, true; }
    }
    return RAW, true;
}
fn literal(l: Lexer&, buf: u8[>..<]&) -> bool {
    if l.code != 3 { return idl_error(l, "expected IDL literal"); }
    let text = word(l);
    var pos: i64 = 1;
    while pos < text.len - 1 {
        let start = pos;
        while pos < text.len - 1 && pos - start < 256 && text[pos] != '\\' { pos++; }
        if start == pos {
            let b = text[pos + 1];
            if !w::work(l.ws, 1, l.at as u64) || !w::reserve(l.ws, 1, l.at as u64) { return false; }
            buf.push(if b == 'n' { '\n' } else if b == 'r' { '\r' } else if b == 't' { '\t' } else { b });
            pos += 2;
        } else {
            let count = (pos - start) as u64;
            if !w::reserve(l.ws, count, l.at as u64) { return false; }
            buf.append(text[start..pos]);
            if !w::cancellation_probe(l.ws, count, l.at as u64) { return false; }
        }
    }
    return lex(l);
}
fn record_label(l: Lexer&, t: TypeDef) -> i64, bool {
    if l.code == 1 {
        let i, ok = lookup(l.schema, t, 0, word(l), l.ws);
        return i, ok && lex(l);
    }
    var buf: u8[>..<] = [];
    if !literal(l, buf) { return RAW, false; }
    let member, ok = lookup(l.schema, t, 0, buf, l.ws);
    return if buf.len == 0 { RAW } else { member }, ok && w::release_scratch(l.ws, buf.len as u64, l.at as u64);
}
fn enum_literal(l: Lexer&, t: TypeDef) -> i64, bool {
    let name = word(l);
    var start: i64 = 0;
    for b, pos in name {
        if !w::key_work(l.ws, 1, l.at as u64) { return RAW, false; }
        if b == '.' { start = pos + 1; }
    }
    if t.shape != Shape.Enum {
        // Enum members are also named integer constants. Resolve the
        // qualifier in the initializer's module, not the caller's module.
        if start == 0 || (t.kind != DOUBLE && !fits(t.kind, 0)) { return RAW, true; }
        let id, ok = find_type(l.schema, name[..start - 1], l.scope, l.ws);
        if !ok { return RAW, false; }
        let enumeration = descriptor(l.schema, id, STOP);
        if enumeration.shape != Shape.Enum { return RAW, true; }
        return lookup(l.schema, enumeration, 0, name[start..], l.ws);
    }
    if start != 0 {
        let prefix = name[..start - 1];
        let type_name = spelling(l.schema, t.name);
        let scope = spelling(l.schema, t.scope);
        if (prefix != type_name || spelling(l.schema, l.scope) != scope) && !(prefix.len == scope.len + type_name.len + 1 && prefix[..scope.len] == scope &&
            prefix[scope.len] == '.' && prefix[scope.len + 1..] == type_name) { return RAW, true; }
    }
    if start == name.len { return RAW, true; }
    return lookup(l.schema, t, 0, name[start..], l.ws);
}
// Thrift allows a leading plus, .5 and leading zeroes; normalize just these
// cases before passing the decimal to the correctly rounded JSON scanner.
fn constant_double(l: Lexer&) -> f64, bool {
    if l.code != 2 { return 0.0, idl_error(l, "expected double constant"); }
    let text = word(l);
    let negative = text[0] == '-';
    var pos = if negative || text[0] == '+' { 1 } else { 0 };
    if text.len > pos + 2 && text[pos..pos + 2] == "0x" {
        let x, ok = idl_int(l);
        return x, ok;
    }
    while pos + 1 < text.len && text[pos] == '0' && digit(text[pos + 1]) {
        if !w::work(l.ws, 1, l.at as u64) { return 0.0, false; }
        pos++;
    }
    var x = 0.0;
    if text[pos] == '.' {
        let size = (text.len - pos + 1) as u64;
        if !w::reserve(l.ws, size, l.at as u64) { return 0.0, false; }
        var normalized: u8[>..<] = ['0'];
        while pos < text.len {
            let end = pos + min(text.len - pos, 256);
            normalized.append(text[pos..end]);
            if !w::cancellation_probe(l.ws, (end - pos) as u64, l.at as u64) { return 0.0, false; }
            pos = end;
        }
        let value, ok = goose_wire_number::parse_f64(normalized, l.ws, l.token.start as u64);
        if !ok || !w::release_scratch(l.ws, size, l.at as u64) { return 0.0, false; }
        x = value;
    } else {
        let value, ok = goose_wire_number::parse_f64(text[pos..], l.ws, l.token.start as u64);
        if !ok { return 0.0, false; }
        x = value;
    }
    return if negative { -x } else { x }, lex(l);
}
fn constant_scalar(l: Lexer&, doc: a::DocumentOwner&, t: TypeDef) -> bool {
    let start = l.token.start as u64;
    var token = m::Token { kind: m::BOOL, flags: t.kind };
    if t.kind == BOOL {
        if word(l) == "true" || word(l) == "1" { token.a = 1; }
        else if word(l) != "false" && word(l) != "0" { return idl_error(l, "invalid bool constant"); }
        if !lex(l) { return false; }
    } else if t.kind == DOUBLE {
        let x, ok = constant_double(l);
        if !ok { return false; }
        token.kind = m::F64; token.a = binary::bits_of_f64(x);
    } else if t.kind == UUID || t.kind == STRING {
        var buf: u8[>..<] = [];
        if !literal(l, buf) { return false; }
        let reserved = buf.len as u64;
        var reader = Reader { ws: l.ws, at: start as i64 };
        if t.kind == UUID && !unuuid(buf, reader) { return false; }
        let text = t.kind == STRING && t.shape != Shape.Blob;
        token.kind = if text { m::TEXT } else { m::BYTES };
        token.a = doc.bytes.len as u64; token.b = buf.len as u64;
        if !a::append_bytes(doc, l.ws, buf, start, text) || !w::release_scratch(l.ws, reserved, start) { return false; }
    } else {
        let value, ok = idl_int(l);
        if !ok || !fits(t.kind, value) { return w::fail(l.ws, e::Category.Range, start, "constant outside declared integer type"); }
        if t.shape == Shape.Enum {
            let variant, found = lookup(l.schema, t, value as i32, "", l.ws);
            if !found || variant == RAW { return w::fail(l.ws, e::Category.UnknownVariant, start, "unknown Thrift enum default"); }
        }
        token = token_for(t.kind, value);
    }
    var r = Reader { ws: l.ws, at: l.token.start };
    return leaf(doc, r, token, start);
}
recursive fn materialize(l: Lexer&, id: i64, doc: a::DocumentOwner&, depth: u32) -> bool {
    let t = descriptor(l.schema, id, STOP);
    let start = l.token.start as u64;
    if l.code == 1 && word(l) != "true" && word(l) != "false" {
        let i, ok = find_constant(l.schema, word(l), l.scope, l.ws);
        if !ok { return false; }
        if i == RAW {
            let variant, valid = enum_literal(l, t);
            if !valid || variant == RAW { return w::fail(l.ws, e::Category.UnknownField, start, "unknown Thrift IDL constant"); }
            let value = l.schema.fields[variant].id;
            var r = Reader { ws: l.ws, at: l.token.end };
            if t.kind == DOUBLE {
                let token = m::Token { kind: m::F64, flags: DOUBLE, a: binary::bits_of_f64(value) };
                return leaf(doc, r, token, start) && lex(l);
            }
            if !fits(t.kind, value) { return w::fail(l.ws, e::Category.Range, start, "constant outside declared integer type"); }
            return leaf(doc, r, token_for(t.kind, value), start) && lex(l);
        }
        if !enter(l.ws, depth, start) { return false; }
        let f = l.schema.constants[i];
        let resume = l.at;
        let limit = l.limit;
        let scope = l.scope;
        l.at = f.initial.start; l.limit = f.initial.end; l.scope = l.schema.types[f.type_id].scope;
        let ready = lex(l) && materialize(l, id, doc, depth + 1);
        l.at = resume; l.limit = limit; l.scope = scope;
        return ready && lex(l);
    }
    if !compound(t.kind) { return constant_scalar(l, doc, t); }
    if !enter(l.ws, depth, start) { return false; }
    let associative = t.kind == MAP || t.kind == STRUCT;
    if !require(l, if associative { '{' } else { '[' }) { return false; }
    let index = doc.tokens.len as u32;
    var token = m::Token { kind: if associative { m::MAP } else { m::SEQUENCE }, flags: t.kind };
    if t.kind != STRUCT {
        let h = collection_types(l.schema, t, 0);
        token.a = h.key; token.b = h.value;
    }
    if !a::append_span(doc, l.ws, token, start, start) { return false; }
    let base = l.ws.indices.len;
    let end: u8 = if associative { '}' } else { ']' };
    while l.code != end {
        if !w::admit_extent(l.ws, token.c, 1, if associative { l.ws.limits.members } else { l.ws.limits.elements }, start, "IDL initializer size limit") { return false; }
        var child = t.value;
        if t.kind == STRUCT {
            let at = l.token.start as u64;
            let field, found = record_label(l, t);
            if !found || field == RAW { return w::fail(l.ws, e::Category.UnknownField, at, "unknown IDL initializer field"); }
            let f = l.schema.fields[field];
            var r = Reader { ws: l.ws, at: l.token.start };
            if !record_id(l.ws, base, f.id as i16, at) || !text_leaf(doc, r, spelling(l.schema, f.name), at) { return false; }
            child = f.type_id;
        } else if t.kind == MAP && !materialize(l, t.key, doc, depth + 1) { return false; }
        if (associative && !require(l, ':')) || !materialize(l, child, doc, depth + 1) || !comma(l) { return false; }
        token.c++;
    }
    if t.kind == STRUCT && (!required(l.schema, t, token.c, l.ws, base, start) || !release_ids(l.ws, base, start)) { return false; }
    token.next = doc.tokens.len as u32;
    doc.tokens[index] = token;
    return distinct(doc, index, l.schema, t, l.ws) && a::close_span(doc, l.ws, index, l.token.end as u64) && lex(l);
}
fn build_initializer(s: Schema&, member: Member, doc: a::DocumentOwner&, ws: w::DecodeWorkspace&, storage: a::Storage) -> bool {
    var l = Lexer { s, ws, member.initial.start, member.initial.end, s.types[member.type_id].scope };
    if !a::begin(doc, ws, m::Domain.Wire, 0, storage) || !lex(l) || !materialize(l, member.type_id, doc, 0) { return false; }
    if l.code != 0 { return idl_error(l, "trailing tokens in IDL initializer"); }
    doc.source_length = s.source.len as u64;
    doc.validation_flags = a::VALID_SYNTAX;
    return a::finalize(doc, ws);
}
// Resolve after linking, using the same typed projection as default_document.
// The reusable scratch tape must be released before restoring its workspace.
fn validate_initializers(s: Schema&, ws: w::DecodeWorkspace&) -> bool {
    var doc = a::DocumentOwner {};
    let saved = w::mark(ws);
    defer { assert(a::reset(doc, ws)); assert(w::restore(ws, saved)); }
    for f in s.constants {
        if !build_initializer(s, f, doc, ws, a::Storage.Scratch) { return false; }
    }
    for f in s.fields {
        if !w::work(ws, 1, f.name.start as u64) { return false; }
        if f.initial.start != f.initial.end && !build_initializer(s, f, doc, ws, a::Storage.Scratch) { return false; }
    }
    return true;
}
fn initial_document(s: Schema&, member: Member, doc: a::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    if member.initial.start == member.initial.end { return w::fail(ws, e::Category.MissingField, 0, "no explicit default"); }
    let saved = w::mark(ws);
    let ok = build_initializer(s, member, doc, ws, a::Storage.Result);
    if !w::restore(ws, saved) || !ok { a::reset(doc, ws); return false; }
    ws.state = m::State.Complete;
    return true;
}
fn default_document(s: Schema&, type_name: const u8[:], name: const u8[:], doc: a::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    if !w::begin(ws, m::Format.Thrift, ws.limits, 0) || !a::reset(doc, ws) { return false; }
    let id, ok = root_id(s, type_name, "", 0, ws);
    if !ok || id == RAW { return mismatch(ws, 0, "default requires a named record"); }
    let t = descriptor(s, id, STOP);
    if t.kind != STRUCT { return mismatch(ws, 0, "default requires a record"); }
    let field, valid = lookup(s, t, 0, name, ws);
    if !valid || field == RAW || name.len == 0 { return w::fail(ws, e::Category.UnknownField, 0, "unknown default field"); }
    return initial_document(s, s.fields[field], doc, ws);
}
fn constant_document(s: Schema&, name: const u8[:], doc: a::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    if !w::begin(ws, m::Format.Thrift, ws.limits, 0) || !a::reset(doc, ws) { return false; }
    if !s.published { return w::fail(ws, e::Category.APIState, 0, "unpublished IDL"); }
    let i, ok = find_constant(s, name, Span {}, ws);
    if !ok || i == RAW { return w::fail(ws, e::Category.UnknownField, 0, "unknown IDL constant"); }
    return initial_document(s, s.constants[i], doc, ws);
}
