// YAML 1.2.2 §3.2.1.3: sequence order matters; mapping order does not.
// Text mappings use the common decoded-name index. Other mappings use a
// bounded in-place heap sort over token IDs; the tape stays in source order.
namespace goose_wire_yaml;
import std;
import model;
import error;
import workspace;
import tape;
import name_index;

fn order(a: u64, b: u64) -> i32 { if a < b { -1 } else if a > b { 1 } else { 0 } }
recursive fn key_cmp(doc: goose_wire_tape::DocumentOwner&, l: u32, r: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> i32, bool {
    if !goose_wire_workspace::key_work(ws, 1, 0) { return 0, false; }
    let a = doc.tokens[l]; let b = doc.tokens[r];
    if a.kind != b.kind { return order(a.kind, b.kind), true; }
    if goose_wire_tape::text_kind(a.kind) || a.kind == goose_wire_model::TAG {
        if a.kind == goose_wire_model::DECIMAL {
            // Give both signed zero spellings the same position relative
            // to every other key, not just to each other.
            let x = a.b <= 4 && (doc.bytes[(a.a as i64)..((a.a+a.b) as i64)] == "0e0" || doc.bytes[(a.a as i64)..((a.a+a.b) as i64)] == "-0e0");
            let y = b.b <= 4 && (doc.bytes[(b.a as i64)..((b.a+b.b) as i64)] == "0e0" || doc.bytes[(b.a as i64)..((b.a+b.b) as i64)] == "-0e0");
            if x || y { return if x && y { 0 } else if x { -1 } else { 1 }, true; }
        }
        let result, ok = goose_wire_name_index::compare(doc, l, r, ws, 0);
        if !ok || result != 0 || a.kind != goose_wire_model::TAG { return result, ok; }
        return key_cmp(doc, l+1, r+1, ws);
    }
    if a.kind != goose_wire_model::MAP && a.kind != goose_wire_model::SEQUENCE { return order(a.a, b.a), true; }
    if a.c != b.c { return order(a.c, b.c), true; }
    let saved = goose_wire_workspace::mark(ws);
    let map = a.kind == goose_wire_model::MAP;
    if map && (!ordered_keys(doc, l, ws, true) || !ordered_keys(doc, r, ws, true)) { return 0, false; }
    var left = l + 1; var right = r + 1;
    for i in a.c as i64 {
        if map { left = ws.indices[saved.indices + i]; right = ws.indices[saved.indices + (a.c as i64) + i]; }
        let cmp, ok = key_cmp(doc, left, right, ws);
        if !ok || cmp != 0 { return cmp, goose_wire_workspace::restore(ws, saved) && ok; }
        left = doc.tokens[left].next; right = doc.tokens[right].next;
        if map {
            let value_cmp, valid = key_cmp(doc, left, right, ws);
            if !valid || value_cmp != 0 { return value_cmp, goose_wire_workspace::restore(ws, saved) && valid; }
        }
    }
    return 0, goose_wire_workspace::restore(ws, saved);
}
recursive fn sift(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, start: i64, i: i64, n: i64) -> bool {
    var root = i;
    let item = ws.indices[start + root];
    while root < n / 2 {
        var child = root * 2 + 1;
        if child + 1 < n {
            let cmp, ok = key_cmp(doc, ws.indices[start + child], ws.indices[start + child + 1], ws);
            if !ok { return false; }
            if cmp < 0 { child++; }
        }
        let cmp, ok = key_cmp(doc, item, ws.indices[start + child], ws);
        if !ok { return false; }
        if cmp >= 0 { break; }
        ws.indices[start + root] = ws.indices[start + child]; root = child;
    }
    ws.indices[start + root] = item;
    return true;
}
recursive fn ordered_keys(doc: goose_wire_tape::DocumentOwner&, index: u32, ws: goose_wire_workspace::DecodeWorkspace&, sort: bool) -> bool {
    let count = doc.tokens[index].c;
    let off = doc.spans[index].start;
    if !sort && count < 2 { return true; }
    let start = ws.indices.len;
    if !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, 4 * count, off) { return false; }
    var text = true;
    var child = index + 1;
    for i in count as i64 {
        if !goose_wire_workspace::key_work(ws, 1, off) { return false; }
        ws.indices.push(child);
        if doc.tokens[child].kind != goose_wire_model::TEXT { text = false; }
        child = doc.tokens[doc.tokens[child].next].next;
    }
    if text && !sort { return goose_wire_name_index::check(doc, ws, start, ws.indices.len, off); }
    var n = count as i64;
    var i = n / 2;
    while i > 0 { i--; if !sift(doc, ws, start, i, n) { return false; } }
    while n > 1 {
        n--;
        let top = ws.indices[start]; ws.indices[start] = ws.indices[start+n]; ws.indices[start+n] = top;
        if !sift(doc, ws, start, 0, n) { return false; }
        if !sort {
            let cmp, ok = key_cmp(doc, top, ws.indices[start], ws);
            if !ok { return false; }
            if cmp == 0 { return goose_wire_name_index::duplicate(ws, top, doc.spans[top].start); }
        }
    }
    return true;
}
