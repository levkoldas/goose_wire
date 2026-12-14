namespace goose_wire_msgpack;
import std;
import model;
import error;
import workspace;
import tape;
import unicode;
import binary;

// MessagePack spec.md: marker families and timestamp extension. RFC 8949
// section 5.6.1 supplies this package's structural map-key equality policy.
struct Options { named_structs: bool = true }
struct Timestamp { seconds: i64, nanoseconds: u32 }

fn attach_path(ws: goose_wire_workspace::DecodeWorkspace&) {
    if ws.error.path.len != 0 || ws.path.len != 0 { return; }
    for frame in ws.frames {
        if frame.mark > frame.count && ws.error.path.len < 128 {
            let ordinal = frame.mark - frame.count - 1;
            ws.error.path.push(goose_wire_error::Segment {
                kind: if frame.kind == goose_wire_model::MAP { goose_wire_error::SegmentKind.Key } else { goose_wire_error::SegmentKind.Index },
                id: if frame.kind == goose_wire_model::MAP { ordinal / 2 } else { ordinal } });
        }
    }
}
// Parse frames retain only a completed key's token index (position) and its
// availability bit (state). Enrich the existing ordinal path before scratch or
// the caller's byte arena is reset; no payload reference enters the diagnostic.
fn attach_path(owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) {
    if ws.error.category == goose_wire_error::Category.None || ws.error.has_token || ws.path.len != 0 { return; }
    attach_path(ws);
    var path_index: i64 = 0;
    for &frame in ws.frames {
        if frame.mark <= frame.count { continue; }
        if path_index == ws.error.path.len { break; }
        let ordinal = frame.mark - frame.count - 1;
        let existing .= ws.error.path[path_index];
        if frame.kind == goose_wire_model::MAP && frame.state == 1 &&
           frame.position < owner.tokens.len as u64 &&
           existing.kind == goose_wire_error::SegmentKind.Key && existing.id == ordinal / 2 && existing.excerpt.len == 0 {
            let key .= owner.tokens[frame.position as i64];
            var segment = goose_wire_error::Segment { goose_wire_error::SegmentKind.Key, ordinal / 2 };
            if key.kind == goose_wire_model::TEXT {
                segment.kind = goose_wire_error::SegmentKind.Field;
                goose_wire_error::set_excerpt(segment, owner.bytes[(key.a as i64)..((key.a + key.b) as i64)]);
            } else { goose_wire_error::describe_key(segment, key); }
            ws.error.path[path_index] = segment;
        }
        path_index++;
    }
}
fn fail(ws: goose_wire_workspace::DecodeWorkspace&, category: goose_wire_error::Category,
        offset: u64, detail: const u8[:]) -> bool {
    let fresh = ws.error.category == goose_wire_error::Category.None;
    let result = goose_wire_workspace::fail(ws, category, offset, detail);
    if fresh { attach_path(ws); }
    return result;
}
fn need(input: const u8[:], position: u64, count: u64,
        ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if position > input.len as u64 || count > input.len as u64 - position {
        return fail(ws, goose_wire_error::Category.UnexpectedEnd, input.len as u64, "truncated MessagePack value");
    }
    return goose_wire_workspace::work(ws, count, position);
}
fn read_be(input: const u8[:], position: u64&, count: u32,
           ws: goose_wire_workspace::DecodeWorkspace&) -> u64, bool {
    if !need(input, position, count as u64, ws) { return 0, false; }
    if !goose_wire_workspace::admit_input(ws, count as u64, position) { return 0, false; }
    var value: u64 = 0;
    var n: u32 = 0;
    while n < count {
        value = (value << 8) | input[position as i64] as u64;
        position++;
        n++;
    }
    return value, true;
}
fn payload_be(input: const u8[:]) -> u64 {
    var value: u64 = 0;
    for byte in input { value = (value << 8) | byte as u64; }
    return value;
}
fn timestamp(input: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&,
             offset: u64) -> Timestamp, bool {
    if input.len == 4 { return Timestamp { payload_be(input) as i64, 0 }, true; }
    if input.len == 8 {
        let bits = payload_be(input);
        let nanos = (bits >> 34) as u32;
        if nanos >= 1000000000 {
            fail(ws, goose_wire_error::Category.Range, offset, "timestamp nanoseconds exceed 999999999");
            return Timestamp { 0, 0 }, false;
        }
        return Timestamp { (bits & 0x3FFFFFFFF) as i64, nanos }, true;
    }
    if input.len == 12 {
        let nanos = payload_be(input[..4]) as u32;
        if nanos >= 1000000000 {
            fail(ws, goose_wire_error::Category.Range, offset, "timestamp nanoseconds exceed 999999999");
            return Timestamp { 0, 0 }, false;
        }
        return Timestamp { payload_be(input[4..]) as! i64, nanos }, true;
    }
    fail(ws, goose_wire_error::Category.InvalidLength, offset, "timestamp requires 4, 8, or 12 payload bytes");
    return Timestamp { 0, 0 }, false;
}

