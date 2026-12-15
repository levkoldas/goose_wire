// https://yaml.org/spec/1.2.2/#52-character-encodings
namespace goose_wire_yaml;
import std;
import binary;
import yaml_lex;
import yaml_parse;
import model;
import error;
import workspace;
import unicode;

enum Encoding { UTF8, LE16, BE16, LE32, BE32 }
fn encoding(s: const u8[:]) -> Encoding {
    if s.len >= 4 {
        let prefix = binary::u32be(s, 0);
        if prefix == 0x0000FEFF || prefix >> 8 == 0 { return Encoding.BE32; }
        if prefix == 0xFFFE0000 || prefix & 0xFFFFFF == 0 { return Encoding.LE32; }
    }
    if s.len >= 2 {
        if s[0] == 0 || binary::u16be(s, 0) == 0xFEFF { return Encoding.BE16; }
        if s[1] == 0 || binary::u16be(s, 0) == 0xFFFE { return Encoding.LE16; }
    }
    return Encoding.UTF8;
}
fn unit_size(enc: Encoding) -> i64 {
    if enc == Encoding.UTF8 { return 1; }
    if enc == Encoding.LE16 || enc == Encoding.BE16 { return 2; }
    return 4;
}
fn unit(s: const u8[:], i: i64, enc: Encoding) -> u32 {
    match enc {
        UTF8 => s[i], LE16 => binary::u16le(s, i),
        BE16 => binary::u16be(s, i), LE32 => binary::u32le(s, i), BE32 => binary::u32be(s, i),
    }
}
fn printable(cp: u32) -> bool {
    cp == 9 || cp == 10 || cp == 13 || cp >= 32 && cp <= 126 || cp == 0x85 ||
    cp >= 0xA0 && cp != 0xFFFE && cp != 0xFFFF && goose_wire_model::is_scalar(cp)
}
fn invalid_text(ws: goose_wire_workspace::DecodeWorkspace&, at: i64) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, at as u64, "invalid YAML character or encoding");
}
// §5.1 nb-json permits non-C0 controls and noncharacters *only* inside
// quoted scalars. Revisit the exceptional input only, against source ranges
// rather than guessing quote state from punctuation in comments and text.
fn check_quoted(p: Parser&, s: const u8[:]) -> bool {
    var i = 0;
    var id = 0;
    while i < s.len {
        if !check(p) { return false; }
        let cp, next, ok = goose_wire_unicode::scan_scalar(s, i);
        if !ok { return invalid_text(p.ws, i); }
        if !printable(cp) || cp == 0xFEFF && i != 0 && !eol(s[i-1]) {
            while id < p.tree.nodes.len && (p.tree.nodes[id].end <= i || p.tree.nodes[id].kind != Kind.Scalar) {
                if !check(p) { return false; }
                id++;
            }
            if id == p.tree.nodes.len { return invalid_text(p.ws, i); }
            let n = p.tree.nodes[id];
            if n.body >= i || n.style != Style.Single && n.style != Style.Double { return invalid_text(p.ws, i); }
        }
        i = next;
    }
    return true;
}
fn parse_input(s: const u8[:], tree: Syntax&, ws: goose_wire_workspace::DecodeWorkspace&, enc: Encoding, retained: bool = false) -> bool {
    var i = 0;
    var exceptional = false;
    let step = unit_size(enc);
    if step == 1 {
        while i < s.len {
            let start = i;
            let stop = i + min(256, s.len - i);
            while i < stop && s[i] >= 32 && s[i] < 127 { i++; }
            if start == i {
                let cp, end, ok = goose_wire_unicode::scan_scalar(s, i);
                if !ok || cp < 32 && !printable(cp) { return invalid_text(ws, i); }
                if !printable(cp) || cp == 0xFEFF && i != 0 { exceptional = true; }
                i = end;
            }
            let count = (i - start) as u64;
            if !goose_wire_workspace::work(ws, count, start as u64) ||
               !goose_wire_workspace::cancellation_probe(ws, count, i as u64) { return false; }
        }
        var p = Parser { tree, ws };
        p.retained = retained;
        return parse_stream(p, s) && (!exceptional || check_quoted(p, s));
    }
    var utf8: u8[>..] = [];
    var offsets: i64[>..<] = [];
    while i < s.len {
        let start = i;
        if s.len - i < step { return invalid_text(ws, i); }
        var cp = unit(s, i, enc); i += step;
        if step == 2 && cp >= 0xD800 && cp <= 0xDBFF {
            if s.len - i < 2 { return invalid_text(ws, start); }
            let low = unit(s, i, enc); i += 2;
            if low < 0xDC00 || low > 0xDFFF { return invalid_text(ws, start); }
            cp = 0x10000 + ((cp - 0xD800) << 10) + (low - 0xDC00);
        }
        var b: u8[..4] = [];
        if cp < 32 && !printable(cp) || !goose_wire_unicode::append_scalar(b, cp) { return invalid_text(ws, start); }
        if !printable(cp) || cp == 0xFEFF && start != 0 { exceptional = true; }
        if !goose_wire_workspace::admit_native_bytes(ws, utf8.len as u64, b.len as u64 + 1, start as u64) ||
           !goose_wire_workspace::reserve(ws, b.len as u64 * 9, start as u64) { return false; }
        utf8.append(b);
        for j in b.len { offsets.push(start); }
        if !goose_wire_workspace::cancellation_probe(ws, (i-start) as u64, i as u64) { return false; }
    }
    if !goose_wire_workspace::reserve(ws, 8, 0) { return false; }
    offsets.push(s.len);
    var p = Parser { tree, ws };
    p.retained = retained;
    if !parse_stream(p, utf8) || exceptional && !check_quoted(p, utf8) {
        if ws.error.offset < offsets.len as u64 { ws.error.offset = offsets[ws.error.offset as i64] as u64; }
        return false;
    }
    for n, j in tree.nodes {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        tree.nodes[j].start = offsets[n.start]; tree.nodes[j].body = offsets[n.body]; tree.nodes[j].end = offsets[n.end];
    }
    for c, j in tree.comments {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        tree.comments[j] = Span { offsets[c.start], offsets[c.end] };
    }
    for d, j in tree.directives {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        tree.directives[j].source = Span { offsets[d.source.start], offsets[d.source.end] };
    }
    return true;
}
fn clear(tree: Syntax&) {
    tree.published = false;
    tree.nodes.resize(0, Node {}); tree.bytes.resize(0); tree.source.resize(0);
    tree.documents.resize(0, Document { 0, false, false });
    tree.comments.resize(0, Span {}); tree.directives.resize(0, Directive {});
}
fn start_yaml(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return goose_wire_workspace::begin(ws, goose_wire_model::Format.YAML, ws.limits, 1);
}
fn copy_source(tree: Syntax&, text: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::admit_input(ws, text.len as u64, 0) ||
       !goose_wire_workspace::admit_native_bytes(ws, tree.source.len as u64, text.len as u64, 0) ||
       !goose_wire_workspace::reserve_result(ws, text.len as u64, 0) { return false; }
    var i = 0;
    while i < text.len {
        let end = i + min(256, text.len-i);
        if !goose_wire_workspace::work(ws, (end-i) as u64, i as u64) { return false; }
        tree.source.append(text[i..end]); i = end;
    }
    return true;
}
fn finish_syntax(tree: Syntax&, ws: goose_wire_workspace::DecodeWorkspace&, copied: bool, baseline: u64) -> bool {
    let mark = goose_wire_workspace::mark(ws);
    let ok = copied && parse_input(tree.source, tree, ws, encoding(tree.source), true);
    let restored = goose_wire_workspace::restore(ws, mark);
    if !ok || !restored {
        clear(tree);
        goose_wire_workspace::release_result(ws, ws.accounting.result_bytes - baseline, 0);
        return false;
    }
    tree.published = true; ws.state = goose_wire_model::State.Complete;
    return true;
}
fn start_syntax(tree: Syntax&, ws: goose_wire_workspace::DecodeWorkspace&, same_source: bool = false) -> bool {
    if !same_source && ws.state == goose_wire_model::State.Ready { clear(tree); }
    if !start_yaml(ws) { return false; }
    return !same_source || goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "YAML edit requires a distinct destination");
}
fn parse_syntax(input: const u8[:], tree: Syntax&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !start_syntax(tree, ws) { return false; }
    let baseline = ws.accounting.result_bytes;
    let copied = copy_source(tree, input, ws);
    return finish_syntax(tree, ws, copied, baseline);
}
// Replace an original source interval (e.g. [node.body,node.end)) with YAML
// in the same encoding and reparse into a distinct destination. Untouched
// comments, directives, aliases, line endings and byte order are byte-exact.
fn splice(source: Syntax&, interval: Span, replacement: const u8[:], destination: Syntax&,
          ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !start_syntax(destination, ws, source.identity == destination.identity) { return false; }
    if !source.published || interval.start < 0 || interval.end < interval.start || interval.end > source.source.len {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "invalid YAML edit interval");
    }
    let baseline = ws.accounting.result_bytes;
    let copied = copy_source(destination, source.source[..interval.start], ws) && copy_source(destination, replacement, ws) &&
        copy_source(destination, source.source[interval.end..], ws);
    return finish_syntax(destination, ws, copied, baseline);
}
// Indicators inserted for an empty scalar must have the source byte order.
fn insert_ascii(tree: Syntax&, text: const u8[:], enc: Encoding, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if enc == Encoding.UTF8 { return copy_source(tree, text, ws); }
    let step = unit_size(enc);
    let low = if enc == Encoding.BE16 || enc == Encoding.BE32 { step - 1 } else { 0 };
    var bytes: u8[128] = [0; 128];
    var i = 0;
    while i < text.len {
        let count = min(text.len - i, bytes.len / step);
        for j in count { bytes[j * step + low] = text[i + j]; }
        if !copy_source(tree, bytes[..count * step], ws) { return false; }
        i += count;
    }
    return true;
}
fn separate_empty(tree: Syntax&, s: const u8[:], node: Node, enc: Encoding,
                  ws: goose_wire_workspace::DecodeWorkspace&) -> i64, bool {
    let step = unit_size(enc);
    let at = node.body;
    let prev: u32 = if at >= step { unit(s, at - step, enc) } else { 0 };
    if node.omitted_colon < 0 {
        let indicator = prev == '-' || prev == ':' || prev == '?';
        let property = node.start < at && prev != ' ' && prev != 9 && prev != 10 && prev != 13;
        return at, !(indicator || property) || insert_ascii(tree, " ", enc, ws);
    }
    if node.omitted_colon == 0 { return at, insert_ascii(tree, " : ", enc, ws); }
    // An explicit block key's value indicator starts its own line. Reuse
    // the preceding physical line break after the newly inserted value.
    var eol = at;
    if prev == 10 || prev == 13 {
        eol -= step;
        if prev == 10 && eol >= step && unit(s, eol - step, enc) == 13 { eol -= step; }
    } else if !insert_ascii(tree, "\n", enc, ws) { return at, false; }
    var indent = node.omitted_colon - 1;
    while indent > 0 {
        let count = min(indent, 32);
        if !insert_ascii(tree, "                                "[..count], enc, ws) { return at, false; }
        indent -= count;
    }
    return eol, insert_ascii(tree, ": ", enc, ws);
}
// Replace a scalar with a flow scalar spelled in the source encoding. Keep
// even a block header's inline comment and original line break. The edited
// stream must still have the same node kinds, document count and topology.
fn replace_scalar(source: Syntax&, id: i64, replacement: const u8[:], destination: Syntax&,
                  ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !start_syntax(destination, ws, source.identity == destination.identity) { return false; }
    if !source.published || id < 0 || id >= source.nodes.len ||
       source.nodes[id].kind != Kind.Scalar {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "expected a published YAML scalar");
    }
    let node = source.nodes[id];
    let s = source.source[..];
    let enc = encoding(s);
    let step = unit_size(enc);
    if node.body < 0 || node.body > node.end || node.end > s.len || (node.end-node.body) % step != 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "invalid YAML scalar range");
    }
    var tail = node.end;
    var stop = node.end;
    if (node.style == Style.Literal || node.style == Style.Folded) && node.body < node.end {
        tail = node.body + step;
        while tail < node.end {
            let c = unit(s, tail, enc);
            if c != '+' && c != '-' && !(c >= '1' && c <= '9') { break; }
            tail += step;
        }
        stop = tail;
        while stop < node.end {
            if !goose_wire_workspace::work(ws, 1, stop as u64) { return false; }
            let c = unit(s, stop, enc);
            stop += step;
            if c == 13 && stop < node.end && unit(s, stop, enc) == 10 { stop += step; }
            if c == 10 || c == 13 { break; }
        }
    }
    let baseline = ws.accounting.result_bytes;
    var copied = copy_source(destination, s[..node.body], ws);
    if copied && node.body == node.end && replacement.len != 0 {
        let from, ok = separate_empty(destination, s, node, enc, ws);
        tail = from; copied = ok;
    }
    let body = destination.source.len;
    copied = copied && copy_source(destination, replacement, ws) && copy_source(destination, s[tail..stop], ws) &&
        copy_source(destination, s[node.end..], ws);
    if !finish_syntax(destination, ws, copied, baseline) { return false; }
    var valid = source.nodes.len == destination.nodes.len && source.documents.len == destination.documents.len;
    if valid {
        // Only the scalar spelling is replaceable here. A tag, anchor, or
        // trailing comment in the replacement would silently change metadata.
        let changed = destination.nodes[id];
        valid = changed.body == body && changed.end - changed.body == replacement.len &&
            changed.style != Style.Literal && changed.style != Style.Folded;
    }
    if valid {
        for n, i in source.nodes {
            if !goose_wire_workspace::work(ws, 1, n.start as u64) { valid = false; break; }
            let other = destination.nodes[i];
            if n.kind != other.kind || n.first != other.first || n.sibling != other.sibling || n.target != other.target {
                valid = false; break;
            }
        }
    }
    if valid { return true; }
    clear(destination);
    if !goose_wire_workspace::release_result(ws, ws.accounting.result_bytes - baseline, 0) { return false; }
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, node.body as u64, "replacement changes YAML graph structure");
}
