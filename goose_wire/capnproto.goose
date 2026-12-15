// Schema projection, not a self-describing wire format. Structs and groups
// map to named model structs, unions to their active field, enum ordinals to
// UInt16 (including unknown ordinals), and capability indices to UInt32.
// Null pointers stay None by default to preserve presence. AnyPointer is an
// unframed single-segment image including its pointer word. For lossless
// forwarding of fields unknown to a schema, use the direct view/copy API.
namespace goose_wire_capnproto;
import std;
import model;
import error;
import workspace;
import tape;
import decode;
import capnproto_schema;
namespace m = goose_wire_model;
namespace w = goose_wire_workspace;
namespace e = goose_wire_error;
namespace t = goose_wire_tape;
namespace d = goose_wire_decode;

fn model_kind(tag: u16) -> u8 {
    if tag == T_VOID { return m::UNIT; }
    if tag == T_BOOL { return m::BOOL; }
    if tag >= T_INT8 && tag <= T_INT64 { return m::I8 + (tag - T_INT8) as u8; }
    if tag >= T_UINT8 && tag <= T_UINT64 { return m::U8 + (tag - T_UINT8) as u8; }
    if tag == T_FLOAT32 { return m::F32; }
    if tag == T_FLOAT64 { return m::F64; }
    if tag == T_ENUM { return m::U16; }
    if tag == T_INTERFACE { return m::U32; }
    if tag == T_TEXT { return m::TEXT; }
    if tag == T_DATA || tag == T_ANY { return m::BYTES; }
    if tag == T_LIST { return m::SEQUENCE; }
    return m::STRUCT;
}
fn append_leaf(doc: t::DocumentOwner&, kind: u8, a: u64, b: u64, ws: w::DecodeWorkspace&) -> bool {
    if doc.tokens.len >= 0xFFFFFFFF { return limited(ws, 0, "too many projected tokens"); }
    return t::append(doc, ws, m::Token { kind: kind, next: doc.tokens.len as u32 + 1, a: a, b: b });
}
fn append_span(doc: t::DocumentOwner&, kind: u8, bytes: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    let at = doc.bytes.len as u64;
    if bytes.len as u64 > ws.limits.string_bytes { return limited(ws, 0, "projected byte span exceeds limit"); }
    return t::append_bytes(doc, ws, bytes, 0, kind == m::TEXT) && append_leaf(doc, kind, at, bytes.len as u64, ws);
}
fn append_scalar(doc: t::DocumentOwner&, tag: u16, data: u64, ws: w::DecodeWorkspace&) -> bool {
    if tag >= T_INT8 && tag <= T_INT64 {
        let size = width(tag);
        if data >> (size - 1) != 0 { return append_leaf(doc, model_kind(tag), data | ~mask(size), 0xFFFFFFFFFFFFFFFF, ws); }
    }
    return append_leaf(doc, model_kind(tag), data, 0, ws);
}
struct Transfer {
    value: View, node: Node = Node { 0 }, child: Type = Type { 0 },
    token: u32 = 0, index: u32 = 0, count: u32 = 0, next: u32 = 0,
    seen: i64 = 0, selected: bool = false
}
fn push_transfer(stack: Transfer[>..<]&, frame: Transfer, ws: w::DecodeWorkspace&) -> bool {
    if !w::admit_depth(ws, stack.len as u64, 1, 0) || !w::reserve(ws, 144, 0) { return false; }
    stack.push(frame);
    return true;
}
fn source_reader(s: Schema&, r: Reader&, value: View) -> Reader& {
    if value.owner == s.source.identity { return s.source; }
    return r;
}
fn project_object(s: Schema&, r: Reader&, value: View, spec: Type, stack: Transfer[>..<]&, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) -> bool {
    if !accepts(spec, value) { return mismatch(ws, "object disagrees with declared field type"); }
    if value.kind == Kind.Null { return append_leaf(doc, m::NONE, 0, 0, ws); }
    var source: Reader& = source_reader(s, r, value);
    if spec.tag == T_INTERFACE { return append_leaf(doc, m::U32, value.capability, 0, ws); }
    if spec.tag == T_ANY {
        var b = Builder {};
        if !init_arena(b, ws, Options { raw: true, nesting_limit: r.options.nesting_limit, capability_count: r.options.capability_count }) { return false; }
        // Resolving the default itself may already have spent message words
        // in this step. Its opaque descendants must fit what remains.
        let held = source.remaining - min(source.remaining, r.remaining);
        source.remaining -= held;
        defer { source.remaining += held; }
        let ok = copy_tree(source, value, b, root_slot(b), false, ws) && append_span(doc, m::BYTES, b.bytes, ws);
        return discard(b, ws) && ok;
    }
    if spec.tag == T_TEXT || spec.tag == T_DATA {
        let bytes, ok = blob(source, value, spec.tag == T_TEXT, ws);
        return ok && append_span(doc, model_kind(spec.tag), bytes, ws);
    }
    var frame = Transfer { value: value, token: doc.tokens.len as u32 };
    var count: u64 = 0;
    if spec.tag == T_LIST {
        if spec.child >= s.types.len { return misuse(ws, "invalid list type index"); }
        frame.child = s.types[spec.child];
        if !accepts_list(frame.child.tag, value) { return mismatch(ws, "incompatible list type"); }
        if value.count > ws.limits.elements { return limited(ws, value.at, "list exceeds element limit"); }
        frame.count = value.count; count = value.count;
    } else {
        let node, ok = find_node(s, spec.id, ws);
        if !ok { return false; }
        if node.group != (spec.tag == T_GROUP) { return mismatch(ws, "incorrect struct/group reference"); }
        frame.node = node; frame.count = node.count;
        count = node.count;
        if node.discriminants != 0 {
            let disc, read = bits(source, value, node.discriminant_offset, 16, ws);
            if !read { return false; }
            if disc >= node.discriminants { return w::fail(ws, e::Category.UnknownVariant, value.at as u64, "unknown union discriminant"); }
            count = count - node.discriminants + 1;
        }
    }
    return t::append(doc, ws, m::Token { kind: model_kind(spec.tag), a: spec.id, c: count }) && push_transfer(stack, frame, ws);
}
fn project(s: Schema&, r: Reader&, id: u64, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, defaults: bool) -> bool {
    let value, valid = message_root(r, ws, defaults);
    if !valid { return false; }
    var stack: Transfer[>..<] = [];
    if !project_object(s, r, value, Type { T_STRUCT, id }, stack, doc, ws) { return false; }
    while stack.len != 0 {
        let at = stack.len - 1;
        let frame = stack[at];
        if !step(ws, frame.value.at) { return false; }
        if frame.index == frame.count {
            doc.tokens[frame.token].next = doc.tokens.len as u32;
            stack.pop();
            if !w::release_scratch(ws, 144, 0) { return false; }
            continue;
        }
        stack[at].index++;
        var source: Reader& = source_reader(s, r, frame.value);
        // Defaults borrow the schema's storage, not an extra traversal
        // allowance. Limit nested pointer reads to the remaining message
        // budget and debit both readers for words actually followed.
        let separate = defaults && s.source.identity != r.identity;
        let available = if separate { min(s.source.remaining, r.remaining) } else { 0 };
        let held = s.source.remaining - available;
        if separate { s.source.remaining = available; }
        defer {
            if separate {
                r.remaining -= available - s.source.remaining;
                s.source.remaining += held;
            }
        }
        if frame.value.kind == Kind.Struct {
            let field = s.fields[frame.node.first + frame.index];
            let present, active_ok = active(source, frame.value, field, ws);
            if !active_ok { return false; }
            if !present { continue; }
            if !append_span(doc, m::TEXT, field_name(s, field), ws) { return false; }
            if scalar(field.spec.tag) {
                let data, ok = read_field(source, frame.value, field, ws);
                if !ok || !append_scalar(doc, field.spec.tag, data, ws) { return false; }
            } else {
                let item, ok = read_pointer(source, frame.value, field, ws, defaults);
                if !ok || !project_object(s, r, item, field.spec, stack, doc, ws) { return false; }
            }
        } else if scalar(frame.child.tag) {
            if frame.child.tag == T_VOID {
                if !append_leaf(doc, m::UNIT, 0, 0, ws) { return false; }
            } else {
                let data, ok = list_bits(source, frame.value, frame.index, width(frame.child.tag), ws);
                if !ok || !append_scalar(doc, frame.child.tag, data, ws) { return false; }
            }
        } else if frame.child.tag == T_STRUCT {
            let item, ok = element(frame.value, frame.index, ws);
            if !ok || !project_object(s, r, item, frame.child, stack, doc, ws) { return false; }
        } else {
            let item, ok = list_pointer(source, frame.value, frame.index, ws);
            if !ok || !project_object(s, r, item, frame.child, stack, doc, ws) { return false; }
        }
    }
    return true;
}
// Project an already-open direct or streamed reader. The caller retains the
// image and schema, and can continue reading both under their original budgets.
fn project_document(s: Schema&, r: Reader&, id: u64, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&,
                    defaults: bool = false) -> bool {
    if ws.state != m::State.Complete || !live(r, r.identity, ws) {
        return misuse(ws, "projection requires an opened message");
    }
    return t::begin(doc, ws, m::Domain.Model, id) && publish_projection(s, r, id, doc, ws, defaults);
}
fn publish_projection(s: Schema&, r: Reader&, id: u64, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&, defaults: bool) -> bool {
    if !root_schema(s, id, ws) { return false; }
    ws.state = m::State.Active;
    let saved = w::mark(ws);
    let profile = s.source.options;
    if defaults {
        s.source.options.nesting_limit = min(profile.nesting_limit, r.options.nesting_limit);
        s.source.options.capability_count = min(profile.capability_count, r.options.capability_count);
    }
    let ok = project(s, r, id, doc, ws, defaults);
    s.source.options = profile;
    if !w::restore(ws, saved) || !ok || !t::finalize(doc, ws) {
        t::reset(doc, ws);
        return false;
    }
    ws.state = m::State.Complete;
    return true;
}
fn parse_document(input: const u8[:], request: const u8[:], id: u64, doc: t::DocumentOwner&, ws: w::DecodeWorkspace&,
                  options: Options = Options {}, defaults: bool = false) -> bool {
    if !start_operation(ws, options) || !t::begin(doc, ws, m::Domain.Model, id) { return false; }
    var stream = Stream {};
    if options.packed {
        init_stream(stream, ws, options);
        if !unpack_frame(stream, input, ws) { return false; }
    }
    let image: const u8[:] = if options.packed { stream.bytes[..] } else { input };
    var r = Reader { input: image };
    let opened = if options.packed { open_stream(r, stream, ws) }
                 else { w::admit_input(ws, input.len as u64, 0) && indexed(r, ws, options) };
    var schema_reader = Reader { input: request };
    var s = Schema { source: schema_reader };
    var ok = opened && load_schema(s, ws) && publish_projection(s, r, id, doc, ws, defaults);
    if s.loaded && !release_schema(s, ws) { ok = false; }
    if opened && !close(r, ws) { ok = false; }
    if options.packed && !discard(stream, ws) { ok = false; }
    return ok;
}

