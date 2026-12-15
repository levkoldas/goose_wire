// Non-owning views: the tape's epoch controls every traversal. Top-level and
// child lists use tape::iterate/next. Entry iteration includes shadowed keys;
// property() applies KDL §3.4's rightmost-wins rule without losing history.
// https://kdl.dev/spec/#section-3.4
namespace goose_wire_kdl;
import std;
import model;
import workspace;
import tape;
import error;
import kdl_parser;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace t = goose_wire_tape;
namespace e = goose_wire_error;

struct Entries { node: t::ValueRef, at: u32 }
struct Entry { value: t::ValueRef, property: bool = false }
fn entry_key(entry: Entry, ws: w::DecodeWorkspace&) -> const u8[:], bool {
    if !entry.property || entry.value.index == 0 { return "", false; }
    return t::bytes(t::ValueRef { entry.value.owner, entry.value.epoch, entry.value.index - 1 }, ws);
}
fn entries(node: t::ValueRef, ws: w::DecodeWorkspace&) -> Entries, bool {
    let tok, ok = t::read(node, ws);
    if !ok { return Entries { node, 0 }, false; }
    if node.owner.format != m::Format.KDL || tok.kind != m::SEQUENCE || tok.flags != NODE || tok.c == 0 {
        return Entries { node, 0 }, w::fail(ws, e::Category.TypeMismatch, 0, "expected a KDL node");
    }
    return Entries { node, node.index + 2 }, true;
}
fn name(node: t::ValueRef, ws: w::DecodeWorkspace&) -> const u8[:], bool {
    let cursor, ok = entries(node, ws);
    if !ok { return "", false; }
    return t::bytes(t::ValueRef { node.owner, node.epoch, node.index + 1 }, ws);
}
fn type_name(value: t::ValueRef, ws: w::DecodeWorkspace&) -> const u8[:], bool {
    let tag, found = t::annotation(value, ws);
    if !found { return "", false; }
    return value.owner.bytes[(tag.type_offset as i64)..((tag.type_offset + tag.type_length) as i64)], true;
}
fn children(node: t::ValueRef, ws: w::DecodeWorkspace&) -> t::ValueRef, bool {
    let cursor, ok = entries(node, ws);
    if !ok { return node, false; }
    let tok = node.owner.tokens[node.index];
    if tok.a == 0 { return node, false; }
    if tok.a >= tok.next - node.index {
        return node, w::fail(ws, e::Category.InvalidLength, 0, "KDL children outside node");
    }
    return t::ValueRef { node.owner, node.epoch, node.index + tok.a as u32 }, true;
}
fn next(cursor: Entries&, ws: w::DecodeWorkspace&) -> Entry, bool {
    let parent = cursor.node;
    let tok, ok = t::read(parent, ws);
    if !ok || cursor.at >= tok.next || !w::work(ws, 1, 0) { return Entry { parent }, false; }
    let item = parent.owner.tokens[cursor.at];
    if item.kind == m::SEQUENCE { return Entry { parent }, false; }
    let at = cursor.at;
    cursor.at++;
    if item.flags == KEY {
        cursor.at++;
        return Entry { t::ValueRef { parent.owner, parent.epoch, at + 1 }, true }, true;
    }
    return Entry { t::ValueRef { parent.owner, parent.epoch, at } }, true;
}
fn argument(node: t::ValueRef, index: u64, ws: w::DecodeWorkspace&) -> t::ValueRef, bool {
    var cursor, ok = entries(node, ws);
    if !ok { return node, false; }
    var ordinal: u64 = 0;
    loop {
        let entry, found = next(cursor, ws);
        if !found { return node, false; }
        if !entry.property {
            if ordinal == index { return entry.value, true; }
            ordinal++;
        }
    }
}
fn property(node: t::ValueRef, key: const u8[:], ws: w::DecodeWorkspace&) -> t::ValueRef, bool {
    // Entries are scalar records; only the final child list can contain
    // subtrees. Walk backward to stop at the first unshadowed match.
    let list, nested = children(node, ws);
    if ws.error.category != e::Category.None { return node, false; }
    var at = if nested { list.index } else { node.owner.tokens[node.index].next };
    let start = node.index + 2;
    while at > start {
        if !w::work(ws, 1, 0) { return node, false; }
        at--;
        if at == start || node.owner.tokens[at - 1].flags != KEY { continue; }
        let value = t::ValueRef { node.owner, node.epoch, at };
        at--;
        let candidate, valid = entry_key(Entry { value, true }, ws);
        if !valid { return node, false; }
        if candidate.len != key.len { continue; }
        var i: i64 = 0;
        while i < key.len {
            let end = i + min(256, key.len - i);
            if !w::key_work(ws, (end - i) as u64, 0) { return node, false; }
            if key[i..end] != candidate[i..end] { break; }
            i = end;
        }
        if i == key.len { return value, true; }
    }
    return node, false;
}
fn original(root: t::ValueRef, ws: w::DecodeWorkspace&) -> const u8[:], bool {
    if !t::valid(root) || root.index != 0 || root.owner.format != m::Format.KDL || root.owner.profile != PRESERVED ||
       root.owner.source_length > root.owner.bytes.len as u64 {
        return "", w::fail(ws, e::Category.APIState, 0, "KDL editing requires a preserved source root");
    }
    let offset = root.owner.bytes.len - root.owner.source_length as i64;
    return root.owner.bytes[offset..], true;
}
