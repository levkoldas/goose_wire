namespace goose_wire_presence;
import std;
import model;
import error;
import workspace;

// Packed finite-set membership: bit i is (word >> (i % width)) & 1.
// https://www.boost.org/doc/libs/latest/libs/dynamic_bitset/doc/html/dynamic_bitset/index.html
// Claim/test is O(1); initialization/storage is O(ceil(native fields / 32)).
// Accepted aliases never enlarge this set: callers supply verified native IDs.
struct Mask {
    count: u32 = 0,
    inline_bits: u64 = 0,
    base: i64 = 0,
    words: u64 = 0,
    live_words: u64 = 0,
    reserved: u64 = 0,
    workspace: u64 = 0,
    generation: u64 = 0,
    active: bool = false
}
fn word_count(count: u32) -> u64 {
    // Widen before rounding: UINT32_MAX fields must not wrap to zero words.
    return if count <= 64 { 0 } else { (count as u64 + 31) / 32 };
}
// Large masks own a LIFO suffix of workspace.indices; offsets, not slices,
// survive growth by nested masks and other scoped index consumers. All scopes
// must release their suffix before an enclosing workspace mark is restored.
// Cleanup performs no fallible LDR/cancellation admission.
fn release(mask: Mask&, ws: goose_wire_workspace::DecodeWorkspace&) {
    if !mask.active { return; }
    if mask.workspace != ws.identity {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "presence cleanup uses another workspace");
        return;
    }
    if mask.generation != ws.generation {
        mask.active = false;
        mask.live_words = 0;
        mask.reserved = 0;
        return;
    }
    if mask.words != 0 {
        if mask.base < 0 || mask.base > ws.indices.len ||
           mask.live_words != (ws.indices.len - mask.base) as u64 ||
           mask.reserved > ws.accounting.scratch_bytes ||
           mask.reserved > ws.accounting.scratch_components.duplicate_indexes {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "presence cleanup requires its live index suffix");
            return;
        }
        ws.indices.resize(mask.base, 0);
        ws.accounting.scratch_bytes -= mask.reserved;
        ws.accounting.scratch_components.duplicate_indexes -= mask.reserved;
    }
    mask.live_words = 0;
    mask.reserved = 0;
    mask.active = false;
}
fn open(ws: goose_wire_workspace::DecodeWorkspace&, count: u32) -> Mask, bool {
    let words = word_count(count);
    var mask = Mask { count: count, base: ws.indices.len, words: words,
        workspace: ws.identity, generation: ws.generation, active: true };
    if words == 0 { return mask, true; }
    if words > 0x7FFFFFFFFFFFFFFF - ws.indices.len as u64 {
        mask.active = false;
        goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "known-field presence index capacity exceeded");
        return mask, false;
    }
    let bytes = words * 4;
    if !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, bytes, 0) {
        mask.active = false;
        return mask, false;
    }
    mask.reserved = bytes;
    for i in words {
        if !goose_wire_workspace::work(ws, 1, 0) {
            release(mask, ws);
            return mask, false;
        }
        ws.indices.push(0);
        mask.live_words++;
    }
    return mask, true;
}
fn check(mask: Mask&, ws: goose_wire_workspace::DecodeWorkspace&, field: u32) -> bool {
    if !mask.active || mask.workspace != ws.identity || mask.generation != ws.generation {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "stale known-field presence mask");
    }
    if mask.words != 0 &&
       (mask.base < 0 || mask.base > ws.indices.len || mask.live_words != mask.words ||
        mask.words > (ws.indices.len - mask.base) as u64) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "known-field presence index span is no longer live");
    }
    if field >= mask.count {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, "generated field ID is out of range");
    }
    return goose_wire_workspace::work(ws, 1, 0);
}
fn contains(mask: Mask&, ws: goose_wire_workspace::DecodeWorkspace&, field: u32) -> bool, bool {
    if !check(mask, ws, field) { return false, false; }
    if mask.count <= 64 { return (mask.inline_bits & (1 as u64 << field)) != 0, true; }
    return (ws.indices[mask.base + (field / 32) as i64] & (1 as u32 << (field % 32))) != 0, true;
}
fn claim(mask: Mask&, ws: goose_wire_workspace::DecodeWorkspace&, field: u32, name: const u8[:]) -> bool {
    if !check(mask, ws, field) { return false; }
    if mask.count <= 64 {
        let bit = 1 as u64 << field;
        if (mask.inline_bits & bit) != 0 {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, 0, name);
        }
        mask.inline_bits |= bit;
    } else {
        let word = mask.base + (field / 32) as i64;
        let bit = 1 as u32 << (field % 32);
        if (ws.indices[word] & bit) != 0 {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, 0, name);
        }
        ws.indices[word] |= bit;
    }
    return true;
}
