// https://kdl.dev/spec/#section-4. Iterative grammar transducer: one frame
// per open list or node. Only an untyped string entry needs one token of
// lookahead (argument vs property key). A slashdash runs the same grammar,
// then drops the unpublished tape tail, including annotations and arena data.
namespace goose_wire_kdl;
import std;
import model;
import error;
import workspace;
import tape;
import kdl_scalar;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace t = goose_wire_tape;
namespace e = goose_wire_error;

// A node list is a SEQUENCE of nodes. A node is a SEQUENCE of name, entries
// in source order and an optional child list. A property takes two consecutive
// scalar records (key, value). The flags distinguish it from two arguments.
// Node and value types use the tape's sparse annotation table, even for ("").
let LIST: u8 = 1;
let NODE: u8 = 2;
let KEY: u8 = 3;
let DISCARD: u8 = 4;

enum Phase { Nodes, Entries, Value, Children }
enum TagState { None, Name, Close, Target }
enum Lex { Idle, Slash, Line, Block, Hash, Word, Open, Body, RawEnd }
enum Status { NeedInput, ValueComplete, Error }
struct FeedResult { consumed: u64, status: Status }
let PRESERVED: u64 = 0x20001;
struct Options { indent: u8 = 4, preserve_source: bool = false }
struct Parser {
    state: m::State = m::State.Ready,
    saved: w::Mark = w::Mark { 0, 0, 0, 0, 0, 0, 0, 0 },
    generation: u64 = 0, epoch: u64 = 0, workspace_id: u64 = 0, owner_id: u64 = 0,
    limits: m::Limits = m::Limits {},
    preserve: bool = false,
    offset: u64 = 0, start: u64 = 0,
    phase: Phase = Phase.Nodes, tag: TagState = TagState.None,
    tag_start: u64 = 0, tag_len: u64 = 0,
    separated: bool = false, dash: bool = false, pending: bool = false,
    entry_bytes: i64 = 0, entry_tokens: i64 = 0, entry_annotations: i64 = 0,
    lex: Lex = Lex.Idle, partial: u8[..4] = [],
    cr: bool = false, continued: bool = false, escaped: bool = false,
    multi: bool = false, hashes: i64 = 0, matched: i64 = 0, quotes: u8 = 0,
    comments: u32 = 0, previous: u32 = 0
}
fn open_group(kind: u8, discard: bool, at: u64, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    let frame = w::Frame { kind: kind, state: if discard { DISCARD } else { 0 }, token: doc.tokens.len as u32,
        mark: doc.bytes.len as u64, position: doc.annotations.len as u64 };
    return w::push_frame(ws, frame, at) && t::append_span(doc, ws, m::Token { kind: m::SEQUENCE, flags: kind }, at, at);
}
fn close_group(end: u64, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    let frame = ws.frames[ws.frames.len - 1];
    ws.frames.pop();
    if !w::release_scratch(ws, 30, end) { return false; }
    if frame.state & DISCARD != 0 {
        return t::truncate(doc, ws, frame.token, frame.mark as i64, frame.position as i64);
    }
    doc.tokens[frame.token].next = doc.tokens.len as u32;
    if !t::close_span(doc, ws, frame.token, end) { return false; }
    if ws.frames.len != 0 {
        let parent = ws.frames[ws.frames.len - 1].token;
        if frame.kind == NODE && !w::admit_extent(ws, doc.tokens[parent].c, 1, ws.limits.elements, end, "too many KDL nodes") { return false; }
        // Direct child-list link, independent of the number of entries.
        if frame.kind == LIST { doc.tokens[parent].a = frame.token - parent; }
        doc.tokens[parent].c++;
    }
    return true;
}
fn finish_entry(p: Parser&, at: u64, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    p.pending = false;
    let property = p.phase == Phase.Value;
    p.phase = Phase.Entries;
    if p.dash {
        p.dash = false;
        return t::truncate(doc, ws, p.entry_tokens, p.entry_bytes, p.entry_annotations);
    }
    let top = ws.frames.len - 1;
    let node = ws.frames[top].token;
    let properties = ws.frames[top].count;
    if property {
        if !w::admit_extent(ws, properties, 1, ws.limits.members, at, "too many KDL properties") { return false; }
        ws.frames[top].count++;
        doc.tokens[node].c += 2;
    } else {
        let arguments = doc.tokens[node].c - 1 - 2 * properties;
        if !w::admit_extent(ws, arguments, 1, ws.limits.elements, at, "too many KDL arguments") { return false; }
        doc.tokens[node].c++;
    }
    return true;
}
fn check_pending(p: Parser&, at: u64, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    return !p.pending || finish_entry(p, at, doc, ws);
}
fn start_item(p: Parser&, at: u64, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    if !check_pending(p, at, doc, ws) { return false; }
    if p.tag == TagState.Close { return syntax(ws, at, "expected ')' after type name"); }
    if p.tag != TagState.None { return true; }
    if p.phase == Phase.Children { return syntax(ws, at, "entry after children block"); }
    if p.phase == Phase.Nodes {
        if !open_group(NODE, p.dash, at, doc, ws) { return false; }
        p.dash = false;
    } else if p.phase == Phase.Entries {
        if !p.separated && !p.dash { return syntax(ws, at, "entries require a separator"); }
        p.entry_bytes = doc.bytes.len; p.entry_tokens = doc.tokens.len; p.entry_annotations = doc.annotations.len;
    }
    return true;
}
fn scalar(p: Parser&, text: const u8[:], string: bool, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    let at = p.start;
    if !start_item(p, at, doc, ws) { return false; }
    let start = doc.bytes.len;
    if !t::admit_token_count(doc.tokens.len as u64, 1, ws, at) { return false; }
    let index = doc.tokens.len as u32;
    var tok = m::Token { kind: m::TEXT, next: index + 1 };
    if string {
        let delimiter = p.hashes + (if p.multi { 3 } else { 1 });
        if !quoted(text[delimiter..text.len - delimiter], p.hashes != 0, p.multi, at + delimiter as u64, doc, ws) { return false; }
    } else if text[0] == '#' {
        if text == "#true" || text == "#false" { tok.kind = m::BOOL; tok.a = if text == "#true" { 1 } else { 0 }; }
        else if text == "#null" { tok.kind = m::NULL; }
        else if text == "#inf" || text == "#-inf" || text == "#nan" {
            if !goose_wire_number::admit_bytes(0, text.len as u64, ws, at) { return false; }
            tok.kind = m::F64;
            tok.a = if text == "#inf" { 0x7FF0000000000000 } else if text == "#-inf" { 0xFFF0000000000000 } else { 0x7FF8000000000000 };
        } else { return syntax(ws, at, "unknown KDL keyword"); }
    } else if number_start(text) {
        tok.kind = m::DECIMAL;
        if !numeric(text, at, doc, ws) { return false; }
    } else {
        if reserved(text) { return syntax(ws, at, "reserved identifier requires quotes or keyword prefix"); }
        if !append_text(doc, ws, start, text, at) { return false; }
    }
    if tok.kind == m::TEXT || tok.kind == m::DECIMAL { tok.a = start as u64; tok.b = (doc.bytes.len - start) as u64; }
    if (p.phase == Phase.Nodes || p.tag == TagState.Name) && tok.kind != m::TEXT {
        return syntax(ws, at, "node names and type annotations require strings");
    }
    p.separated = false;
    if p.tag == TagState.Name {
        p.tag = TagState.Close; p.tag_start = tok.a; p.tag_len = tok.b;
        return true;
    }
    if !t::append_span(doc, ws, tok, at, at + text.len as u64) { return false; }
    let typed = p.tag == TagState.Target;
    if typed {
        let target = if p.phase == Phase.Nodes { index - 1 } else { index };
        if !t::annotate(doc, ws, t::Annotation { token: target, type_offset: p.tag_start, type_length: p.tag_len }) { return false; }
        p.tag = TagState.None;
    }
    if p.phase == Phase.Nodes {
        doc.tokens[index - 1].c = 1;
        p.phase = Phase.Entries;
        return true;
    }
    if p.phase == Phase.Entries && tok.kind == m::TEXT && !typed { p.pending = true; return true; }
    return finish_entry(p, at, doc, ws);
}
fn punct(p: Parser&, c: u32, at: u64, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    // '/' is the scanner's slashdash event, 0 is EOF. Neither can be
    // confused with a literal slash or NUL (both illegal in this context).
    if c == '=' && p.pending {
        doc.tokens[p.entry_tokens].flags = KEY;
        p.pending = false; p.phase = Phase.Value;
        return true;
    }
    if !check_pending(p, at, doc, ws) { return false; }
    if c == ')' && p.tag == TagState.Close { p.tag = TagState.Target; return true; }
    if p.tag != TagState.None { return syntax(ws, at, "incomplete type annotation or missing target"); }
    if c == '(' {
        if !start_item(p, at, doc, ws) { return false; }
        p.tag = TagState.Name;
        return true;
    }
    if p.phase == Phase.Value { return syntax(ws, at, "missing property value"); }
    if c == '/' && !p.dash { p.dash = true; return true; }
    if c == '{' && p.phase != Phase.Nodes {
        let top = ws.frames.len - 1;
        if !p.dash && ws.frames[top].state & 2 != 0 { return syntax(ws, at, "multiple children blocks"); }
        ws.frames[top].state |= if p.dash { 1 } else { 2 };
        if !open_group(LIST, p.dash, at, doc, ws) { return false; }
        p.dash = false; p.phase = Phase.Nodes;
        return true;
    }
    if newline(c) && (p.dash || p.phase == Phase.Nodes) { return true; }
    if p.dash { return syntax(ws, at, "slashdash requires a node, entry or children block"); }
    if c == 0 || c == '}' || c == ';' || newline(c) {
        if p.phase != Phase.Nodes {
            if !close_group(at, doc, ws) { return false; }
            p.phase = Phase.Nodes;
        } else if c == ';' { return syntax(ws, at, "empty node before semicolon"); }
        if c == '}' {
            if ws.frames.len == 1 { return syntax(ws, at, "unmatched closing brace"); }
            if !close_group(at + 1, doc, ws) { return false; }
            p.phase = Phase.Children;
        } else if c == 0 {
            if ws.frames.len != 1 { return w::fail(ws, e::Category.UnexpectedEnd, at, "unclosed children block"); }
            return close_group(at, doc, ws);
        }
        return true;
    }
    return syntax(ws, at, "unexpected punctuation");
}
