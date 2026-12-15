namespace goose_wire_rust_binary_order;
import std;
import model;
import error;
import workspace;
import tape;
import integer;
import cbor_keys;
import postcard;

// borsh-rs sorts by Rust Ord, NOT by serialized bytes (even for LE integers).
// https://docs.rs/crate/borsh/1.9.0/source/src/ser/mod.rs
// https://doc.rust-lang.org/std/cmp/trait.Ord.html#derivable
// Only collections needing a permutation have slots, in tape preorder. Keys
// are token indices; neither keys nor their values are moved/copied. Children
// are ordered before parents, so even sets/maps used as keys compare correctly.
fn locate(ws: goose_wire_workspace::DecodeWorkspace&, parent: u32) -> i64, bool {
    var lo: i64 = 0;
    var hi = ws.slots.len;
    while lo < hi {
        if !goose_wire_workspace::key_work(ws, 1, 0) { return 0, false; }
        let mid = lo + (hi - lo) / 2;
        if ws.slots[mid].field < parent { lo = mid + 1; } else { hi = mid; }
    }
    if lo == ws.slots.len || ws.slots[lo].field != parent || !ws.slots[lo].present { return -1, true; }
    return ws.slots[lo].start, true;
}
fn remember(ws: goose_wire_workspace::DecodeWorkspace&, parent: u32) -> bool {
    let slot = goose_wire_workspace::Slot { parent, 0, 0, false };
    if !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, storage_size(slot), 0) { return false; }
    ws.slots.push(slot);
    return true;
}
fn variant(kind: u8) -> bool { kind >= goose_wire_model::VARIANT_UNIT && kind <= goose_wire_model::VARIANT_STRUCT }
fn atom(a: goose_wire_model::Token, b: goose_wire_model::Token, doc: goose_wire_tape::DocumentOwner&,
        ws: goose_wire_workspace::DecodeWorkspace&) -> i32, bool {
    if variant(a.kind) && variant(b.kind) { return goose_wire_cbor_keys::order_u64(a.a, b.a), true; }
    // Within one schema only None/Some and distinct variants may differ in kind.
    if a.kind != b.kind { return goose_wire_cbor_keys::order_u64(a.kind, b.kind), true; }
    // Model metadata and advisory lengths are not serialized key data.
    if a.kind >= goose_wire_model::NONE { return 0, true; }
    if a.kind == goose_wire_model::TEXT || a.kind == goose_wire_model::BYTES {
        return goose_wire_cbor_keys::bytes_compare(doc.bytes[(a.a as i64)..((a.a + a.b) as i64)],
            doc.bytes[(b.a as i64)..((b.a + b.b) as i64)], ws);
    }
    if goose_wire_postcard::signed_kind(a.kind) {
        return goose_wire_integer::compare(goose_wire_integer::Int128 { a.a, a.b }, goose_wire_integer::Int128 { b.a, b.b }), true;
    }
    if a.kind == goose_wire_model::F32 || a.kind == goose_wire_model::F64 {
        // Non-NaNs in IEEE total order, including -0 before +0. Rust's raw
        // floats have no Ord; this is the bit-preserving total_cmp wrapper.
        let sign: u64 = if a.kind == goose_wire_model::F32 { 0x80000000 } else { 0x8000000000000000 };
        if (a.a & sign) != (b.a & sign) { return if a.a & sign != 0 { -1 } else { 1 }, true; }
        if a.a & sign != 0 { return goose_wire_cbor_keys::order_u64(b.a, a.a), true; }
    }
    return goose_wire_integer::compare(goose_wire_integer::UInt128 { a.a, a.b }, goose_wire_integer::UInt128 { b.a, b.b }), true;
}
fn children(token: goose_wire_model::Token) -> u64 {
    if !goose_wire_model::compound(token.kind) { return 0; }
    return if goose_wire_model::associative(token.kind) { token.c * 2 } else { token.c };
}
fn child(ws: goose_wire_workspace::DecodeWorkspace&, parent: u32, kind: u8, pos: u64, natural: u32) -> u32, bool {
    if ws.indices.len == 0 || ws.slots.len == 0 || kind != goose_wire_model::SEQUENCE && kind != goose_wire_model::MAP ||
       kind == goose_wire_model::MAP && pos % 2 != 0 { return natural, true; }
    let base, ok = locate(ws, parent);
    if !ok || base < 0 { return natural, ok; }
    let entry = if kind == goose_wire_model::MAP { pos / 2 } else { pos };
    return ws.indices[base + entry as i64], true;
}
// A pair of cursors per open compound; lengths break ties only AFTER
// comparing the common prefix. No recursive comparison or key expansion.
fn compare(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, left: u32, right: u32) -> i32, bool {
    var l = left;
    var r = right;
    let base = ws.frames.len;
    var result: i32 = 0;
    loop {
        if !goose_wire_workspace::key_work(ws, 1, 0) { return 0, false; }
        let a = doc.tokens[l];
        let b = doc.tokens[r];
        let order, ok = atom(a, b, doc, ws);
        if !ok { return 0, false; }
        result = order;
        if result != 0 { break; }
        if children(a) != 0 && children(b) != 0 {
            if !goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame { token: l, mark: r }, 0) { return 0, false; }
            l++; r++;
        } else {
            result = goose_wire_cbor_keys::order_u64(children(a), children(b));
            if result != 0 { break; }
            l = a.next; r = b.next;
        }
        var found = false;
        while ws.frames.len > base {
            let top = ws.frames.len - 1;
            let frame = ws.frames[top];
            let x = doc.tokens[frame.token];
            let y = doc.tokens[frame.mark as u32];
            if frame.position == min(children(x), children(y)) {
                result = goose_wire_cbor_keys::order_u64(children(x), children(y));
                if result != 0 { break; }
                l = x.next; r = y.next;
                ws.frames.pop();
                if !goose_wire_workspace::release_scratch(ws, 30, 0) || !goose_wire_workspace::key_work(ws, 1, 0) { return 0, false; }
            } else {
                let lc, lok = child(ws, frame.token, x.kind, frame.position, l);
                let rc, rok = child(ws, frame.mark as u32, y.kind, frame.position, r);
                if !lok || !rok { return 0, false; }
                l = lc; r = rc;
                ws.frames[top].position++;
                found = true;
                break;
            }
        }
        if !found { break; }
    }
    let used = (ws.frames.len - base) as u64 * 30;
    ws.frames.resize(base, goose_wire_workspace::Frame {});
    return result, goose_wire_workspace::release_scratch(ws, used, 0);
}
fn ascending(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, left: u32, right: u32, offset: u64) -> bool {
    let order, ok = compare(doc, ws, left, right);
    if !ok { return false; }
    if order == 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, offset, "duplicate Borsh map key or set element"); }
    if order > 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, offset, "Borsh keys must be strictly increasing"); }
    return true;
}
// Worst-case O(n log n) comparisons, no auxiliary merge buffer.
// https://doc.rust-lang.org/src/core/slice/sort/unstable/heapsort.rs.html
fn sift(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, base: i64, count: i64, root: i64) -> bool {
    var node = root;
    while node < count / 2 {
        var larger = node * 2 + 1;
        if larger + 1 < count {
            let order, ok = compare(doc, ws, ws.indices[base + larger], ws.indices[base + larger + 1]);
            if !ok { return false; }
            if order < 0 { larger++; }
        }
        let saved = ws.indices[base + node];
        let order, ok = compare(doc, ws, saved, ws.indices[base + larger]);
        if !ok { return false; }
        if order >= 0 { break; }
        ws.indices[base + node] = ws.indices[base + larger];
        ws.indices[base + larger] = saved;
        node = larger;
    }
    return true;
}
fn prepare(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var slot = ws.slots.len;
    while slot > 0 {
        slot--;
        let parent = ws.slots[slot].field;
        let token = doc.tokens[parent];
        // Already ordered maps/sets need no permutation. Their children have
        // already been planned, so this compares the final canonical keys.
        var key = parent + 1;
        var sorted = true;
        for i in token.c - 1 {
            let previous = key;
            key = doc.tokens[key].next;
            if token.kind == goose_wire_model::MAP { key = doc.tokens[key].next; }
            let order, valid = compare(doc, ws, previous, key);
            if !valid { return false; }
            if order == 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, 0, "duplicate Borsh map key or set element"); }
            if order > 0 { sorted = false; break; }
        }
        if sorted { continue; }
        let base = ws.indices.len;
        if !goose_wire_workspace::admit_extent(ws, base as u64, token.c, 0xFFFFFFFF, 0, "Borsh key index exceeds u32") ||
           !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, token.c * 4, 0) { return false; }
        ws.slots[slot].start = base as u32;
        ws.slots[slot].present = true;
        let n = token.c as i64;
        key = parent + 1;
        for i in n {
            if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
            ws.indices.push(key);
            key = doc.tokens[key].next;
            if token.kind == goose_wire_model::MAP { key = doc.tokens[key].next; }
        }
        var start = n / 2;
        while start > 0 {
            start--;
            if !sift(doc, ws, base, n, start) { return false; }
        }
        var end = n;
        while end > 1 {
            end--;
            let largest = ws.indices[base];
            ws.indices[base] = ws.indices[base + end];
            ws.indices[base + end] = largest;
            if !sift(doc, ws, base, end, 0) || !ascending(doc, ws, ws.indices[base], largest, 0) { return false; }
        }
    }
    return true;
}
