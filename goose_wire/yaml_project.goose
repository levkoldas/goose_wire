namespace goose_wire_yaml;
import std;
import model;
import workspace;
import error;
import tape;
import yaml_lex;
import yaml_input;
import yaml_resolve;
import yaml_keys;

// Keep cycles and sharing in Syntax. A tree tape cannot represent cycles;
// expansion is bounded by actual nodes visited, not merely alias spellings.
// Compare https://eemeli.org/yaml/#tojs (maxAliasCount).
struct Projection {
    tree: Syntax&, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
    options: Options, expanded: u64 = 0, path: i64[..256] = []
}
fn projection_error(p: Projection&, off: u64) -> bool {
    return goose_wire_workspace::fail(p.ws, goose_wire_error::Category.APIState, off, "invalid YAML syntax graph");
}
fn interval(s: Span, len: i64) -> bool { s.start >= 0 && s.end >= s.start && s.end <= len }
recursive fn compose(p: Projection&, index: i64, depth: u64, reference: Span) -> bool {
    if index < 0 || index >= p.tree.nodes.len { return projection_error(p, 0); }
    var id = index;
    var source = reference;
    if p.tree.nodes[index].kind == Kind.Alias {
        id = p.tree.nodes[index].target;
        if id < 0 || id >= index || p.tree.nodes[id].kind == Kind.Alias { return projection_error(p, 0); }
        if source.start < 0 { source = Span { p.tree.nodes[index].start, p.tree.nodes[index].end }; }
        for ancestor in p.path {
            if !goose_wire_workspace::work(p.ws, 1, source.start as u64) { return false; }
            if ancestor == id { return goose_wire_workspace::fail(p.ws, goose_wire_error::Category.UnsupportedCapability, source.start as u64, "recursive YAML graph requires Syntax"); }
        }
    }
    let node = p.tree.nodes[id];
    if !interval(node.tag, p.tree.bytes.len) || !interval(node.text, p.tree.bytes.len) || node.start < 0 || node.end < node.start { return projection_error(p, 0); }
    if source.start >= 0 {
        if !goose_wire_workspace::admit_extent(p.ws, p.expanded, 1, p.options.max_alias_nodes, source.start as u64, "YAML alias expansion limit") { return false; }
        p.expanded++;
    }
    let off = if source.start < 0 { node.start as u64 } else { source.start as u64 };
    let end = if source.start < 0 { node.end as u64 } else { source.end as u64 };
    if !goose_wire_workspace::work(p.ws, 1, off) { return false; }
    let tag = p.tree.bytes[node.tag.start..node.tag.end];
    if !goose_wire_workspace::admit_extent(p.ws, 0, tag.len as u64, p.ws.limits.string_bytes, off, "YAML tag too long") { return false; }
    let kind = explicit_type(tag);
    let group = node.kind != Kind.Scalar;
    if group && kind != Type.Custom && kind != Type.Infer && tag != "!" &&
       !(kind == Type.Map && node.kind == Kind.Mapping || kind == Type.Seq && node.kind == Kind.Sequence) { return bad_type(p.ws, off); }
    let levels: u64 = (if group { 1 } else { 0 }) + (if kind == Type.Custom { 1 } else { 0 });
    if !goose_wire_workspace::admit_extent(p.ws, depth, levels, min(p.ws.limits.depth, 256), off, "YAML projection depth exceeded") ||
       !goose_wire_tape::admit_token_count(p.doc.tokens.len as u64, if kind == Type.Custom { 2 } else { 1 }, p.ws, off) { return false; }
    let outer = p.doc.tokens.len;
    if kind == Type.Custom {
        // YAML TAG is unary. Its a,b pair is the byte interval (offset,
        // length) of the expanded tag, not a CBOR tag number.
        let wrapper = goose_wire_model::Token { kind: goose_wire_model::TAG, a: p.doc.bytes.len as u64, b: tag.len as u64, c: 1 };
        if !goose_wire_tape::append_bytes(p.doc, p.ws, tag, off, true) || !goose_wire_tape::append_span(p.doc, p.ws, wrapper, off, end) { return false; }
    }
    let pos = p.doc.tokens.len;
    var t = goose_wire_model::Token { kind: goose_wire_model::TEXT, next: (pos + 1) as u32 };
    if !group {
        let text = p.tree.bytes[node.text.start..node.text.end];
        if !goose_wire_workspace::admit_extent(p.ws, 0, text.len as u64, p.ws.limits.string_bytes, off, "YAML scalar too long") ||
           !resolve(text, kind, node.style, p.options.schema, t, p.doc, p.ws, off) { return false; }
    } else {
        let map = node.kind == Kind.Mapping;
        if node.children < 0 || map && node.children % 2 != 0 { return projection_error(p, off); }
        t.kind = if map { goose_wire_model::MAP } else { goose_wire_model::SEQUENCE };
        t.c = if map { (node.children / 2) as u64 } else { node.children as u64 };
        if !goose_wire_workspace::admit_extent(p.ws, 0, t.c, if map { p.ws.limits.members } else { p.ws.limits.elements }, off, "YAML collection size exceeded") { return false; }
    }
    if !goose_wire_tape::append_span(p.doc, p.ws, t, off, end) { return false; }
    if group {
        p.path.push(id);
        var child = node.first;
        for i in node.children {
            if !compose(p, child, depth + levels, source) { return false; }
            child = p.tree.nodes[child].sibling;
        }
        p.path.pop();
        if child != -1 { return projection_error(p, off); }
        p.doc.tokens[pos].next = p.doc.tokens.len as u32;
        if node.kind == Kind.Mapping {
            let saved = goose_wire_workspace::mark(p.ws);
            let ok = ordered_keys(p.doc, pos as u32, p.ws, false);
            if !goose_wire_workspace::restore(p.ws, saved) || !ok { return false; }
        }
    }
    if kind == Type.Custom { p.doc.tokens[outer].next = p.doc.tokens.len as u32; }
    return true;
}
fn publish(tree: Syntax&, index: i64, length: u64, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, options: Options) -> bool {
    var projection = Projection { tree, doc, ws, options };
    if !compose(projection, tree.documents[index].root, 0, Span { -1, -1 }) { return false; }
    doc.source_length = length;
    doc.validation_flags = goose_wire_tape::VALID_SYNTAX | goose_wire_tape::VALID_DUPLICATE_KEYS;
    return goose_wire_tape::finalize(doc, ws);
}
fn end_parse(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, mark: goose_wire_workspace::Mark, valid: bool) -> bool {
    if !goose_wire_workspace::restore(ws, mark) || !valid {
        goose_wire_tape::reset(doc, ws); return false;
    }
    ws.state = goose_wire_model::State.Complete;
    return true;
}
fn start_document(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let ready = ws.state == goose_wire_model::State.Ready;
    if !start_yaml(ws) {
        if ready { goose_wire_tape::reset(doc, ws); }
        return false;
    }
    return goose_wire_tape::begin(doc, ws, goose_wire_model::Domain.Wire, 1);
}
fn project(tree: Syntax&, index: i64, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if !start_document(doc, ws) { return false; }
    if !tree.published || index < 0 || index >= tree.documents.len { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "unavailable YAML document"); }
    let mark = goose_wire_workspace::mark(ws);
    let valid = goose_wire_workspace::admit_input(ws, tree.source.len as u64, 0) && publish(tree, index, tree.source.len as u64, doc, ws, options);
    return end_parse(doc, ws, mark, valid);
}
fn parse_one(input: const u8[:], doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, options: Options, empty_ok: bool, enc: Encoding = Encoding.UTF8) -> bool {
    var tree = Syntax {};
    if !parse_input(input, tree, ws, enc) { return false; }
    if tree.documents.len == 0 {
        return empty_ok || goose_wire_workspace::fail(ws, goose_wire_error::Category.UnexpectedEnd, input.len as u64, "no YAML document");
    }
    if tree.documents.len > 1 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, tree.nodes[tree.documents[1].root].start as u64, "multiple YAML documents require stream API"); }
    return publish(tree, 0, input.len as u64, doc, ws, options);
}
fn parse_document(input: const u8[:], doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, options: Options = Options {}) -> bool {
    if !start_document(doc, ws) { return false; }
    let mark = goose_wire_workspace::mark(ws);
    let valid = goose_wire_workspace::admit_input(ws, input.len as u64, 0) && parse_one(input, doc, ws, options, false, encoding(input));
    return end_parse(doc, ws, mark, valid);
}
