namespace goose_wire_xml;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace t = goose_wire_tape;

// Tape schema. A document is an ordered sequence. Element sequences start
// with QName and expanded URI, followed by contiguous attribute sequences
// [QName, URI, normalized value], then mixed content. Namespace declarations
// remain in attribute order. General entity sequences [NCName, ...content]
// retain both the reference and its parsed replacement. PI = [target, data],
// declaration = [version, encoding, standalone]; the other nodes are Text.
// Missing declaration pseudo-attributes and absent namespaces use empty Text.
let DOCUMENT: u8 = 1;
let ELEMENT: u8 = 2;
let ATTRIBUTE: u8 = 3;
let DEFAULT_ATTRIBUTE: u8 = 4;
let DECLARATION: u8 = 5;
let PI: u8 = 6;
let ENTITY: u8 = 7;
let TEXT: u8 = 8;
let CDATA: u8 = 9;
let COMMENT: u8 = 10;
let DOCTYPE: u8 = 11;
let XML_URI = "http://www.w3.org/XML/1998/namespace";
let XMLNS_URI = "http://www.w3.org/2000/xmlns/";
fn attribute_kind(flag: u8) -> bool { flag == ATTRIBUTE || flag == DEFAULT_ATTRIBUTE }
fn data(doc: Doc&, i: i64) -> const u8[:] {
    let token = doc.tokens[i];
    return doc.bytes[(token.a as i64)..((token.a + token.b) as i64)];
}
fn xml_ref(value: Ref) -> bool {
    return t::valid(value) && value.owner.format == m::Format.XML && value.owner.domain == m::Domain.Wire &&
        value.owner.profile == 1 && (value.owner.validation_flags & t::VALID_SYNTAX) != 0;
}
fn kind(value: Ref) -> u8 { return if xml_ref(value) { value.owner.tokens[value.index].flags } else { 0 }; }
fn declaration_fields(value: Ref) -> const u8[:], const u8[:], const u8[:], bool {
    if kind(value) != DECLARATION { return "", "", "", false; }
    return data(value.owner, value.index + 1), data(value.owner, value.index + 2), data(value.owner, value.index + 3), true;
}
fn processing_instruction(value: Ref) -> const u8[:], const u8[:], bool {
    if kind(value) != PI { return "", "", false; }
    return data(value.owner, value.index + 1), data(value.owner, value.index + 2), true;
}
fn entity_name(value: Ref) -> const u8[:], bool {
    if kind(value) != ENTITY { return "", false; }
    return data(value.owner, value.index + 1), true;
}
fn named(value: Ref) -> const u8[:], const u8[:], bool {
    let flag = kind(value);
    if flag != ELEMENT && !attribute_kind(flag) { return "", "", false; }
    return data(value.owner, value.index as i64 + 1), data(value.owner, value.index as i64 + 2), true;
}
fn expanded_name(value: Ref) -> const u8[:], const u8[:], const u8[:], bool {
    let q, uri, ok = named(value);
    if !ok { return "", "", "", false; }
    let local = value.owner.tokens[value.index + 1].c as i64;
    return q[..max(0, local - 1)], q[local..], uri, true;
}
fn attributes(element: Ref, ws: WS&) -> t::Iterator, bool {
    if kind(element) != ELEMENT {
        w::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "XML attributes require an element"); return t::Iterator { element, 0, 0 }, false;
    }
    return t::Iterator { element, element.index + 3, element.owner.tokens[element.index].a }, true;
}
fn children(value: Ref, ws: WS&) -> t::Iterator, bool {
    let flag = kind(value);
    if flag != DOCUMENT && flag != ELEMENT && flag != ENTITY {
        w::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "XML node has no child list"); return t::Iterator { value, 0, 0 }, false;
    }
    let token = value.owner.tokens[value.index];
    let skip: u64 = if flag == ELEMENT { 2 + token.a } else if flag == ENTITY { 1 } else { 0 };
    return t::Iterator { value, value.index + 1 + (skip + token.a * 3) as u32, token.c - skip }, true;
}
fn attr_value(value: Ref) -> const u8[:], bool {
    if !attribute_kind(kind(value)) { return "", false; }
    return data(value.owner, value.index as i64 + 3), true;
}
fn parent(x: Context) -> u32 {
    return if x.ws.frames.len == 0 { 0 } else { x.ws.frames[x.ws.frames.len - 1].token };
}
fn child(x: Context, doc: Doc&, flag: u8) -> bool {
    let index = parent(x);
    let item = doc.tokens[index];
    if attribute_kind(flag) {
        if !w::admit_extent(x.ws, item.a, 1, x.ws.limits.members, x.start, "XML attribute limit exceeded") { return false; }
        doc.tokens[index].a++;
    } else {
        let skip: u64 = if item.flags == ELEMENT { 2 + item.a } else if item.flags == ENTITY { 1 } else { 0 };
        if !w::admit_extent(x.ws, item.c - skip, 1, x.ws.limits.elements, x.start, "XML child limit exceeded") { return false; }
    }
    doc.tokens[index].c++;
    if index != 0 { x.ws.frames[x.ws.frames.len - 1].state = flag; }
    return true;
}
fn node(x: Context, doc: Doc&, flag: u8, fields: u32) -> bool {
    if !child(x, doc, flag) || !t::admit_token_count(doc.tokens.len as u64, fields as u64 + 1, x.ws, x.start) { return false; }
    let index = doc.tokens.len as u32;
    if !t::append_span(doc, x.ws, m::Token { kind: m::SEQUENCE, flags: flag, next: index + 1 + fields, c: fields }, x.start, x.end) { return false; }
    if flag != ELEMENT && flag != ENTITY { return true; }
    // Inherit both namespace links through elements and entity expansions.
    // count links the nearest prefixed scope; position is the default URI
    // token, independent of how many unrelated prefixes are in scope.
    var frame = w::Frame { kind: flag, token: index, mark: x.ws.indices.len as u64 };
    if x.ws.frames.len != 0 {
        let enclosing = x.ws.frames[x.ws.frames.len - 1];
        frame.count = enclosing.count; frame.position = enclosing.position;
    }
    return w::push_frame(x.ws, frame, x.start);
}
fn close_node(x: Context, doc: Doc&) -> bool {
    let frame = x.ws.frames[x.ws.frames.len - 1];
    doc.tokens[frame.token].next = doc.tokens.len as u32;
    if !t::close_span(doc, x.ws, frame.token, x.end) ||
        !w::release_scratch(x.ws, 30, x.end) ||
        !w::release_component_scratch(x.ws, m::MemoryComponent.NormalizationMetadata,
            (x.ws.indices.len as u64 - frame.mark) * 4, x.end) { return false; }
    x.ws.frames.pop(); x.ws.indices.resize(frame.mark as i64, 0);
    return true;
}
fn field(x: Context, doc: Doc&, s: const u8[:], flag: u8 = 0) -> bool {
    let at = doc.bytes.len as u64;
    if !w::admit_extent(x.ws, 0, s.len as u64, x.ws.limits.string_bytes, x.start, "XML string limit exceeded") ||
        !t::admit_token_count(doc.tokens.len as u64, 1, x.ws, x.start) ||
        !t::append_bytes(doc, x.ws, s, x.start, true) { return false; }
    return t::append_span(doc, x.ws, m::Token { kind: m::TEXT, flags: flag,
        next: doc.tokens.len as u32 + 1, a: at, b: s.len as u64 }, x.start, x.end);
}
fn leaf(x: Context, doc: Doc&, flag: u8, s: const u8[:]) -> bool { return child(x, doc, flag) && field(x, doc, s, flag); }
fn text(x: Context, doc: Doc&, s: const u8[:]) -> bool {
    // Only a direct Text child can be extended, never the last text
    // descendant of a closed element or entity.
    if x.ws.frames.len != 0 && x.ws.frames[x.ws.frames.len - 1].state == TEXT {
        let previous = doc.tokens.len - 1;
        if !w::admit_extent(x.ws, doc.tokens[previous].b, s.len as u64, x.ws.limits.string_bytes, x.start, "XML text limit exceeded") ||
            !t::append_bytes(doc, x.ws, s, x.start, true) { return false; }
        doc.tokens[previous].b += s.len as u64;
        return t::close_span(doc, x.ws, previous as u32, x.end);
    }
    return leaf(x, doc, TEXT, s);
}
fn colon(name: const u8[:], x: Context) -> i64 {
    for b, i in name {
        if i % 128 == 0 && !w::key_work(x.ws, min(128, name.len - i) as u64, x.start) { return -1; }
        if b == ':' { return i; }
    }
    return -1;
}
fn ns_decl(name: const u8[:]) -> bool { name == "xmlns" || name.len > 6 && name[..6] == "xmlns:" }
// https://www.w3.org/TR/xml-names/#ns-decl and §§5–6. Resolve only after
// collecting *all* declarations, including defaults supplied by the DTD.
fn bind_namespace(x: Context, doc: Doc&, index: u32) -> bool {
    let name = data(doc, index as i64);
    if !ns_decl(name) { return true; }
    let uri = data(doc, index as i64 + 2);
    if name == "xmlns:xmlns" || (name == "xmlns:xml") != (uri == XML_URI) || uri == XMLNS_URI ||
        (uri.len == 0 && name.len != 5) { return syntax(x, "invalid reserved or empty namespace binding"); }
    if name == "xmlns" {
        x.ws.frames[x.ws.frames.len - 1].position = index + 2;
        return true;
    }
    if !w::reserve_component(x.ws, m::MemoryComponent.NormalizationMetadata, 4, x.start) { return false; }
    x.ws.indices.push(index); return true;
}
// Sort only the current scope's index, never the attributes themselves.
// Every indexed name has the same "xmlns:" prefix.
let LINEAR_NAMESPACES = 8;
fn index_namespaces(x: Context, doc: Doc&) -> bool {
    let top = x.ws.frames.len - 1;
    let start = x.ws.frames[top].mark as i64;
    if start == x.ws.indices.len { return true; }
    x.ws.frames[top].count = x.ws.frames.len as u64;
    if x.ws.indices.len - start <= LINEAR_NAMESPACES { return true; }
    let saved = w::mark(x.ws);
    let ok = goose_wire_name_index::sorted(doc, x.ws, start, saved.indices, x.start);
    return w::restore(x.ws, saved) && ok;
}
fn namespace_token(x: Context, doc: Doc&, prefix: const u8[:]) -> u32 {
    if prefix.len == 0 { return x.ws.frames[x.ws.frames.len - 1].position as u32; }
    var scope = x.ws.frames[x.ws.frames.len - 1].count as i64;
    var end = x.ws.indices.len;
    while scope != 0 {
        let start = x.ws.frames[scope - 1].mark as i64;
        var lo = start;
        var hi = end;
        let linear = end - start <= LINEAR_NAMESPACES;
        while lo < hi {
            let i = if linear { hi - 1 } else { lo + (hi - lo) / 2 };
            let decl = x.ws.indices[i];
            let name = data(doc, decl);
            let declared = name[6..];
            if linear {
                if same(declared, prefix, x) { return decl + 2; }
                if x.ws.error.category != goose_wire_error::Category.None { return 0; }
                hi = i; continue;
            }
            if !w::key_work(x.ws, 1, x.start) { return 0; }
            let order = compare_local(x, declared, prefix);
            if x.ws.error.category != goose_wire_error::Category.None { return 0; }
            if order == 0 { return decl + 2; }
            if order > 0 { hi = i; } else { lo = i + 1; }
        }
        end = start;
        scope = if scope == 1 { 0 } else { x.ws.frames[scope - 2].count as i64 };
    }
    return 0;
}
fn resolve(x: Context, p: Parser&, doc: Doc&, index: u32, attr: bool) -> bool {
    let name = data(doc, index as i64);
    let split = colon(name, x);
    if x.ws.error.category != goose_wire_error::Category.None { return false; }
    doc.tokens[index].c = (split + 1) as u64;
    let prefix = name[..max(0, split)];
    let xmlns = attr && ns_decl(name);
    if attr && split < 0 && !xmlns { return true; }
    if !attr && prefix == "xmlns" { return syntax(x, "xmlns cannot be an element prefix"); }
    var token: u32 = 0;
    if prefix == "xml" || xmlns {
        token = if xmlns { p.xmlns_uri } else { p.xml_uri };
        if token == 0 {
            let uri = if xmlns { XMLNS_URI } else { XML_URI };
            let offset = doc.bytes.len as u64;
            if !w::admit_extent(x.ws, 0, uri.len as u64, x.ws.limits.string_bytes, x.start, "namespace URI too long") ||
                !t::append_bytes(doc, x.ws, uri, x.start, true) { return false; }
            token = index + 1;
            doc.tokens[token].a = offset; doc.tokens[token].b = uri.len as u64;
            if xmlns { p.xmlns_uri = token; } else { p.xml_uri = token; }
        }
    } else {
        token = namespace_token(x, doc, prefix);
        if x.ws.error.category != goose_wire_error::Category.None { return false; }
    }
    if token == 0 { return prefix.len == 0 || syntax(x, "undeclared namespace prefix"); }
    doc.tokens[index + 1].a = doc.tokens[token].a;
    doc.tokens[index + 1].b = doc.tokens[token].b;
    return true;
}
fn attribute(x: Context, p: Parser&, doc: Doc&, name: const u8[:], value: const u8[:], defaulted: bool, tokenized: bool) -> bool {
    // Both the name and value are copied for every use of a DTD default,
    // including when the normalized value itself is empty.
    if defaulted && !expand_cost(x, p, name.len as u64 + value.len as u64) { return false; }
    let index = doc.tokens.len as u32;
    if !node(x, doc, if defaulted { DEFAULT_ATTRIBUTE } else { ATTRIBUTE }, 3) || !field(x, doc, name) || !field(x, doc, "") { return false; }
    if defaulted {
        if !field(x, doc, value) { return false; }
    } else {
        let at = x.ws.bytes.len;
        if !normalize(x, p, value, at, tokenized) || !field(x, doc, x.ws.bytes[at..]) || !drop_bytes(x, at) { return false; }
    }
    return bind_namespace(x, doc, index + 1);
}
fn compare_expanded(x: Context, doc: Doc&, a: u32, b: u32) -> i32 {
    let left = doc.tokens[a + 1]; let right = doc.tokens[b + 1];
    if left.a != right.a || left.b != right.b {
        let order, ok = goose_wire_name_index::compare(doc, a + 1, b + 1, x.ws, x.start);
        if !ok || order != 0 { return order; }
    }
    let l = data(doc, a as i64)[(doc.tokens[a].c as i64)..];
    let r = data(doc, b as i64)[(doc.tokens[b].c as i64)..];
    return compare_local(x, l, r);
}
fn compare_local(x: Context, l: const u8[:], r: const u8[:]) -> i32 {
    for i in min(l.len, r.len) {
        if !w::key_work(x.ws, 1, x.start) { return 0; }
        if l[i] < r[i] { return -1; } if l[i] > r[i] { return 1; }
    }
    return if l.len < r.len { -1 } else if l.len > r.len { 1 } else { 0 };
}
// In-place heap order over a temporary index, not the ordered attribute list.
// Comparing (URI, local) catches both lexical duplicates and aliased prefixes.
fn unique(x: Context, doc: Doc&, start: i64, count: i64) -> bool {
    if count < 2 { return true; }
    let base = x.ws.indices.len;
    if !w::reserve_component(x.ws, m::MemoryComponent.DuplicateIndexes, count as u64 * 4, x.start) { return false; }
    for i in count {
        if !w::key_work(x.ws, 1, x.start) { return false; }
        x.ws.indices.push((start + i * 4) as u32);
    }
    var width = count; var i = count / 2;
    loop {
        if i > 0 { i--; }
        else {
            width--;
            if width == 0 { break; }
            let top = x.ws.indices[base]; x.ws.indices[base] = x.ws.indices[base + width]; x.ws.indices[base + width] = top;
        }
        var pos = i;
        while pos * 2 + 1 < width {
            if !w::key_work(x.ws, 1, x.start) { return false; }
            var next = pos * 2 + 1;
            if next + 1 < width && compare_expanded(x, doc, x.ws.indices[base + next], x.ws.indices[base + next + 1]) < 0 { next++; }
            let current = x.ws.indices[base + pos];
            if compare_expanded(x, doc, current, x.ws.indices[base + next]) >= 0 { break; }
            x.ws.indices[base + pos] = x.ws.indices[base + next]; x.ws.indices[base + next] = current; pos = next;
        }
    }
    for j in (base + 1)..x.ws.indices.len {
        if !w::key_work(x.ws, 1, x.start) { return false; }
        if compare_expanded(x, doc, x.ws.indices[j - 1], x.ws.indices[j]) == 0 {
            return w::fail(x.ws, goose_wire_error::Category.DuplicateField, x.start, "duplicate expanded XML attribute name");
        }
    }
    x.ws.indices.resize(base, 0);
    return w::release_component_scratch(x.ws, m::MemoryComponent.DuplicateIndexes, count as u64 * 4, x.start);
}
fn start_node(x: Context, p: Parser&, doc: Doc&, name: const u8[:]) -> bool {
    if x.ws.frames.len == 0 {
        if p.root_seen { return syntax(x, "more than one document element"); }
        p.root_seen = true;
    }
    return node(x, doc, ELEMENT, 2) && field(x, doc, name) && field(x, doc, "");
}
fn complete_start(x: Context, p: Parser&, doc: Doc&, name: const u8[:], index: i64) -> bool {
    if !apply_defaults(x, p, doc, name, index) || !index_namespaces(x, doc) ||
        !resolve(x, p, doc, (index + 1) as u32, false) { return false; }
    let count = doc.tokens[index].a as i64;
    for i in count { if !resolve(x, p, doc, (index + 4 + i * 4) as u32, true) { return false; } }
    return unique(x, doc, index + 4, count);
}
fn open_element(s: const u8[:], c: Cursor&, x: Context, p: Parser&, doc: Doc&) -> bool {
    let at = c.i;
    if !qname(s, c, x) { return false; }
    let name = s[at..c.i];
    let index = doc.tokens.len;
    if !start_node(x, p, doc, name) { return false; }
    while spaces(s, c, x) && peek(s, c) != '/' && peek(s, c) != '>' {
        let start = c.i;
        if !qname(s, c, x) { return false; }
        let key = s[start..c.i];
        let value, valid = equal_quoted(s, c, x);
        if !valid || !attribute(x, p, doc, key, slice(s, value), false, tokenized_attr(x, p, name, key)) { return false; }
    }
    let empty = eat(s, c, '/');
    return eat(s, c, '>') && complete_start(x, p, doc, name, index) && (!empty || close_node(x, doc));
}
fn close_element(s: const u8[:], c: Cursor&, x: Context, doc: Doc&) -> bool {
    if x.ws.frames.len == 0 || x.ws.frames[x.ws.frames.len - 1].kind != ELEMENT { return false; }
    let at = c.i;
    if !qname(s, c, x) || !same(s[at..c.i], data(doc, parent(x) as i64 + 1), x) { return syntax(x, "XML end tag mismatch"); }
    spaces(s, c, x);
    return eat(s, c, '>') && close_node(x, doc);
}
