namespace goose_wire_access;
import std;
import model;
import error;
import workspace;
import tape;
import decode;
import integer;

// Deliveries retain only epoch-checked document handles. read_view/name return
// a scoped borrow at the point of use, never a slice stored in a delivery.
struct Text { value: goose_wire_tape::ValueRef }
struct Bytes { value: goose_wire_tape::ValueRef }
struct Decimal { value: goose_wire_tape::ValueRef }
struct TagAccess { cursor: goose_wire_decode::Cursor, tag: u64 }
struct Extension { type_code: i8, value: goose_wire_tape::ValueRef }
struct None {}
struct Unit {}
struct NamedUnit { value: goose_wire_tape::ValueRef }
struct Half { bits: u16 }
struct SeqAccess { cursor: goose_wire_decode::Cursor }
struct MapAccess { cursor: goose_wire_decode::Cursor }
struct NewtypeAccess { cursor: goose_wire_decode::Cursor }
struct SomeAccess { cursor: goose_wire_decode::Cursor }
struct Identifier { value: goose_wire_tape::ValueRef, named: bool, variant: bool = false }
struct EnumAccess { cursor: goose_wire_decode::Cursor, identifier_read: bool = false, issued: bool = false }
struct VariantAccess { parent: goose_wire_decode::Cursor, payload: goose_wire_decode::Cursor, wrapped: bool, unit: bool }

fn scalar_view(value: goose_wire_tape::ValueRef, expected: u8,
               ws: goose_wire_workspace::DecodeWorkspace&) -> const u8[:], bool {
    let token, valid = goose_wire_tape::read(value, ws);
    if !valid { return "", false; }
    if token.kind != expected {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "scoped scalar handle has the wrong kind");
        return "", false;
    }
    return goose_wire_tape::bytes(value, ws);
}
fn read_view(value: Text, ws: goose_wire_workspace::DecodeWorkspace&) -> const u8[:], bool {
    return scalar_view(value.value, goose_wire_model::TEXT, ws);
}
fn read_view(value: Bytes, ws: goose_wire_workspace::DecodeWorkspace&) -> const u8[:], bool {
    return scalar_view(value.value, goose_wire_model::BYTES, ws);
}
fn read_view(value: Decimal, ws: goose_wire_workspace::DecodeWorkspace&) -> const u8[:], bool {
    return scalar_view(value.value, goose_wire_model::DECIMAL, ws);
}
fn read_view(value: Extension, ws: goose_wire_workspace::DecodeWorkspace&) -> const u8[:], bool {
    let token, valid = goose_wire_tape::read(value.value, ws);
    if !valid { return "", false; }
    if token.flags as! i8 != value.type_code {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "extension handle type code changed");
        return "", false;
    }
    return scalar_view(value.value, goose_wire_model::EXTENSION, ws);
}
fn model_name(value: goose_wire_tape::ValueRef, variant: bool,
              ws: goose_wire_workspace::DecodeWorkspace&) -> const u8[:], bool {
    let annotation, found = goose_wire_tape::annotation(value, ws);
    if !found { return "", ws.error.category == goose_wire_error::Category.None; }
    let start = if variant { annotation.variant_offset } else { annotation.type_offset };
    let length = if variant { annotation.variant_length } else { annotation.type_length };
    return value.owner.bytes[(start as i64)..((start + length) as i64)], true;
}
fn name(value: NamedUnit, ws: goose_wire_workspace::DecodeWorkspace&) -> const u8[:], bool {
    let token, valid = goose_wire_tape::read(value.value, ws);
    if !valid { return "", false; }
    if token.kind != goose_wire_model::UNIT_STRUCT {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "named unit handle has the wrong kind");
        return "", false;
    }
    return model_name(value.value, false, ws);
}
fn name(value: NewtypeAccess, ws: goose_wire_workspace::DecodeWorkspace&) -> const u8[:], bool {
    if !goose_wire_decode::check(value.cursor, ws) { return "", false; }
    return model_name(value.cursor.value, false, ws);
}
fn name(value: Identifier, ws: goose_wire_workspace::DecodeWorkspace&) -> const u8[:], bool {
    let token, valid = goose_wire_tape::read(value.value, ws);
    if !valid { return "", false; }
    if !value.named {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "identifier is numeric, not named");
        return "", false;
    }
    if value.variant { return model_name(value.value, true, ws); }
    return scalar_view(value.value, goose_wire_model::TEXT, ws);
}
fn index(value: Identifier, ws: goose_wire_workspace::DecodeWorkspace&) -> u64, bool {
    let token, valid = goose_wire_tape::read(value.value, ws);
    if !valid { return 0, false; }
    if value.named || (!value.variant && (token.kind < goose_wire_model::U8 || token.kind > goose_wire_model::U64)) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "identifier is named, not numeric");
        return 0, false;
    }
    return token.a, true;
}