// Comparison metadata is cached separately from the immutable source tape.
// Class IDs summarize already-normalized descendants, so compound comparisons
// never recurse and never reinterpret source bits. All scans are work-bounded.
fn integer_kind(kind: u8) -> bool {
    kind >= goose_wire_model::I8 && kind <= goose_wire_model::U128
}
fn signed_kind(kind: u8) -> bool {
    kind >= goose_wire_model::I8 && kind <= goose_wire_model::I128
}
fn valid_integer(token: goose_wire_model::Token, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if token.kind == goose_wire_model::I128 || token.kind == goose_wire_model::U128 {
        return fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "MessagePack 128-bit integers require an explicit adapter");
    }
    if signed_kind(token.kind) {
        let value = token.a as! i64;
        if token.b != (if value < 0 { 0xFFFFFFFFFFFFFFFF } else { 0 as u64 }) ||
           (token.kind == goose_wire_model::I8 && (value < -128 || value > 127)) ||
           (token.kind == goose_wire_model::I16 && (value < -32768 || value > 32767)) ||
           (token.kind == goose_wire_model::I32 && (value < -2147483648 || value > 2147483647)) {
            return fail(ws, goose_wire_error::Category.Range, 0, "signed integer does not fit its model width");
        }
    } else if token.b != 0 ||
              (token.kind == goose_wire_model::U8 && token.a > 255) ||
              (token.kind == goose_wire_model::U16 && token.a > 65535) ||
              (token.kind == goose_wire_model::U32 && token.a > 0xFFFFFFFF) {
        return fail(ws, goose_wire_error::Category.Range, 0, "unsigned integer does not fit its model width");
    }
    return true;
}
fn float_kind(kind: u8) -> bool { kind == goose_wire_model::F32 || kind == goose_wire_model::F64 }
fn float_key(token: goose_wire_model::Token) -> u64, bool {
    if token.kind == goose_wire_model::F32 {
        let bits = token.a as u32;
        let fraction = bits & 0x7FFFFF;
        if (bits & 0x7F800000) == 0x7F800000 && fraction != 0 {
            return (fraction as u64) << 41, true;
        }
        if (bits & 0x7FFFFFFF) == 0 { return 0, false; }
        let value = binary::f32_of_bits(bits);
        return binary::bits_of_f64(value as f64), false;
    }
    let fraction = token.a & 0xFFFFFFFFFFFFF;
    if (token.a & 0x7FF0000000000000) == 0x7FF0000000000000 && fraction != 0 {
        return fraction << 12, true;
    }
    if (token.a & 0x7FFFFFFFFFFFFFFF) == 0 { return 0, false; }
    return token.a, false;
}
fn equivalent(owner: goose_wire_tape::DocumentOwner&, tokens: const goose_wire_model::Token[:], x: u32, y: u32,
              base: i64, seen: i64, ws: goose_wire_workspace::DecodeWorkspace&, output: bool) -> bool {
    let a = tokens[x];
    let b = tokens[y];
    if integer_kind(a.kind) && integer_kind(b.kind) {
        let aneg = signed_kind(a.kind) && a.a >> 63 != 0;
        let bneg = signed_kind(b.kind) && b.a >> 63 != 0;
        return aneg == bneg && a.a == b.a && a.b == b.b;
    }
    if float_kind(a.kind) && float_kind(b.kind) {
        let av, an = float_key(a);
        let bv, bn = float_key(b);
        return an == bn && av == bv;
    }
    if a.kind != b.kind { return false; }
    if output && a.kind == goose_wire_model::EXTENSION && a.flags == 255 && b.flags == 255 {
        let at, av = timestamp(owner.bytes[(a.a as i64)..((a.a + a.b) as i64)], ws, 0);
        if !av { return false; }
        let bt, bv = timestamp(owner.bytes[(b.a as i64)..((b.a + b.b) as i64)], ws, 0);
        return bv && at.seconds == bt.seconds && at.nanoseconds == bt.nanoseconds;
    }
    if a.kind == goose_wire_model::TEXT || a.kind == goose_wire_model::BYTES || a.kind == goose_wire_model::EXTENSION {
        if a.b != b.b || (a.kind == goose_wire_model::EXTENSION && a.flags != b.flags) { return false; }
        for i in 0..a.b as i64 {
            if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
            if owner.bytes[a.a as i64 + i] != owner.bytes[b.a as i64 + i] { return false; }
        }
        return true;
    }
    if goose_wire_model::compound(a.kind) {
        if a.c != b.c { return false; }
        var ai = x + 1;
        var bi = y + 1;
        if !goose_wire_model::associative(a.kind) {
            while ai < a.next {
                if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
                if ws.indices[base + ai as i64] != ws.indices[base + bi as i64] { return false; }
                ai = tokens[ai].next;
                bi = tokens[bi].next;
            }
            return true;
        }
        // The current map's duplicate index also maps each key class to its
        // value class. Compare a candidate in one pass, regardless of order.
        while bi < b.next {
            if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
            let bv = tokens[bi].next;
            let key_class = ws.indices[base + bi];
            if ws.indices[seen + key_class] != ws.indices[base + bv] + 1 { return false; }
            bi = tokens[bv].next;
        }
        return true;
    }
    return a.a == b.a && a.b == b.b && a.c == b.c && a.flags == b.flags;
}
fn mix(hash: u32, value: u64) -> u32 {
    let rotated = (hash << 7) | (hash >> 25);
    // Retain the low bits too: a final width/sign limb of zero must not
    // route all small integer keys into one bucket for power-of-two maps.
    return hash ^ rotated ^ (value & 0xFFFFFFFF) as u32 ^ (value >> 32) as u32;
}
fn fingerprint(owner: goose_wire_tape::DocumentOwner&, tokens: const goose_wire_model::Token[:], index: u32,
               base: i64, ws: goose_wire_workspace::DecodeWorkspace&, output: bool) -> u32, bool {
    let token = tokens[index];
    if integer_kind(token.kind) {
        if !valid_integer(token, ws) { return 0, false; }
        let negative = signed_kind(token.kind) && token.a >> 63 != 0;
        return mix(mix(if negative { 97 } else { 53 }, token.a), token.b), true;
    }
    if float_kind(token.kind) {
        if token.kind == goose_wire_model::F32 && token.a > 0xFFFFFFFF {
            fail(ws, goose_wire_error::Category.Range, 0, "float32 bits exceed 32 bits");
            return 0, false;
        }
        let bits, nan = float_key(token);
        return mix(if nan { 211 } else { 199 }, bits), true;
    }
    if output && token.kind == goose_wire_model::EXTENSION && token.flags == 255 {
        let time, valid = timestamp(owner.bytes[(token.a as i64)..((token.a + token.b) as i64)], ws, 0);
        if !valid { return 0, false; }
        return mix(mix(255, time.seconds as! u64), time.nanoseconds as u64), true;
    }
    var hash = token.kind as u32;
    if goose_wire_model::compound(token.kind) {
        var child = index + 1;
        while child < token.next {
            if !goose_wire_workspace::key_work(ws, 1, 0) { return 0, false; }
            let key = ws.indices[base + child as i64];
            if goose_wire_model::associative(token.kind) {
                let value = tokens[child].next;
                hash ^= mix(key, ws.indices[base + value as i64] as u64);
                child = tokens[value].next;
            } else {
                hash = mix(hash, key as u64);
                child = tokens[child].next;
            }
        }
        return mix(hash, token.c), true;
    }
    if token.kind == goose_wire_model::TEXT || token.kind == goose_wire_model::BYTES || token.kind == goose_wire_model::EXTENSION {
        for byte in owner.bytes[(token.a as i64)..((token.a + token.b) as i64)] {
            if !goose_wire_workspace::key_work(ws, 1, 0) { return 0, false; }
            hash = mix(hash, byte as u64);
        }
        return mix(mix(hash, token.b), if token.kind == goose_wire_model::EXTENSION { token.flags as u64 } else { 0 }), true;
    }
    return mix(mix(mix(mix(hash, token.a), token.b), token.c), token.flags as u64), true;
}
// Input checks one wire subtree. A projected output map instead supplies a
// forest of keys only, with an index back to the original model diagnostics.
fn classify(owner: goose_wire_tape::DocumentOwner&, tokens: const goose_wire_model::Token[:],
            ws: goose_wire_workspace::DecodeWorkspace&, output: bool, root: u32, end: i64, sources: i64) -> bool {
    let count = end - root as i64;
    if !goose_wire_workspace::reserve_array(ws, count as u64, 16, 0) { return false; }
    if !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata,
        count as u64 * 4, false, 0) ||
       !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes,
        count as u64 * 12, false, 0) { return false; }
    let storage = ws.indices.len;
    let base = storage - root as i64;
    let links = storage + count - root as i64;
    let buckets = storage + count * 2;
    let seen = storage + count * 3 - root as i64;
    ws.indices.resize(storage + count * 4, 0);
    var i = end;
    while i > root as i64 {
        i--;
        if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
        let token = tokens[i];
        if goose_wire_model::associative(token.kind) {
            var key = i as u32 + 1;
            while key < token.next {
                if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
                let value = tokens[key].next;
                let key_class = ws.indices[base + key];
                if ws.indices[seen + key_class] != 0 {
                    var offset: u64 = 0;
                    if !output && key as u64 < owner.spans.len as u64 {
                        offset = owner.spans[key].start;
                    }
                    ws.error.has_token = true;
                    ws.error.token = if sources < 0 { key } else { ws.indices[sources + (key - root)] };
                    if output { return goose_wire_workspace::normalization_collision(ws, offset, "semantically duplicate MessagePack map key"); }
                    return fail(ws, goose_wire_error::Category.DuplicateField, offset, "semantically duplicate MessagePack map key");
                }
                ws.indices[seen + key_class] = ws.indices[base + value] + 1;
                key = tokens[value].next;
            }
        }
        let hash, hashed = fingerprint(owner, tokens, i as u32, base, ws, output);
        if !hashed { return false; }
        let bucket = buckets + (hash as u64 % count as u64) as i64;
        var class_id = i as u32;
        var candidate = ws.indices[bucket];
        while candidate != 0 {
            let j = candidate - 1;
            if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
            if equivalent(owner, tokens, i as u32, j, base, seen, ws, output) {
                class_id = ws.indices[base + j as i64];
                break;
            }
            if ws.state == goose_wire_model::State.Failed || ws.state == goose_wire_model::State.Cancelled { return false; }
            candidate = ws.indices[links + j as i64];
        }
        ws.indices[base + i] = class_id;
        if candidate == 0 {
            ws.indices[links + i] = ws.indices[bucket];
            ws.indices[bucket] = i as u32 + 1;
        }
        if goose_wire_model::associative(token.kind) {
            var key = i as u32 + 1;
            while key < token.next {
                if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
                ws.indices[seen + ws.indices[base + key]] = 0;
                key = tokens[tokens[key].next].next;
            }
        }
    }
    if sources >= 0 {
        var key = root;
        while key < end {
            if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
            let slot = seen + ws.indices[base + key];
            if ws.indices[slot] != 0 {
                ws.error.has_token = true;
                ws.error.token = ws.indices[sources + (key - root)];
                return goose_wire_workspace::normalization_collision(ws, 0, "semantically duplicate MessagePack map key");
            }
            ws.indices[slot] = 1;
            key = tokens[key].next;
        }
    }
    return true;
}
fn semantic_keys(owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
                 output: bool, root: u32, named: bool = true) -> bool {
    let saved = goose_wire_workspace::mark(ws);
    let ok = if output {
        output_keys(goose_wire_tape::ValueRef { owner, owner.epoch, root }, ws, named)
    } else { classify(owner, owner.tokens, ws, false, root, owner.tokens[root].next, -1) };
    return goose_wire_workspace::restore(ws, saved) && ok;
}

