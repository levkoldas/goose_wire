namespace goose_wire_cbor_keys;
import std;
import binary;
import model;
import error;
import workspace;
import tape;
import name_index;

// RFC 8949 section 5.6.1. This ordering is private: wire ordering uses
// recursively encoded bytes, never this structural comparison order.
struct Node {
    group: u8 = 0,
    a: u64 = 0,
    b: u64 = 0,
    start: u64 = 0,
    count: u64 = 0,
    fingerprint: u64 = 0
}
root struct SemanticKeyView {
    root: u32 = 0,
    nodes: Node[>..<] = [],
    order: u32[>..<] = [],
    temporary: u32[>..<] = [],
    metadata_bytes: u64 = 0
}

fn half_bits(bits: u16) -> u64 {
    let sign = ((bits as u64) & 0x8000) << 48;
    let exponent = (bits >> 10) & 31;
    var fraction = (bits as u64) & 1023;
    if exponent == 31 { return sign | 0x7FF0000000000000 | (fraction << 42); }
    if exponent != 0 { return sign | (((exponent as u64) + 1008) << 52) | (fraction << 42); }
    if fraction == 0 { return sign; }
    var shift: u64 = 0;
    while fraction & 1024 == 0 { fraction <<= 1; shift++; }
    return sign | ((1009 - shift) << 52) | ((fraction & 1023) << 42);
}
fn float_bits(token: goose_wire_model::Token) -> u64 {
    if token.kind == goose_wire_model::F16 { return half_bits(token.a as u16); }
    if token.kind == goose_wire_model::F32 {
        return binary::bits_of_f64(binary::f32_of_bits(token.a as u32) as f64);
    }
    return token.a;
}
fn float_node(token: goose_wire_model::Token) -> Node {
    var fraction: u64 = 0;
    var exponent: u64 = 0;
    if token.kind == goose_wire_model::F16 {
        fraction = (token.a & 1023) << 54;
        exponent = (token.a >> 10) & 31;
        if exponent == 31 && fraction != 0 { return Node { group: 4, a: fraction }; }
    } else if token.kind == goose_wire_model::F32 {
        fraction = (token.a & 0x7FFFFF) << 41;
        exponent = (token.a >> 23) & 255;
        if exponent == 255 && fraction != 0 { return Node { group: 4, a: fraction }; }
    } else {
        fraction = (token.a & 0xFFFFFFFFFFFFF) << 12;
        exponent = (token.a >> 52) & 2047;
        if exponent == 2047 && fraction != 0 { return Node { group: 4, a: fraction }; }
    }
    let bits = float_bits(token);
    return Node { group: 3, a: if bits & 0x7FFFFFFFFFFFFFFF == 0 { 0 } else { bits } };
}
fn scalar_node(token: goose_wire_model::Token) -> Node {
    if token.kind >= goose_wire_model::U8 && token.kind <= goose_wire_model::U128 {
        return Node { group: 1, a: token.b, b: token.a };
    }
    if token.kind >= goose_wire_model::I8 && token.kind <= goose_wire_model::I128 {
        let negative = token.b >> 63 != 0;
        return Node { group: if negative { 2 } else { 1 }, a: token.b, b: token.a };
    }
    if token.kind == goose_wire_model::F16 || token.kind == goose_wire_model::F32 || token.kind == goose_wire_model::F64 {
        return float_node(token);
    }
    if token.kind == goose_wire_model::TEXT { return Node { group: 5, a: token.a, b: token.b }; }
    if token.kind == goose_wire_model::BYTES { return Node { group: 6, a: token.a, b: token.b }; }
    if token.kind == goose_wire_model::BOOL { return Node { group: 7, a: token.a }; }
    if token.kind == goose_wire_model::NULL { return Node { group: 8 }; }
    if token.kind == goose_wire_model::SIMPLE {
        if token.a == 20 || token.a == 21 { return Node { group: 7, a: token.a - 20 }; }
        if token.a == 22 { return Node { group: 8 }; }
        return Node { group: 9, a: token.a };
    }
    if token.kind == goose_wire_model::SEQUENCE { return Node { group: 10, count: token.c }; }
    if token.kind == goose_wire_model::MAP { return Node { group: 11, count: token.c * 2 }; }
    if token.kind == goose_wire_model::TAG { return Node { group: 12, a: token.a, count: 1 }; }
    return Node {};
}
fn order_u64(a: u64, b: u64) -> i32 {
    if a < b { return -1; }
    if a > b { return 1; }
    return 0;
}
fn bytes_compare(a: const u8[:], b: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> i32, bool {
    if !goose_wire_workspace::key_work(ws, 0, 0) { return 0, false; }
    var i: i64 = 0;
    var completed: u64 = 0;
    while i < min(a.len, b.len) {
        if !goose_wire_workspace::key_work(ws, 1, i as u64) { return 0, false; }
        let order: i32 = if a[i] < b[i] { -1 } else if a[i] > b[i] { 1 } else { 0 };
        i++; completed++;
        if order != 0 || completed == 128 {
            if !goose_wire_workspace::cancellation_probe(ws, completed, i as u64) { return 0, false; }
            completed = 0;
            if order != 0 { return order, true; }
        }
    }
    if completed != 0 && !goose_wire_workspace::cancellation_probe(ws, completed, i as u64) { return 0, false; }
    return order_u64(a.len as u64, b.len as u64), true;
}
// Iterative lexicographic traversal of normalized nodes; nested map children
// have already been sorted bottom-up. Scratch is restored, work never is.
fn compare(view: SemanticKeyView&, owner: goose_wire_tape::DocumentOwner&, left: u32, right: u32,
           ws: goose_wire_workspace::DecodeWorkspace&) -> i32, bool {
    let saved = goose_wire_workspace::mark(ws);
    var l = left;
    var r = right;
    var result: i32 = 0;
    var ok = true;
    while true {
        if !goose_wire_workspace::key_work(ws, 1, 0) { ok = false; break; }
        let a = view.nodes[l - view.root];
        let b = view.nodes[r - view.root];
        result = order_u64(a.group as u64, b.group as u64);
        if result != 0 { break; }
        if a.group == 5 || a.group == 6 {
            let order, valid = bytes_compare(owner.bytes[(a.a as i64)..((a.a + a.b) as i64)],
                                             owner.bytes[(b.a as i64)..((b.a + b.b) as i64)], ws);
            result = order;
            if !valid { ok = false; break; }
        } else {
            result = order_u64(a.a, b.a);
            if result == 0 { result = order_u64(a.b, b.b); }
            if result == 0 { result = order_u64(a.count, b.count); }
        }
        if result != 0 { break; }
        if a.count != 0 {
            if !goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame {
                kind: a.group, token: l + 1, mark: (r + 1) as u64,
                count: a.count, position: 0 }, 0) { ok = false; break; }
            if !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata,
                storage_size(goose_wire_workspace::Frame {}), false, 0) { ok = false; break; }
            if a.group == 11 {
                ws.frames[ws.frames.len - 1].token = a.start as u32;
                ws.frames[ws.frames.len - 1].mark = b.start;
            }
        }
        var found = false;
        while ws.frames.len > saved.frames {
            let last = ws.frames.len - 1;
            let frame = ws.frames[last];
            if frame.position == frame.count {
                ws.frames.pop();
                ws.accounting.scratch_bytes -= 30;
                if !goose_wire_workspace::release_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata,
                    storage_size(goose_wire_workspace::Frame {}), false, 0) { ok = false; break; }
                continue;
            }
            if frame.kind == 11 {
                l = view.order[(frame.token as u64 + frame.position) as i64];
                r = view.order[(frame.mark + frame.position) as i64];
            } else {
                l = frame.token;
                r = frame.mark as u32;
                ws.frames[last].token = owner.tokens[l as i64].next;
                ws.frames[last].mark = owner.tokens[r as i64].next as u64;
            }
            ws.frames[last].position++;
            found = true;
            break;
        }
        if !found { break; }
    }
    if !goose_wire_workspace::restore(ws, saved) { return 0, false; }
    return result, ok;
}
fn mix(a: u64, b: u64) -> u64 { ((a << 7) | (a >> 57)) ^ b ^ 0x9E3779B97F4A7C15 }

