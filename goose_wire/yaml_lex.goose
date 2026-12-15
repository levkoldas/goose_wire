// YAML 1.2.2 §§5–6, 9: https://yaml.org/spec/1.2.2/
// Store source offsets, not pointers into a growable buffer. The representation
// graph uses integer edges, including back edges, so retaining a recursive YAML
// document does not require recursive allocations or reference counting.
// Node/byte arena design: https://rapidyaml.readthedocs.io/latest/doxygen/classc4_1_1yml_1_1Tree.html
// See also https://yaml.org/spec/1.2.2/#32-information-models and
// https://github.com/eemeli/yaml/blob/main/src/options.ts (keepSourceTokens).
namespace goose_wire_yaml;
import std;
import workspace;
import model;
import error;
import unicode;

enum Schema { Core, JSON, Failsafe }
enum Layout { Block, Flow }
enum StringStyle { Double, Single, Plain, Literal, Folded }
struct Options {
    schema: Schema = Schema.Core,
    max_alias_nodes: u64 = 100000,
    layout: Layout = Layout.Block,
    strings: StringStyle = StringStyle.Double,
    explicit_start: bool = false,
    explicit_end: bool = false
}
enum Kind { Scalar, Sequence, Mapping, Alias }
enum Style { Plain, Single, Double, Literal, Folded, Block, Flow }
struct Span { start: i64 = 0, end: i64 = 0 }
struct Node {
    kind: Kind = Kind.Scalar, style: Style = Style.Plain,
    // Source interval includes properties. Body excludes them. All source
    // positions are in the original byte encoding, not Unicode columns.
    start: i64 = 0, body: i64 = 0, end: i64 = 0,
    // Text, expanded tag and anchor name index Syntax.bytes.
    text: Span = Span {}, tag: Span = Span {}, anchor: Span = Span {},
    first: i64 = -1, sibling: i64 = -1, target: i64 = -1, children: i64 = 0,
    // A mapping value whose ':' was omitted needs one on insertion.
    // Zero means flow; positive values are one-based block columns.
    omitted_colon: i64 = -1
}
struct Document { root: i64, explicit_start: bool, explicit_end: bool }
enum DirectiveKind { Version, Tag, Reserved }
struct Directive {
    source: Span = Span {}, document: i64 = 0,
    kind: DirectiveKind = DirectiveKind.Reserved, warning: bool = false
}
root struct Syntax {
    source: u8[>..] = [], bytes: u8[>..] = [], nodes: Node[>..<] = [],
    documents: Document[>..<] = [], published: bool = false,
    comments: Span[>..<] = [], directives: Directive[>..<] = [],
    identity: u64 = goose_wire_model::issue_identity()
}
struct Handle { name: Span, prefix: Span }
root struct Parser {
    tree: Syntax&, ws: goose_wire_workspace::DecodeWorkspace&,
    pos: i64 = 0, line: i64 = 0, handles: Handle[>..] = [],
    anchors: i64[>..<] = [], handle_base: i64 = 0, deferred: bool = false,
    depth: u32 = 0, retained: bool = false
}
fn syntax(p: Parser&, msg: const u8[:]) -> bool {
    return goose_wire_workspace::fail(p.ws, goose_wire_error::Category.Syntax, p.pos as u64, msg);
}
fn check(p: Parser&, n: u64 = 1) -> bool {
    return goose_wire_workspace::work(p.ws, n, p.pos as u64);
}
fn reserve_tree(p: Parser&, amount: u64) -> bool {
    if p.retained { return goose_wire_workspace::reserve_result(p.ws, amount, p.pos as u64); }
    return goose_wire_workspace::reserve(p.ws, amount, p.pos as u64);
}
fn space(c: u8) -> bool { c == ' ' || c == '\t' }
fn eol(c: u8) -> bool { c == '\n' || c == '\r' }
fn boundary(c: u8) -> bool { c == 0 || eol(c) || space(c) }
fn flow_sign(c: u8) -> bool { c == '[' || c == ']' || c == '{' || c == '}' || c == ',' }
fn at(p: Parser&, s: const u8[:], i: i64) -> u8 { if i < s.len { s[i] } else { 0 } }
fn peek(p: Parser&, s: const u8[:]) -> u8 { at(p, s, p.pos) }
fn indicator(p: Parser&, s: const u8[:], c: u8) -> bool { peek(p, s) == c && boundary(at(p, s, p.pos + 1)) }
fn marker(p: Parser&, s: const u8[:], c: u8) -> bool {
    p.pos == p.line && s.len - p.pos >= 3 && peek(p, s) == c && s[p.pos + 1] == c &&
    s[p.pos + 2] == c && boundary(at(p, s, p.pos + 3))
}
fn finished(p: Parser&, s: const u8[:]) -> bool {
    p.pos == s.len || marker(p, s, '-') || marker(p, s, '.') || p.pos == p.line && bom(p, s)
}
fn bom(p: Parser&, s: const u8[:]) -> bool {
    s.len - p.pos >= 3 && s[p.pos] == 0xEF && s[p.pos+1] == 0xBB && s[p.pos+2] == 0xBF
}
fn newline(p: Parser&, s: const u8[:]) {
    if peek(p, s) == '\r' { p.pos++; if peek(p, s) == '\n' { p.pos++; } }
    else { p.pos++; }
    p.line = p.pos;
}
fn spaces(p: Parser&, s: const u8[:]) -> bool {
    while space(peek(p, s)) { if !check(p) { return false; } p.pos++; }
    return true;
}
fn comment(p: Parser&, s: const u8[:]) -> bool {
    if peek(p, s) != '#' { return true; }
    if p.pos != p.line && !space(s[p.pos - 1]) { return syntax(p, "comment needs separation"); }
    let start = p.pos;
    while p.pos < s.len && !eol(peek(p, s)) { if !check(p) { return false; } p.pos++; }
    if p.retained {
        if !reserve_tree(p, storage_size(Span {})) { return false; }
        p.tree.comments.push(Span { start, p.pos });
    }
    return true;
}
fn separate(p: Parser&, s: const u8[:]) -> bool {
    loop {
        if !spaces(p, s) || !comment(p, s) { return false; }
        if !eol(peek(p, s)) { return true; }
        if !check(p) { return false; }
        newline(p, s);
    }
}
fn indent(p: Parser&, s: const u8[:], n: i64) -> bool {
    if p.pos - p.line < n { return syntax(p, "insufficient indentation"); }
    for i in n {
        if !check(p) { return false; }
        if s[p.line + i] != ' ' { return syntax(p, "indentation requires spaces"); }
    }
    return true;
}
fn flow_space(p: Parser&, s: const u8[:], minimum: i64) -> bool {
    let line = p.line;
    if !separate(p, s) { return false; }
    if finished(p, s) { return goose_wire_workspace::fail(p.ws, goose_wire_error::Category.UnexpectedEnd, p.pos as u64, "unterminated flow collection"); }
    return line == p.line || indent(p, s, minimum);
}
fn store(p: Parser&, start: i64, text: const u8[:]) -> bool {
    if !goose_wire_workspace::admit_extent(p.ws, (p.tree.bytes.len - start) as u64, text.len as u64,
        min(p.ws.limits.string_bytes, 0x7FFFFFFFFFFFFFFF), p.pos as u64, "YAML scalar or property too long") ||
       !goose_wire_workspace::admit_native_bytes(p.ws, p.tree.bytes.len as u64, text.len as u64, p.pos as u64) ||
       !reserve_tree(p, text.len as u64) { return false; }
    var i = 0;
    while i < text.len {
        let end = i + min(text.len - i, 256);
        if !check(p, (end - i) as u64) { return false; }
        p.tree.bytes.append(text[i..end]);
        if !goose_wire_workspace::cancellation_probe(p.ws, (end - i) as u64, p.pos as u64) { return false; }
        i = end;
    }
    return true;
}
fn put(p: Parser&, start: i64, c: u8) -> bool {
    let b: u8[1] = [c];
    return store(p, start, b);
}
fn hex_digit(c: u8) -> u8 {
    if ascii::is_digit(c) { return c - '0'; }
    if c >= 'A' && c <= 'F' { return c - 'A' + 10; }
    if c >= 'a' && c <= 'f' { return c - 'a' + 10; }
    return 255;
}
fn word(c: u8) -> bool { ascii::is_digit(c) || c >= 'a' && c <= 'z' || c >= 'A' && c <= 'Z' || c == '-' }
fn uri_char(c: u8) -> bool {
    if word(c) { return true; }
    for x in "#;/?:@&=+$,_.!~*'()[]%" { if c == x { return true; } }
    return false;
}
fn uri(p: Parser&, s: const u8[:], start: i64, part: Span) -> bool {
    var i = part.start;
    while i < part.end {
        let begin = i;
        while i < part.end && s[i] != '%' {
            if !check(p) { return false; }
            if !uri_char(s[i]) { return syntax(p, "invalid tag URI"); }
            i++;
        }
        if begin < i && !store(p, start, s[begin..i]) { return false; }
        if i == part.end { break; }
        if part.end - i < 3 { return syntax(p, "short URI escape"); }
        let a = hex_digit(s[i+1]); let b = hex_digit(s[i+2]);
        if a > 15 || b > 15 { return syntax(p, "invalid URI escape"); }
        if !put(p, start, (a << 4) | b) { return false; }
        i += 3;
    }
    return goose_wire_unicode::validate_text(p.tree.bytes[start..], p.ws, p.pos as u64);
}
fn same(p: Parser&, a: const u8[:], b: const u8[:]) -> bool {
    if a.len != b.len { return false; }
    var i = 0;
    while i < a.len {
        let end = i + min(256, a.len - i);
        if !goose_wire_workspace::key_work(p.ws, (end-i) as u64, p.pos as u64) || a[i..end] != b[i..end] { return false; }
        i = end;
    }
    return true;
}
fn handle_ok(p: Parser&, s: const u8[:], name: Span) -> bool {
    if name.end == name.start || s[name.start] != '!' || s[name.end - 1] != '!' { return syntax(p, "invalid tag handle"); }
    var i = name.start + 1;
    while i < name.end - 1 {
        if !check(p) { return false; }
        if !word(s[i]) { return syntax(p, "invalid character in tag handle"); }
        i++;
    }
    return true;
}
fn parameter(p: Parser&, s: const u8[:]) -> Span {
    let start = p.pos;
    while !boundary(peek(p, s)) { if !check(p) { break; } p.pos++; }
    return Span { start, p.pos };
}
fn directives(p: Parser&, s: const u8[:]) -> bool {
    var version = false;
    while p.pos == p.line && peek(p, s) == '%' {
        var d = Directive { document: p.tree.documents.len };
        d.source.start = p.pos;
        p.pos++;
        let key = parameter(p, s);
        if key.start == key.end { return syntax(p, "empty directive"); }
        if !spaces(p, s) { return false; }
        if s[key.start..key.end] == "YAML" {
            d.kind = DirectiveKind.Version;
            if version { return syntax(p, "duplicate YAML directive"); }
            version = true;
            let v = parameter(p, s);
            var major = v.start;
            while major < v.end && s[major] == '0' { if !check(p) { return false; } major++; }
            if v.end - major < 3 || s[major] != '1' || s[major + 1] != '.' { return syntax(p, "expected YAML version 1.x"); }
            var minor = major + 2;
            while minor < v.end-1 && s[minor] == '0' { if !check(p) { return false; } minor++; }
            d.warning = s[minor..v.end] != "2";
            for c in s[minor..v.end] {
                if !check(p) { return false; }
                if !ascii::is_digit(c) { return syntax(p, "invalid YAML minor version"); }
            }
        } else if s[key.start..key.end] == "TAG" {
            d.kind = DirectiveKind.Tag;
            let name = parameter(p, s);
            if !handle_ok(p, s, name) || !spaces(p, s) { return false; }
            let prefix = parameter(p, s);
            if prefix.end == prefix.start || flow_sign(s[prefix.start]) { return syntax(p, "invalid tag prefix"); }
            for h in p.handles[p.handle_base..] {
                if !check(p) { return false; }
                if same(p, s[name.start..name.end], s[h.name.start..h.name.end]) { return syntax(p, "duplicate tag handle"); }
            }
            let start = p.tree.bytes.len;
            if !uri(p, s, start, prefix) { return false; }
            let h = Handle { name, prefix };
            if !goose_wire_workspace::reserve(p.ws, storage_size(h), p.pos as u64) { return false; }
            p.handles.push(h);
        } else {
            d.warning = true;
            while p.pos < s.len && !eol(peek(p, s)) && peek(p, s) != '#' {
                parameter(p, s);
                if !check(p) || !spaces(p, s) { return false; }
            }
        }
        if p.retained {
            d.source.end = p.pos;
            if !reserve_tree(p, storage_size(d)) { return false; }
            p.tree.directives.push(d);
        }
        if !spaces(p, s) || !comment(p, s) { return false; }
        if p.pos < s.len && !eol(peek(p, s)) { return syntax(p, "extra directive argument"); }
        if !separate(p, s) { return false; }
    }
    return marker(p, s, '-') || syntax(p, "directives require document start");
}
fn tag(p: Parser&, s: const u8[:]) -> bool {
    let start = p.tree.bytes.len;
    let begin = p.pos;
    p.pos++;
    if peek(p, s) == '<' {
        p.pos++;
        let first = p.pos;
        while !boundary(peek(p, s)) && peek(p, s) != '>' { if !check(p) { return false; } p.pos++; }
        if peek(p, s) != '>' || first == p.pos { return syntax(p, "invalid verbatim tag"); }
        p.pos++;
        return uri(p, s, start, Span { first, p.pos - 1 });
    }
    var cut = p.pos;
    while !boundary(peek(p, s)) && !flow_sign(peek(p, s)) {
        if !check(p) { return false; }
        if peek(p, s) == '!' {
            if cut != begin + 1 { return syntax(p, "unescaped ! in tag suffix"); }
            cut = p.pos + 1;
        }
        p.pos++;
    }
    if p.pos == begin + 1 { return store(p, start, "!"); }
    if cut == p.pos || !handle_ok(p, s, Span { begin, cut }) { return syntax(p, "missing tag suffix"); }
    let name = s[begin..cut];
    for h in p.handles[p.handle_base..] {
        if !check(p) { return false; }
        if same(p, name, s[h.name.start..h.name.end]) {
            return uri(p, s, start, h.prefix) && uri(p, s, start, Span { cut, p.pos });
        }
    }
    if name != "!" && name != "!!" { return syntax(p, "undeclared tag handle"); }
    if name == "!!" { if !store(p, start, "tag:yaml.org,2002:") { return false; } }
    else if !store(p, start, "!") { return false; }
    return uri(p, s, start, Span { cut, p.pos });
}
// YAML §6.9.1, example 6.25: only the bare '!' is non-specific.
// After handle expansion a specific tag needs a nonempty local name or
// a URI scheme (RFC 3986 §3.1), not just a string of URI characters.
fn specific_tag(p: Parser&, name: const u8[:]) -> bool {
    if name[0] == '!' { return name.len > 1 || syntax(p, "empty local tag"); }
    if !word(name[0]) || ascii::is_digit(name[0]) || name[0] == '-' { return syntax(p, "invalid global tag scheme"); }
    for c in name[1..] {
        if !check(p) { return false; }
        if c == ':' { return true; }
        if !word(c) && c != '+' && c != '.' { break; }
    }
    return syntax(p, "missing global tag scheme");
}
fn anchor_name(p: Parser&, s: const u8[:]) -> bool {
    p.pos++;
    let begin = p.pos;
    while !boundary(peek(p, s)) && !flow_sign(peek(p, s)) { if !check(p) { return false; } p.pos++; }
    if begin == p.pos { return syntax(p, "empty anchor or alias name"); }
    return store(p, p.tree.bytes.len, s[begin..p.pos]);
}
fn property(p: Parser&, s: const u8[:], id: i64) -> bool {
    let start = p.tree.bytes.len;
    if peek(p, s) == '&' {
        let old = p.tree.nodes[id].anchor;
        if old.end != old.start { return syntax(p, "duplicate anchor property"); }
        if !anchor_name(p, s) || !goose_wire_workspace::reserve(p.ws, 8, p.pos as u64) { return false; }
        p.tree.nodes[id].anchor = Span { start, p.tree.bytes.len };
        p.anchors.push(id);
    } else {
        let old = p.tree.nodes[id].tag;
        if old.end != old.start { return syntax(p, "duplicate tag property"); }
        let at = p.pos;
        if !tag(p, s) || p.pos != at + 1 && !specific_tag(p, p.tree.bytes[start..]) { return false; }
        p.tree.nodes[id].tag = Span { start, p.tree.bytes.len };
    }
    let c = peek(p, s);
    if !boundary(c) && c != ',' && c != ']' && c != '}' { return syntax(p, "missing property separation"); }
    return true;
}
fn alias(p: Parser&, s: const u8[:], id: i64) -> bool {
    if p.tree.nodes[id].start != p.pos { return syntax(p, "alias cannot have properties"); }
    let start = p.tree.bytes.len;
    if !anchor_name(p, s) { return false; }
    p.tree.nodes[id].kind = Kind.Alias;
    p.tree.nodes[id].text = Span { start, p.tree.bytes.len };
    // Keep the small/recent-anchor case allocation-free. For a long history,
    // sort unresolved references with definitions once, not once per alias.
    if !p.deferred {
        var i = p.anchors.len;
        while i > 0 {
            if !check(p) { return false; }
            i--;
            let ref = p.anchors[i];
            let a = p.tree.nodes[ref].anchor;
            if same(p, p.tree.bytes[a.start..a.end], p.tree.bytes[start..]) {
                p.tree.nodes[id].target = ref;
                return true;
            }
            if i >= 8 { break; }
        }
        if i == 0 { return syntax(p, "unidentified alias"); }
        p.deferred = true;
    }
    if !goose_wire_workspace::reserve(p.ws, 8, p.pos as u64) { return false; }
    p.anchors.push(id);
    return true;
}
fn binding_name(p: Parser&, id: i64) -> Span {
    let n = p.tree.nodes[id];
    return if n.kind == Kind.Alias { n.text } else { n.anchor };
}
// YAML §7.1: a repeated name shadows only *subsequent* aliases. Sort by
// name, breaking ties by encounter order so forward references still fail.
fn binding_less(p: Parser&, left: i64, right: i64) -> bool {
    if !goose_wire_workspace::key_work(p.ws, 1, p.pos as u64) { return false; }
    let a = binding_name(p, left); let b = binding_name(p, right);
    let len = a.end - a.start;
    if len != b.end - b.start { return len < b.end - b.start; }
    for i in len {
        if !goose_wire_workspace::key_work(p.ws, 1, p.pos as u64) { return false; }
        let x = p.tree.bytes[a.start + i]; let y = p.tree.bytes[b.start + i];
        if x != y { return x < y; }
    }
    return left < right;
}
fn bind_aliases(p: Parser&) -> bool {
    if p.deferred {
        var width = p.anchors.len;
        var i = width / 2;
        loop {
            if !check(p) { return false; }
            if i > 0 { i--; }
            else {
                width--;
                if width == 0 { break; }
                let top = p.anchors[0]; p.anchors[0] = p.anchors[width]; p.anchors[width] = top;
            }
            var pos = i;
            let item = p.anchors[pos];
            while pos < width / 2 {
                var next = pos * 2 + 1;
                if next + 1 < width && binding_less(p, p.anchors[next], p.anchors[next + 1]) { next++; }
                if !binding_less(p, item, p.anchors[next]) { break; }
                p.anchors[pos] = p.anchors[next]; pos = next;
            }
            p.anchors[pos] = item;
        }
        var target = -1;
        for id in p.anchors {
            if !check(p) { return false; }
            if p.tree.nodes[id].kind != Kind.Alias { target = id; continue; }
            let a = binding_name(p, id);
            let b = if target < 0 { Span {} } else { binding_name(p, target) };
            if !same(p, p.tree.bytes[a.start..a.end], p.tree.bytes[b.start..b.end]) {
                return goose_wire_workspace::fail(p.ws, goose_wire_error::Category.Syntax, p.tree.nodes[id].start as u64, "unidentified alias");
            }
            p.tree.nodes[id].target = target;
        }
        p.deferred = false;
    }
    let bytes = p.anchors.len as u64 * 8;
    p.anchors.resize(0, 0);
    return goose_wire_workspace::release_scratch(p.ws, bytes, p.pos as u64);
}