fn wire_container(kind: u8, named: bool) -> u8 {
    if kind == goose_wire_model::MAP || named && (kind == goose_wire_model::STRUCT || kind == goose_wire_model::VARIANT_STRUCT) {
        return goose_wire_model::MAP;
    }
    return goose_wire_model::SEQUENCE;
}
// Borrow text, byte and extension spans from the source. A single scalar
// Text and a Char share one internal comparison form, without a UTF-8 spool.
fn key_token(owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
             source: u32, value: goose_wire_model::Token) -> bool {
    if !goose_wire_workspace::key_work(ws, 1, 0) ||
       !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata, 4, 0) { return false; }
    var token = value;
    if token.kind == goose_wire_model::TEXT && token.b <= 4 {
        let bytes = owner.bytes[(token.a as i64)..((token.a + token.b) as i64)];
        let scalar, end, valid = goose_wire_unicode::scan_scalar(bytes, 0);
        if valid && end == bytes.len { token = goose_wire_model::Token { kind: goose_wire_model::CHAR, a: scalar }; }
    }
    if !goose_wire_workspace::push_token(ws, token, 0) { return false; }
    ws.indices.push(source);
    ws.tokens[ws.tokens.len - 1].next = ws.tokens.len as u32;
    return true;
}
fn key_container(owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, source: u32,
                 kind: u8, count: u64, positional: bool) -> bool {
    if !key_token(owner, ws, source, goose_wire_model::Token { kind: kind, c: count }) { return false; }
    return goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame {
        state: if positional { 1 } else { 0 }, token: (ws.tokens.len - 1) as u32,
        mark: owner.tokens[source].next, position: source + 1
    }, 0);
}
fn project_key(owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, key: u32, named: bool) -> bool {
    let depth = ws.frames.len;
    let end = owner.tokens[key].next;
    var index = key;
    loop {
        while ws.frames.len > depth && ws.frames[ws.frames.len - 1].mark == index {
            let frame = ws.frames.pop();
            ws.accounting.scratch_bytes -= 30;
            ws.tokens[frame.token].next = ws.tokens.len as u32;
        }
        if index == end { return true; }
        if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
        if ws.frames.len > depth && ws.frames[ws.frames.len - 1].state == 1 {
            // Positional fields are emitted in declaration order without names.
            let top = ws.frames.len - 1;
            if index == ws.frames[top].position {
                index = owner.tokens[index].next;
                ws.frames[top].position = owner.tokens[index].next;
            }
        }
        let source = index;
        var token = owner.tokens[index];
        index++;
        let kind = token.kind;
        if kind == goose_wire_model::SOME || kind == goose_wire_model::NEWTYPE { continue; }
        if kind >= goose_wire_model::VARIANT_UNIT && kind <= goose_wire_model::VARIANT_STRUCT {
            let name, found = goose_wire_tape::annotation(goose_wire_tape::ValueRef { owner, owner.epoch, source }, ws);
            if !found { return fail(ws, goose_wire_error::Category.APIState, 0, "variant name metadata is required"); }
            if kind != goose_wire_model::VARIANT_UNIT && !key_container(owner, ws, source, goose_wire_model::MAP, 1, false) { return false; }
            if !key_token(owner, ws, source, goose_wire_model::Token {
                kind: goose_wire_model::TEXT, a: name.variant_offset, b: name.variant_length }) { return false; }
            if kind == goose_wire_model::VARIANT_UNIT || kind == goose_wire_model::VARIANT_NEWTYPE { continue; }
        }
        if goose_wire_model::compound(kind) {
            if kind == goose_wire_model::TAG { return fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "CBOR tags have no MessagePack mapping"); }
            let wire = wire_container(kind, named);
            if !key_container(owner, ws, source, wire, token.c, wire == goose_wire_model::SEQUENCE && goose_wire_model::associative(kind)) { return false; }
            continue;
        }
        if kind == goose_wire_model::UNIT_STRUCT { token = goose_wire_model::Token { kind: goose_wire_model::SEQUENCE }; }
        else if kind == goose_wire_model::NONE || kind == goose_wire_model::UNIT || kind == goose_wire_model::NULL {
            token = goose_wire_model::Token { kind: goose_wire_model::NULL };
        } else if kind == goose_wire_model::BOOL || kind == goose_wire_model::CHAR {
            token = goose_wire_model::Token { kind: kind, a: token.a };
        }
        if !key_token(owner, ws, source, token) { return false; }
    }
}
fn check_model_map(owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, index: u32, named: bool) -> bool {
    let saved = goose_wire_workspace::mark(ws);
    let end = owner.tokens[index].next;
    var key = index + 1;
    while key < end {
        if !project_key(owner, ws, key, named) { return false; }
        key = owner.tokens[owner.tokens[key].next].next;
    }
    let ok = classify(owner, ws.tokens, ws, true, saved.tokens as u32, ws.tokens.len, saved.indices);
    return goose_wire_workspace::restore(ws, saved) && ok;
}
// Only a multi-entry map needs a sibling comparison. Skip the key subtrees
// already classified above, but visit any further maps inside their values.
fn output_keys(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&, named: bool) -> bool {
    let saved = goose_wire_workspace::mark(ws);
    let end = value.owner.tokens[value.index].next;
    var index = value.index;
    while index < end {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        while ws.frames.len > saved.frames && ws.frames[ws.frames.len - 1].mark == index {
            ws.frames.pop();
            ws.accounting.scratch_bytes -= 30;
        }
        if ws.frames.len > saved.frames {
            let top = ws.frames.len - 1;
            if ws.frames[top].position == index {
                index = value.owner.tokens[index].next;
                ws.frames[top].position = value.owner.tokens[index].next;
            }
        }
        let token = value.owner.tokens[index];
        if token.c > 1 && wire_container(token.kind, named) == goose_wire_model::MAP {
            if !goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame { mark: token.next, position: index + 1 }, 0) ||
               !check_model_map(value.owner, ws, index, named) { return false; }
        }
        index++;
    }
    return true;
}

