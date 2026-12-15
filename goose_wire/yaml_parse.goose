// YAML 1.2.2 §§7.4, 8.2, 9. Prefix ambiguity is confined to the
// specification's single-line, 1024-code-point implicit key lookahead.
namespace goose_wire_yaml;
import std;
import yaml_lex;
import yaml_scalar;
import model;
import workspace;
import error;

fn add_node(p: Parser&) -> i64 {
    let node = Node { start: p.pos, body: p.pos, end: p.pos };
    if !reserve_tree(p, storage_size(node)) { return -1; }
    let id = p.tree.nodes.len;
    p.tree.nodes.push(node);
    return id;
}
fn open_group(p: Parser&, id: i64, map: bool, flow: bool) -> bool {
    // An independent hard bound protects native call frames even when an
    // application deliberately configures a huge workspace depth limit.
    if !goose_wire_workspace::admit_extent(p.ws, p.depth, 1, min(256, p.ws.limits.depth), p.pos as u64, "YAML nesting limit") { return false; }
    p.depth++;
    p.ws.accounting.max_depth = max(p.ws.accounting.max_depth, p.depth);
    p.tree.nodes[id].kind = if map { Kind.Mapping } else { Kind.Sequence };
    p.tree.nodes[id].style = if flow { Style.Flow } else { Style.Block };
    return true;
}
fn admit_child(p: Parser&, id: i64) -> bool {
    let n = p.tree.nodes[id].children as u64;
    if p.tree.nodes[id].kind == Kind.Mapping {
        return goose_wire_workspace::admit_extent(p.ws, n / 2, 1, p.ws.limits.members, p.pos as u64, "YAML member limit");
    }
    return goose_wire_workspace::admit_extent(p.ws, n, 1, p.ws.limits.elements, p.pos as u64, "YAML element limit");
}
fn link(p: Parser&, id: i64, last: i64&, child: i64) {
    if last < 0 { p.tree.nodes[id].first = child; }
    else { p.tree.nodes[last].sibling = child; }
    p.tree.nodes[id].children++;
    p.tree.nodes[id].end = p.tree.nodes[child].end;
    last = child;
}
fn implicit_length(p: Parser&, s: const u8[:], start: i64) -> bool {
    var n = 0;
    for c in s[start..p.pos] {
        if !check(p) { return false; }
        if (c & 0xC0) != 0x80 { n++; }
        if n > 1024 { return syntax(p, "implicit mapping key exceeds 1024 characters"); }
    }
    return true;
}
recursive fn flow_item(p: Parser&, s: const u8[:], id: i64, minimum: i64, flow: bool, key: bool) -> bool {
    while peek(p, s) == '&' || peek(p, s) == '!' {
        if !property(p, s, id) || !spaces(p, s) { return false; }
        if flow && !flow_space(p, s, minimum) { return false; }
        if !flow && (boundary(peek(p, s)) || peek(p, s) == '#') { return syntax(p, "incomplete implicit key"); }
    }
    p.tree.nodes[id].body = p.pos;
    let start = p.tree.bytes.len;
    let c = peek(p, s);
    if c == '*' {
        if !alias(p, s, id) { return false; }
    } else if c == '[' || c == '{' {
        if !flow_collection(p, s, id, minimum) { return false; }
    } else {
        if c == '"' || c == '\'' {
            p.tree.nodes[id].style = if c == '"' { Style.Double } else { Style.Single };
            if !quoted(p, s, start, minimum) { return false; }
        } else if !(key && colon(p, s, flow)) && !(flow && (c == ',' || c == ']' || c == '}')) {
            if !plain(p, s, start, minimum, flow, key && !flow) { return false; }
        }
        p.tree.nodes[id].text = Span { start, p.tree.bytes.len };
    }
    p.tree.nodes[id].end = p.pos;
    return true;
}
recursive fn flow_collection(p: Parser&, s: const u8[:], id: i64, minimum: i64) -> bool {
    let map = peek(p, s) == '{';
    let close: u8 = if map { '}' } else { ']' };
    if !open_group(p, id, map, true) { return false; }
    p.pos++;
    if !flow_space(p, s, minimum) { return false; }
    var last = -1;
    while peek(p, s) != close {
        if !admit_child(p, id) { return false; }
        if peek(p, s) == ',' || peek(p, s) == ']' || peek(p, s) == '}' { return syntax(p, "missing flow entry"); }
        let pair_start = p.pos;
        let explicit = indicator(p, s, '?');
        if explicit { p.pos++; if !flow_space(p, s, minimum) { return false; } }
        let line = p.line;
        let key = add_node(p);
        if key < 0 || !flow_item(p, s, key, minimum, true, true) || !flow_space(p, s, minimum) { return false; }
        let pair = peek(p, s) == ':';
        if pair && !explicit && !map && line != p.line { return syntax(p, "multiline implicit flow pair key"); }
        if pair && !explicit && !implicit_length(p, s, p.tree.nodes[key].start) { return false; }
        if map || pair || explicit {
            var parent = id;
            var tail = last;
            if !map {
                parent = add_node(p);
                if parent < 0 || !open_group(p, parent, true, true) || !admit_child(p, parent) { return false; }
                p.tree.nodes[parent].start = pair_start;
                p.tree.nodes[parent].body = pair_start;
                tail = -1;
            }
            link(p, parent, tail, key);
            if pair {
                // [147] A YAML-style key needs separation before a nonempty
                // value. Adjacent collections are legal only for JSON keys.
                let next = at(p, s, p.pos + 1);
                if p.tree.nodes[key].style == Style.Plain && !boundary(next) && next != close && next != ',' {
                    return syntax(p, "missing flow value separation");
                }
                p.pos++;
                if !flow_space(p, s, minimum) { return false; }
            }
            let value = add_node(p);
            if value < 0 { return false; }
            if pair && peek(p, s) != close && peek(p, s) != ',' {
                if !flow_item(p, s, value, minimum, true, false) || !flow_space(p, s, minimum) { return false; }
            } else if !pair {
                let at = p.tree.nodes[key].end;
                p.tree.nodes[value] = Node { start: at, body: at, end: at, omitted_colon: 0 };
            }
            link(p, parent, tail, value);
            if !map { p.depth--; link(p, id, last, parent); }
            else { last = tail; }
        } else { link(p, id, last, key); }
        if peek(p, s) == close { break; }
        if peek(p, s) != ',' { return syntax(p, "expected comma or closing flow delimiter"); }
        p.pos++;
        if !flow_space(p, s, minimum) { return false; }
    }
    p.pos++; p.depth--;
    return true;
}
// Non-consuming recognizer; actual parsing and length validation happen once.
fn mapping_ahead(p: Parser&, s: const u8[:]) -> bool {
    if indicator(p, s, '?') || indicator(p, s, ':') { return true; }
    let stop = p.pos + min(4097, s.len - p.pos);
    var i = p.pos;
    var quote: u8 = 0;
    var nesting = 0;
    var first = true;
    while i < stop && !eol(s[i]) {
        if !check(p) { return false; }
        let c = s[i];
        if quote != 0 {
            if c == quote {
                if c == '\'' && at(p, s, i + 1) == '\'' { i++; }
                else { quote = 0; }
            } else if c == '\\' && quote == '"' && i + 1 < stop { i++; }
        } else if c == '#' && i > p.pos && space(s[i-1]) { return false; }
        else if first && (c == '&' || c == '!' || c == '*') {
            let verbatim = c == '!' && at(p, s, i + 1) == '<';
            while i < stop && !boundary(s[i]) && (verbatim || !flow_sign(s[i])) {
                if !check(p) { return false; }
                let end = verbatim && s[i] == '>';
                i++;
                if end { break; }
            }
            continue;
        } else if first && (c == '"' || c == '\'') {
            quote = c; first = false;
        } else if (first || nesting > 0) && (c == '[' || c == '{') { nesting++; first = true; }
        else if nesting > 0 && (c == ']' || c == '}') { nesting--; first = false; }
        else if nesting > 0 && (c == ',' || c == ':' || c == '?') { first = true; }
        else if nesting == 0 && c == ':' && boundary(at(p, s, i + 1)) { return true; }
        else if !space(c) { first = false; }
        i++;
    }
    return false;
}
fn next_block(p: Parser&, s: const u8[:], id: i64) -> bool {
    let line = p.line;
    let at_start = p.pos == p.line || p.tree.nodes[id].style == Style.Block;
    if !separate(p, s) { return false; }
    return at_start || p.line != line || p.pos == s.len || syntax(p, "unexpected trailing content");
}
recursive fn nested(p: Parser&, s: const u8[:], id: i64, parent: i64, compact: bool, indentless: bool) -> bool {
    let line = p.line;
    let begin = p.pos;
    if !separate(p, s) { return false; }
    if finished(p, s) || p.line != line && p.pos - p.line <= parent &&
        !(indentless && p.pos - p.line == parent && indicator(p, s, '-')) {
        p.tree.nodes[id].start = begin; p.tree.nodes[id].body = begin; p.tree.nodes[id].end = begin;
        return true;
    }
    let inline = p.line == line;
    if !inline && !indent(p, s, min(parent + 1, p.pos - p.line)) { return false; }
    return block_node(p, s, id, parent, !inline || compact, if inline { begin } else { p.line }, indentless);
}
recursive fn block_collection(p: Parser&, s: const u8[:], id: i64, map: bool, column: i64, begin: i64) -> bool {
    if !open_group(p, id, map, false) { return false; }
    for c in s[begin..p.pos] {
        if !check(p) { return false; }
        if c != ' ' { return syntax(p, "tab before block collection"); }
    }
    var last = -1;
    while !finished(p, s) && p.pos - p.line == column {
        if !check(p) { return false; }
        if !map && !indicator(p, s, '-') { break; }
        if !admit_child(p, id) { return false; }
        var explicit = false;
        if map {
            explicit = indicator(p, s, '?');
            let key = add_node(p);
            if key < 0 { return false; }
            if explicit {
                p.pos++;
                if !nested(p, s, key, column, true, true) { return false; }
            } else {
                let line = p.line;
                if !flow_item(p, s, key, column + 1, false, true) || !spaces(p, s) { return false; }
                if p.line != line || !indicator(p, s, ':') { return syntax(p, "expected : after single-line mapping key"); }
                if !implicit_length(p, s, p.tree.nodes[key].start) { return false; }
            }
            link(p, id, last, key);
        }
        let value = add_node(p);
        if value < 0 { return false; }
        if !explicit || p.pos - p.line == column && indicator(p, s, ':') {
            p.pos++;
            if !nested(p, s, value, column, !map || explicit, map) { return false; }
        } else {
            // Insert before the following line's indentation, including
            // when that line belongs to a less-indented ancestor.
            let at = if p.pos < s.len { p.line } else { p.pos };
            p.tree.nodes[value] = Node { start: at, body: at, end: at, omitted_colon: column + 1 };
        }
        link(p, id, last, value);
        if !finished(p, s) && p.pos - p.line == column && !indent(p, s, column) { return false; }
    }
    p.depth--;
    return true;
}
recursive fn block_node(p: Parser&, s: const u8[:], id: i64, parent: i64, allow_group: bool, begin: i64, indentless: bool) -> bool {
    p.tree.nodes[id].start = p.pos;
    p.tree.nodes[id].body = p.pos;
    p.tree.nodes[id].end = p.pos;
    var group = allow_group;
    var prefix = begin;
    loop {
        if !check(p) { return false; }
        let seq = indicator(p, s, '-');
        if group && (seq || mapping_ahead(p, s)) {
            p.tree.nodes[id].body = p.pos;
            return block_collection(p, s, id, !seq, p.pos - p.line, prefix);
        }
        if peek(p, s) != '!' && peek(p, s) != '&' { break; }
        if !property(p, s, id) { return false; }
        p.tree.nodes[id].body = p.pos; p.tree.nodes[id].end = p.pos;
        let line = p.line;
        if !separate(p, s) { return false; }
        group = p.line != line;
        prefix = p.line;
        if finished(p, s) || group && p.pos - p.line <= parent &&
            !(indentless && p.pos - p.line == parent && indicator(p, s, '-')) { return true; }
        if group && !indent(p, s, min(parent + 1, p.pos - p.line)) { return false; }
    }
    p.tree.nodes[id].body = p.pos;
    if peek(p, s) == '|' || peek(p, s) == '>' {
        p.tree.nodes[id].style = if peek(p, s) == '|' { Style.Literal } else { Style.Folded };
        let start = p.tree.bytes.len;
        if !block_text(p, s, start, parent) { return false; }
        p.tree.nodes[id].text = Span { start, p.tree.bytes.len };
        p.tree.nodes[id].end = p.pos;
    } else if !flow_item(p, s, id, parent + 1, false, false) { return false; }
    return next_block(p, s, id);
}
fn parse_stream(p: Parser&, s: const u8[:]) -> bool {
    while p.pos < s.len {
        if !check(p) { return false; }
        if !separate(p, s) { return false; }
        while p.pos == p.line && bom(p, s) {
            if !check(p) { return false; }
            p.pos += 3; p.line = p.pos;
            if !separate(p, s) { return false; }
        }
        if p.pos == s.len { break; }
        if marker(p, s, '.') {
            p.pos += 3;
            if !spaces(p, s) || !comment(p, s) { return false; }
            if p.pos < s.len && !eol(peek(p, s)) { return syntax(p, "invalid document end marker"); }
            if p.pos < s.len { newline(p, s); }
            continue;
        }
        if p.tree.documents.len > 0 && !p.tree.documents[p.tree.documents.len-1].explicit_end && !marker(p, s, '-') {
            return syntax(p, "missing document separation marker");
        }
        if !goose_wire_workspace::admit_extent(p.ws, p.tree.documents.len as u64, 1, p.ws.limits.pieces, p.pos as u64, "YAML document count limit") { return false; }
        if p.pos == p.line && peek(p, s) == '%' && !directives(p, s) { return false; }
        let explicit = marker(p, s, '-');
        let line = p.line;
        if explicit { p.pos += 3; }
        let id = add_node(p);
        if id < 0 { return false; }
        // Keep an empty document's insertion point after '---', before
        // comments and separation, not on the next document's marker.
        if explicit && !separate(p, s) { return false; }
        if !finished(p, s) && !block_node(p, s, id, -1, !explicit || line != p.line, p.line, false) { return false; }
        if !finished(p, s) { return syntax(p, "expected YAML document boundary"); }
        let doc = Document { id, explicit, marker(p, s, '.') };
        if !reserve_tree(p, storage_size(doc)) { return false; }
        p.tree.documents.push(doc);
        if !bind_aliases(p) { return false; }
        p.handle_base = p.handles.len;
    }
    return p.ws.error.category == goose_wire_error::Category.None;
}
