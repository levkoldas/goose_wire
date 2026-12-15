namespace goose_wire_thrift;
namespace w = goose_wire_workspace;
namespace m = goose_wire_model;
namespace e = goose_wire_error;
namespace a = goose_wire_tape;
import std;
import model;
import workspace;
import error;
import tape;
import name_index;
import thrift_value;

// https://thrift.apache.org/docs/types#containers
// Reject duplicates before a downstream map/set implementation can discard
// them. Numeric keys are checked *after* IDL conversion. Hashes only filter
// candidates; full equality includes unordered records, sets and maps. The
// workspace key budget bounds probing and adversarial compound comparisons.
struct KeySlot { digest: u64 = 0, index: u32 = 0 }
struct KeyContext { doc: a::DocumentOwner&, s: Schema&, ws: w::DecodeWorkspace& }
struct Part { number: i16 = 0, key: u32 = 0, value: u32 = 0, type_id: i64 = RAW }
fn part(ctx: KeyContext&, t: TypeDef, raw: bool, position: u32&, end: u32) -> Part, bool {
    while position < end {
        if !w::key_work(ctx.ws, 1, position) { return Part {}, false; }
        let i = position;
        position = ctx.doc.tokens[i].next;
        if t.kind == SET || t.kind == LIST { return Part { value: i, type_id: t.value }, true; }
        let v = position;
        position = ctx.doc.tokens[v].next;
        if t.kind == MAP { return Part { key: i, value: v, type_id: t.value }, true; }
        // Match encode_node's presence decision, including a transparent
        // newtype around an absent optional inside a record key.
        let value, valid = unwrap(ctx.doc, v, ctx.ws, 0);
        if !valid { return Part {}, false; }
        if ctx.doc.tokens[value].kind == m::NONE { continue; }
        let number, id, ok = output_member(ctx.doc, i, ctx.s, t, raw, Unknown.Preserve, ctx.ws);
        return Part { number: number, value: value, type_id: id }, ok;
    }
    return Part {}, true;
}
fn avalanche(x: u64) -> u64 {
    // SplitMix64 finalizer: https://prng.di.unimi.it/splitmix64.c
    let a1 = (x ^ (x >> 30)) * 0xbf58476d1ce4e5b9;
    let a2 = (a1 ^ (a1 >> 27)) * 0x94d049bb133111eb;
    return a2 ^ (a2 >> 31);
}
fn scalar_key(ctx: KeyContext&, t: TypeDef, i: u32) -> u64, bool {
    let token = ctx.doc.tokens[i];
    if t.kind == BOOL { return token.a, true; }
    if t.kind == DOUBLE {
        let bits, ok = float_value(ctx.doc, token, ctx.ws, i);
        if bits & 0x7FFFFFFFFFFFFFFF == 0 { return 0, ok; }
        if bits & 0x7FFFFFFFFFFFFFFF > 0x7FF0000000000000 { return 0x7FF8000000000000, ok; }
        return bits, ok;
    }
    let x, ok = integer_value(ctx.doc, i, ctx.s, t, ctx.ws);
    return x as! u64, ok;
}
recursive fn digest_key(ctx: KeyContext&, index: u32, id: i64, depth: u32) -> u64, bool {
    let i, ok = unwrap(ctx.doc, index, ctx.ws, depth);
    if !ok || !w::key_work(ctx.ws, 1, index) { return 0, false; }
    let t = descriptor(ctx.s, id, infer(ctx.doc, i));
    let token = ctx.doc.tokens[i];
    if t.kind == STRING || t.kind == UUID {
        if ctx.ws.name_profile == m::DynamicNameProfile.HostSecret { return goose_wire_name_index::hash(payload(ctx.doc, token), ctx.ws, i); }
        var hash: u64 = 0;
        for b in payload(ctx.doc, token) {
            if !w::key_work(ctx.ws, 1, i) { return 0, false; }
            hash = hash * 257 + b;
        }
        return avalanche(hash), true;
    }
    if !compound(t.kind) {
        let bits, valid = scalar_key(ctx, t, i);
        return avalanche(bits), valid;
    }
    if !enter(ctx.ws, depth, i) { return 0, false; }
    var hash = t.kind as u64;
    var pos = i + 1;
    while pos < token.next {
        let entry, valid = part(ctx, t, id == RAW, pos, token.next);
        if !valid { return 0, false; }
        if entry.value == 0 { break; }
        let value, good = digest_key(ctx, entry.value, entry.type_id, depth + 1);
        if !good { return 0, false; }
        if t.kind == MAP {
            let key, found = digest_key(ctx, entry.key, t.key, depth + 1);
            if !found { return 0, false; }
            hash += avalanche(31 * key + value);
        } else if t.kind == LIST { hash = avalanche(hash + value); }
        else { hash += avalanche(value + (entry.number as! u64)); }
    }
    return avalanche(hash), true;
}
recursive fn key_equal(ctx: KeyContext&, x: u32, y: u32, id: i64, depth: u32) -> bool, bool {
    let i, left = unwrap(ctx.doc, x, ctx.ws, depth);
    let j, right = unwrap(ctx.doc, y, ctx.ws, depth);
    if !left || !right || !w::key_work(ctx.ws, 1, x) { return false, false; }
    let t = descriptor(ctx.s, id, infer(ctx.doc, i));
    if id == RAW && t.kind != infer(ctx.doc, j) { return false, true; }
    if t.kind == STRING || t.kind == UUID {
        let order, ok = goose_wire_name_index::compare(ctx.doc, i, j, ctx.ws, x);
        return order == 0, ok;
    }
    if !compound(t.kind) {
        let l, ok = scalar_key(ctx, t, i);
        let r, valid = scalar_key(ctx, t, j);
        return l == r, ok && valid;
    }
    if !enter(ctx.ws, depth, i) { return false, false; }
    let a_end = ctx.doc.tokens[i].next;
    let b_end = ctx.doc.tokens[j].next;
    var ai = i + 1;
    var bi = j + 1;
    var count: u64 = 0;
    while ai < a_end {
        let a_part, valid = part(ctx, t, id == RAW, ai, a_end);
        if !valid { return false, false; }
        if a_part.value == 0 { break; }
        count++;
        if t.kind != LIST { bi = j + 1; }
        var matched = false;
        while bi < b_end {
            let b_part, good = part(ctx, t, id == RAW, bi, b_end);
            if !good { return false, false; }
            if b_part.value == 0 { break; }
            if a_part.number != b_part.number { continue; }
            if t.kind == MAP {
                let same, ok = key_equal(ctx, a_part.key, b_part.key, t.key, depth + 1);
                if !ok { return false, false; }
                if !same { continue; }
            }
            let same, ok = key_equal(ctx, a_part.value, b_part.value, a_part.type_id, depth + 1);
            if !ok { return false, false; }
            if same { matched = true; break; }
            if t.kind != SET { break; }
        }
        if !matched { return false, true; }
    }
    if t.kind != STRUCT { return count == ctx.doc.tokens[j].c, true; }
    bi = j + 1;
    while bi < b_end {
        let entry, good = part(ctx, t, id == RAW, bi, b_end);
        if !good { return false, false; }
        if entry.value == 0 { break; }
        if count == 0 { return false, true; }
        count--;
    }
    return count == 0, true;
}
fn distinct(doc: a::DocumentOwner&, index: u32, s: Schema&, t: TypeDef, ws: w::DecodeWorkspace&) -> bool {
    let token = doc.tokens[index];
    if token.c < 2 || (t.kind != MAP && t.kind != SET) { return true; }
    let capacity = token.c * 2;
    let charge = storage_size(KeySlot {}) * capacity;
    if !w::reserve_component(ws, m::MemoryComponent.DuplicateIndexes, charge, index) { return false; }
    var table: KeySlot[>..<] = [];
    while table.len < capacity as i64 {
        let count = min(16, capacity as i64 - table.len);
        table.resize(table.len + count, KeySlot {});
        if !w::cancellation_probe(ws, count as u64, index) { return false; }
    }
    var ctx = KeyContext { doc, s, ws };
    let id = if t.kind == SET { t.value } else { t.key };
    var i = index + 1;
    while i < token.next {
        let hash, valid = digest_key(ctx, i, id, 0);
        if !valid { return false; }
        var at = (hash % capacity) as i64;
        while table[at].index != 0 {
            if !w::key_work(ws, 1, i) { return false; }
            if table[at].digest == hash {
                let same, ok = key_equal(ctx, i, table[at].index, id, 0);
                if !ok { return false; }
                if same { return w::fail(ws, e::Category.DuplicateField, i, "duplicate Thrift map key or set member"); }
            }
            at++;
            if at == table.len { at = 0; }
        }
        table[at] = KeySlot { hash, i };
        i = doc.tokens[i].next;
        if t.kind == MAP { i = doc.tokens[i].next; }
    }
    return w::release_component_scratch(ws, m::MemoryComponent.DuplicateIndexes, charge, index);
}
