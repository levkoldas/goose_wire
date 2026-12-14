namespace goose_wire_postcard;
import std;
import model;
import error;
import workspace;
import tape;
import descriptor;
import integer;
import unicode;

// Stable Postcard 1.x: https://postcard.jamesmunns.com/wire-format
// Model widths and identities come only from the caller's descriptor graph.
fn read_byte(data: const u8[:], cursor: i64&, ws: goose_wire_workspace::DecodeWorkspace&) -> u8, bool {
    if cursor >= data.len {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.UnexpectedEnd, cursor as u64, "truncated Postcard value");
        return 0, false;
    }
    if !goose_wire_workspace::work(ws, 1, cursor as u64) || !goose_wire_workspace::admit_input(ws, 1, cursor as u64) { return 0, false; }
    let value = data[cursor];
    cursor++;
    return value, true;
}
fn write_byte(out: u8[>..<]&, value: u8, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::admit_native_bytes(ws, out.len as u64, 1, out.len as u64) { return false; }
    if ws.output_is_scratch {
        if !goose_wire_workspace::work(ws, 1, out.len as u64) ||
           !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.ByteSpool, 1, out.len as u64) { return false; }
    } else {
        if !goose_wire_model::within(ws.accounting.output_bytes, 1, ws.limits.output_bytes) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, out.len as u64, "Postcard output budget exceeded");
        }
        if !goose_wire_workspace::work(ws, 1, out.len as u64) { return false; }
        ws.accounting.output_bytes++;
    }
    out.push(value);
    return true;
}
fn read_varint(data: const u8[:], cursor: i64&, bits: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_integer::UInt128, bool {
    var result = goose_wire_integer::UInt128 { 0, 0 };
    var shift: u32 = 0;
    while shift < bits {
        let byte, ok = read_byte(data, cursor, ws);
        if !ok { return result, false; }
        let payload = (byte & 127) as u64;
        let remaining = bits - shift;
        if remaining < 7 && payload >= (1 as u64 << remaining) {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, (cursor - 1) as u64, "varint payload exceeds declared width");
            return result, false;
        }
        let limb = goose_wire_integer::shift_left(goose_wire_integer::UInt128 { payload, 0 }, shift);
        result.lo |= limb.lo;
        result.hi |= limb.hi;
        if byte & 128 == 0 { return result, true; }
        shift += 7;
    }
    goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, (cursor - 1) as u64, "varint exceeds declared byte bound");
    return result, false;
}
fn write_varint(out: u8[>..<]&, value: goose_wire_integer::UInt128, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var remaining = value;
    loop {
        let payload = (remaining.lo & 127) as u8;
        remaining = goose_wire_integer::shift_right(remaining, 7);
        let more = remaining.lo != 0 || remaining.hi != 0;
        if !write_byte(out, payload | (if more { 128 as u8 } else { 0 as u8 }), ws) { return false; }
        if !more { return true; }
    }
}
fn width(kind: u8) -> u32 {
    if kind == goose_wire_model::I8 || kind == goose_wire_model::U8 { return 8; }
    if kind == goose_wire_model::I16 || kind == goose_wire_model::U16 { return 16; }
    if kind == goose_wire_model::I32 || kind == goose_wire_model::U32 { return 32; }
    if kind == goose_wire_model::I64 || kind == goose_wire_model::U64 { return 64; }
    return 128;
}
fn signed_kind(kind: u8) -> bool { kind >= goose_wire_model::I8 && kind <= goose_wire_model::I128 }
fn integer_kind(kind: u8) -> bool { kind >= goose_wire_model::I8 && kind <= goose_wire_model::U128 }
fn read_count(data: const u8[:], cursor: i64&, ws: goose_wire_workspace::DecodeWorkspace&) -> u64, bool {
    let value, ok = read_varint(data, cursor, 64, ws);
    return value.lo, ok;
}
fn bounds(item: const goose_wire_descriptor::TypeDescriptor&, count: u64, ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> bool {
    if count < item.min_length || count > item.max_length {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, offset, "Postcard length outside descriptor bounds");
    }
    return true;
}
fn payload_bounds(item: const goose_wire_descriptor::TypeDescriptor&, count: u64, ws: goose_wire_workspace::DecodeWorkspace&, offset: u64) -> bool {
    if !bounds(item, count, ws, offset) { return false; }
    if count > ws.limits.string_bytes {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, offset, "Postcard string byte limit exceeded");
    }
    return true;
}
fn decode_char(bytes: const u8[:], length: u64, token: goose_wire_model::Token&, ws: goose_wire_workspace::DecodeWorkspace&, start: u64) -> bool {
    let scalar, at, valid = goose_wire_unicode::scan_scalar(bytes, 0);
    if !valid || at as u64 != length {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, start + at as u64, "Char requires exactly one UTF8 scalar");
    }
    token.a = scalar;
    return true;
}
fn scalar_decode(data: const u8[:], cursor: i64&, item: const goose_wire_descriptor::TypeDescriptor&, token: goose_wire_model::Token&,
                 owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let kind = item.kind;
    if kind == goose_wire_model::UNIT || kind == goose_wire_model::UNIT_STRUCT { return true; }
    if kind == goose_wire_model::BOOL || kind == goose_wire_model::I8 || kind == goose_wire_model::U8 {
        let byte, ok = read_byte(data, cursor, ws);
        if !ok { return false; }
        if kind == goose_wire_model::BOOL && byte > 1 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, (cursor - 1) as u64, "invalid boolean discriminant"); }
        if kind == goose_wire_model::I8 {
            let signed = goose_wire_integer::from_i64((byte as! i8) as i64);
            token.a = signed.lo; token.b = signed.hi;
        } else { token.a = byte; }
        return true;
    }
    if integer_kind(kind) {
        let bits, ok = read_varint(data, cursor, width(kind), ws);
        if !ok { return false; }
        if signed_kind(kind) {
            let value = goose_wire_integer::zigzag_decode(bits);
            token.a = value.lo; token.b = value.hi;
        } else { token.a = bits.lo; token.b = bits.hi; }
        return true;
    }
    if kind == goose_wire_model::F32 || kind == goose_wire_model::F64 {
        let count: u32 = if kind == goose_wire_model::F32 { 4 } else { 8 };
        var shift: u32 = 0;
        for i in count {
            let byte, ok = read_byte(data, cursor, ws);
            if !ok { return false; }
            token.a |= (byte as u64) << shift;
            shift += 8;
        }
        return true;
    }
    if kind == goose_wire_model::CHAR || kind == goose_wire_model::TEXT || kind == goose_wire_model::BYTES {
        let prefix = cursor as u64;
        let count, ok = read_count(data, cursor, ws);
        if !ok || !payload_bounds(item, count, ws, prefix) { return false; }
        if count > (data.len - cursor) as u64 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnexpectedEnd, data.len as u64, "truncated byte string"); }
        let start = cursor;
        let end = start + count as i64;
        let bytes = data[start..end];
        if !goose_wire_workspace::work(ws, count, start as u64) || !goose_wire_workspace::admit_input(ws, count, start as u64) { return false; }
        // The complete borrowed payload has been admitted before validation or
        // result reservation. Never leave its cursor behind on either failure.
        cursor = end;
        if kind == goose_wire_model::CHAR {
            return decode_char(bytes, count, token, ws, start as u64);
        } else {
            if kind == goose_wire_model::TEXT && !goose_wire_unicode::validate_text(bytes, ws, start as u64) { return false; }
            token.a = owner.bytes.len as u64; token.b = count;
            if !goose_wire_tape::append_bytes(owner, ws, bytes, start as u64, kind == goose_wire_model::TEXT) { return false; }
        }
        return true;
    }
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, cursor as u64, "descriptor kind has no Postcard scalar mapping");
}
fn scalar_encode(token: goose_wire_model::Token, item: const goose_wire_descriptor::TypeDescriptor&,
                 owner: goose_wire_tape::DocumentOwner&, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let kind = token.kind;
    if kind == goose_wire_model::UNIT || kind == goose_wire_model::UNIT_STRUCT { return true; }
    if kind == goose_wire_model::BOOL {
        if token.a > 1 || token.b != 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "invalid boolean model value"); }
        return write_byte(out, token.a as u8, ws);
    }
    if integer_kind(kind) {
        var bits = goose_wire_integer::UInt128 { token.a, token.b };
        if signed_kind(kind) {
            let value = goose_wire_integer::Int128 { token.a, token.b };
            if width(kind) < 128 {
                let narrowed, fits = goose_wire_integer::to_i64(value);
                if !fits { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "signed integer exceeds model width"); }
                let n = width(kind);
                if n < 64 && (narrowed < -(1 as i64 << (n - 1)) || narrowed > (1 as i64 << (n - 1)) - 1) {
                    return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "signed integer exceeds model width");
                }
            }
            if kind == goose_wire_model::I8 { return write_byte(out, (token.a & 255) as u8, ws); }
            bits = goose_wire_integer::zigzag_encode(value);
        } else if width(kind) < 128 {
            if bits.hi != 0 || (width(kind) < 64 && bits.lo >= (1 as u64 << width(kind))) {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "unsigned integer exceeds model width");
            }
            if kind == goose_wire_model::U8 { return write_byte(out, bits.lo as u8, ws); }
        }
        return write_varint(out, bits, ws);
    }
    if kind == goose_wire_model::F32 || kind == goose_wire_model::F64 {
        if token.b != 0 || (kind == goose_wire_model::F32 && token.a > 0xFFFFFFFF) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "invalid floating bits"); }
        let count: u32 = if kind == goose_wire_model::F32 { 4 } else { 8 };
        for i in count { if !write_byte(out, ((token.a >> (i * 8)) & 255) as u8, ws) { return false; } }
        return true;
    }
    if kind == goose_wire_model::CHAR {
        if token.a > 0x10FFFF || !goose_wire_model::is_scalar(token.a as u32) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, 0, "invalid Char scalar"); }
        var bytes: u8[..4] = [];
        if !goose_wire_unicode::append_scalar(bytes, token.a as u32) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, 0, "invalid Char scalar"); }
        if !payload_bounds(item, bytes.len as u64, ws, out.len as u64) { return false; }
        if !write_varint(out, goose_wire_integer::from_u64(bytes.len as u64), ws) { return false; }
        for byte in bytes { if !write_byte(out, byte, ws) { return false; } }
        return true;
    }
    if kind == goose_wire_model::TEXT || kind == goose_wire_model::BYTES {
        if token.a > owner.bytes.len as u64 || token.b > owner.bytes.len as u64 - token.a { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "invalid model byte span"); }
        if !payload_bounds(item, token.b, ws, out.len as u64) { return false; }
        let start = token.a as i64;
        let end = (token.a + token.b) as i64;
        let bytes = owner.bytes[start..end];
        if kind == goose_wire_model::TEXT && !goose_wire_unicode::validate_text(bytes, ws) { return false; }
        if !write_varint(out, goose_wire_integer::from_u64(token.b), ws) { return false; }
        for byte in bytes { if !write_byte(out, byte, ws) { return false; } }
        return true;
    }
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "model kind has no Postcard mapping");
}
// Frames retain only active ancestors: memory is O(depth), including unit sequences.
fn layout_count(item: goose_wire_descriptor::TypeDescriptor, ws: goose_wire_workspace::DecodeWorkspace&) -> u64, bool {
    if item.kind == goose_wire_model::SOME || item.kind == goose_wire_model::NEWTYPE {
        if item.edge_count != 1 { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "wrapper descriptor requires one edge"); return 0, false; }
        return 1, true;
    }
    if item.kind == goose_wire_model::SEQUENCE {
        if item.edge_count != 1 { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "sequence descriptor requires one edge"); return 0, false; }
        return 0, true;
    }
    if item.kind == goose_wire_model::MAP {
        if item.edge_count != 2 { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "map descriptor requires two edges"); return 0, false; }
        return 0, true;
    }
    if item.kind == goose_wire_model::TUPLE || item.kind == goose_wire_model::TUPLE_STRUCT {
        if item.arity != item.edge_count { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "tuple descriptor arity mismatch"); return 0, false; }
        return item.arity, true;
    }
    if item.kind == goose_wire_model::STRUCT { return item.field_count, true; }
    return 0, true;
}
fn field_key(owner: goose_wire_tape::DocumentOwner&, graph: goose_wire_descriptor::DescriptorGraph&, field: goose_wire_descriptor::FieldDescriptor,
             ws: goose_wire_workspace::DecodeWorkspace&, writing: bool, index: u32&, source_offset: u64 = 0) -> bool {
    let name = goose_wire_descriptor::name(graph, field.name_offset, field.name_length);
    if !goose_wire_unicode::validate(name) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, 0, "invalid descriptor field name"); }
    if writing {
        if index as i64 >= owner.tokens.len { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "missing struct field name"); }
        let key = owner.tokens[index];
        if key.kind != goose_wire_model::TEXT || key.next != index + 1 || key.a > owner.bytes.len as u64 || key.b > owner.bytes.len as u64 - key.a {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "struct field key has invalid shape");
        }
        let start = key.a as i64;
        let end = (key.a + key.b) as i64;
        if owner.bytes[start..end] != name {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "struct fields must follow exact descriptor order");
        }
        index++;
        return true;
    }
    let token = goose_wire_model::Token { kind: goose_wire_model::TEXT, next: (owner.tokens.len + 1) as u32, a: owner.bytes.len as u64, b: name.len as u64 };
    return goose_wire_tape::append_bytes(owner, ws, name, source_offset) &&
        goose_wire_tape::append_span(owner, ws, token, source_offset, source_offset);
}
fn child_type(frame: goose_wire_workspace::Frame&, graph: goose_wire_descriptor::DescriptorGraph&, owner: goose_wire_tape::DocumentOwner&,
              ws: goose_wire_workspace::DecodeWorkspace&, writing: bool, index: u32&, source_offset: u64 = 0) -> u32, bool {
    let item = graph.types[frame.mark as u32];
    var result: u32 = 0;
    if frame.kind == goose_wire_model::STRUCT || frame.kind == goose_wire_model::VARIANT_STRUCT {
        let field = graph.fields[item.field_start + frame.position as u32];
        if ((field.encode_callable != 0 || field.decode_callable != 0) &&
            (field.policies & goose_wire_descriptor::EXPLICIT_WIRE) == 0) ||
           (field.policies & (goose_wire_descriptor::FLATTEN | goose_wire_descriptor::SKIP_SERIALIZING | goose_wire_descriptor::SKIP_DESERIALIZING)) != 0 ||
           (field.policies & 3) != 3 {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "Postcard field adapter requires a typed codec"); return 0, false;
        }
        if !field_key(owner, graph, field, ws, writing, index, source_offset) { return 0, false; }
        result = field.type_id;
    } else if frame.kind == goose_wire_model::MAP { result = graph.edges[item.edge_start + (frame.position % 2) as u32]; }
    else if frame.kind == goose_wire_model::TUPLE || frame.kind == goose_wire_model::TUPLE_STRUCT || frame.kind == goose_wire_model::VARIANT_TUPLE {
        result = graph.edges[item.edge_start + frame.position as u32];
    } else if frame.kind == goose_wire_model::VARIANT_NEWTYPE { result = frame.mark as u32; }
    else { result = graph.edges[item.edge_start]; }
    frame.position++;
    frame.count--;
    return result, true;
}
// Same descriptor walk governs both directions; there is no read-any fallback.
fn transfer(data: const u8[:], cursor: i64&, graph: goose_wire_descriptor::DescriptorGraph&, root_type: u32,
            owner: goose_wire_tape::DocumentOwner&, index: u32&, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, writing: bool) -> bool {
    let saved = goose_wire_workspace::mark(ws);
    var type_id = root_type;
    while true {
        if !goose_wire_workspace::work(ws, 1, cursor as u64) { return false; }
        let token_start = cursor as u64;
        if type_id as i64 >= graph.types.len { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, cursor as u64, "unknown Postcard descriptor type"); }
        var item = graph.types[type_id];
        var kind = item.kind;
        if kind < goose_wire_model::BOOL || (kind > goose_wire_model::STRUCT && kind != goose_wire_model::ENUM) || kind == goose_wire_model::NONE {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, cursor as u64, "descriptor has no native Postcard mapping");
        }
        var token = goose_wire_model::Token { kind: kind, a: if kind == goose_wire_model::UNIT_STRUCT || kind == goose_wire_model::NEWTYPE || kind == goose_wire_model::TUPLE_STRUCT || kind == goose_wire_model::STRUCT { type_id as u64 } else { 0 } };
        let token_index = if writing { index } else { owner.tokens.len as u32 };
        if writing {
            if index as i64 >= owner.tokens.len { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "missing model child"); }
            token = owner.tokens[index];
            index++;
        }
        var count: u64 = 0;
        var compound = false;
        if kind == goose_wire_model::ENUM {
            var discriminant: u64 = token.a;
            if !writing {
                let value, ok = read_varint(data, cursor, 32, ws);
                if !ok { return false; }
                discriminant = value.lo;
            }
            var found = false;
            for i in item.variant_count {
                let variant = graph.variants[item.variant_start + i];
                if !goose_wire_workspace::work(ws, 1, cursor as u64) { return false; }
                if variant.declaration_index as u64 == discriminant {
                    found = true;
                    kind = variant.kind;
                    token.kind = if writing { token.kind } else { kind };
                    if writing && (token.kind != kind || token.b != type_id) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "enum variant identity mismatch"); }
                    token.a = discriminant; token.b = type_id;
                    if kind == goose_wire_model::VARIANT_UNIT { count = 0; }
                    else if kind == goose_wire_model::VARIANT_NEWTYPE { count = 1; compound = true; }
                    else if kind == goose_wire_model::VARIANT_TUPLE || kind == goose_wire_model::VARIANT_STRUCT {
                        item = graph.types[variant.payload_type];
                        if (kind == goose_wire_model::VARIANT_TUPLE && item.kind != goose_wire_model::TUPLE) ||
                           (kind == goose_wire_model::VARIANT_STRUCT && item.kind != goose_wire_model::STRUCT) {
                            return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "variant payload descriptor shape mismatch");
                        }
                        let n, ok = layout_count(item, ws);
                        if !ok || !bounds(item, n, ws, token_start) { return false; }
                        count = n; compound = true;
                    } else { return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "invalid variant descriptor kind"); }
                    if kind == goose_wire_model::VARIANT_NEWTYPE { item = graph.types[variant.payload_type]; }
                    break;
                }
            }
            if !found { return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownVariant, token_start, "unknown Postcard declaration index"); }
            if writing && !write_varint(out, goose_wire_integer::from_u64(discriminant), ws) { return false; }
        } else if kind == goose_wire_model::SOME {
            var tag: u8 = if token.kind == goose_wire_model::SOME { 1 } else { 0 };
            if !writing {
                let byte, ok = read_byte(data, cursor, ws);
                if !ok { return false; }
                tag = byte;
            }
            if tag > 1 || (writing && token.kind != goose_wire_model::NONE && token.kind != goose_wire_model::SOME) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, token_start, "invalid option discriminant"); }
            if writing && !write_byte(out, tag, ws) { return false; }
            kind = if tag == 0 { goose_wire_model::NONE } else { goose_wire_model::SOME };
            token.kind = kind;
            if tag == 1 {
                let n, ok = layout_count(item, ws);
                if !ok || !bounds(item, n, ws, token_start) { return false; }
                count = n; compound = true;
            }
        } else {
            if writing && token.kind != kind { return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "model kind differs from descriptor"); }
            if writing && (kind == goose_wire_model::UNIT_STRUCT || kind == goose_wire_model::NEWTYPE || kind == goose_wire_model::TUPLE_STRUCT || kind == goose_wire_model::STRUCT) && token.a != type_id {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "named model identity differs from descriptor");
            }
            compound = goose_wire_model::compound(kind);
            if compound {
                let n, ok = layout_count(item, ws);
                if !ok { return false; }
                count = n;
                if kind == goose_wire_model::SEQUENCE || kind == goose_wire_model::MAP {
                    if writing {
                        count = token.c;
                    } else {
                        let n, ok = read_count(data, cursor, ws);
                        if !ok { return false; }
                        count = n;
                    }
                }
                if !bounds(item, count, ws, token_start) { return false; }
            } else {
                if writing {
                    if !scalar_encode(token, item, owner, out, ws) { return false; }
                } else if !scalar_decode(data, cursor, item, token, owner, ws) { return false; }
            }
        }
        if compound {
            let limit = if goose_wire_model::associative(kind) { ws.limits.members } else { ws.limits.elements };
            if kind == goose_wire_model::MAP && count > 0x7FFFFFFFFFFFFFFF { return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, cursor as u64, "map child count exceeds range"); }
            if count > limit { return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, cursor as u64, "compound count exceeds limit"); }
            if writing && token.c != count { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "model compound count differs from descriptor"); }
            if writing && (kind == goose_wire_model::SEQUENCE || kind == goose_wire_model::MAP) &&
               !write_varint(out, goose_wire_integer::from_u64(count), ws) { return false; }
            token.c = count;
        }
        if !writing {
            token.next = token_index + 1;
            if !goose_wire_tape::append_span(owner, ws, token, token_start, cursor as u64) { return false; }
        } else if !compound && token.next != index { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "scalar has model descendants"); }
        if compound {
            let children = if kind == goose_wire_model::MAP { count * 2 } else { count };
            if !goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame { kind: kind, token: token_index, count: children, mark: item.id, position: 0 }, cursor as u64) { return false; }
        }
        var descend = false;
        while ws.frames.len > saved.frames {
            let top = ws.frames.len - 1;
            if ws.frames[top].count != 0 {
                let child, ok = child_type(ws.frames[top], graph, owner, ws, writing, index, cursor as u64);
                if !ok { return false; }
                type_id = child; descend = true; break;
            }
            let parent = ws.frames[top].token;
            if writing {
                if owner.tokens[parent].next != index { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "model container has unexpected children"); }
            } else {
                owner.tokens[parent].next = owner.tokens.len as u32;
                if !goose_wire_tape::close_span(owner, ws, parent, cursor as u64) { return false; }
            }
            ws.frames.resize(top, goose_wire_workspace::Frame {});
            ws.accounting.scratch_bytes -= 30;
        }
        if !descend { break; }
    }
    return goose_wire_workspace::restore(ws, saved);
}
fn attach_path(owner: goose_wire_tape::DocumentOwner&, graph: goose_wire_descriptor::DescriptorGraph&,
               ws: goose_wire_workspace::DecodeWorkspace&) {
    for frame in ws.frames {
        if frame.kind == goose_wire_model::VARIANT_NEWTYPE || frame.kind == goose_wire_model::VARIANT_TUPLE || frame.kind == goose_wire_model::VARIANT_STRUCT {
            if ws.error.path.len < 128 { ws.error.path.push(goose_wire_error::Segment { goose_wire_error::SegmentKind.Variant, owner.tokens[frame.token].a }); }
        }
        if frame.position == 0 || ws.error.path.len == 128 { continue; }
        let position = frame.position - 1;
        if frame.kind == goose_wire_model::STRUCT || frame.kind == goose_wire_model::VARIANT_STRUCT {
            let item = graph.types[frame.mark as u32];
            let field = graph.fields[item.field_start + position as u32];
            var segment = goose_wire_error::Segment { goose_wire_error::SegmentKind.Field, field.id };
            let name = goose_wire_descriptor::name(graph, field.name_offset, field.name_length);
            goose_wire_error::set_excerpt(segment, name);
            ws.error.path.push(segment);
        } else if frame.kind == goose_wire_model::MAP {
            ws.error.path.push(goose_wire_error::Segment { goose_wire_error::SegmentKind.Key, position / 2 });
        } else if frame.kind == goose_wire_model::SEQUENCE || frame.kind == goose_wire_model::TUPLE || frame.kind == goose_wire_model::TUPLE_STRUCT || frame.kind == goose_wire_model::VARIANT_TUPLE {
            ws.error.path.push(goose_wire_error::Segment { goose_wire_error::SegmentKind.Index, position });
        }
    }
}
fn decode_next(data: const u8[:], cursor: i64&, graph: goose_wire_descriptor::DescriptorGraph&, type_id: u32,
               owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, limits: goose_wire_model::Limits) -> bool {
    if cursor < 0 || cursor > data.len { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "invalid input cursor"); }
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.Postcard, limits, 0) || !goose_wire_descriptor::validate(graph, ws) ||
       !goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Model, type_id) { return false; }
    let saved = goose_wire_workspace::mark(ws);
    var index: u32 = 0;
    var unused: u8[>..<] = [];
    if !transfer(data, cursor, graph, type_id, owner, index, unused, ws, false) {
        attach_path(owner, graph, ws);
        if !goose_wire_workspace::restore(ws, saved) { return false; }
        return false;
    }
    owner.source_length = cursor as u64;
    let finalized = goose_wire_tape::finalize(owner, ws);
    if !goose_wire_workspace::restore(ws, saved) { return false; }
    if !finalized { return false; }
    ws.state = goose_wire_model::State.Complete;
    return true;
}
fn decode_exact(data: const u8[:], graph: goose_wire_descriptor::DescriptorGraph&, type_id: u32,
                owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, limits: goose_wire_model::Limits) -> bool {
    var cursor: i64 = 0;
    if !decode_next(data, cursor, graph, type_id, owner, ws, limits) { return false; }
    if cursor != data.len {
        owner.published = false;
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, cursor as u64, "trailing Postcard payload bytes");
    }
    return true;
}
fn encode(value: goose_wire_tape::ValueRef, graph: goose_wire_descriptor::DescriptorGraph&, type_id: u32,
          out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, limits: goose_wire_model::Limits) -> bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.Postcard, limits, 0) { return false; }
    if !goose_wire_tape::valid(value) || value.owner.domain != goose_wire_model::Domain.Model { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "Postcard encode requires a live model value"); }
    if !goose_wire_descriptor::validate(graph, ws) { return false; }
    let saved = goose_wire_workspace::mark(ws);
    let start = out.len;
    var cursor: i64 = 0;
    var index = value.index;
    if !transfer("", cursor, graph, type_id, value.owner, index, out, ws, true) {
        attach_path(value.owner, graph, ws);
        out.resize(start, 0);
        if !goose_wire_workspace::restore(ws, saved) { return false; }
        return false;
    }
    if !goose_wire_workspace::restore(ws, saved) { return false; }
    ws.state = goose_wire_model::State.Complete;
    return true;
}
