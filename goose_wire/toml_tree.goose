namespace goose_wire_toml_tree;
import std;
import model;
import error;
import workspace;
import tape;
import unicode;
import toml_scan;
import avl;

namespace t = goose_wire_tape;
namespace w = goose_wire_workspace;
namespace m = goose_wire_model;
namespace e = goose_wire_error;
namespace scan = goose_wire_toml_scan;
// https://toml.io/en/v1.1.0#table and #array-of-tables
// TOML may reopen a super-table or interleave definitions. Resolve the names
// before flattening to preorder, while writing decoded text directly to its
// permanent arena. Node 0 is the root and the null sibling/index sentinel.
enum Form { Value, Implicit, Dotted, Header, ArrayOfTables }
struct Node {
    key: scan::Name = scan::Name {},
    token: m::Token = m::Token { 0 },
    span: t::SourceSpan = t::SourceSpan {},
    form: Form = Form.Value,
    parent: u32 = 0, depth: u32 = 0, first: u32 = 0, last: u32 = 0, sibling: u32 = 0,
    names: u32 = 0, left: u32 = 0, right: u32 = 0, height: u8 = 1,
    tape_index: u32 = 0
}
struct Tree { section: u32 = 0, nodes: Node[>..<] = [] }
// Key and non-contiguous table spans cannot be treated as value literals.
let KEY: u8 = 1;
let SECTION: u8 = 2;
fn begin(tree: Tree&, ws: w::DecodeWorkspace&) -> bool {
    if !w::admit_depth(ws, 0, 1, 0) ||
       !w::reserve(ws, storage_size(Node {}), 0) { return false; }
    tree.section = 0;
    tree.nodes.push(Node { depth: 1, form: Form.Header, token: m::Token { kind: m::MAP, flags: SECTION } });
    return true;
}
fn child(tree: Tree&, parent: u32, key: scan::Name,
         ws: w::DecodeWorkspace&, offset: u64) -> u32, bool {
    let table = tree.nodes[parent].token.kind == m::MAP;
    let limit = if table { ws.limits.members } else { ws.limits.elements };
    if !w::admit_extent(ws, tree.nodes[parent].token.c, 1, limit, offset, "TOML container limit exceeded") ||
       !t::admit_token_count(tree.nodes.len as u64, 1, ws, offset) ||
       !w::reserve(ws, storage_size(Node {}), offset) { return 0, false; }
    // The AVL links, height and root are part of the node, not a second allocation.
    if table && !w::retain_component(ws, m::MemoryComponent.DuplicateIndexes, 13, false, offset) { return 0, false; }
    let id = tree.nodes.len as u32;
    let previous = tree.nodes[parent].last;
    tree.nodes.push(Node { key: key, parent: parent });
    if previous != 0 { tree.nodes[previous].sibling = id; }
    else { tree.nodes[parent].first = id; }
    tree.nodes[parent].last = id;
    tree.nodes[parent].token.c++;
    return id, true;
}
fn container(tree: Tree&, id: u32, form: Form, kind: u8, start: u64, end: u64,
             ws: w::DecodeWorkspace&) -> bool {
    let depth = tree.nodes[tree.nodes[id].parent].depth;
    if !w::admit_depth(ws, depth, 1, start) { return false; }
    tree.nodes[id].depth = depth + 1;
    tree.nodes[id].form = form;
    tree.nodes[id].token.kind = kind;
    if form != Form.Value { tree.nodes[id].token.flags = SECTION; }
    tree.nodes[id].span = t::SourceSpan { start, end };
    return true;
}
// Unlike a close-time duplicate check, lookup must also return an existing
// child while definitions are still arriving. Intrusive AVL indexing gives
// deterministic logarithmic access even with adversarial or sorted keys.
// https://xlinux.nist.gov/dads/HTML/avltree.html
fn insert(tree: Tree&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, table: u32, root: u32,
          key: scan::Name) -> u32, u32, bool {
    var path = goose_wire_avl::Path {};
    var at = root;
    while at != 0 {
        let other = tree.nodes[at].key;
        let order, compared = goose_wire_avl::compare(doc.bytes[key.at..key.at + key.size],
            doc.bytes[other.at..other.at + other.size], ws, key.start);
        if !compared { return 0, 0, false; }
        if order == 0 {
            // Only the first occurrence owns decoded name bytes.
            return root, at, t::truncate(doc, ws, doc.tokens.len, key.at, doc.annotations.len);
        }
        goose_wire_avl::descend(path, at, order > 0);
        at = if order < 0 { tree.nodes[at].left } else { tree.nodes[at].right };
    }
    if !w::key_work(ws, path.parents.len as u64, key.start) { return 0, 0, false; }
    let id, ok = child(tree, table, key, ws, key.start);
    if !ok { return 0, 0, false; }
    // The document root is not part of the one-based child index.
    return goose_wire_avl::attach(tree.nodes[1..], path), id, true;
}
fn conflict(ws: w::DecodeWorkspace&, pos: u64) -> bool {
    return w::fail(ws, e::Category.DuplicateField, pos, "TOML key or table already defined");
}
fn path(tree: Tree&, s: scan::Scanner&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, input: const u8[:], base: u32, header: bool) -> u32, bool {
    let start = scan::offset(s);
    if header { s.pos++; }
    let array = header && scan::take(s, input, '[');
    var table = base;
    loop {
        if !scan::skip_space(s, ws, input) { return 0, false; }
        let key, read = scan::name(s, doc, ws, input);
        if !read || !scan::skip_space(s, ws, input) { return 0, false; }
        let count = tree.nodes.len;
        let root, id, ok = insert(tree, doc, ws, table, tree.nodes[table].names, key);
        if !ok { return 0, false; }
        tree.nodes[table].names = root;
        let fresh = tree.nodes.len != count;
        let form = tree.nodes[id].form;
        if scan::take(s, input, '.') {
            if fresh {
                if !container(tree, id, if header { Form.Implicit } else { Form.Dotted }, m::MAP,
                    start, key.end, ws) { return 0, false; }
            } else if header && form == Form.ArrayOfTables {
                table = tree.nodes[id].last;
                continue;
            } else if form == Form.Value || (!header && (form == Form.Header || form == Form.ArrayOfTables)) {
                return 0, conflict(ws, key.start);
            } else if !header { tree.nodes[id].form = Form.Dotted; }
            table = id;
            continue;
        }
        if !header {
            if !fresh { return 0, conflict(ws, key.start); }
            if !scan::take(s, input, '=') { return 0, scan::invalid(s, ws, input, "expected '=' after TOML key"); }
            return id, scan::skip_space(s, ws, input);
        }
        if !scan::take(s, input, ']') || (array && !scan::take(s, input, ']')) {
            return 0, scan::invalid(s, ws, input, "unterminated TOML table header");
        }
        let end = scan::offset(s);
        if array {
            if !fresh && form != Form.ArrayOfTables { return 0, conflict(ws, key.start); }
            if fresh && !container(tree, id, Form.ArrayOfTables, m::SEQUENCE, start, end, ws) { return 0, false; }
            let item, added = child(tree, id, scan::Name {}, ws, start);
            return item, added && container(tree, item, Form.Header, m::MAP, start, end, ws);
        }
        if !fresh {
            if form != Form.Implicit { return 0, conflict(ws, key.start); }
            tree.nodes[id].form = Form.Header;
            tree.nodes[id].span.end = end;
            return id, true;
        }
        return id, container(tree, id, Form.Header, m::MAP, start, end, ws);
    }
}
fn value(tree: Tree&, s: scan::Scanner&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, input: const u8[:], target: u32) -> bool {
    var id = target;
    loop {
        let start = scan::offset(s);
        if !w::work(ws, 1, start) { return false; }
        let c = scan::peek(s, input);
        var opening = c == '[' || c == '{';
        if opening {
            let kind = if c == '[' { m::SEQUENCE } else { m::MAP };
            if !container(tree, id, Form.Value, kind, start, start, ws) { return false; }
            s.pos++;
        } else {
            let scalar, ok = scan::scalar(s, doc, ws, input);
            if !ok { return false; }
            tree.nodes[id].token = scalar;
            tree.nodes[id].span = t::SourceSpan { start, scan::offset(s) };
        }
        loop {
            if !opening {
                if id == target { return true; }
                id = tree.nodes[id].parent;
                while tree.nodes[id].form == Form.Dotted {
                    if !w::work(ws, 1, scan::offset(s)) { return false; }
                    id = tree.nodes[id].parent;
                }
            }
            if !scan::trivia(s, ws, input) { return false; }
            let array = tree.nodes[id].token.kind == m::SEQUENCE;
            let close: u8 = if array { ']' } else { '}' };
            if !opening && scan::peek(s, input) != close {
                if !scan::take(s, input, ',') { return scan::invalid(s, ws, input, "expected TOML comma or closing delimiter"); }
                if !scan::trivia(s, ws, input) { return false; }
            }
            if scan::take(s, input, close) {
                tree.nodes[id].span.end = scan::offset(s);
                opening = false;
                continue;
            }
            if array {
                let item, added = child(tree, id, scan::Name {}, ws, scan::offset(s));
                if !added { return false; }
                id = item;
            } else {
                let item, added = path(tree, s, doc, ws, input, id, false);
                if !added { return false; }
                id = item;
            }
            break;
        }
    }
}
fn consume(tree: Tree&, input: const u8[:], base: u64, doc: t::DocumentOwner&,
           ws: w::DecodeWorkspace&, allow_bom: bool) -> bool {
    if !goose_wire_unicode::validate_text(input, ws, base) || !w::work(ws, input.len as u64, base) { return false; }
    var s = scan::Scanner { base };
    if base == 0 && allow_bom && input.len >= 3 && input[0] == 0xEF && input[1] == 0xBB && input[2] == 0xBF { s.pos = 3; }
    loop {
        if !scan::trivia(s, ws, input) { return false; }
        if s.pos == input.len { return true; }
        let header = scan::peek(s, input) == '[';
        let id, ok = path(tree, s, doc, ws, input, if header { 0 } else { tree.section }, header);
        if !ok { return false; }
        if header { tree.section = id; }
        else if !value(tree, s, doc, ws, input, id) { return false; }
        if !scan::trivia(s, ws, input, true) { return false; }
    }
}
fn flatten(tree: Tree&, size: u64, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    tree.nodes[0].span.end = size;
    var id: u32 = 0;
    loop {
        let key = tree.nodes[id].key;
        if key.end != 0 {
            let name = m::Token { kind: m::TEXT, flags: KEY, a: key.at as u64, b: key.size as u64 };
            if !t::append_span(doc, ws, name, key.start, key.end) { return false; }
            doc.tokens[doc.tokens.len - 1].next = doc.tokens.len as u32;
        }
        tree.nodes[id].tape_index = doc.tokens.len as u32;
        if !t::append(doc, ws, tree.nodes[id].token, tree.nodes[id].span) { return false; }
        if tree.nodes[id].first != 0 { id = tree.nodes[id].first; continue; }
        loop {
            let index = tree.nodes[id].tape_index;
            doc.tokens[index].next = doc.tokens.len as u32;
            if id == 0 { return true; }
            if !w::work(ws, 1, doc.spans[index].start) { return false; }
            let parent = tree.nodes[id].parent;
            let enclosing = tree.nodes[parent].tape_index;
            doc.spans[enclosing].end = max(doc.spans[enclosing].end, doc.spans[index].end);
            if tree.nodes[id].sibling != 0 { id = tree.nodes[id].sibling; break; }
            id = parent;
        }
    }
}