fn validate_scalar(token: goose_wire_model::Token, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_model::scalar_payload_valid(token) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "invalid CBOR scalar token payload");
    }
    if token.kind == goose_wire_model::TAG && token.c != 1 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "CBOR tag requires exactly one child");
    }
    if token.kind == goose_wire_model::SIMPLE && (token.a > 255 || token.a >= 24 && token.a < 32) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, 0, "reserved CBOR simple value");
    }
    return true;
}
fn build(view: SemanticKeyView&, owner: goose_wire_tape::DocumentOwner&,
         ws: goose_wire_workspace::DecodeWorkspace&, root: u32 = 0, deterministic: bool = false) -> bool {
    if view.nodes.len != 0 || view.order.len != 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "semantic view must be empty");
    }
    // Keep token IDs absolute for diagnostics/iteration but reserve metadata
    // for the completed subtree only, not any open ancestor of an event map.
    view.root = root;
    let end = owner.tokens[root].next;
    let count = (end - root) as u64;
    if count > ws.limits.scratch_bytes / 64 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "semantic key metadata exceeds scratch budget");
    }
    if !goose_wire_workspace::reserve_array(ws, count, 64, 0) { return false; }
    let metadata = count * (storage_size(Node {}) + 4);
    if !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata,
        metadata, false, 0) { return false; }
    view.metadata_bytes = metadata;
    view.nodes.resize(count as i64, Node {});
    view.temporary.resize(count as i64, 0);
    var i = end as i64;
    while i > root {
        i--;
        if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
        let token = owner.tokens[i];
        if !validate_scalar(token, ws) { return false; }
        var node = scalar_node(token);
        // The deterministic equivalence relation contains every generic
        // duplicate and also merges all NaNs. Fuse both checks in one sort:
        // normalize before hashing or sorting *any* parent, including the
        // values of maps used as keys. The source bits are never changed.
        if deterministic && node.group == 4 { node.a = 0x8000000000000000; }
        if node.group == 0 {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "not a CBOR wire value");
        }
        if token.kind == goose_wire_model::MAP {
            node.start = view.order.len as u64;
            var child = i + 1;
            var member: u64 = 0;
            var text_keys = true;
            // Text names share strict JSON's keyed decoded-name validator.
            // Structural sorting below still normalizes map-key comparisons.
            while member < token.c {
                if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
                view.temporary[member as i64] = child as u32;
                if owner.tokens[child].kind != goose_wire_model::TEXT { text_keys = false; }
                child = owner.tokens[owner.tokens[child].next as i64].next as i64;
                member++;
            }
            // Bottom-up stable mergesort. ws.indices is the alternate run.
            var mark = goose_wire_workspace::mark(ws);
            if !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes,
                token.c * 4, 0) { return false; }
            let base = ws.indices.len;
            ws.indices.resize(base + token.c as i64, 0);
            if text_keys {
                for index in 0..token.c as i64 {
                    if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
                    ws.indices[base + index] = view.temporary[index];
                }
                if !goose_wire_name_index::check(owner, ws, base, base + token.c as i64, 0) { return false; }
            }
            var width: u64 = 1;
            while width < token.c {
                var start: u64 = 0;
                while start < token.c {
                    let mid = min(start + width, token.c);
                    let end = min(mid + width, token.c);
                    var a = start;
                    var b = mid;
                    var dest = start;
                    while dest < end {
                        if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
                        var take_left = b == end;
                        if a < mid && b < end {
                            let order, valid = compare(view, owner, view.temporary[a as i64], view.temporary[b as i64], ws);
                            if !valid { return false; }
                            take_left = order <= 0;
                        }
                        if a == mid { take_left = false; }
                        ws.indices[base + dest as i64] = if take_left { view.temporary[a as i64] } else { view.temporary[b as i64] };
                        if take_left { a++; } else { b++; }
                        dest++;
                    }
                    start = end;
                }
                for index in 0..token.c as i64 {
                    if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
                    view.temporary[index] = ws.indices[base + index];
                }
                width *= 2;
            }
            member = 0;
            while member < token.c {
                if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
                let key = view.temporary[member as i64];
                if member != 0 && !text_keys {
                    let order, valid = compare(view, owner, view.temporary[member as i64 - 1], key, ws);
                    if !valid { return false; }
                    if order == 0 {
                        if deterministic {
                            goose_wire_workspace::normalization_collision(ws, 0, "normalization-stage collision in deterministic CBOR keys");
                        } else {
                            goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, 0, "semantic duplicate CBOR map key");
                        }
                        ws.error.has_token = true;
                        ws.error.token = key;
                        if ws.error.path.len < 128 {
                            var segment = goose_wire_error::Segment { kind: goose_wire_error::SegmentKind.Key, id: member };
                            goose_wire_error::describe_key(segment, owner.tokens[key as i64]);
                            ws.error.path.push(segment);
                        }
                        return false;
                    }
                }
                if !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata,
                    8, false, 0) { return false; }
                view.metadata_bytes += 8;
                mark.components.normalization_metadata += 8;
                view.order.push(key);
                view.order.push(owner.tokens[key as i64].next);
                member++;
            }
            if !goose_wire_workspace::restore(ws, mark) { return false; }
        }
        node.fingerprint = mix(mix(node.group as u64, node.a), node.b);
        if node.group == 5 || node.group == 6 {
            node.fingerprint = node.group as u64;
            for byte in owner.bytes[(node.a as i64)..((node.a + node.b) as i64)] {
                if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
                node.fingerprint = mix(node.fingerprint, byte as u64);
            }
        } else if node.count != 0 {
            var child = i + 1;
            var n: u64 = 0;
            while n < node.count {
                if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
                let index = if node.group == 11 { view.order[(node.start + n) as i64] as i64 } else { child };
                node.fingerprint = mix(node.fingerprint, view.nodes[index - root].fingerprint);
                child = owner.tokens[index].next as i64;
                n++;
            }
        }
        view.nodes[i - root] = node;
    }
    return true;
}
fn equal(view: SemanticKeyView&, owner: goose_wire_tape::DocumentOwner&, left: u32, right: u32,
         ws: goose_wire_workspace::DecodeWorkspace&) -> bool, bool {
    if !goose_wire_workspace::key_work(ws, 1, 0) { return false, false; }
    if view.nodes[left - view.root].fingerprint != view.nodes[right - view.root].fingerprint { return false, true; }
    let order, ok = compare(view, owner, left, right, ws);
    return order == 0, ok;
}
