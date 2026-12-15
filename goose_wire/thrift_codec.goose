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
import thrift_value;
import thrift_keys;

fn collection_types(s: Schema&, t: TypeDef, count: u64) -> Collection {
    return Collection { if t.kind == MAP { s.types[t.key].kind } else { STOP }, s.types[t.value].kind, count };
}
struct Node {
    container: Container, id: i64, token: u32, base: i64
}
fn decode_node(input: const u8[:], r: Reader&, doc: a::DocumentOwner&, s: Schema&, id: i64,
               field: Field, unknown: Unknown) -> bool {
    var stack: Node[>..<] = [];
    var f = field;
    var type_id = id;
    var key = false;
    loop {
        if f.kind != STOP {
            let start = r.at as u64;
            let t = descriptor(s, type_id, f.kind);
            if t.kind != f.kind { return mismatch(r.ws, start, "Thrift type disagrees with schema"); }
            if compound(f.kind) {
                var c = Container { f.kind };
                if !open_container(input, r, c, stack.len as u32) { return false; }
                var token = m::Token { kind: m::MAP, flags: f.kind };
                if f.kind != STRUCT {
                    let h = c.header;
                    if type_id != RAW {
                        let expected = collection_types(s, t, h.count);
                        if !(r.protocol == Protocol.Compact && f.kind == MAP && h.count == 0) && (h.key != expected.key || h.value != expected.value) {
                            return mismatch(r.ws, start, "Thrift element type disagrees with schema");
                        }
                        token.a = expected.key; token.b = expected.value;
                    } else { token.a = h.key; token.b = h.value; }
                    if f.kind != MAP { token.kind = m::SEQUENCE; }
                    token.c = h.count;
                }
                let node = Node { c, type_id, doc.tokens.len as u32, r.ws.indices.len };
                if !w::reserve(r.ws, storage_size(node), start) || !a::append_span(doc, r.ws, token, start, r.at as u64) { return false; }
                stack.push(node);
            } else if !scalar(input, r, doc, f, t, type_id == RAW, key) { return false; }
        }
        if stack.len == 0 { return true; }
        let top = stack.len - 1;
        let at = r.at as u64;
        let child, is_key, valid = next_child(input, r, stack[top].container);
        if !valid { return false; }
        let node = stack[top];
        let t = descriptor(s, node.id, node.container.kind);
        f = child;
        key = is_key;
        if f.kind == STOP {
            if t.kind == STRUCT {
                // Check cardinality on the wire, before unknown arms disappear
                // from the projection. A skipped exception isn't void success.
                if !required(s, t, node.container.position, r.ws, node.base, at) ||
                   !release_ids(r.ws, node.base, at) { return false; }
                if node.container.position != 0 && doc.tokens[node.token].c == 0 &&
                   (t.shape == Shape.Union || t.shape == Shape.Result || t.shape == Shape.VoidResult) {
                    return w::fail(r.ws, e::Category.MissingField, at, "no recognized Thrift union or result arm");
                }
            }
            doc.tokens[node.token].next = doc.tokens.len as u32;
            if !distinct(doc, node.token, s, t, r.ws) { return false; }
            if !a::close_span(doc, r.ws, node.token, r.at as u64) || !w::release_scratch(r.ws, storage_size(node), at) { return false; }
            stack.pop();
        } else if t.kind == STRUCT {
            if !record_id(r.ws, node.base, f.id, at) { return false; }
            let member, found = lookup(s, t, f.id, "", r.ws);
            if !found { return false; }
            if node.id != RAW && member == RAW && unknown != Unknown.Preserve {
                if unknown == Unknown.Reject { return w::fail(r.ws, e::Category.UnknownField, at, "unknown Thrift field id"); }
                if !skip(input, r, f, stack.len as u32) { return false; }
                f = Field {};
                continue;
            }
            if member == RAW {
                if !leaf(doc, r, token_for(I16, f.id), at) { return false; }
                type_id = RAW;
            } else {
                let definition = s.fields[member];
                if !text_leaf(doc, r, spelling(s, definition.name), at) { return false; }
                type_id = definition.type_id;
            }
            doc.tokens[node.token].c++;
        } else { type_id = if key { t.key } else { t.value }; }
    }
}
fn unwrap(doc: a::DocumentOwner&, index: u32, ws: w::DecodeWorkspace&, depth: u32) -> u32, bool {
    var i = index;
    while doc.tokens[i].kind == m::SOME || doc.tokens[i].kind == m::NEWTYPE {
        if !w::admit_depth(ws, depth, i - index + 1, i) || !w::work(ws, 1, i) { return index, false; }
        i++;
    }
    return i, true;
}
fn infer(doc: a::DocumentOwner&, index: u32) -> u8 {
    let token = doc.tokens[index];
    if doc.format == m::Format.Thrift && compact_code(token.flags) != 0 { return token.flags; }
    if token.kind == m::BOOL { return BOOL; }
    if token.kind == m::TEXT || token.kind == m::BYTES { return STRING; }
    if token.kind == m::I8 { return BYTE; }
    if token.kind == m::I16 { return I16; }
    if token.kind == m::I32 { return I32; }
    if token.kind == m::I64 { return I64; }
    if token.kind == m::F32 || token.kind == m::F64 { return DOUBLE; }
    if token.kind == m::SEQUENCE || token.kind == m::TUPLE { return LIST; }
    if token.kind == m::MAP { return MAP; }
    if token.kind == m::STRUCT { return STRUCT; }
    return STOP;
}
fn output_member(doc: a::DocumentOwner&, index: u32, s: Schema&, t: TypeDef, raw: bool, unknown: Unknown,
                 ws: w::DecodeWorkspace&) -> i16, i64, bool {
    let key = doc.tokens[index];
    if key.kind == m::TEXT && !raw {
        let member, ok = lookup(s, t, 0, payload(doc, key), ws);
        if !ok || member == RAW || key.b == 0 { return 0, RAW, w::fail(ws, e::Category.UnknownField, index, "unknown Thrift field name"); }
        let f = s.fields[member];
        return f.id as i16, f.type_id, true;
    }
    let number, valid = numeric(doc, key, ws);
    if !valid || !fits(I16, number) { return 0, RAW, w::fail(ws, e::Category.Range, index, "Thrift field id must fit i16"); }
    let member, ok = lookup(s, t, number as i32, "", ws);
    if !ok { return 0, RAW, false; }
    if member != RAW { return number as i16, s.fields[member].type_id, true; }
    if !raw && unknown != Unknown.Preserve { return 0, RAW, w::fail(ws, e::Category.UnknownField, index, "undeclared Thrift output field"); }
    return number as i16, RAW, true;
}
recursive fn encode_node(p: Writer&, doc: a::DocumentOwner&, position: u32, s: Schema&, id: i64, kind: u8,
                         unknown: Unknown, depth: u32, key: bool = false) -> bool {
    if !w::work(p.ws, 1, position) { return false; }
    let index, ok = unwrap(doc, position, p.ws, depth);
    if !ok { return false; }
    let token = doc.tokens[index];
    let t = descriptor(s, id, kind);
    if !compound(t.kind) { return write_scalar(p, s, doc, index, t, id == RAW, key); }
    if !enter(p.ws, depth, index) { return false; }
    var child = index + 1;
    if t.kind == STRUCT {
        if !m::associative(token.kind) { return mismatch(p.ws, index, "expected Thrift record"); }
        if !w::admit_extent(p.ws, 0, token.c, p.ws.limits.members, index, "Thrift member limit") || !punctuation(p, '{') { return false; }
        let saved = w::mark(p.ws);
        var previous: i16 = 0;
        var count: u64 = 0;
        while child < token.next {
            let number, inner, valid = output_member(doc, child, s, t, id == RAW, unknown, p.ws);
            if !valid { return false; }
            let pos = doc.tokens[child].next;
            child = doc.tokens[pos].next;
            let value, good = unwrap(doc, pos, p.ws, depth + 1);
            if !good { return false; }
            if doc.tokens[value].kind == m::NONE && inner != RAW { continue; }
            if !record_id(p.ws, saved.indices, number, pos) { return false; }
            let k = if inner == RAW { infer(doc, value) } else { s.types[inner].kind };
            if k == BOOL && doc.tokens[value].kind != m::BOOL { return mismatch(p.ws, value, "expected Thrift bool"); }
            if !write_field(p, previous, number, k, doc.tokens[value].a != 0, count == 0) { return false; }
            if !(p.protocol == Protocol.Compact && k == BOOL) && !encode_node(p, doc, value, s, inner, k, unknown, depth + 1) { return false; }
            if !punctuation(p, '}') { return false; }
            previous = number; count++;
        }
        return required(s, t, count, p.ws, saved.indices, index) && w::restore(p.ws, saved) && write_stop(p);
    }
    if (t.kind == MAP && token.kind != m::MAP) || (t.kind != MAP && token.kind != m::SEQUENCE && token.kind != m::TUPLE && token.kind != m::TUPLE_STRUCT) {
        return mismatch(p.ws, index, "expected matching Thrift collection");
    }
    var h = Collection { count: token.c };
    if id != RAW { h = collection_types(s, t, token.c); }
    else if doc.format == m::Format.Thrift {
        if token.a > UUID || token.b > UUID { return mismatch(p.ws, index, "invalid Thrift collection metadata"); }
        h.key = token.a as u8; h.value = token.b as u8;
    } else if token.c > 0 {
        if t.kind == MAP { h.key = infer(doc, child); h.value = infer(doc, doc.tokens[child].next); }
        else { h.value = infer(doc, child); }
    }
    if !write_collection(p, t.kind, h) { return false; }
    for i in token.c {
        if (t.kind != MAP || i > 0) && !punctuation(p, ',') { return false; }
        if t.kind == MAP {
            if !encode_node(p, doc, child, s, t.key, h.key, unknown, depth + 1, true) || !punctuation(p, ':') { return false; }
            child = doc.tokens[child].next;
        }
        if !encode_node(p, doc, child, s, t.value, h.value, unknown, depth + 1) { return false; }
        child = doc.tokens[child].next;
    }
    return distinct(doc, index, s, t, p.ws) && (t.kind != MAP || punctuation(p, '}')) && punctuation(p, ']');
}
