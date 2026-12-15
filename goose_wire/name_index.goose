namespace goose_wire_name_index;
import std;
import binary;
import model;
import error;
import workspace;
import tape;
import siphash;

// Supply 16 cryptographically unpredictable host bytes before this worker's
// first keyed operation. Binding is immutable for the actual native worker's
// lifetime; a spawned child must supply its own key or use its host facility.
fn configure_host_key(ws: goose_wire_workspace::DecodeWorkspace&, secret: const u8[:]) -> bool {
    if ws.state != goose_wire_model::State.Ready || ws.retired || goose_wire_siphash::host_key_initialized() || secret.len != 16 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "host name key must be supplied once before use");
    }
    if !goose_wire_siphash::install_host_key(secret) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "host name key identity exhausted");
    }
    return true;
}
// Deterministic fixtures must opt into the existing explicit test mode.
fn configure_test_host_key(ws: goose_wire_workspace::DecodeWorkspace&, secret: const u8[:]) -> bool {
    if ws.test_failure_plan.mode == goose_wire_model::TestFailureMode.Disabled {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "test name key requires explicit test mode");
    }
    return configure_host_key(ws, secret);
}
fn bind(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if ws.name_profile == goose_wire_model::DynamicNameProfile.BoundedSort {
        if ws.state != goose_wire_model::State.Ready && ws.name_binding != 0 {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "bounded name profile binding changed during operation");
        }
        ws.name_binding = 0;
        return true;
    }
    let binding, ok = goose_wire_siphash::ensure_host_key();
    if !ok {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "secure host entropy unavailable; explicitly select bounded name sorting");
    }
    if ws.state != goose_wire_model::State.Ready && ws.name_binding != binding {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "host name key binding changed during operation");
    }
    ws.name_binding = binding;
    return true;
}
fn hash(bytes: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> u64, bool {
    return goose_wire_siphash::host_hash(bytes, ws, offset, goose_wire_workspace::key_work);
}
// Compare within both remaining budgets. Equal machine words skip eight
// bytes; a differing word is resolved bytewise so only the common prefix
// and the first mismatch are charged. No read crosses the admitted window.
fn compare_bytes(a: const u8[:], b: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&,
                 offset: u64, relative: bool) -> i32, bool {
    if !goose_wire_workspace::key_work(ws, if relative { 0 } else { 1 }, offset) { return 0, false; }
    let length = min(a.len, b.len);
    var at: i64 = 0;
    while at < length {
        let room = min(ws.limits.work - ws.accounting.work, ws.limits.key_work - ws.accounting.key_work);
        let start = at;
        let end = at + min(min(room, 128) as i64, length - at);
        let origin = if relative { at as u64 } else { offset };
        if at == end { return 0, goose_wire_workspace::key_work(ws, 1, origin); }
        while end - at >= 8 && binary::u64le(a, at) == binary::u64le(b, at) { at += 8; }
        while at < end && a[at] == b[at] { at++; }
        let different = at < end;
        let spent = (at - start) as u64 + (if different { 1 } else { 0 });
        if !goose_wire_workspace::key_work(ws, spent, origin) ||
           !goose_wire_workspace::cancellation_probe(ws, spent, if relative { origin + spent } else { offset }) { return 0, false; }
        if different { return if a[at] < b[at] { -1 } else { 1 }, true; }
    }
    return if a.len < b.len { -1 } else if a.len > b.len { 1 } else { 0 }, true;
}
fn compare(owner: goose_wire_tape::DocumentOwner&, left: u32, right: u32,
           ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> i32, bool {
    let a = owner.tokens[left as i64];
    let b = owner.tokens[right as i64];
    return compare_bytes(owner.bytes[(a.a as i64)..((a.a + a.b) as i64)],
                         owner.bytes[(b.a as i64)..((b.a + b.b) as i64)], ws, offset, false);
}
fn duplicate(ws: goose_wire_workspace::DecodeWorkspace&, token: u32, offset: u64) -> bool {
    goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, offset, "duplicate decoded object name");
    ws.error.has_token = true;
    ws.error.token = token;
    return false;
}
fn linear(owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
          start: i64, end: i64, offset: u64) -> bool {
    for right in start..end {
        for left in start..right {
            let order, ok = compare(owner, ws.indices[left], ws.indices[right], ws, offset);
            if !ok { return false; }
            if order == 0 { return duplicate(ws, ws.indices[right], offset); }
        }
    }
    return true;
}
fn sorted(owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
          start: i64, end: i64, offset: u64) -> bool {
    let count = end - start;
    if count > (0x7FFFFFFFFFFFFFFF - end) || count as u64 > 0xFFFFFFFFFFFFFFFF / 4 ||
       !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, count as u64 * 4, offset) {
        if ws.error.category == goose_wire_error::Category.None {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, offset, "name sort capacity exceeded");
        }
        return false;
    }
    for i in count {
        if !goose_wire_workspace::key_work(ws, 1, offset) { return false; }
        ws.indices.push(0);
    }
    var width: i64 = 1;
    while width < count {
        var base: i64 = 0;
        while base < count {
            let middle = min(base + width, count);
            let stop = min(middle + width, count);
            var left = base;
            var right = middle;
            var dest = base;
            while dest < stop {
                if !goose_wire_workspace::key_work(ws, 1, offset) { return false; }
                var take_left = right == stop;
                if left < middle && right < stop {
                    let order, ok = compare(owner, ws.indices[start + left], ws.indices[start + right], ws, offset);
                    if !ok { return false; }
                    take_left = order <= 0;
                }
                if left == middle { take_left = false; }
                ws.indices[end + dest] = if take_left { ws.indices[start + left] } else { ws.indices[start + right] };
                if take_left { left++; } else { right++; }
                dest++;
            }
            base = stop;
        }
        for i in count {
            if !goose_wire_workspace::key_work(ws, 1, offset) { return false; }
            ws.indices[start + i] = ws.indices[end + i];
        }
        width *= 2;
    }
    for i in (start + 1)..end {
        let order, ok = compare(owner, ws.indices[i - 1], ws.indices[i], ws, offset);
        if !ok { return false; }
        if order == 0 { return duplicate(ws, ws.indices[i], offset); }
    }
    return true;
}
fn flat(owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
        start: i64, end: i64, offset: u64) -> bool {
    let count = (end - start) as u64;
    var capacity: u64 = 16;
    while count > capacity - capacity / 4 {
        if capacity > 0x4000000000000000 {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, offset, "name table capacity exceeded");
        }
        capacity *= 2;
    }
    if capacity > (0x7FFFFFFFFFFFFFFF - ws.indices.len as u64) ||
       capacity > (0x7FFFFFFFFFFFFFFF - ws.bytes.len as u64) || capacity > 0xFFFFFFFFFFFFFFFF / 5 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, offset, "name table capacity exceeded");
    }
    // Pre-admit all growth. Controls and token ids reuse caller-owned scratch;
    // token spans survive growth of the document's separate decoded byte store.
    if !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, capacity * 5, offset) { return false; }
    let controls = ws.bytes.len;
    let entries = ws.indices.len;
    for i in 0..capacity as i64 {
        if !goose_wire_workspace::key_work(ws, 1, offset) { return false; }
        ws.bytes.push(0);
        ws.indices.push(0);
    }
    for i in start..end {
        let token = ws.indices[i];
        let name = owner.tokens[token as i64];
        let value, ok = hash(owner.bytes[(name.a as i64)..((name.a + name.b) as i64)], ws, offset);
        if !ok { return false; }
        let fingerprint = (0x80 | ((value >> 57) as u8));
        var slot = value & (capacity - 1);
        var probes: u64 = 0;
        var inserted = false;
        while probes < capacity {
            // The configured monotonic key/work limits cap probes even with a
            // hostile collision set. Exhaustion is an error, never absence.
            if !goose_wire_workspace::key_work(ws, 1, offset) { return false; }
            let control = ws.bytes[controls + slot as i64];
            if control == 0 {
                ws.bytes[controls + slot as i64] = fingerprint;
                ws.indices[entries + slot as i64] = token;
                inserted = true;
                break;
            }
            if control == fingerprint {
                let order, equal_ok = compare(owner, ws.indices[entries + slot as i64], token, ws, offset);
                if !equal_ok { return false; }
                if order == 0 { return duplicate(ws, token, offset); }
            }
            slot = (slot + 1) & (capacity - 1);
            probes++;
        }
        if !inserted { return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, offset, "name table probe limit exceeded"); }
    }
    return true;
}
// Validate every supplied decoded UTF-8 name, including unknown and empty
// names. The input is a workspace index span, not a per-object root allocation.
// Only the explicit no-entropy profile sorts; hashes never establish ordering.
fn check(owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
         start: i64, end: i64, offset: u64) -> bool {
    if start < 0 || end < start || end > ws.indices.len {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, offset, "invalid decoded name index span");
    }
    if !bind(ws) { return false; }
    for i in start..end {
        if !goose_wire_workspace::key_work(ws, 1, offset) { return false; }
        let index = ws.indices[i] as i64;
        if index >= owner.tokens.len { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, offset, "invalid decoded name token"); }
        let token = owner.tokens[index];
        if token.kind != goose_wire_model::TEXT || token.a > owner.bytes.len as u64 || token.b > owner.bytes.len as u64 - token.a {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, offset, "invalid decoded name span");
        }
    }
    let saved = goose_wire_workspace::mark(ws);
    var ok = true;
    if end - start <= 8 { ok = linear(owner, ws, start, end, offset); }
    else if ws.name_profile == goose_wire_model::DynamicNameProfile.BoundedSort { ok = sorted(owner, ws, start, end, offset); }
    else { ok = flat(owner, ws, start, end, offset); }
    if !goose_wire_workspace::restore(ws, saved) { return false; }
    return ok;
}