fn parse_value(input: const u8[:], position: u64&, owner: goose_wire_tape::DocumentOwner&,
               ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let offset = position;
    if owner.tokens.len as u64 >= 0xFFFFFFFF {
        return fail(ws, goose_wire_error::Category.LimitExceeded, offset, "MessagePack token index exceeds u32");
    }
    let marker_value, ok = read_be(input, position, 1, ws);
    if !ok { return false; }
    let marker = marker_value as u8;
    var token = goose_wire_model::Token { kind: goose_wire_model::NULL, next: owner.tokens.len as u32 + 1 };
    var length: u64 = 0;
    var payload = false;
    var container = false;
    if marker <= 0x7F { token.kind = goose_wire_model::U8; token.a = marker as u64; }
    else if marker >= 0xE0 {
        token.kind = goose_wire_model::I8;
        token.a = (marker as u64) | 0xFFFFFFFFFFFFFF00;
    } else if marker >= 0x80 && marker <= 0x9F {
        token.kind = if marker < 0x90 { goose_wire_model::MAP } else { goose_wire_model::SEQUENCE };
        length = (marker & 15) as u64;
        container = true;
    } else if marker >= 0xA0 && marker <= 0xBF {
        token.kind = goose_wire_model::TEXT; length = (marker & 31) as u64; payload = true;
    } else if marker == 0xC1 {
        return fail(ws, goose_wire_error::Category.Syntax, offset, "reserved MessagePack marker C1");
    } else if marker == 0xC2 || marker == 0xC3 {
        token.kind = goose_wire_model::BOOL; token.a = (marker - 0xC2) as u64;
    } else if marker == 0xCA || marker == 0xCB {
        token.kind = if marker == 0xCA { goose_wire_model::F32 } else { goose_wire_model::F64 };
        let bits, valid = read_be(input, position, if marker == 0xCA { 4 } else { 8 }, ws);
        if !valid { return false; }
        token.a = bits;
    } else if marker >= 0xCC && marker <= 0xD3 {
        let signed = marker >= 0xD0;
        let size: u32 = 1 << ((marker - (if signed { 0xD0 } else { 0xCC })) as u32);
        let bits, valid = read_be(input, position, size, ws);
        if !valid { return false; }
        token.kind = if signed { (goose_wire_model::I8 as u32 + (marker - 0xD0) as u32) as u8 }
                     else { (goose_wire_model::U8 as u32 + (marker - 0xCC) as u32) as u8 };
        token.a = bits;
        if signed && size < 8 && (bits >> (size * 8 - 1)) != 0 { token.a |= 0xFFFFFFFFFFFFFFFF << (size * 8); }
    } else if marker != 0xC0 {
        var width: u32 = 0;
        if marker >= 0xC4 && marker <= 0xC6 {
            token.kind = goose_wire_model::BYTES; width = 1 << ((marker - 0xC4) as u32); payload = true;
        } else if marker >= 0xC7 && marker <= 0xC9 {
            token.kind = goose_wire_model::EXTENSION; width = 1 << ((marker - 0xC7) as u32); payload = true;
        } else if marker >= 0xD4 && marker <= 0xD8 {
            token.kind = goose_wire_model::EXTENSION; length = 1 << ((marker - 0xD4) as u32); payload = true;
        } else if marker >= 0xD9 && marker <= 0xDB {
            token.kind = goose_wire_model::TEXT; width = 1 << ((marker - 0xD9) as u32); payload = true;
        } else if marker >= 0xDC && marker <= 0xDF {
            token.kind = if marker < 0xDE { goose_wire_model::SEQUENCE } else { goose_wire_model::MAP };
            width = if marker == 0xDC || marker == 0xDE { 2 } else { 4 };
            container = true;
        }
        if width != 0 {
            let size, valid = read_be(input, position, width, ws);
            if !valid { return false; }
            length = size;
        }
    }
    if signed_kind(token.kind) && token.a >> 63 != 0 { token.b = 0xFFFFFFFFFFFFFFFF; }
    if payload {
        if length > ws.limits.string_bytes { return fail(ws, goose_wire_error::Category.LimitExceeded, offset, "payload byte limit exceeded"); }
        if token.kind == goose_wire_model::EXTENSION {
            let code, valid = read_be(input, position, 1, ws);
            if !valid { return false; }
            token.flags = code as u8;
            if token.flags == 255 && length != 4 && length != 8 && length != 12 {
                return fail(ws, goose_wire_error::Category.InvalidLength, offset, "timestamp requires 4, 8, or 12 payload bytes");
            }
        }
        if !need(input, position, length, ws) { return false; }
        if !goose_wire_workspace::admit_input(ws, length, position) { return false; }
        let start = position;
        position += length;
        let bytes = input[(start as i64)..(position as i64)];
        if token.kind == goose_wire_model::TEXT && !goose_wire_unicode::validate_text(bytes, ws, start) { return false; }
        if token.kind == goose_wire_model::EXTENSION && token.flags == 255 {
            let value, valid = timestamp(bytes, ws, start);
            if !valid { return false; }
        }
        token.a = owner.bytes.len as u64;
        token.b = length;
        if !goose_wire_tape::append_bytes(owner, ws, bytes, start, token.kind == goose_wire_model::TEXT) { return false; }
    }
    if container {
        let limit = if token.kind == goose_wire_model::MAP { ws.limits.members } else { ws.limits.elements };
        if length > limit { return fail(ws, goose_wire_error::Category.LimitExceeded, offset, "container count limit exceeded"); }
        // Admit no storage until a nonempty container's first child is present.
        // Check availability only: reading that child accounts for its work.
        if length != 0 && position == input.len as u64 {
            return fail(ws, goose_wire_error::Category.UnexpectedEnd, position, "truncated MessagePack value");
        }
        // Parse each present child before diagnosing a missing later child.
        // A minimum-size preflight would mask earlier syntax or limit failures.
        let children = length * (if token.kind == goose_wire_model::MAP { 2 } else { 1 });
        token.c = length;
        if !goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame {
                kind: token.kind, token: owner.tokens.len as u32, count: children, mark: children }, offset) { return false; }
    }
    return goose_wire_tape::append_span(owner, ws, token, offset, position);
}
fn parse_active(input: const u8[:], position: u64&, owner: goose_wire_tape::DocumentOwner&,
               ws: goose_wire_workspace::DecodeWorkspace&, exact: bool, options: Options) -> bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.MessagePack, ws.limits, if options.named_structs { 1 } else { 2 }) { return false; }
    if position > input.len as u64 { return fail(ws, goose_wire_error::Category.APIState, position, "cursor escapes input"); }
    if exact && input.len as u64 - position > ws.limits.input_bytes {
        return fail(ws, goose_wire_error::Category.LimitExceeded, position, "MessagePack input byte budget exceeded");
    }
    if !goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Wire, if options.named_structs { 1 } else { 2 }) { return false; }
    let saved = goose_wire_workspace::mark(ws);
    if !parse_value(input, position, owner, ws) { return false; }
    while ws.frames.len > saved.frames {
        let top = ws.frames.len - 1;
        if ws.frames[top].kind == goose_wire_model::MAP && ws.frames[top].count % 2 != 0 {
            ws.frames[top].state = 1;
        }
        if ws.frames[top].count == 0 {
            owner.tokens[ws.frames[top].token].next = owner.tokens.len as u32;
            if !goose_wire_tape::close_span(owner, ws, ws.frames[top].token, position) { return false; }
            ws.frames.resize(top, goose_wire_workspace::Frame {});
            ws.accounting.scratch_bytes -= 30;
        } else {
            if ws.frames[top].kind == goose_wire_model::MAP && ws.frames[top].count % 2 == 0 {
                ws.frames[top].position = owner.tokens.len as u64;
                ws.frames[top].state = 0;
            }
            ws.frames[top].count--;
            if !parse_value(input, position, owner, ws) { return false; }
        }
    }
    if exact && position != input.len as u64 { return fail(ws, goose_wire_error::Category.Syntax, position, "trailing MessagePack input"); }
    if !semantic_keys(owner, ws, false, 0) { return false; }
    owner.source_length = position;
    if !goose_wire_workspace::restore(ws, saved) || !goose_wire_tape::finalize(owner, ws) { return false; }
    owner.validation_flags = 7; // syntax, scalar UTF-8, semantic duplicate keys
    ws.state = goose_wire_model::State.Complete;
    return true;
}
// Error paths must own their frame excerpts before scratch is restored. Partial
// caller-owned document reservations remain live until its explicit reset.
fn parse_inner(input: const u8[:], position: u64&, owner: goose_wire_tape::DocumentOwner&,
               ws: goose_wire_workspace::DecodeWorkspace&, exact: bool, options: Options) -> bool {
    let saved = goose_wire_workspace::mark(ws);
    let ok = parse_active(input, position, owner, ws, exact, options);
    if !ok {
        attach_path(owner, ws);
        if !goose_wire_workspace::restore(ws, saved) { return false; }
    }
    return ok;
}
fn parse_document(input: const u8[:], owner: goose_wire_tape::DocumentOwner&,
                  ws: goose_wire_workspace::DecodeWorkspace&, options: Options) -> bool {
    var position: u64 = 0;
    return parse_inner(input, position, owner, ws, true, options);
}
fn parse_next(input: const u8[:], cursor: u64&, owner: goose_wire_tape::DocumentOwner&,
              ws: goose_wire_workspace::DecodeWorkspace&, options: Options) -> bool {
    var position = cursor;
    if !parse_inner(input, position, owner, ws, false, options) { return false; }
    cursor = position;
    return true;
}

