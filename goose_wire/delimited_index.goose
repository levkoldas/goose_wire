namespace goose_wire_delimited_index;
import std;
import model;
import error;
import workspace;

// Sort column ordinals once, never the names or the user's record. Unlike a
// duplicate-only set the index also maps arbitrarily ordered object fields to
// output columns. O(n log n) comparisons, two u32s per column during the merge,
// one thereafter. No attacker-controlled hash or unbounded prefix comparison.
fn compare(a: const u8[:], b: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&,
           offset: u64) -> i32, bool {
    if !goose_wire_workspace::key_work(ws, 1, offset) { return 0, false; }
    var at = 0;
    let length = min(a.len, b.len);
    while at < length {
        let end = at + min(128, length - at);
        let count = (end - at) as u64;
        if !goose_wire_workspace::key_work(ws, count, offset) { return 0, false; }
        while at < end {
            if a[at] < b[at] { return -1, true; }
            if a[at] > b[at] { return 1, true; }
            at++;
        }
        if !goose_wire_workspace::cancellation_probe(ws, count, offset) { return 0, false; }
    }
    if a.len < b.len { return -1, true; }
    return if a.len == b.len { 0 } else { 1 }, true;
}
// Name(source, ordinal) returns a transient byte slice. The caller restores its
// workspace mark after the last lookup, including on an interrupted merge.
fn build<S, Name>(source: const S&, count: i64, ws: goose_wire_workspace::DecodeWorkspace&,
                  offset: u64) -> u32, bool {
    let base = ws.indices.len;
    if count > 0xFFFFFFFF || count > (0x7FFFFFFFFFFFFFFF - base) / 2 {
        return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, offset, "column index capacity exceeded");
    }
    if count < 2 { return 0, true; }
    if !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes,
        count as u64 * 8, offset) { return 0, false; }
    for i in count * 2 {
        if !goose_wire_workspace::key_work(ws, 1, offset) { return 0, false; }
        ws.indices.push(if i < count { i as u32 } else { 0 });
    }
    var width = 1;
    while width < count {
        var start = 0;
        while start < count {
            let middle = min(start + width, count);
            let end = min(middle + width, count);
            var left = start;
            var right = middle;
            for dest in start..end {
                if !goose_wire_workspace::key_work(ws, 1, offset) { return 0, false; }
                var take_left = right == end;
                if left < middle && right < end {
                    let a = ws.indices[base + left];
                    let b = ws.indices[base + right];
                    let order, ok = compare(Name(source, a), Name(source, b), ws, offset);
                    if !ok { return 0, false; }
                    if order == 0 {
                        return b, goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, offset, "duplicate column name");
                    }
                    take_left = order < 0;
                }
                if take_left { ws.indices[base + count + dest] = ws.indices[base + left]; left++; }
                else { ws.indices[base + count + dest] = ws.indices[base + right]; right++; }
            }
            start = end;
        }
        for i in count {
            if !goose_wire_workspace::key_work(ws, 1, offset) { return 0, false; }
            ws.indices[base + i] = ws.indices[base + count + i];
        }
        width *= 2;
    }
    ws.indices.resize(base + count, 0);
    return 0, goose_wire_workspace::release_component_scratch(ws, goose_wire_model::MemoryComponent.DuplicateIndexes,
        count as u64 * 4, offset);
}
fn lookup<S, Name>(source: const S&, base: i64, ordinal: u32, text: const u8[:],
                   ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> u32, bool {
    // Generated structs and materialized rows normally stay in header order.
    let order, same = compare(Name(source, ordinal), text, ws, offset);
    if !same || order == 0 { return ordinal, same; }
    var low = base;
    var high = ws.indices.len;
    while low < high {
        let mid = low + (high - low) / 2;
        let index = ws.indices[mid];
        let comparison, ok = compare(Name(source, index), text, ws, offset);
        if !ok { return 0, false; }
        if comparison == 0 { return index, true; }
        if comparison < 0 { low = mid + 1; } else { high = mid; }
    }
    return 0, goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownField, offset, "row contains a field absent from the header");
}
