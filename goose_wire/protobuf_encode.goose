namespace goose_wire_protobuf;
import std;
import binary;
import model;
import error;
import workspace;
import tape;
import number;
import integer;
import protobuf_wire;
import protobuf_schema;
import protobuf_compile;
import protobuf_decode;

namespace W = goose_wire_workspace;
namespace T = goose_wire_tape;
namespace M = goose_wire_model;
namespace E = goose_wire_error;

fn mismatch(ws: W::DecodeWorkspace&, at: i64, detail: const u8[:]) -> bool {
    return W::fail(ws, E::Category.TypeMismatch, at as u64, detail);
}
fn token_bytes(doc: T::DocumentOwner&, token: M::Token) -> const u8[:] {
    return doc.bytes[(token.a as i64)..((token.a + token.b) as i64)];
}
fn tag(out: u8[>..<]&, n: u32, wire: u8, ws: W::DecodeWorkspace&) -> bool {
    var bytes: u8[..5] = [];
    append_varint(bytes, ((n as u64) << 3) | wire);
    return output(out, bytes, ws);
}
// A one-byte reservation makes small embedded values copy-free. Larger
// payloads move backwards once, never into a second message-sized allocation.
fn finish_length(out: u8[>..<]&, start: i64, ws: W::DecodeWorkspace&) -> bool {
    let length = out.len - start - 1;
    if length as u64 > MAX_MESSAGE { return limit(ws, start, "protobuf length exceeds 2 GiB"); }
    if length < 128 { out[start] = length as u8; return true; }
    var prefix: u8[..5] = [];
    append_varint(prefix, length as u64);
    if !output(out, prefix[1..], ws) || !W::work(ws, length as u64, start as u64) { return false; }
    var n = length;
    while n > 0 {
        let chunk = min(256, n);
        for i in chunk { n--; out[start + prefix.len + n] = out[start + 1 + n]; }
        if !W::cancellation_probe(ws, chunk as u64, start as u64) { return false; }
    }
    for c, i in prefix { out[start + i] = c; }
    return true;
}
fn numeric(doc: T::DocumentOwner&, index: u32, s: Schema&, f: FieldDescriptor, ws: W::DecodeWorkspace&) -> u64, bool {
    var t = doc.tokens[index];
    let k = f.kind;
    if k == Kind.Bool {
        if t.kind != M::BOOL { return 0, mismatch(ws, index, "expected protobuf bool"); }
        return t.a, true;
    }
    if k == Kind.Float || k == Kind.Double {
        if k == Kind.Float && t.kind == M::F32 || k == Kind.Double && t.kind == M::F64 { return t.a, true; }
        if k == Kind.Double && t.kind == M::F32 { return binary::bits_of_f64(binary::f32_of_bits(t.a as u32)), true; }
        if t.kind == M::DECIMAL {
            if k == Kind.Float {
                let value, ok = goose_wire_number::parse_f32(token_bytes(doc, t), ws);
                return binary::bits_of_f32(value), ok;
            }
            let value, ok = goose_wire_number::parse_f64(token_bytes(doc, t), ws);
            return binary::bits_of_f64(value), ok;
        }
        return 0, mismatch(ws, index, "expected matching protobuf floating point width");
    }
    if k == Kind.Enum && (t.kind == M::TEXT || t.kind == M::VARIANT_UNIT) {
        if t.kind == M::VARIANT_UNIT {
            let annotation, found = T::annotation(T::ValueRef { doc, doc.epoch, index }, ws);
            if !found || annotation.variant_length == 0 { return 0, mismatch(ws, index, "enum requires symbolic variant annotation"); }
            t.a = annotation.variant_offset; t.b = annotation.variant_length;
        }
        let j = find_name(s, f.target, token_bytes(doc, t), ws);
        if j < 0 { return 0, W::fail(ws, E::Category.UnknownVariant, index, "unknown protobuf enum label"); }
        return normalized(k, descriptor(s, f.target, j).number), true;
    }
    if t.kind == M::DECIMAL {
        if !goose_wire_number::admit_bytes(0, t.b, ws, index) || !W::work(ws, t.b, index) { return 0, false; }
        let integer, exact = goose_wire_number::integer_token(token_bytes(doc, t), M::Format.Protobuf);
        if !exact { return 0, mismatch(ws, index, "expected an integer protobuf value"); }
        t = integer;
    }
    if t.kind < M::I8 || t.kind > M::U128 { return 0, mismatch(ws, index, "expected protobuf integer"); }
    if k == Kind.Uint32 || k == Kind.Uint64 || k == Kind.Fixed32 || k == Kind.Fixed64 {
        if t.b != 0 || (k == Kind.Uint32 || k == Kind.Fixed32) && t.a > 0xFFFFFFFF {
            return 0, W::fail(ws, E::Category.Range, index, "unsigned protobuf value out of range");
        }
        return t.a, true;
    }
    let signed, fits = goose_wire_integer::to_i64(goose_wire_integer::Int128 { t.a, t.b });
    let narrow = k == Kind.Int32 || k == Kind.Sint32 || k == Kind.Sfixed32 || k == Kind.Enum;
    if !fits || t.kind == M::U128 && t.b != 0 || narrow && (signed < -2147483648 || signed > 2147483647) {
        return 0, W::fail(ws, E::Category.Range, index, "signed protobuf value out of range");
    }
    if unknown_enum(s, f, t.a) { return 0, W::fail(ws, E::Category.UnknownVariant, index, "unrecognized closed enum value"); }
    if k == Kind.Sint32 || k == Kind.Sint64 { return zigzag(signed), true; }
    if k == Kind.Sfixed32 { return t.a & 0xFFFFFFFF, true; }
    return t.a, true;
}
fn encode_scalar(doc: T::DocumentOwner&, index: u32, s: Schema&, f: FieldDescriptor, number: u32, omit_default: bool,
                 out: u8[>..<]&, ws: W::DecodeWorkspace&) -> bool {
    let t = doc.tokens[index];
    if f.kind == Kind.String || f.kind == Kind.Bytes {
        if f.kind == Kind.Bytes && t.kind != M::BYTES || f.kind == Kind.String && t.kind != M::TEXT && (f.utf8 || t.kind != M::BYTES) {
            return mismatch(ws, index, "protobuf string/bytes type mismatch");
        }
        if t.b > ws.limits.string_bytes { return limit(ws, index, "protobuf string too long"); }
        return omit_default && t.b == 0 || write_bytes(out, number, token_bytes(doc, t), ws);
    }
    let bits, ok = numeric(doc, index, s, f, ws);
    return ok && (omit_default && bits == 0 || emit_bits(out, number, wire_type(f.kind), bits, ws));
}
fn unique_keys(doc: T::DocumentOwner&, index: u32, s: Schema&, f: FieldDescriptor, ws: W::DecodeWorkspace&) -> bool {
    let n = doc.tokens[index].c;
    if n < 2 { return true; }
    let saved = W::mark(ws);
    defer assert(W::restore(ws, saved));
    if !W::reserve_array(ws, n, storage_size(Key { 0, 0, 0, 0 }), index) { return false; }
    var keys: Key[>..<] = [];
    var at = index + 1;
    for i in n {
        if !W::work(ws, 1, at) { return false; }
        let t = doc.tokens[at];
        if f.kind == Kind.String {
            if t.kind != M::TEXT && (t.kind != M::BYTES || f.utf8) { return mismatch(ws, at, "expected string map key"); }
            keys.push(Key { 0, t.a as i64, (t.a + t.b) as i64, at });
        } else {
            let bits, valid = numeric(doc, at, s, f, ws);
            if !valid { return false; }
            keys.push(Key { bits, 0, 0, at });
        }
        at = doc.tokens[t.next].next;
    }
    if !sort_keys(keys, doc.bytes, ws) { return false; }
    for i in keys.len - 1 {
        if !W::work(ws, 1, index) { return false; }
        if compare_key(keys[i], keys[i + 1], doc.bytes, ws) == 0 { return W::fail(ws, E::Category.DuplicateField, index, "duplicate protobuf map key"); }
    }
    return true;
}
recursive fn encode_item(doc: T::DocumentOwner&, index: u32, s: Schema&, f: FieldDescriptor, number: u32, depth: u32,
                         out: u8[>..<]&, ws: W::DecodeWorkspace&) -> bool {
    if !W::work(ws, 1, index) { return false; }
    if f.kind != Kind.Message && f.kind != Kind.Group {
        return encode_scalar(doc, index, s, f, number, f.presence == Presence.Implicit, out, ws);
    }
    if !tag(out, number, wire_type(f.kind), ws) { return false; }
    let pos = out.len;
    if f.kind == Kind.Message && !output(out, "\x00", ws) { return false; }
    if !encode_message(doc, index, s, f.target, depth + 1, out, ws) { return false; }
    if f.kind == Kind.Group { return tag(out, number, END_GROUP, ws); }
    return finish_length(out, pos, ws);
}
recursive fn encode_collection(doc: T::DocumentOwner&, index: u32, s: Schema&, f: FieldDescriptor, depth: u32,
                               out: u8[>..<]&, ws: W::DecodeWorkspace&) -> bool {
    if !depth_ok(ws, depth, index) { return false; }
    let t = doc.tokens[index];
    let map = f.presence == Presence.Map;
    if map && t.kind != M::MAP || !map && t.kind != M::SEQUENCE && t.kind != M::TUPLE {
        return mismatch(ws, index, "expected protobuf collection");
    }
    if t.c > (if map { ws.limits.members } else { ws.limits.elements }) { return limit(ws, index, "protobuf collection too large"); }
    if t.c == 0 { return true; }
    let key = FieldDescriptor { kind: f.key, utf8: f.utf8 };
    if map && !unique_keys(doc, index, s, key, ws) { return false; }
    if f.packed && !tag(out, f.number, LENGTH, ws) { return false; }
    let prefix = out.len;
    if f.packed && !output(out, "\x00", ws) { return false; }
    var at = index + 1;
    for i in t.c {
        if map {
            if !tag(out, f.number, LENGTH, ws) { return false; }
            let pos = out.len;
            if !output(out, "\x00", ws) || !encode_scalar(doc, at, s, key, 1, false, out, ws) { return false; }
            at = doc.tokens[at].next;
            if !encode_item(doc, at, s, f, 2, depth, out, ws) || !finish_length(out, pos, ws) { return false; }
        } else if !encode_item(doc, at, s, f, if f.packed { 0 } else { f.number }, depth, out, ws) { return false; }
        at = doc.tokens[at].next;
    }
    return !f.packed || finish_length(out, prefix, ws);
}
// The raw sidecar is data, not permission to inject known fields or malformed
// frames. Reuse the same classifier for wire mismatches and closed enum maps.
fn encode_unknown(data: const u8[:], s: Schema&, id: i64, depth: u32, out: u8[>..<]&, ws: W::DecodeWorkspace&) -> bool {
    let saved = W::mark(ws);
    defer assert(W::restore(ws, saved));
    var m = Merge {};
    let base, ok = allocate_message(m, s, id, ws);
    if !ok || !merge_message(data, 0, data.len, m, s, id, base, depth, ws) { return false; }
    for i in s.types[id].count {
        if !W::work(ws, 1, 0) { return false; }
        if m.slots[base + i].count != 0 { return mismatch(ws, 0, "known field in protobuf unknown set"); }
    }
    return output(out, data, ws);
}
recursive fn encode_message(doc: T::DocumentOwner&, index: u32, s: Schema&, id: i64, depth: u32,
                            out: u8[>..<]&, ws: W::DecodeWorkspace&) -> bool {
    if !depth_ok(ws, depth, index) { return false; }
    let t = doc.tokens[index];
    if !M::associative(t.kind) { return mismatch(ws, index, "expected protobuf message object"); }
    if t.c > ws.limits.members { return limit(ws, index, "too many protobuf members"); }
    let saved = W::mark(ws);
    defer assert(W::restore(ws, saved));
    let count = s.types[id].count;
    let slots = count + 1 + s.types[id].choices;
    if !W::reserve_array(ws, slots as u64, 4, index) { return false; }
    for i in slots {
        if !W::work(ws, 1, index) { return false; }
        ws.indices.push(0);
    }
    var at = index + 1;
    for i in t.c {
        let key = doc.tokens[at];
        if key.kind != M::TEXT { return mismatch(ws, at, "expected protobuf field name"); }
        if key.b > ws.limits.string_bytes { return limit(ws, at, "protobuf field name too long"); }
        let name = token_bytes(doc, key);
        let slot = if name == "$unknown" { count } else { find_name(s, id, name, ws) };
        if slot < 0 { return W::fail(ws, E::Category.UnknownField, at, name); }
        if ws.indices[saved.indices + slot] != 0 { return W::fail(ws, E::Category.DuplicateField, at, name); }
        ws.indices[saved.indices + slot] = key.next;
        at = doc.tokens[key.next].next;
    }
    for i in count {
        if !W::work(ws, 1, index) { return false; }
        let f = descriptor(s, id, i);
        var value = ws.indices[saved.indices + i];
        while value != 0 && (doc.tokens[value].kind == M::SOME || doc.tokens[value].kind == M::NEWTYPE) {
            if !W::work(ws, 1, value) { return false; }
            value++;
        }
        if value == 0 || doc.tokens[value].kind == M::NONE || doc.tokens[value].kind == M::NULL {
            ws.indices[saved.indices + i] = 0;
            if f.presence == Presence.Required { return W::fail(ws, E::Category.MissingField, index, text(s, f.name)); }
            continue;
        }
        if f.choice >= 0 {
            let selected = saved.indices + count + 1 + f.choice;
            if ws.indices[selected] != 0 {
                return W::fail(ws, E::Category.DuplicateField, value, "multiple protobuf oneof cases");
            }
            ws.indices[selected] = value;
        }
        if f.presence == Presence.Map || f.presence == Presence.Repeated {
            if !encode_collection(doc, value, s, f, depth + 1, out, ws) { return false; }
        } else if !encode_item(doc, value, s, f, f.number, depth, out, ws) { return false; }
    }
    let unknown = ws.indices[saved.indices + count];
    if unknown == 0 { return true; }
    let raw = doc.tokens[unknown];
    if raw.kind != M::BYTES { return mismatch(ws, unknown, "protobuf unknown set must be bytes"); }
    if raw.b > ws.limits.string_bytes { return limit(ws, unknown, "protobuf unknown set too large"); }
    return encode_unknown(token_bytes(doc, raw), s, id, depth, out, ws);
}
fn encode(root: T::ValueRef, s: Schema&, name: const u8[:], out: u8[>..<]&, ws: W::DecodeWorkspace&, delimited: bool = false) -> bool {
    if !begin(ws) { return false; }
    if !T::valid(root) { return W::fail(ws, E::Category.APIState, 0, "protobuf requires a live document"); }
    let id = root_id(s, name, ws);
    if id < 0 { return false; }
    let start = out.len;
    defer { if ws.state != M::State.Complete { rollback_output(out, start, ws); } }
    if delimited && !output(out, "\x00", ws) { return false; }
    let body = out.len;
    if !encode_message(root.owner, root.index, s, id, 1, out, ws) { return false; }
    if (out.len - body) as u64 > MAX_MESSAGE { return limit(ws, body, "protobuf message exceeds 2 GiB"); }
    if delimited && !finish_length(out, start, ws) { return false; }
    ws.state = M::State.Complete;
    return true;
}