fn emit<A>(out: A&, value: u64, count: u32,
        ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if count > 8 { return fail(ws, goose_wire_error::Category.APIState, 0, "fixed integer byte width exceeds u64"); }
    if !goose_wire_workspace::admit_native_bytes(ws, out.len as u64, count as u64, 0) { return false; }
    if ws.output_is_scratch {
        if !goose_wire_workspace::work(ws, count as u64, 0) ||
           !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.ByteSpool, count as u64, 0) { return false; }
    } else {
        if !goose_wire_model::within(ws.accounting.output_bytes, count as u64, ws.limits.output_bytes) {
            return fail(ws, goose_wire_error::Category.LimitExceeded, 0, "MessagePack output byte limit exceeded");
        }
        if !goose_wire_workspace::work(ws, count as u64, 0) { return false; }
        ws.accounting.output_bytes += count as u64;
    }
    var remaining = count;
    while remaining != 0 { remaining--; out.push(((value >> (remaining * 8)) & 255) as u8); }
    return true;
}
fn emit_bytes<A>(out: A&, bytes: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::admit_native_bytes(ws, out.len as u64, bytes.len as u64, 0) { return false; }
    if !ws.output_is_scratch && !goose_wire_workspace::admit_extent(ws, ws.accounting.output_bytes,
        bytes.len as u64, ws.limits.output_bytes, 0, "MessagePack output byte limit exceeded") { return false; }
    if !goose_wire_workspace::work(ws, bytes.len as u64, 0) { return false; }
    if ws.output_is_scratch && !goose_wire_workspace::reserve(ws, bytes.len as u64, 0) { return false; }
    var at: i64 = 0;
    var copied = true;
    while at < bytes.len {
        let end = at + min(256, bytes.len - at);
        let count = (end - at) as u64;
        if ws.output_is_scratch && !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.ByteSpool,
            count, false, 0) { copied = false; break; }
        out.append(bytes[at..end]);
        if !ws.output_is_scratch { ws.accounting.output_bytes += count; }
        at = end;
        if !goose_wire_workspace::cancellation_probe(ws, count, 0) { copied = false; break; }
    }
    if !copied {
        if ws.output_is_scratch { goose_wire_workspace::release_scratch(ws, (bytes.len - at) as u64, 0); }
        return false;
    }
    return true;
}
fn write_unsigned<A>(out: A&, value: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if value <= 127 { return emit(out, value, 1, ws); }
    let width: u32 = if value <= 255 { 1 } else if value <= 65535 { 2 } else if value <= 0xFFFFFFFF { 4 } else { 8 };
    let marker: u64 = if width == 1 { 0xCC } else if width == 2 { 0xCD } else if width == 4 { 0xCE } else { 0xCF };
    return emit(out, marker, 1, ws) && emit(out, value, width, ws);
}
fn write_signed<A>(out: A&, value: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if value >= 0 { return write_unsigned(out, value as u64, ws); }
    if value >= -32 { return emit(out, (value as! u64) & 255, 1, ws); }
    let width: u32 = if value >= -128 { 1 } else if value >= -32768 { 2 } else if value >= -2147483648 { 4 } else { 8 };
    let marker: u64 = if width == 1 { 0xD0 } else if width == 2 { 0xD1 } else if width == 4 { 0xD2 } else { 0xD3 };
    return emit(out, marker, 1, ws) && emit(out, value as! u64, width, ws);
}
fn header<A>(out: A&, kind: u8, count: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if count > 0xFFFFFFFF { return fail(ws, goose_wire_error::Category.InvalidLength, 0, "MessagePack length exceeds u32"); }
    if kind == goose_wire_model::SEQUENCE || kind == goose_wire_model::MAP {
        let map = kind == goose_wire_model::MAP;
        if count > (if map { ws.limits.members } else { ws.limits.elements }) {
            return fail(ws, goose_wire_error::Category.LimitExceeded, 0, "container count limit exceeded");
        }
        if count <= 15 { return emit(out, (if map { 0x80 } else { 0x90 }) | count, 1, ws); }
        return emit(out, if count <= 65535 { if map { 0xDE } else { 0xDC } } else { if map { 0xDF } else { 0xDD } }, 1, ws) &&
               emit(out, count, if count <= 65535 { 2 } else { 4 }, ws);
    }
    if count > ws.limits.string_bytes { return fail(ws, goose_wire_error::Category.LimitExceeded, 0, "payload byte limit exceeded"); }
    if kind == goose_wire_model::TEXT && count <= 31 { return emit(out, 0xA0 | count, 1, ws); }
    if kind == goose_wire_model::EXTENSION && (count == 1 || count == 2 || count == 4 || count == 8 || count == 16) {
        return emit(out, if count == 1 { 0xD4 } else if count == 2 { 0xD5 } else if count == 4 { 0xD6 } else if count == 8 { 0xD7 } else { 0xD8 }, 1, ws);
    }
    let width: u32 = if count <= 255 { 1 } else if count <= 65535 { 2 } else { 4 };
    let base: u64 = if kind == goose_wire_model::TEXT { 0xD9 } else if kind == goose_wire_model::BYTES { 0xC4 } else { 0xC7 };
    return emit(out, base + (if width == 1 { 0 } else if width == 2 { 1 } else { 2 }), 1, ws) && emit(out, count, width, ws);
}
fn extension_code(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> i8, bool {
    let token, valid = goose_wire_tape::read(value, ws);
    if !valid { return 0, false; }
    if token.kind != goose_wire_model::EXTENSION {
        fail(ws, goose_wire_error::Category.TypeMismatch, 0, "expected MessagePack extension");
        return 0, false;
    }
    return token.flags as! i8, true;
}
fn read_timestamp(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> Timestamp, bool {
    let code, valid = extension_code(value, ws);
    if !valid { return Timestamp { 0, 0 }, false; }
    if code != -1 {
        fail(ws, goose_wire_error::Category.TypeMismatch, 0, "expected timestamp extension code -1");
        return Timestamp { 0, 0 }, false;
    }
    let bytes, present = goose_wire_tape::bytes(value, ws);
    if !present { return Timestamp { 0, 0 }, false; }
    return timestamp(bytes, ws, 0);
}
fn write_timestamp<A>(out: A&, value: Timestamp, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if value.nanoseconds >= 1000000000 { return fail(ws, goose_wire_error::Category.Range, 0, "timestamp nanoseconds exceed 999999999"); }
    let length: u64 = if value.seconds >= 0 && value.seconds <= 0xFFFFFFFF && value.nanoseconds == 0 { 4 }
                     else if value.seconds >= 0 && value.seconds <= 0x3FFFFFFFF { 8 } else { 12 };
    if length > ws.limits.string_bytes { return fail(ws, goose_wire_error::Category.LimitExceeded, 0, "timestamp payload byte limit exceeded"); }
    if value.seconds >= 0 && value.seconds <= 0xFFFFFFFF && value.nanoseconds == 0 {
        return emit(out, 0xD6FF, 2, ws) && emit(out, value.seconds as u64, 4, ws);
    }
    if value.seconds >= 0 && value.seconds <= 0x3FFFFFFFF {
        return emit(out, 0xD7FF, 2, ws) && emit(out, ((value.nanoseconds as u64) << 34) | value.seconds as u64, 8, ws);
    }
    return emit(out, 0xC70CFF, 3, ws) && emit(out, value.nanoseconds as u64, 4, ws) && emit(out, value.seconds as! u64, 8, ws);
}
fn write_inner<A>(value: goose_wire_tape::ValueRef, out: A&, ws: goose_wire_workspace::DecodeWorkspace&, options: Options) -> bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.MessagePack, ws.limits, if options.named_structs { 1 } else { 2 }) { return false; }
    if !goose_wire_tape::valid(value) { return fail(ws, goose_wire_error::Category.APIState, 0, "stale or unpublished MessagePack source"); }
    let saved = goose_wire_workspace::mark(ws);
    if !semantic_keys(value.owner, ws, true, value.index, options.named_structs) { return false; }
    var index = value.index;
    let end = value.owner.tokens[index].next;
    while index < end {
        while ws.frames.len > saved.frames && ws.frames[ws.frames.len - 1].token == index {
            ws.frames.resize(ws.frames.len - 1, goose_wire_workspace::Frame {});
            ws.accounting.scratch_bytes -= 30;
        }
        if ws.frames.len > saved.frames {
            let top = ws.frames.len - 1;
            if ws.frames[top].state == 1 && ws.frames[top].count % 2 == 0 {
                let key = value.owner.tokens[index];
                if key.kind != goose_wire_model::TEXT { return fail(ws, goose_wire_error::Category.TypeMismatch, 0, "struct field name must be Text"); }
                ws.frames[top].count++;
                index = key.next;
                continue;
            }
            ws.frames[top].count++;
        }
        let token = value.owner.tokens[index];
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        ws.error.has_token = true;
        ws.error.token = index;
        if token.kind == goose_wire_model::I128 || token.kind == goose_wire_model::U128 {
            return fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "MessagePack 128-bit integers require an explicit adapter");
        } else if integer_kind(token.kind) {
            if signed_kind(token.kind) {
                if !write_signed(out, token.a as! i64, ws) { return false; }
            } else if !write_unsigned(out, token.a, ws) { return false; }
        } else if token.kind == goose_wire_model::UNIT_STRUCT {
            if !emit(out, 0x90, 1, ws) { return false; }
        } else if token.kind == goose_wire_model::NULL || token.kind == goose_wire_model::NONE || token.kind == goose_wire_model::UNIT {
            if !emit(out, 0xC0, 1, ws) { return false; }
        } else if token.kind == goose_wire_model::BOOL {
            if token.a > 1 { return fail(ws, goose_wire_error::Category.Range, 0, "boolean payload exceeds one"); }
            if !emit(out, 0xC2 + token.a, 1, ws) { return false; }
        } else if float_kind(token.kind) {
            if !emit(out, if token.kind == goose_wire_model::F32 { 0xCA } else { 0xCB }, 1, ws) ||
               !emit(out, token.a, if token.kind == goose_wire_model::F32 { 4 } else { 8 }, ws) { return false; }
        } else if token.kind == goose_wire_model::CHAR {
            if token.a > 0x10FFFF || !goose_wire_model::is_scalar(token.a as u32) { return fail(ws, goose_wire_error::Category.InvalidText, 0, "invalid Char scalar"); }
            var bytes: u8[..4] = [];
            if !goose_wire_unicode::append_scalar(bytes, token.a as u32) { return fail(ws, goose_wire_error::Category.InvalidText, 0, "invalid Char scalar"); }
            if !header(out, goose_wire_model::TEXT, bytes.len as u64, ws) || !emit_bytes(out, bytes, ws) { return false; }
        } else if token.kind == goose_wire_model::TEXT || token.kind == goose_wire_model::BYTES || token.kind == goose_wire_model::EXTENSION {
            let bytes = value.owner.bytes[(token.a as i64)..((token.a + token.b) as i64)];
            if token.kind == goose_wire_model::TEXT {
                if !goose_wire_unicode::validate_text(bytes, ws) { return false; }
            }
            if token.kind == goose_wire_model::EXTENSION && token.flags == 255 {
                let time, valid = timestamp(bytes, ws, 0);
                if !valid || !write_timestamp(out, time, ws) { return false; }
            } else {
                if !header(out, token.kind, token.b, ws) { return false; }
                if token.kind == goose_wire_model::EXTENSION && !emit(out, token.flags as u64, 1, ws) { return false; }
                if !emit_bytes(out, bytes, ws) { return false; }
            }
        } else if token.kind >= goose_wire_model::VARIANT_UNIT && token.kind <= goose_wire_model::VARIANT_STRUCT {
            let metadata, found = goose_wire_tape::annotation(goose_wire_tape::ValueRef { value.owner, value.epoch, index }, ws);
            if !found { return fail(ws, goose_wire_error::Category.APIState, 0, "variant name metadata is required"); }
            let name = value.owner.bytes[(metadata.variant_offset as i64)..((metadata.variant_offset + metadata.variant_length) as i64)];
            if !goose_wire_unicode::validate_text(name, ws) { return false; }
            if token.kind != goose_wire_model::VARIANT_UNIT && !header(out, goose_wire_model::MAP, 1, ws) { return false; }
            if !header(out, goose_wire_model::TEXT, name.len as u64, ws) || !emit_bytes(out, name, ws) { return false; }
            if token.kind == goose_wire_model::VARIANT_NEWTYPE && token.c != 1 {
                return fail(ws, goose_wire_error::Category.InvalidLength, 0, "newtype variant requires one child");
            }
            if token.kind == goose_wire_model::VARIANT_NEWTYPE {
                if !goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame { token: token.next }, 0) { return false; }
            }
            if token.kind == goose_wire_model::VARIANT_TUPLE || token.kind == goose_wire_model::VARIANT_STRUCT {
                let positional = token.kind == goose_wire_model::VARIANT_STRUCT && !options.named_structs;
                if token.kind == goose_wire_model::VARIANT_STRUCT {
                    var key = index + 1;
                    while key < token.next {
                        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
                        if value.owner.tokens[key].kind != goose_wire_model::TEXT { return fail(ws, goose_wire_error::Category.TypeMismatch, 0, "variant field name must be Text"); }
                        key = value.owner.tokens[value.owner.tokens[key].next].next;
                    }
                }
                if !header(out, wire_container(token.kind, options.named_structs), token.c, ws) { return false; }
                if !goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame { token: token.next, state: if positional { 1 } else { 0 } }, 0) { return false; }
            }
        } else if token.kind == goose_wire_model::SOME || token.kind == goose_wire_model::NEWTYPE {
            if token.c != 1 { return fail(ws, goose_wire_error::Category.InvalidLength, 0, "transparent wrapper requires one child"); }
            if !goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame { token: token.next }, 0) { return false; }
        } else if token.kind == goose_wire_model::SEQUENCE || token.kind == goose_wire_model::TUPLE || token.kind == goose_wire_model::TUPLE_STRUCT || token.kind == goose_wire_model::MAP || token.kind == goose_wire_model::STRUCT {
            let positional = token.kind == goose_wire_model::STRUCT && !options.named_structs;
            let kind = wire_container(token.kind, options.named_structs);
            if !header(out, kind, token.c, ws) { return false; }
            if token.kind == goose_wire_model::STRUCT && options.named_structs {
                var key = index + 1;
                while key < token.next {
                    if !goose_wire_workspace::work(ws, 1, 0) { return false; }
                    if value.owner.tokens[key].kind != goose_wire_model::TEXT { return fail(ws, goose_wire_error::Category.TypeMismatch, 0, "struct field name must be Text"); }
                    key = value.owner.tokens[value.owner.tokens[key].next].next;
                }
            }
            if !goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame { token: token.next, state: if positional { 1 } else { 0 } }, 0) { return false; }
        } else {
            return fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "model kind requires an explicit MessagePack representation adapter");
        }
        index++;
    }
    if !goose_wire_workspace::restore(ws, saved) { return false; }
    ws.error.has_token = false;
    ws.state = goose_wire_model::State.Complete;
    return true;
}
// Append is transactional for destination length; accounting never rewinds work.
fn write_document(value: goose_wire_tape::ValueRef, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, options: Options) -> bool {
    let saved = goose_wire_workspace::mark(ws);
    let start = out.len;
    let ok = write_inner(value, out, ws, options);
    if !ok { attach_path(ws); out.resize(start, 0); }
    if !goose_wire_workspace::restore(ws, saved) { out.resize(start, 0); return false; }
    return ok;
}
