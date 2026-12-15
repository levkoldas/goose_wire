namespace goose_wire_ron;
import std;
import model;
import error;
import workspace;
import tape;
import descriptor;
import name_index;
import cbor_keys;
import ron_scalar;
import postcard;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace e = goose_wire_error;
namespace t = goose_wire_tape;
namespace d = goose_wire_descriptor;

// https://docs.rs/crate/ron/0.12.3/source/docs/extensions.md
// The profile records syntax-affecting extensions, not formatting preferences.
let UNWRAP_NEWTYPES: u64 = 1;
let IMPLICIT_SOME: u64 = 2;
let UNWRAP_VARIANT_NEWTYPES: u64 = 4;
let EXPLICIT_STRUCT_NAMES: u64 = 8;
enum Style { Compact, Pretty }
struct Options {
    extensions: u64 = 0,
    style: Style = Style.Compact,
    indent: u32 = 4,
    number_suffixes: bool = false,
    raw_strings: bool = false,
    compact_ranges: bool = false,
    struct_names: bool = true
}
fn start_operation(ws: w::DecodeWorkspace&, options: Options) -> bool {
    if !w::begin(ws, m::Format.RON, ws.limits, ws.options_id) { return false; }
    if options.extensions > 15 { return w::fail(ws, e::Category.APIState, 0, "unrecognized RON extension bits"); }
    return true;
}
let DYNAMIC: u32 = 0xFFFFFFFF;
enum Status { NeedInput, ValueComplete, Error }
struct FeedResult { consumed: u64, status: Status }
struct Progress {
    state: m::State = m::State.Ready,
    saved: w::Mark = w::Mark { 0, 0, 0, 0, 0, 0, 0, 0 },
    limits: m::Limits = m::Limits {},
    workspace_id: u64 = 0, generation: u64 = 0, owner_id: u64 = 0, epoch: u64 = 0,
    options_id: u64 = 0, name_binding: u64 = 0,
    name_profile: m::DynamicNameProfile = m::DynamicNameProfile.HostSecret,
    root_type: u32 = DYNAMIC,
    attribute: u8 = 0,
    offset: u64 = 0,
    // [start,end) is the current lexeme, independent of intervening comments.
    start: u64 = 0, end: u64 = 0,
    comment: u8 = 0, nested: u64 = 0, previous: u8 = 0,
    quote: u8 = 0, escaped: bool = false, hashes: u64 = 0,
    raw: bool = false, matching: u64 = 0,
    utf8: u8[..4] = []
}
root struct Parser {
    pending: u8[>..<] = [],
    progress: Progress = Progress {},
    descriptor: d::DescriptorGraph? = null
}
struct Reader { p: Progress&, graph: d::DescriptorGraph& }
fn extension_name(bit: u64) -> const u8[:] {
    if bit == UNWRAP_NEWTYPES { return "unwrap_newtypes"; }
    if bit == IMPLICIT_SOME { return "implicit_some"; }
    if bit == UNWRAP_VARIANT_NEWTYPES { return "unwrap_variant_newtypes"; }
    return "explicit_struct_names";
}
fn attribute(r: Reader, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, word: const u8[:], c: u8, at: u64) -> bool {
    let state = r.p.attribute;
    if state == 0 && c == '#' { r.p.attribute = 1; }
    else if state == 1 && c == '!' { r.p.attribute = 2; }
    else if state == 2 && c == '[' { r.p.attribute = 3; }
    else if state == 3 && word == "enable" { r.p.attribute = 4; }
    else if state == 3 && (word == "type" || word == "schema") { r.p.attribute = 8; }
    else if state == 4 && c == '(' { r.p.attribute = 5; }
    else if state == 5 && c == 0 && word.len > 0 {
        var bit: u64 = 1;
        while bit <= EXPLICIT_STRUCT_NAMES && extension_name(bit) != word { bit <<= 1; }
        if bit > EXPLICIT_STRUCT_NAMES { return syntax(ws, at, "unknown RON extension"); }
        doc.profile |= bit; r.p.attribute = 6;
    } else if state == 6 && c == ',' { r.p.attribute = 5; }
    else if (state == 5 || state == 6) && c == ')' { r.p.attribute = 7; }
    else if state == 7 && c == ']' { r.p.attribute = 0; }
    else if state == 8 && c == '=' { r.p.attribute = 9; }
    else if state == 9 && word.len != 0 && (word[0] == 'r' || word[0] == '"') {
        // Rust accepts but does not interpret tooling metadata.
        let token, ok = string_token(word, doc, ws, at);
        if !ok || !t::truncate(doc, ws, 0, token.a as i64, 0) { return false; }
        r.p.attribute = 7;
    } else { return syntax(ws, at, "invalid RON document attribute"); }
    return true;
}
fn identity(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, index: u32, name: const u8[:], variant: const u8[:], at: u64) -> bool {
    if name.len == 0 && variant.len == 0 { return true; }
    let pos = doc.bytes.len as u64;
    if !length_ok(name.len as u64, ws, at) || !length_ok(variant.len as u64, ws, at) ||
       !t::append_bytes(doc, ws, name, at) || !t::append_bytes(doc, ws, variant, at) { return false; }
    return t::annotate(doc, ws, t::Annotation { index, pos, name.len as u64, pos + name.len as u64, variant.len as u64 });
}
fn named_kind(kind: u8) -> bool {
    return kind == m::UNIT_STRUCT || kind == m::STRUCT || kind == m::NEWTYPE || kind == m::TUPLE_STRUCT;
}
fn fields_kind(kind: u8) -> bool { return kind == m::STRUCT || kind == m::VARIANT_STRUCT; }
fn unary(kind: u8) -> bool { return kind == m::SOME || kind == m::NEWTYPE || kind == m::VARIANT_NEWTYPE; }
fn paren(kind: u8) -> bool {
    return named_kind(kind) || kind == m::TUPLE || kind == m::UNIT;
}
fn closing(kind: u8) -> u8 {
    if kind == m::MAP { return '}'; }
    if kind == m::SEQUENCE || kind == m::BYTES { return ']'; }
    return ')';
}
// A RON constructor is a single identifier. Preserve the full native
// spelling in the descriptor/annotation, not the module or type arguments
// in the constructor. Field and variant names are never shortened.
fn constructor_name(name: const u8[:], ws: w::DecodeWorkspace&, at: u64) -> const u8[:] {
    var start = 0;
    var end = 0;
    while end < name.len && name[end] != '<' {
        if end & 255 == 0 && !w::work(ws, min(256, name.len - end) as u64, at) { return ""; }
        if name[end] == ':' && end > start && name[end - 1] == ':' { start = end + 1; }
        end++;
    }
    return name[start..end];
}
fn type_name(graph: d::DescriptorGraph&, id: u32) -> const u8[:] {
    let item = graph.types[id];
    return d::name(graph, item.name_offset, item.name_length);
}
fn readable(item: const d::TypeDescriptor&, ws: w::DecodeWorkspace&, at: u64) -> bool {
    if item.capabilities & d::DESERIALIZE == 0 {
        return w::fail(ws, e::Category.UnsupportedCapability, at, "RON descriptor does not support deserialization");
    }
    if item.capabilities & d::CAPTURE == 0 && m::compound(item.kind) {
        let count, valid = goose_wire_postcard::layout_count(item, ws);
        if !valid { return false; }
    }
    return true;
}
fn matches_name(r: Reader, ws: w::DecodeWorkspace&, word: const u8[:], offset: u64, length: u64, aliases: u32, count: u32) -> bool {
    let order, ok = goose_wire_cbor_keys::bytes_compare(word, d::name(r.graph, offset, length), ws);
    if !ok || order == 0 { return ok; }
    for j in count {
        let name = r.graph.aliases[aliases as i64 + j];
        let cmp, valid = goose_wire_cbor_keys::bytes_compare(word, d::name(r.graph, name.offset, name.length), ws);
        if !valid || cmp == 0 { return valid; }
    }
    return false;
}
// A frame starts with one slot per declaration. The first name that is
// out of order builds a sorted (field, alias) permutation in those slots;
// only aliases need extra space. Presence bits stay in declaration order.
// The last slot's end records the indexed extent, including aliases.
fn field_slots(ws: w::DecodeWorkspace&, fields: u32) -> u32 {
    if fields == 0 { return 0; }
    return max(fields, ws.slots[ws.slots.len - 1].end);
}
fn input_name(r: Reader, item: const d::TypeDescriptor&, slot: w::Slot) -> const u8[:] {
    let field = r.graph.fields[item.field_start as i64 + slot.field];
    if field.policies & d::DESERIALIZE == 0 || field.policies & d::SKIP_DESERIALIZING != 0 { return ""; }
    if slot.start != 0 {
        let alias = r.graph.aliases[field.alias_start as i64 + slot.start - 1];
        return d::name(r.graph, alias.offset, alias.length);
    }
    if field.input_length != 0 { return d::name(r.graph, field.input_offset, field.input_length); }
    return d::name(r.graph, field.name_offset, field.name_length);
}
fn swap_names(ws: w::DecodeWorkspace&, a: i64, b: i64) {
    let saved = ws.slots[a];
    ws.slots[a].field = ws.slots[b].field; ws.slots[a].start = ws.slots[b].start;
    ws.slots[b].field = saved.field; ws.slots[b].start = saved.start;
}
fn name_less(r: Reader, item: const d::TypeDescriptor&, ws: w::DecodeWorkspace&, a: i64, b: i64, at: u64) -> bool, bool {
    if !w::key_work(ws, 1, at) { return false, false; }
    let left = ws.slots[a]; let right = ws.slots[b];
    let cmp, ok = goose_wire_cbor_keys::bytes_compare(input_name(r, item, left), input_name(r, item, right), ws);
    return cmp < 0 || cmp == 0 && left.field < right.field, ok;
}
fn index_fields(r: Reader, item: const d::TypeDescriptor&, ws: w::DecodeWorkspace&, at: u64) -> bool {
    let base = ws.slots.len - item.field_count;
    for j in item.field_count {
        if !w::work(ws, 1, at) { return false; }
        ws.slots[base + j].field = j;
        let field = r.graph.fields[item.field_start as i64 + j];
        if field.alias_count == 0 || field.policies & d::DESERIALIZE == 0 || field.policies & d::SKIP_DESERIALIZING != 0 { continue; }
        if !w::admit_extent(ws, (ws.slots.len - base) as u64, field.alias_count, 0xFFFFFFFF, at, "RON field index too large") ||
           !w::admit_native_bytes(ws, ws.slots.len as u64, field.alias_count, at) ||
           !w::reserve_array(ws, field.alias_count, storage_size(ws.slots[base]), at) { return false; }
        for k in field.alias_count {
            if !w::work(ws, 1, at) { return false; }
            ws.slots.push(w::Slot { j, k + 1, 0, false });
        }
    }
    // Bottom-up heapsort. Equal spellings resolve in declaration order.
    var count = ws.slots.len - base;
    ws.slots[ws.slots.len - 1].end = count as u32;
    var start = count / 2;
    while count > 1 {
        if start > 0 { start--; }
        else { count--; swap_names(ws, base, base + count); }
        var node = start;
        while node < count / 2 {
            var child = node * 2 + 1;
            if child + 1 < count {
                let less, ok = name_less(r, item, ws, base + child, base + child + 1, at);
                if !ok { return false; }
                if less { child++; }
            }
            let less, ok = name_less(r, item, ws, base + node, base + child, at);
            if !ok { return false; }
            if !less { break; }
            swap_names(ws, base + node, base + child);
            node = child;
        }
    }
    return true;
}
fn lookup_field(r: Reader, item: const d::TypeDescriptor&, ws: w::DecodeWorkspace&, name: const u8[:], next: u64, at: u64) -> u32, bool {
    if item.field_count == 0 { return DYNAMIC, true; }
    if ws.slots[ws.slots.len - 1].end == 0 {
        if next < item.field_count {
            let expected = w::Slot { next as u32, 0, 0, false };
            let cmp, ok = goose_wire_cbor_keys::bytes_compare(name, input_name(r, item, expected), ws);
            if !ok || cmp == 0 { return next as u32, ok; }
        }
        if !index_fields(r, item, ws, at) { return DYNAMIC, false; }
    }
    var lo = ws.slots.len - field_slots(ws, item.field_count);
    var hi = ws.slots.len;
    var found = DYNAMIC;
    while lo < hi {
        if !w::key_work(ws, 1, at) { return DYNAMIC, false; }
        let mid = lo + (hi - lo) / 2;
        let cmp, ok = goose_wire_cbor_keys::bytes_compare(name, input_name(r, item, ws.slots[mid]), ws);
        if !ok { return DYNAMIC, false; }
        if cmp == 0 { found = ws.slots[mid].field; }
        if cmp > 0 { lo = mid + 1; } else { hi = mid; }
    }
    return found, true;
}
fn check_fields(doc: t::DocumentOwner&, index: u32, ws: w::DecodeWorkspace&, at: u64) -> bool {
    let item = doc.tokens[index];
    if item.c < 2 { return true; }
    let save = w::mark(ws);
    if !w::reserve_component(ws, m::MemoryComponent.DuplicateIndexes, item.c * 4, at) { return false; }
    var key = index + 1;
    while key < item.next {
        if !w::work(ws, 1, at) { return false; }
        ws.indices.push(key);
        key = doc.tokens[doc.tokens[key].next].next;
    }
    let ok = goose_wire_name_index::check(doc, ws, save.indices, ws.indices.len, at);
    if !ok && ws.error.category == e::Category.DuplicateField && doc.spans.len != 0 {
        ws.error.offset = doc.spans[ws.error.token].start;
    }
    return w::restore(ws, save) && ok;
}

