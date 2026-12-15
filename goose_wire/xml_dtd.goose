namespace goose_wire_xml;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace t = goose_wire_tape;

// Non-validating processing per https://www.w3.org/TR/xml/#proc-types .
// Read every internal declaration, including complete declarations supplied
// by internal parameter entities. Never open system or public identifiers.
// Declarations are ranges in a separate arena: expansion never retains a
// borrowed chunk and cannot invalidate published text or namespace names.
struct Entity {
    name: Range = Range {}, value: Range = Range {}, parameter: bool = false,
    external: bool = false, unparsed: bool = false, active: bool = false
}
struct AttributeDecl {
    element: Range = Range {}, name: Range = Range {}, value: Range = Range {},
    tokenized: bool = false, present: bool = false
}
fn retain(x: Context, p: Parser&, s: const u8[:]) -> Range, bool {
    let start = p.data.len; let count = s.len as u64;
    if !w::admit_native_bytes(x.ws, start as u64, count, x.start) ||
        !w::admit_extent(x.ws, 0, count, x.ws.limits.string_bytes, x.start, "XML DTD string limit exceeded") ||
        !w::reserve_component(x.ws, m::MemoryComponent.DecodedText, count, x.start) { return Range {}, false; }
    var i: i64 = 0;
    while i < s.len {
        let end = i + min(128, s.len - i);
        if !w::work(x.ws, (end - i) as u64, x.start) { return Range {}, false; }
        p.data.append(s[i..end]); i = end;
    }
    return Range { start, p.data.len }, true;
}
fn collect(x: Context, s: const u8[:], at: i64) -> bool {
    if !w::admit_extent(x.ws, (x.ws.bytes.len - at) as u64, s.len as u64, x.ws.limits.string_bytes, x.start, "XML normalized string too long") ||
        !w::admit_native_bytes(x.ws, x.ws.bytes.len as u64, s.len as u64, x.start) ||
        !w::reserve_component(x.ws, m::MemoryComponent.DecodedText, s.len as u64, x.start) { return false; }
    var i: i64 = 0;
    while i < s.len {
        let end = i + min(128, s.len - i);
        if !w::work(x.ws, (end - i) as u64, x.start) { return false; }
        x.ws.bytes.append(s[i..end]); i = end;
    }
    return true;
}
fn drop_bytes(x: Context, at: i64) -> bool {
    let amount = (x.ws.bytes.len - at) as u64;
    x.ws.bytes.resize(at, 0);
    return w::release_component_scratch(x.ws, m::MemoryComponent.DecodedText, amount, x.start);
}
// Charge indirect input before every inclusion, including default attributes,
// repeated references and empty replacements. A shared depth limit protects
// all three explicit stacks. See https://libexpat.github.io/doc/xml-security/
fn expand_cost(x: Context, p: Parser&, amount: u64) -> bool {
    if !w::admit_extent(x.ws, p.expansion, amount, p.binding.options.expansion_bytes, x.start, "XML entity expansion budget exceeded") ||
        !w::work(x.ws, amount, x.start) { return false; }
    p.expansion += amount; return true;
}
fn find_entity(x: Context, p: Parser&, name: const u8[:], parameter: bool) -> i64 {
    for entity, i in p.entities {
        if !w::key_work(x.ws, 1, x.start) { return -1; }
        if entity.parameter == parameter && same(name, slice(p.data, entity.name), x) { return i; }
    }
    return -1;
}
fn enter_entity(x: Context, p: Parser&, name: const u8[:], parameter: bool, attr: bool) -> i64 {
    let i = find_entity(x, p, name, parameter);
    if i < 0 { syntax(x, "undeclared XML entity"); return -1; }
    let entity = p.entities[i];
    if entity.active { syntax(x, "recursive XML entity"); return -1; }
    if entity.unparsed || attr && entity.external { syntax(x, "forbidden XML entity reference"); return -1; }
    if entity.external { w::fail(x.ws, goose_wire_error::Category.UnsupportedCapability, x.start, "external XML entity resolution is disabled"); return -1; }
    let opts = p.binding.options;
    if !w::admit_extent(x.ws, p.nesting, 1, min(48, opts.entity_depth), x.start, "XML entity nesting limit exceeded") ||
        !w::admit_extent(x.ws, p.references, 1, opts.entity_references, x.start, "XML entity reference limit exceeded") ||
        !expand_cost(x, p, (entity.value.end - entity.value.at) as u64) { return -1; }
    p.entities[i].active = true; p.references++; p.nesting++;
    return i;
}
fn leave_entity(x: Context, p: Parser&, i: i64) { p.entities[i].active = false; p.nesting--; }
struct Inclusion { entity: i64 = 0, at: i64 = 0, depth: i64 = 0 }
fn content_entity(x: Context, p: Parser&, doc: Doc&, name: const u8[:]) -> bool {
    let index = enter_entity(x, p, name, false, false);
    if index < 0 || !node(x, doc, ENTITY, 1) || !field(x, doc, name) { return false; }
    p.content.push(Inclusion { index, p.entities[index].value.at, x.ws.frames.len });
    return true;
}
// The source of every event in a replacement is the physical reference.
// Park the parent inclusion's cursor before dispatching another reference.
fn drain_entities(x: Context, p: Parser&, doc: Doc&) -> bool {
    while p.content.len != 0 {
        let top = p.content.len - 1; let frame = p.content[top];
        let end = p.entities[frame.entity].value.end;
        if frame.at == end {
            if frame.depth != x.ws.frames.len { return syntax(x, "unbalanced markup in XML entity"); }
            if !close_node(x, doc) { return false; }
            leave_entity(x, p, frame.entity); p.content.pop(); continue;
        }
        var f = Framer {}; var i = frame.at; var complete = false;
        while i < end {
            let b = p.data[i];
            if i != frame.at && f.mode == Mode.Text && (b == '<' || b == '&') { break; }
            if (i - frame.at) % 128 == 0 && !w::work(x.ws, min(128, end - i) as u64, x.start) { return false; }
            i++;
            if boundary(f, p.data[frame.at..i]) { complete = true; break; }
        }
        if !complete && f.mode != Mode.Text { return syntax(x, "unfinished markup in XML entity"); }
        p.content[top].at = i;
        if !piece(x, p, doc, f.mode, p.data[frame.at..i]) { return false; }
    }
    return true;
}
// §3.3.3: normalize literal whitespace recursively, but never a character
// reference to whitespace. Only declared non-CDATA types collapse U+0020.
fn normalize(x: Context, p: Parser&, original: const u8[:], at: i64, tokenized: bool) -> bool {
    var c = Cursor {}; var stack: ParameterFrame[..48] = [];
    loop {
        let s = if stack.len == 0 { original } else { slice(p.data, p.entities[stack[stack.len - 1].entity].value) };
        let start = c.i;
        while c.i < s.len && peek(s, c) != '&' && peek(s, c) != '<' && peek(s, c) != 9 && peek(s, c) != 10 && peek(s, c) != 13 {
            if !advance(c, x) { return false; }
        }
        if c.i != start && !collect(x, s[start..c.i], at) { return false; }
        if c.i == s.len {
            if stack.len == 0 { break; }
            let frame = stack[stack.len - 1]; stack.pop();
            leave_entity(x, p, frame.entity); c.i = frame.resume; continue;
        }
        if eat(s, c, '<') { return syntax(x, "literal '<' in XML attribute"); }
        if !eat(s, c, '&') { c.i++; if !collect(x, " ", at) { return false; } continue; }
        let cp, r, valid = reference(s, c, x);
        if !valid { return syntax(x, "invalid XML attribute reference"); }
        if cp != 0 {
            var bytes: u8[..4] = []; goose_wire_unicode::append_scalar(bytes, cp);
            if !collect(x, bytes, at) { return false; }
        } else {
            let index = enter_entity(x, p, slice(s, r), false, true);
            if index < 0 { return false; }
            stack.push(ParameterFrame { index, c.i }); c.i = 0;
        }
    }
    if tokenized {
        var dest = at; var gap = false;
        for i in at..x.ws.bytes.len {
            if i % 128 == 0 && !w::work(x.ws, min(128, x.ws.bytes.len - i) as u64, x.start) { return false; }
            let b = x.ws.bytes[i];
            if b == ' ' { gap = dest != at; continue; }
            if gap { x.ws.bytes[dest] = ' '; dest++; gap = false; }
            x.ws.bytes[dest] = b; dest++;
        }
        return drop_bytes(x, dest);
    }
    return true;
}
fn tokenized_attr(x: Context, p: Parser&, element: const u8[:], name: const u8[:]) -> bool {
    for item in p.defaults {
        if !w::key_work(x.ws, 1, x.start) { return false; }
        if same(name, slice(p.data, item.name), x) && same(element, slice(p.data, item.element), x) { return item.tokenized; }
    }
    return false;
}
fn apply_defaults(x: Context, p: Parser&, doc: Doc&, element: const u8[:], index: i64) -> bool {
    for item in p.defaults {
        if !w::key_work(x.ws, 1, x.start) { return false; }
        if !item.present || !same(element, slice(p.data, item.element), x) { continue; }
        let key = slice(p.data, item.name);
        var found = false;
        for j in doc.tokens[index].a as i64 {
            if same(key, data(doc, index + 4 + j * 4), x) { found = true; break; }
            if x.ws.error.category != goose_wire_error::Category.None { return false; }
        }
        if !found && !attribute(x, p, doc, key, slice(p.data, item.value), true, item.tokenized) { return false; }
    }
    return true;
}
fn external_id(s: const u8[:], c: Cursor&, x: Context, p: Parser&, notation: bool) -> bool {
    if p.binding.options.dtd != DTDPolicy.AllowExternalDeclarations {
        return w::fail(x.ws, goose_wire_error::Category.UnsupportedCapability, x.start, "external XML identifiers are disabled");
    }
    p.external = true;
    if take(s, c, "PUBLIC") {
        if !spaces(s, c, x) { return false; }
        let r, valid = quoted(s, c, x);
        if !valid { return false; }
        for b in slice(s, r) {
            if !w::work(x.ws, 1, x.start) { return false; }
            if b == 10 || b == 13 || b == 32 || b >= '0' && b <= '9' || b >= 'A' && b <= 'Z' || b >= 'a' && b <= 'z' { continue; }
            var allowed = false;
            for allowed_byte in "-'()+,./:=?;!*#@$_%" { if b == allowed_byte { allowed = true; break; } }
            if !allowed { return false; }
        }
        let gap = spaces(s, c, x);
        if notation && peek(s, c) == '>' { return true; }
        if !gap { return false; }
    } else if !take(s, c, "SYSTEM") || !spaces(s, c, x) { return false; }
    let system, ok = quoted(s, c, x);
    if !ok { return false; }
    for b, i in slice(s, system) {
        if b == '#' || i % 128 == 0 && !w::work(x.ws, 1, x.start) { return false; }
    }
    return true;
}
// §4.5: character references are included now, general references bypassed
// until expansion. A PEReference inside an internal markupdecl is forbidden.
fn replacement(x: Context, p: Parser&, s: const u8[:]) -> Range, bool {
    let at = x.ws.bytes.len; var c = Cursor {};
    while c.i < s.len {
        let start = c.i;
        while c.i < s.len && peek(s, c) != '&' && peek(s, c) != '%' { if !advance(c, x) { return Range {}, false; } }
        if !collect(x, s[start..c.i], at) { return Range {}, false; }
        if c.i == s.len { break; }
        let amp = c.i;
        if !eat(s, c, '&') { return Range {}, false; }
        let cp, name, ok = reference(s, c, x, true);
        if !ok { return Range {}, false; }
        if cp == 0 { if !collect(x, s[amp..c.i], at) { return Range {}, false; } }
        else {
            var bytes: u8[..4] = []; goose_wire_unicode::append_scalar(bytes, cp);
            if !collect(x, bytes, at) { return Range {}, false; }
        }
    }
    let result, stored = retain(x, p, x.ws.bytes[at..]);
    return result, stored && drop_bytes(x, at);
}
fn predefined(x: Context, p: Parser&, name: const u8[:], value: Range, external: bool) -> bool {
    let cp: u32 = if name == "amp" { 38 } else if name == "lt" { 60 } else if name == "gt" { 62 }
        else if name == "apos" { 39 } else if name == "quot" { 34 } else { 0 };
    if cp == 0 { return true; }
    if external { return false; }
    let s = slice(p.data, value);
    if cp != 38 && cp != 60 && s.len == 1 && s[0] == cp { return true; }
    var c = Cursor {};
    if !eat(s, c, '&') || peek(s, c) != '#' { return false; }
    let scalar, r, valid = reference(s, c, x);
    return valid && c.i == s.len && scalar == cp;
}
fn entity_decl(s: const u8[:], c: Cursor&, x: Context, p: Parser&) -> bool {
    if !spaces(s, c, x) { return false; }
    let parameter = eat(s, c, '%');
    if parameter && !spaces(s, c, x) { return false; }
    let at = c.i;
    if !ncname(s, c, x) { return false; }
    let name = s[at..c.i];
    if !spaces(s, c, x) { return false; }
    var entry = Entity { parameter: parameter };
    if peek(s, c) == '"' || peek(s, c) == '\'' {
        let r, ok = quoted(s, c, x);
        if !ok { return false; }
        let value, stored = replacement(x, p, slice(s, r));
        if !stored { return false; }
        entry.value = value;
    } else {
        entry.external = true;
        if !external_id(s, c, x, p, false) { return false; }
        if !parameter && spaces(s, c, x) && take(s, c, "NDATA") {
            if !spaces(s, c, x) || !ncname(s, c, x) { return false; }
            entry.unparsed = true;
        }
    }
    if !parameter && !predefined(x, p, name, entry.value, entry.external) { return false; }
    if find_entity(x, p, name, parameter) >= 0 { return true; }
    let label, ok = retain(x, p, name);
    if !ok || !w::admit_extent(x.ws, p.entities.len as u64, 1, x.ws.limits.members, x.start, "XML entity table limit exceeded") ||
        !w::reserve(x.ws, storage_size(entry), x.start) { return false; }
    entry.name = label; p.entities.push(entry); return true;
}
fn attr_type(s: const u8[:], c: Cursor&, x: Context) -> bool {
    if take(s, c, "IDREFS") || take(s, c, "IDREF") || take(s, c, "ID") || take(s, c, "ENTITIES") || take(s, c, "ENTITY") ||
        take(s, c, "NMTOKENS") || take(s, c, "NMTOKEN") { return true; }
    let notation = take(s, c, "NOTATION");
    if notation && !spaces(s, c, x) || !eat(s, c, '(') { return false; }
    loop {
        spaces(s, c, x);
        if !ncname(s, c, x, !notation) { return false; }
        spaces(s, c, x);
        if !eat(s, c, '|') { return eat(s, c, ')'); }
    }
}
fn attr_decl(s: const u8[:], c: Cursor&, x: Context, p: Parser&) -> bool {
    if !spaces(s, c, x) { return false; }
    let at = c.i;
    if !qname(s, c, x) { return false; }
    let element = s[at..c.i];
    let label, ok = retain(x, p, element);
    if !ok { return false; }
    while spaces(s, c, x) && peek(s, c) != '>' {
        let start = c.i;
        if !qname(s, c, x) { return false; }
        let name = s[start..c.i];
        if !spaces(s, c, x) { return false; }
        let tokenized = !take(s, c, "CDATA");
        if tokenized && !attr_type(s, c, x) || !spaces(s, c, x) { return false; }
        var item = AttributeDecl { element: label, tokenized: tokenized };
        if !take(s, c, "#REQUIRED") && !take(s, c, "#IMPLIED") {
            if take(s, c, "#FIXED") && !spaces(s, c, x) { return false; }
            let value, valid = quoted(s, c, x);
            let base = x.ws.bytes.len;
            if !valid || !normalize(x, p, slice(s, value), base, tokenized) { return false; }
            let normalized, stored = retain(x, p, x.ws.bytes[base..]);
            if !stored || !drop_bytes(x, base) { return false; }
            item.present = true; item.value = normalized;
        }
        var bound = false;
        for existing in p.defaults {
            if !w::key_work(x.ws, 1, x.start) { return false; }
            if same(slice(p.data, existing.name), name, x) && same(slice(p.data, existing.element), element, x) { bound = true; break; }
        }
        if !bound {
            let key, stored = retain(x, p, name);
            if !stored || !w::admit_extent(x.ws, p.defaults.len as u64, 1, x.ws.limits.members, x.start, "XML attribute declaration limit exceeded") ||
                !w::reserve(x.ws, storage_size(item), x.start) { return false; }
            item.name = key; p.defaults.push(item);
        }
    }
    return true;
}
// [45]–[51]. A group stack enforces consistent ',' or '|' separators without
// recursion, including on very deeply nested adversarial content models.
fn element_decl(s: const u8[:], c: Cursor&, x: Context) -> bool {
    if !spaces(s, c, x) || !qname(s, c, x) || !spaces(s, c, x) { return false; }
    if take(s, c, "EMPTY") || take(s, c, "ANY") { return true; }
    if !eat(s, c, '(') { return false; }
    spaces(s, c, x);
    if take(s, c, "#PCDATA") {
        spaces(s, c, x); var mixed = false;
        while eat(s, c, '|') {
            mixed = true; spaces(s, c, x);
            if !qname(s, c, x) { return false; }
            spaces(s, c, x);
        }
        return eat(s, c, ')') && (eat(s, c, '*') || !mixed);
    }
    let base = x.ws.indices.len;
    var group = true;
    loop {
        if !w::work(x.ws, 1, x.start) { return false; }
        if group {
            if !w::admit_depth(x.ws, (x.ws.indices.len - base) as u64, 1, x.start) || !w::reserve(x.ws, 4, x.start) { return false; }
            x.ws.indices.push(0); group = false;
        }
        spaces(s, c, x);
        if eat(s, c, '(') { group = true; continue; }
        if !qname(s, c, x) { return false; }
        loop {
            if !w::work(x.ws, 1, x.start) { return false; }
            if peek(s, c) == '?' || peek(s, c) == '+' || peek(s, c) == '*' { c.i++; }
            if x.ws.indices.len == base { return true; }
            spaces(s, c, x);
            if eat(s, c, ')') { x.ws.indices.pop(); if !w::release_scratch(x.ws, 4, x.start) { return false; } continue; }
            let op = peek(s, c); let top = x.ws.indices.len - 1;
            if (op != ',' && op != '|') || x.ws.indices[top] != 0 && x.ws.indices[top] != op { return false; }
            x.ws.indices[top] = op; c.i++; break;
        }
    }
}
struct ParameterFrame { entity: i64, resume: i64 }
fn subset(original: const u8[:], c: Cursor&, x: Context, p: Parser&, doc: Doc&) -> bool {
    var stack: ParameterFrame[..48] = [];
    loop {
        let s = if stack.len == 0 { original } else { slice(p.data, p.entities[stack[stack.len - 1].entity].value) };
        spaces(s, c, x);
        if c.i == s.len || peek(s, c) == ']' {
            if stack.len == 0 { return true; }
            if c.i != s.len { return false; }
            let frame = stack[stack.len - 1]; stack.pop();
            leave_entity(x, p, frame.entity);
            c.i = frame.resume; continue;
        }
        if !w::work(x.ws, 1, x.start) { return false; }
        if eat(s, c, '%') {
            let start = c.i;
            if !ncname(s, c, x) || !eat(s, c, ';') { return false; }
            let index = enter_entity(x, p, s[start..(c.i - 1)], true, false);
            if index < 0 { return false; }
            stack.push(ParameterFrame { index, c.i }); c.i = 0;
            continue;
        }
        if take(s, c, "<!--") { if !comment(s, c, x) { return false; } continue; }
        if take(s, c, "<?") { if !instruction(s, c, x, p, doc, true) { return false; } continue; }
        if take(s, c, "<!ELEMENT") { if !element_decl(s, c, x) { return false; } }
        else if take(s, c, "<!ATTLIST") { if !attr_decl(s, c, x, p) { return false; } }
        else if take(s, c, "<!ENTITY") { if !entity_decl(s, c, x, p) { return false; } }
        else if take(s, c, "<!NOTATION") {
            if !spaces(s, c, x) || !ncname(s, c, x) || !spaces(s, c, x) || !external_id(s, c, x, p, true) { return false; }
        } else { return false; }
        spaces(s, c, x);
        if !eat(s, c, '>') { return false; }
    }
}
// The complete (normalized) declaration is one retained string, including
// the internal subset. Check its budget before processing declarations.
fn admit_doctype(x: Context, p: Parser&, size: u64) -> bool {
    if p.binding.options.dtd == DTDPolicy.Forbid { return w::fail(x.ws, goose_wire_error::Category.UnsupportedCapability, x.start, "XML DOCTYPE disabled"); }
    return w::admit_extent(x.ws, 0, size, x.ws.limits.string_bytes, x.start, "XML DOCTYPE too long");
}
fn doctype(s: const u8[:], c: Cursor&, x: Context, p: Parser&, doc: Doc&) -> bool {
    if p.root_seen || p.doctype || !admit_doctype(x, p, s.len as u64) { return false; }
    p.doctype = true;
    if !spaces(s, c, x) || !qname(s, c, x) { return false; }
    if spaces(s, c, x) && (peek(s, c) == 'S' || peek(s, c) == 'P') {
        if !external_id(s, c, x, p, false) { return false; }
        spaces(s, c, x);
    }
    if eat(s, c, '[') {
        if !subset(s, c, x, p, doc) || !eat(s, c, ']') { return false; }
        spaces(s, c, x);
    }
    if !eat(s, c, '>') || !leaf(x, doc, DOCTYPE, s) { return false; }
    if p.external { doc.tokens[doc.tokens.len - 1].c = 1; }
    return true;
}
