namespace goose_wire_protobuf;
import std;
import model;
import error;
import workspace;
import tape;
import unicode;
import protobuf_wire;
import protobuf_schema;
import protobuf_compile;

// Merge directly into descriptor slots; never concatenate submessages. Offsets
// survive growth of both arenas. A oneof switch drops the old merge target.
// https://github.com/protocolbuffers/protobuf/blob/main/upb/wire/decode.c
// https://protobuf.dev/programming-guides/field_presence/
// https://protobuf.dev/programming-guides/enum/
struct Chain { first: i64 = -1, last: i64 = -1, count: i64 = 0 }
struct Occurrence { field: Field, child: i64 = -1, next: i64 = -1, key: i64 = -1 }
root struct Merge {
    slots: Chain[>..<] = [], entries: Occurrence[>..<] = [], keys: Field[>..<] = []
}
fn allocate_message(m: Merge&, s: Schema&, id: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> i64, bool {
    let base = m.slots.len;
    let n = s.types[id].count + 1 + s.types[id].choices;
    if !goose_wire_workspace::work(ws, n as u64, 0) ||
       !goose_wire_workspace::reserve_array(ws, n as u64, storage_size(Chain {}), 0) { return 0, false; }
    for i in n {
        m.slots.push(Chain {});
        if i % 256 == 255 && !goose_wire_workspace::cancellation_probe(ws, 256, 0) { return 0, false; }
    }
    return base, true;
}
fn append_occurrence(m: Merge&, pos: i64, entry: Occurrence, cap: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let chain = m.slots[pos];
    if chain.count as u64 >= cap { return limit(ws, entry.field.start, "protobuf collection limit exceeded"); }
    if !goose_wire_workspace::reserve(ws, storage_size(entry), entry.field.start as u64) { return false; }
    let index = m.entries.len;
    m.entries.push(entry);
    if chain.last >= 0 { m.entries[chain.last].next = index; } else { m.slots[pos].first = index; }
    m.slots[pos].last = index; m.slots[pos].count++;
    return true;
}
fn unknown_enum(s: Schema&, f: FieldDescriptor, bits: u64) -> bool {
    return f.kind == Kind.Enum && s.types[f.target].closed && find_number(s, f.target, (bits & 0xFFFFFFFF) as u32) < 0;
}
fn check_string(data: const u8[:], record: Field, verify: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if (record.end - record.payload) as u64 > ws.limits.string_bytes { return limit(ws, record.start, "protobuf string limit exceeded"); }
    return !verify || goose_wire_unicode::validate_text(data[record.payload..record.end], ws, record.payload as u64);
}
fn matches(f: FieldDescriptor, wire: u8) -> bool {
    if f.presence == Presence.Map { return wire == LENGTH; }
    return wire_type(f.kind) == wire || f.presence == Presence.Repeated && packable(f.kind) && wire == LENGTH;
}
fn normalized(k: Kind, bits: u64) -> u64 {
    if k == Kind.Bool { return if bits == 0 { 0 } else { 1 }; }
    if k == Kind.Uint32 || k == Kind.Fixed32 { return bits & 0xFFFFFFFF; }
    if k == Kind.Sint32 { return unzigzag(bits & 0xFFFFFFFF) as! u64; }
    if k == Kind.Sint64 { return unzigzag(bits) as! u64; }
    if k == Kind.Int32 || k == Kind.Sfixed32 || k == Kind.Enum {
        let low = (bits & 0xFFFFFFFF) as u32;
        return (low as! i32) as! u64;
    }
    return bits;
}
recursive fn merge_map(data: const u8[:], m: Merge&, s: Schema&, f: FieldDescriptor, field: Field,
                       slot: i64, unknown: i64, depth: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !depth_ok(ws, depth, field.start) { return false; }
    var at = field.payload;
    var key = Field { start: at, payload: at, end: at, next: at };
    var value = key;
    var child: i64 = -1;
    var unrecognized = false;
    while at < field.end {
        let part, ok = scan_field(data[..field.end], at, depth, ws);
        if !ok { return false; }
        if part.wire == END_GROUP { return syntax(ws, at, "unexpected end group in map entry"); }
        at = part.next;
        if part.number == 1 && part.wire == wire_type(f.key) {
            if f.key == Kind.String && !check_string(data, part, f.utf8, ws) { return false; }
            key = part;
        } else if part.number == 2 && part.wire == wire_type(f.kind) {
            if unknown_enum(s, f, part.bits) { unrecognized = true; continue; }
            if (f.kind == Kind.String || f.kind == Kind.Bytes) && !check_string(data, part, f.utf8 && f.kind == Kind.String, ws) { return false; }
            if f.kind == Kind.Message {
                if child < 0 {
                    let base, valid = allocate_message(m, s, f.target, ws);
                    if !valid { return false; }
                    child = base;
                }
                if !merge_message(data, part.payload, part.end, m, s, f.target, child, depth + 1, ws) { return false; }
            }
            value = part;
        } else { unrecognized = true; }
    }
    // Like upb, retain an entry with unknown fields as one opaque parent
    // record. This also handles unknown values of closed map enums.
    if unrecognized { return append_occurrence(m, unknown, Occurrence { field }, ws.limits.members, ws); }
    if f.kind == Kind.Message && child < 0 {
        let base, ok = allocate_message(m, s, f.target, ws);
        if !ok { return false; }
        child = base;
    }
    if !goose_wire_workspace::reserve(ws, storage_size(key), field.start as u64) { return false; }
    let key_index = m.keys.len;
    m.keys.push(key);
    return append_occurrence(m, slot, Occurrence { value, child, -1, key_index }, ws.limits.members, ws);
}
recursive fn merge_message(data: const u8[:], start: i64, end: i64, m: Merge&, s: Schema&, id: i64, base: i64,
                           depth: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !depth_ok(ws, depth, start) { return false; }
    let unknown = base + s.types[id].count;
    var at = start;
    while at < end {
        let record, ok = scan_field(data[..end], at, depth, ws);
        if !ok { return false; }
        if record.wire == END_GROUP { return syntax(ws, at, "stray protobuf end group"); }
        at = record.next;
        let index = find_number(s, id, record.number);
        if index < 0 || !matches(descriptor(s, id, index), record.wire) {
            if !append_occurrence(m, unknown, Occurrence { record }, ws.limits.members, ws) { return false; }
            continue;
        }
        let f = descriptor(s, id, index);
        let slot = base + index;
        if f.presence == Presence.Map {
            if !merge_map(data, m, s, f, record, slot, unknown, depth + 1, ws) { return false; }
            continue;
        }
        if record.wire == LENGTH && packable(f.kind) {
            var cursor = record.payload;
            while cursor < record.end {
                let offset = cursor;
                let bits, valid = consume_bits(data[..record.end], cursor, wire_type(f.kind), ws);
                if !valid { return false; }
                // start == payload denotes an untagged packed element.
                let element = Field { f.number, wire_type(f.kind), bits, offset, offset, cursor, cursor };
                if unknown_enum(s, f, bits) {
                    if !append_occurrence(m, unknown, Occurrence { element }, ws.limits.members, ws) { return false; }
                } else if !append_occurrence(m, slot, Occurrence { element }, ws.limits.elements, ws) { return false; }
            }
            continue;
        }
        if unknown_enum(s, f, record.bits) {
            if !append_occurrence(m, unknown, Occurrence { record }, ws.limits.members, ws) { return false; }
            continue;
        }
        if (f.kind == Kind.String || f.kind == Kind.Bytes) && !check_string(data, record, f.kind == Kind.String && f.utf8, ws) { return false; }
        if f.choice >= 0 {
            let selected = unknown + 1 + f.choice;
            let prior = m.slots[selected].first;
            if prior >= 0 && prior != slot { m.slots[prior] = Chain {}; }
            m.slots[selected].first = slot;
        }
        let previous = if f.presence == Presence.Repeated { -1 } else { m.slots[slot].first };
        var value = Occurrence { record };
        if f.kind == Kind.Message || f.kind == Kind.Group {
            if previous >= 0 { value.child = m.entries[previous].child; value.field.start = m.entries[previous].field.start; }
            else {
                let child, allocated = allocate_message(m, s, f.target, ws);
                if !allocated { return false; }
                value.child = child;
            }
            if !merge_message(data, record.payload, record.end, m, s, f.target, value.child, depth + 1, ws) { return false; }
        }
        if previous >= 0 { m.entries[previous] = value; }
        else if !append_occurrence(m, slot, value, if f.presence == Presence.Repeated { ws.limits.elements } else { 1 }, ws) { return false; }
    }
    return true;
}
fn append_text(doc: goose_wire_tape::DocumentOwner&, bytes: const u8[:], start: i64, end: i64, as_text: bool,
               ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if bytes.len as u64 > ws.limits.string_bytes { return limit(ws, start, "protobuf tape string too long"); }
    let kind = if as_text { goose_wire_model::TEXT } else { goose_wire_model::BYTES };
    let token = goose_wire_model::Token { kind: kind, next: (doc.tokens.len + 1) as u32, a: doc.bytes.len as u64, b: bytes.len as u64 };
    return goose_wire_tape::append_bytes(doc, ws, bytes, start as u64, as_text) &&
           goose_wire_tape::append_span(doc, ws, token, start as u64, end as u64);
}
fn token_for(k: Kind, bits: u64) -> goose_wire_model::Token {
    var t = goose_wire_model::Token { kind: goose_wire_model::I64, a: normalized(k, bits) };
    if k == Kind.Bool { t.kind = goose_wire_model::BOOL; }
    else if k == Kind.Double { t.kind = goose_wire_model::F64; }
    else if k == Kind.Float { t.kind = goose_wire_model::F32; }
    else if k == Kind.Fixed32 || k == Kind.Uint32 { t.kind = goose_wire_model::U32; }
    else if k == Kind.Fixed64 || k == Kind.Uint64 { t.kind = goose_wire_model::U64; }
    else {
        if k == Kind.Int32 || k == Kind.Sint32 || k == Kind.Sfixed32 || k == Kind.Enum { t.kind = goose_wire_model::I32; }
        if t.a >> 63 != 0 { t.b = 0xFFFFFFFFFFFFFFFF; }
    }
    return t;
}
fn scalar(data: const u8[:], k: Kind, utf8: bool, field: Field, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if k == Kind.String || k == Kind.Bytes {
        let bytes = data[field.payload..field.end];
        var as_text = k == Kind.String;
        if as_text && !utf8 {
            var at: i64 = 0;
            while at < bytes.len {
                if !goose_wire_workspace::work(ws, 1, at as u64) { return false; }
                let code, next, ok = goose_wire_unicode::scan_scalar(bytes, at);
                if !ok { as_text = false; break; }
                at = next;
            }
        }
        return append_text(doc, bytes, field.start, field.next, as_text, ws);
    }
    var t = token_for(k, field.bits);
    t.next = (doc.tokens.len + 1) as u32;
    return goose_wire_tape::append_span(doc, ws, t, field.start as u64, field.next as u64);
}
recursive fn project_value(data: const u8[:], s: Schema&, m: Merge&, f: FieldDescriptor, value: Occurrence,
                           doc: goose_wire_tape::DocumentOwner&, depth: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if value.child >= 0 {
        return project(data, s, m, f.target, value.child, value.field.start, value.field.next, doc, depth + 1, ws);
    }
    return scalar(data, f.kind, f.utf8, value.field, doc, ws);
}
recursive fn project_collection(data: const u8[:], s: Schema&, m: Merge&, f: FieldDescriptor, chain: Chain, start: i64, end: i64,
                                doc: goose_wire_tape::DocumentOwner&, depth: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !depth_ok(ws, depth, start) { return false; }
    let map = f.presence == Presence.Map;
    let token = doc.tokens.len;
    let kind = if map { goose_wire_model::MAP } else { goose_wire_model::SEQUENCE };
    if !goose_wire_tape::append_span(doc, ws, goose_wire_model::Token { kind }, start as u64, end as u64) { return false; }
    var index = chain.first;
    if map && chain.count > 1 {
        let saved = goose_wire_workspace::mark(ws);
        defer assert(goose_wire_workspace::restore(ws, saved));
        var keys: Key[>..<] = [];
        if !goose_wire_workspace::reserve_array(ws, chain.count as u64, storage_size(Key { 0, 0, 0, 0 }), start as u64) { return false; }
        while index >= 0 {
            if !goose_wire_workspace::work(ws, 1, 0) { return false; }
            let key = m.keys[m.entries[index].key];
            keys.push(Key { normalized(f.key, key.bits), key.payload, if f.key == Kind.String { key.end } else { key.payload }, index });
            index = m.entries[index].next;
        }
        if !sort_keys(keys, data, ws) { return false; }
        var i = keys.len;
        while i > 0 {
            i--;
            if i + 1 < keys.len && compare_key(keys[i], keys[i + 1], data, ws) == 0 { continue; }
            m.entries[keys[i].index].next = index;
            index = keys[i].index;
        }
        if ws.error.category != goose_wire_error::Category.None { return false; }
    }
    while index >= 0 {
        if map {
            if !scalar(data, f.key, f.utf8, m.keys[m.entries[index].key], doc, ws) { return false; }
        }
        if !project_value(data, s, m, f, m.entries[index], doc, depth, ws) { return false; }
        doc.tokens[token].c++;
        index = m.entries[index].next;
    }
    doc.tokens[token].next = doc.tokens.len as u32;
    return true;
}
fn project_unknown(data: const u8[:], m: Merge&, chain: Chain, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let start = m.entries[chain.first].field.start;
    let end = m.entries[chain.last].field.next;
    if !append_text(doc, "$unknown", start, start, true, ws) { return false; }
    let base = doc.bytes.len;
    var index = chain.first;
    while index >= 0 {
        let field = m.entries[index].field;
        var tag: u8[..5] = [];
        if field.start == field.payload { append_varint(tag, (field.number as u64) << 3); }
        if !goose_wire_workspace::admit_extent(ws, (doc.bytes.len - base) as u64, (field.next - field.start + tag.len) as u64,
            ws.limits.string_bytes, field.start as u64, "unknown protobuf fields too large") { return false; }
        if tag.len > 0 && !goose_wire_tape::append_bytes(doc, ws, tag, field.start as u64) { return false; }
        if !goose_wire_tape::append_bytes(doc, ws, data[field.start..field.next], field.start as u64) { return false; }
        index = m.entries[index].next;
    }
    let t = goose_wire_model::Token { kind: goose_wire_model::BYTES, next: (doc.tokens.len + 1) as u32,
        a: base as u64, b: (doc.bytes.len - base) as u64 };
    return goose_wire_tape::append_span(doc, ws, t, start as u64, end as u64);
}
recursive fn project(data: const u8[:], s: Schema&, m: Merge&, id: i64, base: i64, start: i64, end: i64,
                     doc: goose_wire_tape::DocumentOwner&, depth: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !depth_ok(ws, depth, start) { return false; }
    let root = doc.tokens.len;
    if !goose_wire_tape::append_span(doc, ws, goose_wire_model::Token { goose_wire_model::MAP }, start as u64, end as u64) { return false; }
    for i in s.types[id].count {
        if !goose_wire_workspace::work(ws, 1, start as u64) { return false; }
        let f = descriptor(s, id, i);
        let chain = m.slots[base + i];
        if chain.first < 0 && f.presence == Presence.Explicit { continue; }
        if chain.first < 0 && f.presence == Presence.Required {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.MissingField, end as u64, text(s, f.name));
        }
        let offset = if chain.first >= 0 { m.entries[chain.first].field.start } else { end };
        let stop = if chain.last >= 0 { m.entries[chain.last].field.next } else { end };
        if doc.tokens[root].c >= ws.limits.members { return limit(ws, offset, "protobuf member limit exceeded"); }
        if !append_text(doc, text(s, f.name), offset, offset, true, ws) { return false; }
        if f.presence == Presence.Map || f.presence == Presence.Repeated {
            if !project_collection(data, s, m, f, chain, offset, stop, doc, depth + 1, ws) { return false; }
        } else if chain.first >= 0 {
            if !project_value(data, s, m, f, m.entries[chain.first], doc, depth, ws) { return false; }
        } else if !scalar(data, f.kind, f.utf8, Field { start: end, payload: end, end: end, next: end }, doc, ws) { return false; }
        doc.tokens[root].c++;
    }
    let unknown = m.slots[base + s.types[id].count];
    if unknown.count != 0 {
        if doc.tokens[root].c >= ws.limits.members { return limit(ws, start, "protobuf member limit exceeded"); }
        if !project_unknown(data, m, unknown, doc, ws) { return false; }
        doc.tokens[root].c++;
    }
    doc.tokens[root].next = doc.tokens.len as u32;
    return true;
}
fn root_id(s: Schema&, name: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> i64 {
    if !s.ready { goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "unlinked protobuf schema"); return -1; }
    let id = lookup(s, name, ws);
    if id < 0 || s.types[id].enumeration { syntax(ws, 0, "unknown protobuf message"); return -1; }
    return id;
}
fn decode_body(data: const u8[:], s: Schema&, id: i64, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_tape::begin(doc, ws, goose_wire_model::Domain.Wire, id as u64) { return false; }
    let saved = goose_wire_workspace::mark(ws);
    defer {
        assert(goose_wire_workspace::restore(ws, saved));
        if !doc.published { assert(goose_wire_tape::reset(doc, ws)); }
    }
    var m = Merge {};
    let base, ok = allocate_message(m, s, id, ws);
    if !ok || !merge_message(data, 0, data.len, m, s, id, base, 1, ws) ||
       !project(data, s, m, id, base, 0, data.len, doc, 1, ws) { return false; }
    doc.validation_flags = goose_wire_tape::VALID_SYNTAX;
    return goose_wire_tape::finalize(doc, ws);
}
fn decode_exact(data: const u8[:], s: Schema&, name: const u8[:], doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !begin(ws) { return false; }
    let id = root_id(s, name, ws);
    if id < 0 { return false; }
    if data.len as u64 > MAX_MESSAGE { return limit(ws, 0, "protobuf message exceeds 2 GiB"); }
    if !goose_wire_workspace::admit_input(ws, data.len as u64, 0) || !decode_body(data, s, id, doc, ws) { return false; }
    ws.state = goose_wire_model::State.Complete;
    return true;
}