// Frame states: 0 = first item or after comma, 1 = map key read, 2 = colon
// read, 3 = complete item. Count is in pairs for maps and named fields.
// mark is the descriptor of the layout, position the next field's type id.
fn open(r: Reader, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, token: m::Token, id: u32, name: const u8[:], variant: const u8[:], at: u64, end: u64) -> bool {
    let index = doc.tokens.len as u32;
    if !w::push_frame(ws, w::Frame { kind: token.kind, mark: id, token: index }, at) ||
       !append_token(doc, ws, token, at, end) || !identity(doc, ws, index, name, variant, at) { return false; }
    if id != DYNAMIC && fields_kind(token.kind) {
        let item = r.graph.types[id];
        let slot = w::Slot { 0, 0, 0, false };
        if !w::reserve_array(ws, item.field_count, storage_size(slot), at) ||
           !w::admit_native_bytes(ws, ws.slots.len as u64, item.field_count, at) { return false; }
        for j in item.field_count {
            if !w::work(ws, 1, at) { return false; }
            ws.slots.push(slot);
        }
    }
    return true;
}
fn close(r: Reader, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, end: u64) -> bool {
    if !w::work(ws, 1, end - 1) { return false; }
    let f = ws.frames[ws.frames.len - 1];
    if f.state == 1 || f.state == 2 || unary(f.kind) && f.count != 1 {
        return syntax(ws, end - 1, "missing RON value");
    }
    let id = f.mark as u32;
    if id != DYNAMIC && !unary(f.kind) {
        let item = r.graph.types[id];
        if (f.kind == m::TUPLE || f.kind == m::TUPLE_STRUCT || f.kind == m::VARIANT_TUPLE) && f.count != item.edge_count ||
           f.count < item.min_length || f.count > item.max_length {
            return w::fail(ws, e::Category.InvalidLength, end - 1, "RON container has incorrect length");
        }
        if fields_kind(f.kind) {
            let count = field_slots(ws, item.field_count);
            let base = ws.slots.len - count;
            for j in item.field_count {
                if !w::work(ws, 1, end - 1) { return false; }
                let field = r.graph.fields[item.field_start as i64 + j];
                if field.policies & d::DESERIALIZE != 0 && field.policies & d::REQUIRED != 0 && field.policies & (d::HAS_DEFAULT | d::SKIP_DESERIALIZING) == 0 &&
                   !ws.slots[base + j].present { return w::fail(ws, e::Category.MissingField, end - 1, "missing required RON field"); }
            }
            let slot = w::Slot { 0, 0, 0, false };
            ws.slots.resize(base, slot);
            if !w::release_scratch(ws, storage_size(slot) * count, end) { return false; }
        }
    }
    let token .= doc.tokens[f.token];
    if f.count == 0 && f.kind == m::TUPLE && id == DYNAMIC { token.kind = m::UNIT; }
    if token.flags & SOME_GROUP != 0 && f.kind == m::TUPLE_STRUCT && f.count == 1 { token.kind = m::SOME; }
    token.next = doc.tokens.len as u32;
    if f.kind == m::BYTES { token.b = f.count; }
    else { token.c = f.count; }
    if fields_kind(f.kind) && !check_fields(doc, f.token, ws, end - 1) { return false; }
    if !t::close_span(doc, ws, f.token, end) { return false; }
    ws.frames.pop();
    return w::release_scratch(ws, 30, end);
}
fn complete(r: Reader, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, end: u64) -> bool {
    while ws.frames.len > 0 {
        let f = ws.frames[ws.frames.len - 1];
        if doc.tokens[f.token].flags & TRANSPARENT == 0 { break; }
        if !close(r, doc, ws, end) { return false; }
    }
    return true;
}
fn field_key(r: Reader, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, word: const u8[:], at: u64, end: u64) -> bool {
    let f .= ws.frames[ws.frames.len - 1];
    if f.mark == DYNAMIC && f.count == 0 && (f.kind == m::TUPLE || f.kind == m::TUPLE_STRUCT) {
        if f.kind == m::TUPLE && doc.profile & EXPLICIT_STRUCT_NAMES != 0 { return mismatch(ws, at); }
        f.kind = m::STRUCT; doc.tokens[f.token].kind = f.kind;
    }
    if !fields_kind(f.kind) || f.state != 0 { return syntax(ws, at, "unexpected named field"); }
    if !w::admit_extent(ws, f.count, 1, ws.limits.members, at, "too many RON fields") { return false; }
    let name, valid = read_name(word, ws, at);
    if !valid { return false; }
    f.position = DYNAMIC; f.state = 2;
    if f.mark != DYNAMIC {
        let item = r.graph.types[f.mark as u32];
        let j, ok = lookup_field(r, item, ws, name, f.count, at);
        if !ok { return false; }
        if j != DYNAMIC {
            let field = r.graph.fields[item.field_start as i64 + j];
            if field.decode_callable != 0 && field.policies & d::EXPLICIT_WIRE == 0 {
                return w::fail(ws, e::Category.UnsupportedCapability, at, "RON field adapter needs an explicit wire type");
            }
            let base = ws.slots.len - field_slots(ws, item.field_count);
            let slot .= ws.slots[base + j];
            if slot.present { return w::fail(ws, e::Category.DuplicateField, at, "duplicate RON field or alias"); }
            slot.present = true; f.position = field.type_id;
        }
        if f.position == DYNAMIC && item.capabilities & d::DENY_UNKNOWN != 0 {
            return w::fail(ws, e::Category.UnknownField, at, "unknown RON field");
        }
    }
    let token = m::Token { kind: m::TEXT, a: doc.bytes.len as u64, b: name.len as u64 };
    return t::append_bytes(doc, ws, name, at, true) && append_token(doc, ws, token, at, end);
}
fn next_type(r: Reader, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, at: u64) -> u32, bool {
    if ws.frames.len == 0 {
        if doc.tokens.len != 0 { return DYNAMIC, syntax(ws, at, "trailing data after RON value"); }
        return r.p.root_type, true;
    }
    let f .= ws.frames[ws.frames.len - 1];
    let kind = f.kind;
    if f.state == 3 || f.state == 1 || fields_kind(kind) && f.state != 2 {
        return DYNAMIC, syntax(ws, at, "expected field name, colon or comma");
    }
    if kind == m::UNIT || kind == m::UNIT_STRUCT || unary(kind) && f.count != 0 {
        return DYNAMIC, syntax(ws, at, "too many values in RON constructor");
    }
    let key = kind == m::MAP && f.state == 0;
    let member = m::associative(kind);
    if !unary(kind) && !w::admit_extent(ws, f.count, 1, if member { ws.limits.members } else { ws.limits.elements },
            at, "RON container limit exceeded") { return DYNAMIC, false; }
    var id = f.mark as u32;
    if id != DYNAMIC {
        let item = r.graph.types[id];
        if !unary(kind) && f.count >= item.max_length {
            return DYNAMIC, w::fail(ws, e::Category.InvalidLength, at, "RON container exceeds descriptor length");
        }
        if fields_kind(kind) { id = f.position as u32; }
        else if kind == m::MAP && item.capabilities & d::CAPTURE != 0 { id = DYNAMIC; }
        else if kind != m::VARIANT_NEWTYPE {
            let edge: u64 = if kind == m::MAP { if key { 0 } else { 1 } }
                else if kind == m::SEQUENCE || unary(kind) { 0 } else { f.count };
            if edge >= item.edge_count { return DYNAMIC, w::fail(ws, e::Category.InvalidLength, at, "missing RON child descriptor"); }
            id = r.graph.edges[item.edge_start + edge as i64];
        }
    }
    f.state = if key { 1 } else { 3 };
    if !key { f.count++; }
    return id, true;
}
fn wrap(r: Reader, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, kind: u8, id: u32, at: u64) -> u32, bool {
    let item = r.graph.types[id];
    if item.edge_count != 1 { return id, w::fail(ws, e::Category.InvalidLength, at, "expected unary RON descriptor"); }
    let token = m::Token { kind: kind, flags: TRANSPARENT, a: if kind == m::NEWTYPE { id } else { 0 } };
    if !open(r, doc, ws, token, id, type_name(r.graph, id), "", at, at) { return id, false; }
    return next_type(r, doc, ws, at);
}
fn constructor(r: Reader, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, id: u32, word: const u8[:], group: bool, at: u64, end: u64) -> bool {
    let want = if id == DYNAMIC { 0 as u8 } else { r.graph.types[id].kind };
    let option = word == "Some" && (want == 0 || want == m::SOME);
    let index = doc.tokens.len as u32;
    var token = m::Token { want };
    var layout = id;
    var name: const u8[:] = word[..0];
    var variant: const u8[:] = word[..0];
    if word.len != 0 && !option {
        let ident, valid = read_name(word, ws, at);
        if !valid { return false; }
        name = ident;
    }
    if option {
        if !group { return syntax(ws, at, "Some requires parentheses"); }
        token.kind = m::SOME;
        // With no descriptor, Some(x:1), Some(1,2) and Some() expose the
        // wrapped layout directly. Preserve that syntax without inventing a
        // payload type. An ordinary one-argument Some is resolved at close.
        if id == DYNAMIC && doc.profile & UNWRAP_VARIANT_NEWTYPES != 0 {
            token.kind = m::TUPLE_STRUCT; token.flags = SOME_GROUP;
        }
    } else if want == m::ENUM {
        let item = r.graph.types[id];
        variant = name;
        for j in item.variant_count {
            if !w::work(ws, 1, at) { return false; }
            let v = r.graph.variants[item.variant_start as i64 + j];
            if v.policies & d::DESERIALIZE == 0 || v.policies & d::SKIP_DESERIALIZING != 0 { continue; }
            let input = v.input_length != 0;
            if !matches_name(r, ws, variant, if input { v.input_offset } else { v.name_offset },
                             if input { v.input_length } else { v.name_length }, v.alias_start, v.alias_count) {
                if ws.error.category != e::Category.None { return false; }
                continue;
            }
            if v.kind < m::VARIANT_UNIT || v.kind > m::VARIANT_STRUCT || group == (v.kind == m::VARIANT_UNIT) { return mismatch(ws, at); }
            if v.decode_callable != 0 && v.policies & d::EXPLICIT_WIRE == 0 {
                return w::fail(ws, e::Category.UnsupportedCapability, at, "RON variant adapter needs an explicit wire type");
            }
            layout = v.payload_type;
            if v.kind == m::VARIANT_TUPLE && r.graph.types[layout].kind != m::TUPLE ||
               v.kind == m::VARIANT_STRUCT && r.graph.types[layout].kind != m::STRUCT { return mismatch(ws, at); }
            if (v.kind == m::VARIANT_TUPLE || v.kind == m::VARIANT_STRUCT) && !readable(r.graph.types[layout], ws, at) { return false; }
            token = m::Token { kind: v.kind, a: v.declaration_index, b: id }; break;
        }
        if token.kind == m::ENUM { return w::fail(ws, e::Category.UnknownVariant, at, "unknown RON enum variant"); }
    } else if want == 0 {
        if keyword(word) { return syntax(ws, at, "reserved RON identifier; use r#"); }
        token.kind = if !group { m::UNIT_STRUCT } else if word.len == 0 { m::TUPLE } else { m::TUPLE_STRUCT };
    } else {
        if !paren(want) || !group && want != m::UNIT_STRUCT || group && want == m::UNIT_STRUCT && word.len != 0 { return mismatch(ws, at); }
        if named_kind(want) {
            if word.len == 0 && doc.profile & EXPLICIT_STRUCT_NAMES != 0 { return mismatch(ws, at); }
            let expected = constructor_name(type_name(r.graph, id), ws, at);
            if ws.error.category != e::Category.None { return false; }
            if word.len != 0 {
                let cmp, ok = goose_wire_cbor_keys::bytes_compare(name, expected, ws);
                if !ok || cmp != 0 { return mismatch(ws, at); }
            }
            token.a = id;
        } else if word.len != 0 { return mismatch(ws, at); }
    }
    let declared = id != DYNAMIC && (named_kind(want) || want == m::ENUM);
    if !group {
        if !append_token(doc, ws, token, at, end) { return false; }
        if declared {
            if !identity(doc, ws, index, type_name(r.graph, id), variant, at) { return false; }
        } else if !identity(doc, ws, index, name, variant, at) { return false; }
        return true;
    }
    if declared {
        if !open(r, doc, ws, token, layout, type_name(r.graph, id), variant, at, end) { return false; }
    } else if !open(r, doc, ws, token, layout, name, variant, at, end) { return false; }
    return true;
}
// Explicit Some and newtype variants unwrap one structural layer. An
// implicit Some does not consume that privilege. Wait for the next event
// to distinguish it from an explicit Some or None, even for a field name
// or an empty tuple, before dispatching punctuation to the payload.
// https://docs.rs/crate/ron/0.12.3/source/src/de/mod.rs (deserialize_option)
fn flatten_payload(r: Reader, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, word: const u8[:]) -> bool {
    let outer = ws.frames[ws.frames.len - 1];
    if outer.mark == DYNAMIC || outer.count != 0 || outer.kind != m::SOME && outer.kind != m::VARIANT_NEWTYPE { return true; }
    let at = doc.spans[outer.token].end - 1;
    var payload = outer.mark as u32;
    if outer.kind == m::SOME {
        let item = r.graph.types[payload];
        if item.edge_count != 1 { return mismatch(ws, at); }
        payload = r.graph.edges[item.edge_start];
    }
    loop {
        let kind = r.graph.types[payload].kind;
        let implicit = kind == m::SOME && doc.profile & IMPLICIT_SOME != 0 && word != "Some" && word != "None";
        if !implicit && !paren(kind) { return true; }
        let child, ok = next_type(r, doc, ws, at + 1);
        if !ok || !readable(r.graph.types[child], ws, at) { return false; }
        let inner = m::Token { kind: kind, flags: if implicit { TRANSPARENT } else { FLATTENED },
            a: if named_kind(kind) { child } else { 0 } };
        if !open(r, doc, ws, inner, child, type_name(r.graph, child), "", at, at + 1) { return false; }
        if !implicit { return true; }
        let item = r.graph.types[child];
        if item.edge_count != 1 { return mismatch(ws, at); }
        payload = r.graph.edges[item.edge_start];
    }
}