fn size_hint(access: SeqAccess, ws: goose_wire_workspace::DecodeWorkspace&) -> u64, bool {
    if !goose_wire_decode::check(access.cursor, ws) { return 0, false; }
    let record = ws.cursors[access.cursor.slot];
    if record.phase != 1 && record.phase != 2 {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "sequence access is not open");
        return 0, false;
    }
    return record.remaining, true;
}
fn size_hint(access: MapAccess, ws: goose_wire_workspace::DecodeWorkspace&) -> u64, bool {
    if !goose_wire_decode::check(access.cursor, ws) { return 0, false; }
    let record = ws.cursors[access.cursor.slot];
    if record.phase != 1 && record.phase != 2 {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "map access is not open");
        return 0, false;
    }
    return record.remaining / 2 + record.remaining % 2, true;
}
fn next_element(access: SeqAccess, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_decode::Cursor, bool {
    return goose_wire_decode::next_element(access.cursor, ws);
}
fn next_key(access: MapAccess, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_decode::Cursor, bool {
    return goose_wire_decode::next_key(access.cursor, ws);
}
fn next_value(access: MapAccess, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_decode::Cursor, bool {
    return goose_wire_decode::next_value(access.cursor, ws);
}
fn finish_child(access: SeqAccess, child: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return goose_wire_decode::finish_child(access.cursor, child, ws);
}
fn finish_child(access: MapAccess, child: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return goose_wire_decode::finish_child(access.cursor, child, ws);
}
fn close(access: SeqAccess, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { return goose_wire_decode::close(access.cursor, ws); }
fn close(access: MapAccess, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { return goose_wire_decode::close(access.cursor, ws); }
fn skip_remaining(access: SeqAccess, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { return goose_wire_decode::skip_remaining(access.cursor, ws); }
fn skip_remaining(access: MapAccess, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { return goose_wire_decode::skip_remaining(access.cursor, ws); }

fn identifier(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> Identifier, bool {
    let token, available = goose_wire_decode::peek(cursor, ws);
    if !available { return Identifier { cursor.value, false }, false; }
    if token.kind == goose_wire_model::TEXT {
        return Identifier { cursor.value, true }, goose_wire_decode::consume(cursor, ws);
    }
    if token.kind >= goose_wire_model::U8 && token.kind <= goose_wire_model::U64 {
        return Identifier { cursor.value, false }, goose_wire_decode::consume(cursor, ws);
    }
    goose_wire_decode::mismatch_value(cursor, ws, goose_wire_model::TEXT, token.kind);
    return Identifier { cursor.value, false }, false;
}
fn enum_access(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> EnumAccess, bool {
    let token, available = goose_wire_decode::peek(cursor, ws);
    let result = EnumAccess { cursor };
    if !available { return result, false; }
    if token.kind == goose_wire_model::TEXT || token.kind >= goose_wire_model::VARIANT_UNIT && token.kind <= goose_wire_model::VARIANT_STRUCT {
        return result, true;
    }
    if token.kind == goose_wire_model::MAP && token.c == 1 { return result, true; }
    goose_wire_decode::mismatch_value(cursor, ws, goose_wire_model::ENUM, token.kind);
    return result, false;
}
fn enum_identifier(access: EnumAccess&, ws: goose_wire_workspace::DecodeWorkspace&) -> Identifier, bool {
    if access.identifier_read || !goose_wire_decode::check(access.cursor, ws) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "enum identifier already consumed");
        return Identifier { access.cursor.value, false }, false;
    }
    let token, available = goose_wire_decode::peek(access.cursor, ws);
    if !available { return Identifier { access.cursor.value, false }, false; }
    if token.kind == goose_wire_model::TEXT {
        let result, accepted = identifier(access.cursor, ws);
        access.identifier_read = accepted;
        return result, accepted;
    }
    if token.kind == goose_wire_model::MAP {
        if !goose_wire_decode::open(access.cursor, ws, true) { return Identifier { access.cursor.value, false }, false; }
        let key, found = goose_wire_decode::next_key(access.cursor, ws);
        if !found { return Identifier { access.cursor.value, false }, false; }
        let result, accepted = identifier(key, ws);
        if !accepted || !goose_wire_decode::finish_child(access.cursor, key, ws) { return result, false; }
        access.identifier_read = true;
        return result, true;
    }
    access.identifier_read = true;
    let annotation, named = goose_wire_tape::annotation(access.cursor.value, ws);
    return Identifier { access.cursor.value, named, true }, true;
}
fn variant(access: EnumAccess&, ws: goose_wire_workspace::DecodeWorkspace&) -> VariantAccess, bool {
    let empty = VariantAccess { access.cursor, access.cursor, false, false };
    if !goose_wire_decode::check(access.cursor, ws) || !access.identifier_read || access.issued {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "variant requires one consumed identifier");
        return empty, false;
    }
    let token = access.cursor.value.owner.tokens[access.cursor.value.index];
    access.issued = true;
    if token.kind == goose_wire_model::TEXT || token.kind == goose_wire_model::VARIANT_UNIT {
        return VariantAccess { access.cursor, access.cursor, false, true }, true;
    }
    if token.kind == goose_wire_model::MAP {
        let payload, found = goose_wire_decode::next_value(access.cursor, ws);
        return VariantAccess { access.cursor, payload, true, false }, found;
    }
    if token.kind == goose_wire_model::VARIANT_NEWTYPE {
        if !goose_wire_decode::open(access.cursor, ws, false) { return empty, false; }
        let payload, found = goose_wire_decode::next_element(access.cursor, ws);
        return VariantAccess { access.cursor, payload, true, false }, found;
    }
    return VariantAccess { access.cursor, access.cursor, false, false }, true;
}
fn unit_variant(access: VariantAccess, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_decode::check(access.parent, ws) || !access.unit {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "variant has a payload");
    }
    if ws.cursors[access.parent.slot].phase == 3 { return true; }
    return goose_wire_decode::consume(access.parent, ws);
}
fn finish_variant(access: VariantAccess, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if access.unit { return unit_variant(access, ws); }
    if !goose_wire_decode::check(access.payload, ws) { return false; }
    if access.wrapped {
        return goose_wire_decode::finish_child(access.parent, access.payload, ws) && goose_wire_decode::close(access.parent, ws);
    }
    if ws.cursors[access.payload.slot].phase != 3 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "variant payload is unread");
    }
    return true;
}
fn child(access: SomeAccess, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_decode::Cursor, bool {
    return goose_wire_decode::next_element(access.cursor, ws);
}
fn child(access: NewtypeAccess, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_decode::Cursor, bool {
    return goose_wire_decode::next_element(access.cursor, ws);
}
fn finish_child(access: SomeAccess, child: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return goose_wire_decode::finish_child(access.cursor, child, ws) && goose_wire_decode::close(access.cursor, ws);
}
fn finish_child(access: NewtypeAccess, child: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return goose_wire_decode::finish_child(access.cursor, child, ws) && goose_wire_decode::close(access.cursor, ws);
}
fn callback_complete(cursor: goose_wire_decode::Cursor, accepted: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !accepted {
        if ws.error.category == goose_wire_error::Category.None {
            goose_wire_decode::fail_value(cursor, ws, goose_wire_error::Category.Conversion, "visitor rejected value");
        }
        return false;
    }
    return goose_wire_decode::value_complete(cursor, ws);
}
// F is a compile-time overload set. Native scalar types keep width-specific
// callbacks distinct; compound callbacks must close their linear child access.
recursive fn visit_inner<S, F>(cursor: goose_wire_decode::Cursor, expected: u8, state: S&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let token, available = goose_wire_decode::peek(cursor, ws);
    if !available { return false; }
    if expected != 0 && token.kind != expected { return goose_wire_decode::mismatch_value(cursor, ws, expected, token.kind); }
    var accepted = false;
    if token.kind == goose_wire_model::BOOL {
        let value, ok = goose_wire_decode::boolean(cursor, ws); accepted = ok && F(state, value, ws);
    } else if token.kind >= goose_wire_model::I8 && token.kind <= goose_wire_model::I64 {
        let bits: u32 = if token.kind == goose_wire_model::I8 { 8 } else if token.kind == goose_wire_model::I16 { 16 } else if token.kind == goose_wire_model::I32 { 32 } else { 64 };
        let value, ok = goose_wire_decode::signed(cursor, ws, bits);
        if !ok { return false; }
        if token.kind == goose_wire_model::I8 { accepted = F(state, value as i8, ws); }
        else if token.kind == goose_wire_model::I16 { accepted = F(state, value as i16, ws); }
        else if token.kind == goose_wire_model::I32 { accepted = F(state, value as i32, ws); }
        else { accepted = F(state, value, ws); }
    } else if token.kind == goose_wire_model::I128 {
        let value, ok = goose_wire_decode::signed128(cursor, ws); accepted = ok && F(state, value, ws);
    } else if token.kind >= goose_wire_model::U8 && token.kind <= goose_wire_model::U64 {
        let bits: u32 = if token.kind == goose_wire_model::U8 { 8 } else if token.kind == goose_wire_model::U16 { 16 } else if token.kind == goose_wire_model::U32 { 32 } else { 64 };
        let value, ok = goose_wire_decode::unsigned(cursor, ws, bits);
        if !ok { return false; }
        if token.kind == goose_wire_model::U8 { accepted = F(state, value as u8, ws); }
        else if token.kind == goose_wire_model::U16 { accepted = F(state, value as u16, ws); }
        else if token.kind == goose_wire_model::U32 { accepted = F(state, value as u32, ws); }
        else { accepted = F(state, value, ws); }
    } else if token.kind == goose_wire_model::U128 {
        let value, ok = goose_wire_decode::unsigned128(cursor, ws); accepted = ok && F(state, value, ws);
    } else if token.kind == goose_wire_model::F32 {
        let value, ok = goose_wire_decode::float32(cursor, ws); accepted = ok && F(state, value, ws);
    } else if token.kind == goose_wire_model::F64 {
        let value, ok = goose_wire_decode::float64(cursor, ws); accepted = ok && F(state, value, ws);
    } else if token.kind == goose_wire_model::F16 {
        accepted = goose_wire_decode::consume(cursor, ws) && F(state, Half { token.a as u16 }, ws);
    } else if token.kind == goose_wire_model::CHAR {
        let value, ok = goose_wire_decode::character(cursor, ws); accepted = ok && F(state, value, ws);
    } else if token.kind == goose_wire_model::TEXT {
        accepted = goose_wire_decode::consume(cursor, ws) && F(state, Text { cursor.value }, ws);
    } else if token.kind == goose_wire_model::DECIMAL {
        accepted = goose_wire_decode::consume(cursor, ws) && F(state, Decimal { cursor.value }, ws);
    } else if token.kind == goose_wire_model::BYTES {
        accepted = goose_wire_decode::consume(cursor, ws) && F(state, Bytes { cursor.value }, ws);
    } else if token.kind == goose_wire_model::NONE {
        accepted = goose_wire_decode::consume(cursor, ws) && F(state, None {}, ws);
    } else if token.kind == goose_wire_model::UNIT || token.kind == goose_wire_model::NULL {
        accepted = goose_wire_decode::unit(cursor, ws) && F(state, Unit {}, ws);
    } else if token.kind == goose_wire_model::UNIT_STRUCT {
        accepted = goose_wire_decode::unit(cursor, ws) && F(state, NamedUnit { cursor.value }, ws);
    } else if token.kind == goose_wire_model::SOME {
        accepted = goose_wire_decode::open(cursor, ws, false) && F(state, SomeAccess { cursor }, ws);
    } else if token.kind == goose_wire_model::NEWTYPE {
        accepted = goose_wire_decode::open(cursor, ws, false) && F(state, NewtypeAccess { cursor }, ws);
    } else if token.kind >= goose_wire_model::VARIANT_UNIT && token.kind <= goose_wire_model::VARIANT_STRUCT {
        var access, ok = enum_access(cursor, ws); accepted = ok && F(state, access, ws);
    } else if goose_wire_model::associative(token.kind) {
        accepted = goose_wire_decode::open(cursor, ws, true) && F(state, MapAccess { cursor }, ws);
    } else if token.kind == goose_wire_model::SEQUENCE || token.kind == goose_wire_model::TUPLE || token.kind == goose_wire_model::TUPLE_STRUCT {
        accepted = goose_wire_decode::open(cursor, ws, false) && F(state, SeqAccess { cursor }, ws);
    } else {
        return goose_wire_decode::fail_value(cursor, ws, goose_wire_error::Category.UnsupportedCapability, "visitor requires a declared extension adapter");
    }
    return callback_complete(cursor, accepted, ws);
}
recursive fn visit<S, F>(cursor: goose_wire_decode::Cursor, expected: u8, state: S&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let saved = goose_wire_workspace::mark(ws);
    // Root delivery has depth zero. Even a callback that creates another root
    // cursor must consume this workspace's bounded visitor call-frame budget.
    if !goose_wire_workspace::admit_depth(ws, saved.frames as u64, 0, 0) ||
       !goose_wire_workspace::reserve(ws, storage_size(goose_wire_workspace::Frame {}), 0) { return false; }
    ws.frames.push(goose_wire_workspace::Frame {});
    let accepted = visit_inner(cursor, expected, state, ws, F);
    let cleaned = goose_wire_workspace::restore(ws, saved);
    return accepted && cleaned;
}
recursive fn read_any<S, F>(cursor: goose_wire_decode::Cursor, state: S&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_decode::check(cursor, ws) { return false; }
    if !goose_wire_model::capabilities(cursor.value.owner.format).self_describing {
        return goose_wire_decode::fail_value(cursor, ws, goose_wire_error::Category.UnsupportedCapability, "source requires a typed read request");
    }
    return visit(cursor, 0, state, ws, F);
}
// Optional format namespaces are explicit. A mismatched namespace rejects
// before consuming the token or invoking an application callback.
recursive fn extension_inner<S, F>(cursor: goose_wire_decode::Cursor, source_format: goose_wire_model::Format,
                  state: S&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let token, available = goose_wire_decode::peek(cursor, ws);
    if !available { return false; }
    if source_format == goose_wire_model::Format.CBOR && token.kind == goose_wire_model::TAG {
        if !goose_wire_decode::open(cursor, ws, false) { return false; }
        return callback_complete(cursor, F(state, TagAccess { cursor, token.a }, ws), ws);
    }
    if source_format == goose_wire_model::Format.MessagePack && token.kind == goose_wire_model::EXTENSION {
        if !goose_wire_decode::consume(cursor, ws) { return false; }
        return callback_complete(cursor, F(state, Extension { token.flags as! i8, cursor.value }, ws), ws);
    }
    return goose_wire_decode::fail_value(cursor, ws, goose_wire_error::Category.UnsupportedCapability, "unsupported format extension namespace");
}
recursive fn extension<S, F>(cursor: goose_wire_decode::Cursor, source_format: goose_wire_model::Format,
                            state: S&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let saved = goose_wire_workspace::mark(ws);
    if !goose_wire_workspace::admit_depth(ws, saved.frames as u64, 0, 0) ||
       !goose_wire_workspace::reserve(ws, storage_size(goose_wire_workspace::Frame {}), 0) { return false; }
    ws.frames.push(goose_wire_workspace::Frame {});
    let accepted = extension_inner(cursor, source_format, state, ws, F);
    let cleaned = goose_wire_workspace::restore(ws, saved);
    return accepted && cleaned;
}
fn child(access: TagAccess, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_decode::Cursor, bool {
    return goose_wire_decode::next_element(access.cursor, ws);
}
fn finish_child(access: TagAccess, child: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return goose_wire_decode::finish_child(access.cursor, child, ws) && goose_wire_decode::close(access.cursor, ws);
}

// Explicit token/scalar adapters validate into a caller-owned Model document.
// They never reinterpret raw token memory as bytes of a wire format.
fn from_tokens(tokens: const goose_wire_model::Token[:], bytes: const u8[:],
               owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
               limits: goose_wire_model::Limits = goose_wire_model::Limits {}) -> goose_wire_tape::ValueRef, bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, limits, 0) ||
       !goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Model, 0) ||
       !goose_wire_tape::admit_replay(tokens, ws) ||
       !goose_wire_tape::append_bytes(owner, ws, bytes, 0) { return goose_wire_tape::root(owner), false; }
    for token in tokens {
        if !goose_wire_tape::append(owner, ws, token) { return goose_wire_tape::root(owner), false; }
    }
    if !goose_wire_tape::finalize(owner, ws) { return goose_wire_tape::root(owner), false; }
    return goose_wire_tape::root(owner), true;
}
fn from_scalar(token: goose_wire_model::Token, owner: goose_wire_tape::DocumentOwner&,
               ws: goose_wire_workspace::DecodeWorkspace&,
               limits: goose_wire_model::Limits = goose_wire_model::Limits {}) -> goose_wire_tape::ValueRef, bool {
    if goose_wire_model::compound(token.kind) || goose_wire_tape::text_kind(token.kind) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "scalar adapter requires an inline scalar token");
        return goose_wire_tape::root(owner), false;
    }
    let tokens: goose_wire_model::Token[1] = [token];
    return from_tokens(tokens, "", owner, ws, limits);
}