fn scalar_data(value: t::ValueRef, tag: u16, ws: w::DecodeWorkspace&) -> u64, bool {
    let token, ok = t::read(value, ws);
    if !ok { return 0, false; }
    let expected = model_kind(tag);
    if token.kind == expected {
        if !m::scalar_payload_valid(token) { return 0, w::fail(ws, e::Category.Range, 0, "invalid scalar payload"); }
        if tag == T_INTERFACE { return token.a, true; }
        return token.a & mask(width(tag)), true;
    }
    if tag == T_ENUM && token.kind == m::VARIANT_UNIT {
        if token.a > 65535 { return 0, w::fail(ws, e::Category.Range, 0, "enum ordinal exceeds UInt16"); }
        return token.a, true;
    }
    if (tag < T_INT8 || tag > T_UINT64) && tag != T_ENUM && tag != T_INTERFACE {
        return 0, mismatch(ws, "scalar token does not match Cap'n Proto type");
    }
    let saved = w::mark(ws);
    let cursor, made = d::make(value, ws);
    var data: u64 = 0; var read = false;
    if made {
        if tag >= T_INT8 && tag <= T_INT64 {
            let number, valid = d::signed(cursor, ws, width(tag));
            data = (number as! u64) & mask(width(tag)); read = valid;
        } else {
            let number, valid = d::unsigned(cursor, ws, if tag == T_INTERFACE { 32 } else { width(tag) });
            data = number; read = valid;
        }
    }
    return data, w::restore(ws, saved) && read;
}
fn copy_any(b: Builder&, slot: Slot, spec: Type, data: const u8[:], ws: w::DecodeWorkspace&) -> bool {
    if data.len as u64 > ws.limits.string_bytes || !w::reserve(ws, data.len as u64, 0) {
        return limited(ws, 0, "AnyPointer image exceeds budget");
    }
    // Tape bytes are grow-shrink storage; a stable borrowed Reader needs a
    // grow-only owner. This copy is confined to opaque AnyPointer fields.
    var stable: u8[>..] = [];
    var at: i64 = 0;
    var ok = true;
    while at < data.len {
        let end = at + min(256, data.len - at);
        if !step(ws, at, (end - at) as u64) { ok = false; break; }
        stable.append(data[at..end]); at = end;
    }
    var reader = Reader { input: stable };
    var options = b.options; options.raw = true; options.packed = false;
    ok = ok && indexed(reader, ws, options);
    if ok {
        ws.state = m::State.Active;
        let item, read = root(reader, ws);
        if read && !accepts(spec, item) { ok = mismatch(ws, "AnyPointer constraint violated"); }
        else { ok = read && copy_tree(reader, item, b, slot, false, ws); }
        if !close(reader, ws) { ok = false; }
    }
    return w::release_scratch(ws, data.len as u64, 0) && ok;
}
fn build_object(s: Schema&, b: Builder&, slot: Slot, inline_value: View, spec: Type, value: t::ValueRef,
                stack: Transfer[>..<]&, ws: w::DecodeWorkspace&) -> bool {
    let token, valid = t::read(value, ws);
    if !valid { return false; }
    if token.kind == m::NONE || token.kind == m::NULL {
        if inline_value.kind != Kind.Null { return mismatch(ws, "inline structs cannot be null"); }
        return clear(b, slot, ws);
    }
    if spec.tag == T_INTERFACE {
        let index, ok = scalar_data(value, spec.tag, ws);
        return ok && set_capability(b, slot, index as u32, ws);
    }
    if spec.tag == T_TEXT || spec.tag == T_DATA || spec.tag == T_ANY {
        if token.kind != model_kind(spec.tag) { return mismatch(ws, "expected Text or Bytes payload"); }
        let bytes, ok = t::bytes(value, ws);
        if !ok { return false; }
        if spec.tag == T_ANY { return copy_any(b, slot, spec, bytes, ws); }
        return set_blob(b, slot, bytes, spec.tag == T_TEXT, ws);
    }
    if token.c > 0xFFFFFFFF { return limited(ws, 0, "container count exceeds addressable range"); }
    var frame = Transfer { value: inline_value, token: value.index, count: token.c as u32, next: value.index + 1, seen: ws.indices.len };
    if spec.tag == T_LIST {
        if token.kind != m::SEQUENCE && token.kind != m::TUPLE && token.kind != m::TUPLE_STRUCT { return mismatch(ws, "expected sequence for list"); }
        if token.c > ws.limits.elements { return limited(ws, 0, "too many list elements"); }
        if spec.child >= s.types.len { return misuse(ws, "invalid list type index"); }
        frame.child = s.types[spec.child];
        var layout = Layout {};
        if frame.child.tag == T_STRUCT {
            let node, ok = find_node(s, frame.child.id, ws);
            if !ok { return false; }
            layout = node.layout;
        }
        let list, made = init_list(b, slot, element_code(frame.child.tag), frame.count, ws, layout);
        if !made { return false; }
        frame.value = list;
    } else {
        if token.kind != m::STRUCT && token.kind != m::MAP { return mismatch(ws, "expected named struct or map"); }
        if token.c > ws.limits.members { return limited(ws, 0, "too many struct fields"); }
        let node, ok = find_node(s, spec.id, ws);
        if !ok { return false; }
        if node.group != (spec.tag == T_GROUP) { return mismatch(ws, "incorrect struct/group reference"); }
        frame.node = node;
        if inline_value.kind == Kind.Null {
            let object, made = init_struct(b, slot, node.layout, ws);
            if !made { return false; }
            frame.value = object;
        }
        if !w::reserve_array(ws, node.count, 4, 0) { return false; }
        for i in node.count {
            if !step(ws, 0) { return false; }
            ws.indices.push(0);
        }
    }
    return push_transfer(stack, frame, ws);
}
fn build_tape(s: Schema&, b: Builder&, id: u64, root_value: t::ValueRef, ws: w::DecodeWorkspace&) -> bool {
    var stack: Transfer[>..<] = [];
    if !build_object(s, b, root_slot(b), View {}, Type { T_STRUCT, id }, root_value, stack, ws) { return false; }
    while stack.len != 0 {
        let at = stack.len - 1;
        let frame = stack[at];
        if !step(ws, frame.value.at) { return false; }
        if frame.index == frame.count {
            let used = ws.indices.len - frame.seen;
            ws.indices.resize(frame.seen, 0); stack.pop();
            if !w::release_scratch(ws, 144 + used as u64 * 4, 0) { return false; }
            continue;
        }
        stack[at].index++;
        var child = t::ValueRef { root_value.owner, root_value.epoch, frame.next };
        var field = Field { frame.child };
        let is_struct = frame.value.kind == Kind.Struct;
        if is_struct {
            let key, named = t::read(child, ws);
            if !named { return false; }
            if key.kind != m::TEXT { return mismatch(ws, "Cap'n Proto field name must be text"); }
            let name, got = t::bytes(child, ws);
            if !got { return false; }
            let index, found = find_field(s, frame.node, name, ws);
            if !found { return false; }
            field = s.fields[index];
            let mark = frame.seen + (index - frame.node.first);
            if ws.indices[mark] != 0 || (frame.selected && field.discriminant != NOT_UNION) {
                return w::fail(ws, e::Category.DuplicateField, 0, "duplicate field or conflicting union alternatives");
            }
            ws.indices[mark] = 1;
            if field.discriminant != NOT_UNION { stack[at].selected = true; }
            child.index = key.next;
        }
        let token, ok = t::read(child, ws);
        if !ok { return false; }
        stack[at].next = token.next;
        if scalar(field.spec.tag) {
            let data, read = scalar_data(child, field.spec.tag, ws);
            if !read { return false; }
            if is_struct {
                if !set_field(b, frame.value, field, data, ws) { return false; }
            } else if !set_list_bits(b, frame.value, frame.index, data, ws) { return false; }
            continue;
        }
        var slot = root_slot(b); var inline_value = View {};
        if is_struct {
            if field.spec.tag == T_GROUP {
                if !select_field(b, frame.value, field, ws) { return false; }
                inline_value = frame.value;
            } else {
                let target, selected = field_slot(b, frame.value, field, ws);
                if !selected { return false; }
                slot = target;
            }
        } else {
            let item, got = element(frame.value, frame.index, ws);
            if !got { return false; }
            if field.spec.tag == T_STRUCT { inline_value = item; }
            else {
                let target, located = pointer_slot(item, 0, ws);
                if !located { return false; }
                slot = target;
            }
        }
        if !build_object(s, b, slot, inline_value, field.spec, child, stack, ws) { return false; }
    }
    return true;
}
fn write_value(value: t::ValueRef, request: const u8[:], id: u64, out: u8[>..<]&, ws: w::DecodeWorkspace&,
               options: Options = Options {}, canonical: bool = false) -> bool {
    var b = Builder {};
    let saved = w::mark(ws);
    if !begin(b, ws, options) { return false; }
    var schema_reader = Reader { input: request };
    var s = Schema { source: schema_reader };
    var ok = load_schema(s, ws);
    if ok {
        ok = root_schema(s, id, ws) && build_tape(s, b, id, value, ws);
        if !release_schema(s, ws) { ok = false; }
    }
    if !ok {
        discard(b, ws);
        w::restore(ws, saved);
        return false;
    }
    return finish(b, out, ws, canonical);
}