// Range syntax was added in ron 0.12. The Rust type determines whether a
// compact range is legal, not merely the presence of fields named start/end.
// https://docs.rs/crate/ron/0.12.3/source/src/de/mod.rs (deserialize_struct).
fn range_name(start: bool, end: bool, inclusive: bool) -> const u8[:] {
    if !end { return if start { "RangeFrom" } else { "RangeFull" }; }
    if start { return if inclusive { "RangeInclusive" } else { "Range" }; }
    return if inclusive { "RangeToInclusive" } else { "RangeTo" };
}
fn typed_number(r: Reader, word: const u8[:], id: u32, ws: w::DecodeWorkspace&, at: u64, bound: bool = false) -> m::Token, bool {
    let want = if id == DYNAMIC { 0 as u8 } else { r.graph.types[id].kind };
    var token, valid = numeric(word, if bound { 0 } else { want }, ws, at);
    if valid && bound && want != 0 && token.kind != want && !project_bound(token, want, ws, at) { return token, false; }
    if valid && id != DYNAMIC && r.graph.types[id].capabilities & d::NONZERO != 0 && token.a == 0 && token.b == 0 {
        return token, w::fail(ws, e::Category.Range, at, "expected nonzero RON integer");
    }
    return token, valid;
}
fn range_split(word: const u8[:], ws: w::DecodeWorkspace&, at: u64) -> i64, bool {
    if !w::work(ws, word.len as u64, at) { return -1, false; }
    for i in word.len - 1 {
        if i % 128 == 127 && !w::cancellation_probe(ws, 128, at + i as u64) { return -1, false; }
        if word[i] == '.' && word[i + 1] == '.' { return i, true; }
    }
    return -1, true;
}
fn bounds_literal(r: Reader, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, word: const u8[:], id: u32, split: i64, at: u64, flattened: bool) -> bool {
    let inclusive = word.len - split > 2 && word[split + 2] == '=';
    let right = split + (if inclusive { 3 } else { 2 });
    if inclusive && right == word.len { return syntax(ws, at + right as u64, "inclusive range requires an end"); }
    let name = range_name(split != 0, right != word.len, inclusive);
    let full = name == "RangeFull";
    let kind = if full { m::UNIT_STRUCT } else { m::STRUCT };
    if id != DYNAMIC {
        let item = r.graph.types[id];
        if item.kind != kind || constructor_name(type_name(r.graph, id), ws, at) != name ||
           item.field_count != (if full { 0 } else if split != 0 && right != word.len { 2 } else { 1 }) {
            return mismatch(ws, at);
        }
    }
    let token = m::Token { kind: kind, flags: RANGE_LITERAL, a: if id == DYNAMIC { 0 } else { id } };
    let end = at + word.len as u64;
    if flattened {
        let index = ws.frames[ws.frames.len - 1].token;
        doc.tokens[index].flags |= RANGE_LITERAL;
        if full { return close(r, doc, ws, end) && complete(r, doc, ws, end); }
    } else if full {
        let index = doc.tokens.len as u32;
        if !append_token(doc, ws, token, at, end) { return false; }
        if id == DYNAMIC {
            if !identity(doc, ws, index, name, "", at) { return false; }
        } else if !identity(doc, ws, index, type_name(r.graph, id), "", at) { return false; }
        return complete(r, doc, ws, end);
    } else if id == DYNAMIC {
        if !open(r, doc, ws, token, id, name, "", at, end) { return false; }
    } else if !open(r, doc, ws, token, id, type_name(r.graph, id), "", at, end) { return false; }
    for side in 2 {
        let lo = if side == 0 { 0 } else { right };
        let hi = if side == 0 { split } else { word.len };
        if lo == hi { continue; }
        let offset = at + lo as u64;
        let f .= ws.frames[ws.frames.len - 1]; f.state = 0;
        var field: const u8[:] = if side == 0 { "start" } else { "end" };
        if id != DYNAMIC {
            // ron accepts the historical "last" spelling only for inclusive
            // bounds. A similarly named struct cannot silently acquire fields.
            let declared = r.graph.fields[r.graph.types[id].field_start as i64 + f.count as i64];
            let accepted = if declared.input_length != 0 { d::name(r.graph, declared.input_offset, declared.input_length) }
                           else { d::name(r.graph, declared.name_offset, declared.name_length) };
            if side == 1 && inclusive && accepted == "last" { field = "last"; }
            if accepted != field || declared.policies & d::DESERIALIZE == 0 || declared.policies & d::SKIP_DESERIALIZING != 0 {
                return mismatch(ws, offset);
            }
        }
        if !field_key(r, doc, ws, field, offset, offset) { return false; }
        let child, valid = next_type(r, doc, ws, offset);
        if !valid { return false; }
        if child != DYNAMIC && !readable(r.graph.types[child], ws, offset) { return false; }
        let bound, ok = typed_number(r, word[lo..hi], child, ws, offset, true);
        if !ok || !append_token(doc, ws, bound, offset, at + hi as u64) { return false; }
    }
    return close(r, doc, ws, end) && complete(r, doc, ws, end);
}
fn value(r: Reader, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, word: const u8[:], c: u8, at: u64, end: u64) -> bool {
    // deserialize_byte_buf accepts both byte literals and sequences of u8.
    // A typed list can stream directly into the document's byte arena without
    // an intermediate token per element. Dynamic lists are always sequences.
    // https://docs.rs/crate/ron/0.12.3/source/src/de/mod.rs
    if ws.frames.len > 0 && ws.frames[ws.frames.len - 1].kind == m::BYTES {
        let f .= ws.frames[ws.frames.len - 1];
        if c != 0 || f.state != 0 { return syntax(ws, at, "expected a byte or separator in RON byte list"); }
        if !w::admit_extent(ws, f.count, 1, ws.limits.elements, at, "too many RON bytes") { return false; }
        if f.count >= r.graph.types[f.mark as u32].max_length {
            return w::fail(ws, e::Category.InvalidLength, at, "RON byte list exceeds descriptor length");
        }
        let value, valid = numeric(word, m::U8, ws, at);
        if !valid { return false; }
        let byte: u8[1] = [value.a as u8];
        f.count++; f.state = 3;
        return string_bytes(doc, ws, doc.tokens[f.token].a, byte, at, false);
    }
    // Rust checks compact range syntax before deserializing the flattened
    // fields. Reuse the payload frame already opened by the constructor.
    if c == 0 && ws.frames.len > 0 {
        let f = ws.frames[ws.frames.len - 1];
        if (f.kind == m::STRUCT || f.kind == m::UNIT_STRUCT) && f.count == 0 && f.state == 0 &&
           doc.tokens[f.token].flags & FLATTENED != 0 {
            let split, valid = range_split(word, ws, at);
            if !valid { return false; }
            if split >= 0 { return bounds_literal(r, doc, ws, word, f.mark as u32, split, at, true); }
        }
    }
    let expected, ok = next_type(r, doc, ws, at);
    if !ok { return false; }
    var id = expected;
    var want: u8 = 0;
    while id != DYNAMIC {
        if !readable(r.graph.types[id], ws, at) { return false; }
        want = r.graph.types[id].kind;
        let implicit = want == m::SOME && doc.profile & IMPLICIT_SOME != 0 && word != "Some" && word != "None";
        // Transparent application types have no constructor even when
        // ordinary RON newtypes still use their explicit wrapper.
        let unwrapped = want == m::NEWTYPE && (doc.profile & UNWRAP_NEWTYPES != 0 ||
            r.graph.types[id].capabilities & d::TRANSPARENT != 0);
        if !implicit && !unwrapped { break; }
        let child, valid = wrap(r, doc, ws, want, id, at);
        if !valid { return false; }
        id = child;
    }
    if c == '[' && want == m::BYTES {
        return open(r, doc, ws, m::Token { kind: m::BYTES, a: doc.bytes.len as u64 }, id, "", "", at, end);
    }
    if c == '[' || c == '{' {
        let kind = if c == '[' { m::SEQUENCE } else { m::MAP };
        if want != 0 && want != kind { return mismatch(ws, at); }
        return open(r, doc, ws, m::Token { kind }, id, "", "", at, end);
    }
    if c == '(' { return constructor(r, doc, ws, id, word, true, at, end); }
    if want == m::ENUM { return constructor(r, doc, ws, id, word, false, at, end) && complete(r, doc, ws, end); }
    var token = m::Token { 0 };
    let first = word[0];
    if word == "true" || word == "false" {
        token = m::Token { kind: m::BOOL, a: if first == 't' { 1 } else { 0 } };
    } else if word == "None" { token.kind = m::NONE; }
    else if first == 39 {
        let ch, valid = character(word, false, ws, at);
        if !valid { return false; }
        token = ch;
    } else if first == '"' || word.len >= 2 && (word[..2] == "b\"" || word[..2] == "r\"") ||
              word.len >= 3 && (word[..3] == "br\"" || word[..3] == "br#" || word[..3] == "r#\"" || word[..3] == "r##") {
        let str, valid = string_token(word, doc, ws, at);
        if !valid { return false; }
        token = str;
    } else if first == '+' || first == '-' || first == '.' || first >= '0' && first <= '9' || special(word) ||
              word.len >= 2 && word[0] == 'b' && word[1] == 39 ||
              word.len > 4 && special(word[..3]) && word[3] == '.' ||
              word.len > 7 && special(word[..6]) && word[6] == '.' {
        let split, valid_split = range_split(word, ws, at);
        if !valid_split { return false; }
        if split >= 0 { return bounds_literal(r, doc, ws, word, id, split, at, false); }
        let number, valid = typed_number(r, word, id, ws, at);
        if !valid { return false; }
        token = number;
    } else { return constructor(r, doc, ws, id, word, false, at, end) && complete(r, doc, ws, end); }
    if want != 0 && want != token.kind && !(want == m::SOME && token.kind == m::NONE) { return mismatch(ws, at); }
    if id != DYNAMIC && (want == m::TEXT || want == m::BYTES) {
        let item = r.graph.types[id];
        if token.b < item.min_length || token.b > item.max_length {
            return w::fail(ws, e::Category.InvalidLength, at, "RON string has incorrect byte length");
        }
    }
    return append_token(doc, ws, token, at, end) && complete(r, doc, ws, end);
}
fn punctuation(r: Reader, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, c: u8, at: u64) -> bool {
    if r.p.attribute != 0 || c == '#' && doc.tokens.len == 0 { return attribute(r, doc, ws, "", c, at); }
    if c == '[' || c == '{' || c == '(' { return value(r, doc, ws, "", c, at, at + 1); }
    if ws.frames.len == 0 { return syntax(ws, at, "unexpected RON punctuation"); }
    let f .= ws.frames[ws.frames.len - 1];
    if c == ',' && f.state == 3 { f.state = 0; return true; }
    if c == ':' && f.state == 1 { f.state = 2; return true; }
    if c != closing(f.kind) { return syntax(ws, at, "unexpected delimiter in RON container"); }
    let flattened = doc.tokens[f.token].flags & FLATTENED != 0;
    if !close(r, doc, ws, at + 1) || !complete(r, doc, ws, at + 1) { return false; }
    return !flattened || close(r, doc, ws, at + 1) && complete(r, doc, ws, at + 1);
}
fn event(r: Reader, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, word: const u8[:], c: u8, at: u64) -> bool {
    if doc.profile & UNWRAP_VARIANT_NEWTYPES != 0 && ws.frames.len != 0 && (word.len != 0 || c != 0) &&
       !flatten_payload(r, doc, ws, word) { return false; }
    if word.len > 0 {
        if r.p.attribute != 0 {
            if !attribute(r, doc, ws, word, 0, r.p.start) { return false; }
        } else if c == '(' { return value(r, doc, ws, word, c, r.p.start, at + 1); }
        else if c == ':' && ws.frames.len != 0 && ws.frames[ws.frames.len - 1].kind != m::MAP {
            return field_key(r, doc, ws, word, r.p.start, r.p.end);
        } else if !value(r, doc, ws, word, 0, r.p.start, r.p.end) { return false; }
    }
    return c == 0 || punctuation(r, doc, ws, c, at);
}
