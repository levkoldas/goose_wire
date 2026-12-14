import std;
import access;
import model;
import error;
import workspace;
import tape;
import encode;
import decode;
import integer;
import descriptor;
import json_format;
import cbor;
import msgpack;
import postcard;

struct Visits { calls: u64 = 0, kinds: u64 = 0, reject: bool = false, leave_open: bool = false }
fn counted(state: Visits&, kind: u8) -> bool { state.calls++; state.kinds |= 1 as u64 << kind; return !state.reject; }
fn receive(state: Visits&, value: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { assert(value); return counted(state, goose_wire_model::BOOL); }
fn receive(state: Visits&, value: i8, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { assert(value == 7); return counted(state, goose_wire_model::I8); }
fn receive(state: Visits&, value: i16, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { assert(value == 7); return counted(state, goose_wire_model::I16); }
fn receive(state: Visits&, value: i32, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { assert(value == 7); return counted(state, goose_wire_model::I32); }
fn receive(state: Visits&, value: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { assert(value == 7); return counted(state, goose_wire_model::I64); }
fn receive(state: Visits&, value: goose_wire_integer::Int128, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { assert(value.lo == 7 && value.hi == 0); return counted(state, goose_wire_model::I128); }
fn receive(state: Visits&, value: u8, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { assert(value == 7); return counted(state, goose_wire_model::U8); }
fn receive(state: Visits&, value: u16, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { assert(value == 7); return counted(state, goose_wire_model::U16); }
fn receive(state: Visits&, value: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { assert(value == 7); return counted(state, goose_wire_model::U32); }
fn receive(state: Visits&, value: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { assert(value == 7); return counted(state, goose_wire_model::U64); }
fn receive(state: Visits&, value: goose_wire_integer::UInt128, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { assert(value.lo == 7 && value.hi == 0); return counted(state, goose_wire_model::U128); }
fn receive(state: Visits&, value: f32, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { assert(value == 1.5); return counted(state, goose_wire_model::F32); }
fn receive(state: Visits&, value: f64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { assert(value == 1.5); return counted(state, goose_wire_model::F64); }
fn receive(state: Visits&, value: goose_wire_model::Char, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { assert(value.scalar == 0x1F600); return counted(state, goose_wire_model::CHAR); }
fn receive(state: Visits&, value: goose_wire_access::Half, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { assert(value.bits == 0x3E00); return counted(state, goose_wire_model::F16); }
fn receive(state: Visits&, value: goose_wire_access::Text, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let bytes, readable = goose_wire_access::read_view(value, ws);
    assert(readable && (bytes == "x" || bytes == "a\nb"));
    return counted(state, goose_wire_model::TEXT);
}
fn receive(state: Visits&, value: goose_wire_access::Decimal, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let lexeme, readable = goose_wire_access::read_view(value, ws);
    assert(readable && lexeme == "7"); return counted(state, goose_wire_model::DECIMAL);
}
fn receive(state: Visits&, value: goose_wire_access::Bytes, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let bytes, readable = goose_wire_access::read_view(value, ws);
    assert(readable && bytes == "\x00\xFF"); return counted(state, goose_wire_model::BYTES);
}
fn receive(state: Visits&, value: goose_wire_access::None, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { return counted(state, goose_wire_model::NONE); }
fn receive(state: Visits&, value: goose_wire_access::Unit, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { return counted(state, goose_wire_model::UNIT); }
fn receive(state: Visits&, value: goose_wire_access::NamedUnit, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let name, readable = goose_wire_access::name(value, ws);
    assert(readable && name == "Named"); return counted(state, goose_wire_model::UNIT_STRUCT);
}
recursive fn receive(state: Visits&, value: goose_wire_access::SeqAccess, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !counted(state, value.cursor.value.owner.tokens[value.cursor.value.index].kind) { return false; }
    if state.leave_open { return true; }
    var count, hinted = goose_wire_access::size_hint(value, ws);
    assert(hinted);
    while count != 0 {
        let child, found = goose_wire_access::next_element(value, ws);
        if !found || !goose_wire_access::read_any(child, state, ws, receive) || !goose_wire_access::finish_child(value, child, ws) { return false; }
        let remaining, valid = goose_wire_access::size_hint(value, ws);
        assert(valid && remaining == count - 1);
        count = remaining;
    }
    return goose_wire_access::close(value, ws);
}
recursive fn receive(state: Visits&, value: goose_wire_access::MapAccess, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !counted(state, value.cursor.value.owner.tokens[value.cursor.value.index].kind) { return false; }
    if state.leave_open { return true; }
    let count, hinted = goose_wire_access::size_hint(value, ws);
    assert(hinted);
    for _ in count {
        let key, found = goose_wire_access::next_key(value, ws);
        if !found || !goose_wire_access::read_any(key, state, ws, receive) || !goose_wire_access::finish_child(value, key, ws) { return false; }
        let child, exists = goose_wire_access::next_value(value, ws);
        if !exists || !goose_wire_access::read_any(child, state, ws, receive) || !goose_wire_access::finish_child(value, child, ws) { return false; }
    }
    return goose_wire_access::close(value, ws);
}
recursive fn receive(state: Visits&, value: goose_wire_access::SomeAccess, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !counted(state, goose_wire_model::SOME) { return false; }
    let child, found = goose_wire_access::child(value, ws);
    return found && goose_wire_access::read_any(child, state, ws, receive) && goose_wire_access::finish_child(value, child, ws);
}
recursive fn receive(state: Visits&, value: goose_wire_access::NewtypeAccess, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let name, readable = goose_wire_access::name(value, ws);
    assert(readable && name == "Named");
    if !counted(state, goose_wire_model::NEWTYPE) { return false; }
    let child, found = goose_wire_access::child(value, ws);
    return found && goose_wire_access::read_any(child, state, ws, receive) && goose_wire_access::finish_child(value, child, ws);
}
recursive fn receive(state: Visits&, value: goose_wire_access::EnumAccess&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let kind = value.cursor.value.owner.tokens[value.cursor.value.index].kind;
    if !counted(state, kind) { return false; }
    let name, identified = goose_wire_access::enum_identifier(value, ws);
    if !identified { return false; }
    let text, readable = goose_wire_access::name(name, ws);
    assert(name.named && readable && text == "Event");
    let payload, exists = goose_wire_access::variant(value, ws);
    if !exists { return false; }
    if payload.unit { return goose_wire_access::unit_variant(payload, ws); }
    let token = payload.payload.value.owner.tokens[payload.payload.value.index];
    if token.kind == goose_wire_model::VARIANT_TUPLE {
        if !goose_wire_decode::open(payload.payload, ws, false) || !receive(state, goose_wire_access::SeqAccess { payload.payload }, ws) { return false; }
    } else if token.kind == goose_wire_model::VARIANT_STRUCT {
        if !goose_wire_decode::open(payload.payload, ws, true) || !receive(state, goose_wire_access::MapAccess { payload.payload }, ws) { return false; }
    } else if !goose_wire_access::read_any(payload.payload, state, ws, receive) { return false; }
    return goose_wire_access::finish_variant(payload, ws);
}
fn primitive_matrix() {
    for kind in 1..37 {
        if kind > 20 && kind != goose_wire_model::F16 { continue; }
        var owner = goose_wire_tape::DocumentOwner {};
        var ws = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_encode::begin(owner, ws, goose_wire_model::Limits {}));
        if kind == goose_wire_model::TEXT { assert(goose_wire_encode::text(owner, ws, "x")); }
        else if kind == goose_wire_model::BYTES { assert(goose_wire_encode::bytes(owner, ws, "\x00\xFF")); }
        else if kind == goose_wire_model::SOME {
            assert(goose_wire_encode::begin_compound(owner, ws, kind as u8, true, 1, 0));
            assert(goose_wire_encode::scalar(owner, ws, goose_wire_model::U8, 7, 0) && goose_wire_encode::end_compound(owner, ws));
        } else {
            let bits: u64 = if kind == goose_wire_model::BOOL { 1 }
                else if kind == goose_wire_model::F32 { 0x3FC00000 }
                else if kind == goose_wire_model::F64 { 0x3FF8000000000000 }
                else if kind == goose_wire_model::F16 { 0x3E00 }
                else if kind == goose_wire_model::CHAR { 0x1F600 }
                else if kind >= goose_wire_model::NONE { 0 } else { 7 };
            assert(goose_wire_encode::scalar(owner, ws, kind as u8, bits, 0));
            if kind == goose_wire_model::UNIT_STRUCT { assert(goose_wire_encode::identity(owner, ws, 0, "Named", "")); }
        }
        assert(goose_wire_encode::finish(owner, ws) && goose_wire_workspace::reset(ws));
        let cursor, made = goose_wire_decode::make(goose_wire_tape::root(owner), ws);
        var state = Visits {};
        assert(made && goose_wire_access::visit(cursor, kind as u8, state, ws, receive) && goose_wire_decode::complete(cursor, ws));
        assert((state.kinds & (1 as u64 << kind)) != 0);
        assert(goose_wire_workspace::reset(ws));
        let wrong, wrong_made = goose_wire_decode::make(goose_wire_tape::root(owner), ws);
        let calls = state.calls;
        let expected: u8 = if kind == goose_wire_model::BOOL { goose_wire_model::TEXT } else { goose_wire_model::BOOL };
        assert(wrong_made && !goose_wire_access::visit(wrong, expected, state, ws, receive));
        assert(state.calls == calls && ws.error.category == goose_wire_error::Category.TypeMismatch);
        assert(ws.error.expected == expected && ws.error.observed == kind as u8 && ws.cursors[wrong.slot].phase == 0);
    }
}
fn compound_matrix() {
    for kind in 21..31 {
        var owner = goose_wire_tape::DocumentOwner {};
        var ws = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_encode::begin(owner, ws, goose_wire_model::Limits {}));
        if kind == goose_wire_model::VARIANT_UNIT { assert(goose_wire_encode::scalar(owner, ws, kind as u8, 0, 0)); }
        else {
            assert(goose_wire_encode::begin_compound(owner, ws, kind as u8, true, 1, 0));
            if goose_wire_model::associative(kind as u8) { assert(goose_wire_encode::text(owner, ws, "x")); }
            assert(goose_wire_encode::scalar(owner, ws, goose_wire_model::U8, 7, 0));
            assert(goose_wire_encode::end_compound(owner, ws));
        }
        assert(goose_wire_encode::identity(owner, ws, 0, "Named", "Event"));
        assert(goose_wire_encode::finish(owner, ws) && goose_wire_workspace::reset(ws));
        let cursor, made = goose_wire_decode::make(goose_wire_tape::root(owner), ws);
        var state = Visits {};
        assert(made && goose_wire_access::visit(cursor, kind as u8, state, ws, receive) && goose_wire_decode::complete(cursor, ws));
        assert((state.kinds & (1 as u64 << kind)) != 0);
    }
}
fn wire_and_misuse() {
    for input in ["\"Event\"", "{\"Event\":7}"] {
        var doc = goose_wire_tape::DocumentOwner {}; var ws = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_json::parse_document(input, doc, ws) && goose_wire_workspace::reset(ws));
        let cursor, made = goose_wire_decode::make(goose_wire_tape::root(doc), ws);
        var state = Visits {};
        var access, opened = goose_wire_access::enum_access(cursor, ws);
        assert(made && opened && receive(state, access, ws) && goose_wire_decode::complete(cursor, ws));
        let repeated, repeated_ok = goose_wire_access::enum_identifier(access, ws);
        assert(!repeated_ok && ws.error.category == goose_wire_error::Category.APIState);
    }
    var graph = goose_wire_descriptor::DescriptorGraph {};
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::U8 });
    var doc = goose_wire_tape::DocumentOwner {}; var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_postcard::decode_exact("\x07", graph, 0, doc, parse_ws, goose_wire_model::Limits {}));
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(doc), ws);
    var state = Visits {};
    assert(made && !goose_wire_access::read_any(cursor, state, ws, receive));
    assert(state.calls == 0 && ws.error.category == goose_wire_error::Category.UnsupportedCapability);
    assert(ws.cursors[cursor.slot].phase == 0 && ws.cursors[cursor.slot].position == 0);
    assert(goose_wire_workspace::reset(ws));
    let typed, typed_ok = goose_wire_decode::make(goose_wire_tape::root(doc), ws);
    assert(typed_ok && goose_wire_access::visit(typed, goose_wire_model::U8, state, ws, receive));
    assert(state.calls == 1 && goose_wire_decode::complete(typed, ws));
    for leave_open in [false, true] {
        var owner = goose_wire_tape::DocumentOwner {}; var current = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_json::parse_document("[7]", owner, current) && goose_wire_workspace::reset(current));
        let root, ok = goose_wire_decode::make(goose_wire_tape::root(owner), current);
        var visitor = Visits { reject: !leave_open, leave_open: leave_open };
        assert(ok && !goose_wire_access::read_any(root, visitor, current, receive));
        assert(current.error.category == (if leave_open { goose_wire_error::Category.APIState } else { goose_wire_error::Category.Conversion }));
    }
    var escaped = goose_wire_tape::DocumentOwner {}; var transient = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document("\"a\\nb\"", escaped, transient) && goose_wire_workspace::reset(transient));
    let text, text_ok = goose_wire_decode::make(goose_wire_tape::root(escaped), transient);
    var visits = Visits {};
    assert(text_ok && goose_wire_access::read_any(text, visits, transient, receive) && visits.calls == 1);
}
struct ExtensionCalls { calls: u64 = 0 }
fn extension(state: ExtensionCalls&, value: goose_wire_access::TagAccess, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    state.calls++; assert(value.tag == 42);
    let child, found = goose_wire_access::child(value, ws);
    let number, accepted = goose_wire_decode::unsigned(child, ws, 8);
    return found && accepted && number == 7 && goose_wire_access::finish_child(value, child, ws);
}
fn extension(state: ExtensionCalls&, value: goose_wire_access::Extension, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let bytes, readable = goose_wire_access::read_view(value, ws);
    state.calls++; assert(readable && value.type_code == 1 && bytes == "x"); return true;
}
fn extensions() {
    for cbor in [false, true] {
        var doc = goose_wire_tape::DocumentOwner {}; var ws = goose_wire_workspace::DecodeWorkspace {};
        if cbor { assert(goose_wire_cbor::parse_document("\xD8\x2A\x07", doc, ws, goose_wire_model::Limits {})); }
        else { assert(goose_wire_msgpack::parse_document("\xD4\x01x", doc, ws, goose_wire_msgpack::Options {})); }
        assert(goose_wire_workspace::reset(ws));
        var state = ExtensionCalls {};
        let first, made = goose_wire_decode::make(goose_wire_tape::root(doc), ws);
        assert(made && !goose_wire_access::extension(first, goose_wire_model::Format.JSON, state, ws, extension));
        assert(state.calls == 0 && ws.error.category == goose_wire_error::Category.UnsupportedCapability && ws.cursors[first.slot].phase == 0);
        assert(goose_wire_workspace::reset(ws));
        let cursor, ok = goose_wire_decode::make(goose_wire_tape::root(doc), ws);
        assert(ok && goose_wire_access::extension(cursor, if cbor { goose_wire_model::Format.CBOR } else { goose_wire_model::Format.MessagePack }, state, ws, extension));
        assert(state.calls == 1 && goose_wire_decode::complete(cursor, ws));
    }
}
fn identifiers_and_inputs() {
    var owner = goose_wire_tape::DocumentOwner {}; var ws = goose_wire_workspace::DecodeWorkspace {};
    let input, accepted = goose_wire_access::from_scalar(goose_wire_model::Token { kind: goose_wire_model::U8, next: 1, a: 7 }, owner, ws);
    assert(accepted);
    let cursor, made = goose_wire_decode::make(input, ws);
    let identifier, identified = goose_wire_access::identifier(cursor, ws);
    let number, numeric = goose_wire_access::index(identifier, ws);
    assert(made && identified && !identifier.named && numeric && number == 7);
    assert(goose_wire_decode::complete(cursor, ws) && goose_wire_workspace::reset(ws));
    let tokens: goose_wire_model::Token[1] = [goose_wire_model::Token { kind: goose_wire_model::TEXT, next: 1, b: 1 }];
    let text, text_ok = goose_wire_access::from_tokens(tokens, "x", owner, ws);
    assert(text_ok);
    let named, named_ok = goose_wire_decode::make(text, ws);
    let name, read_name = goose_wire_access::identifier(named, ws);
    let bytes, readable = goose_wire_access::name(name, ws);
    assert(named_ok && read_name && name.named && readable && bytes == "x");
    assert(goose_wire_decode::complete(named, ws) && goose_wire_workspace::reset(ws));
    let invalid, published = goose_wire_access::from_scalar(goose_wire_model::Token { kind: goose_wire_model::BOOL, next: 1, a: 2 }, owner, ws);
    assert(!published && !owner.published && ws.error.category == goose_wire_error::Category.Range);
    assert(goose_wire_workspace::reset(ws));
    let boolean, boolean_ok = goose_wire_access::from_scalar(goose_wire_model::Token { kind: goose_wire_model::BOOL, next: 1, a: 1 }, owner, ws);
    let wrong, wrong_ok = goose_wire_decode::make(boolean, ws);
    let ignored, wrong_kind = goose_wire_access::identifier(wrong, ws);
    assert(boolean_ok && wrong_ok && !wrong_kind && ws.error.category == goose_wire_error::Category.TypeMismatch);
    assert(ws.error.expected == goose_wire_model::TEXT && ws.error.observed == goose_wire_model::BOOL);
}
fn token_limits() {
    let tokens: goose_wire_model::Token[4] = [
        goose_wire_model::Token { kind: goose_wire_model::MAP, next: 4, c: 1 },
        goose_wire_model::Token { kind: goose_wire_model::TEXT, next: 2, b: 2 },
        goose_wire_model::Token { kind: goose_wire_model::SEQUENCE, next: 4, c: 1 },
        goose_wire_model::Token { kind: goose_wire_model::DECIMAL, next: 4, a: 2, b: 3 }
    ];
    for mode in 0..5 {
        var owner = goose_wire_tape::DocumentOwner {}; var ws = goose_wire_workspace::DecodeWorkspace {};
        var limits = goose_wire_model::Limits { members: 1, elements: 1, string_bytes: 2, numeric_bytes: 3 };
        if mode == 1 { limits.members = 0; }
        if mode == 2 { limits.elements = 0; }
        if mode == 3 { limits.string_bytes = 1; }
        if mode == 4 { limits.numeric_bytes = 2; }
        let value, ok = goose_wire_access::from_tokens(tokens, "ab123", owner, ws, limits);
        if mode == 0 {
            assert(ok && goose_wire_tape::valid(value) && owner.bytes == "ab123");
        } else {
            assert(!ok && !owner.published && ws.error.category == goose_wire_error::Category.LimitExceeded);
            assert(owner.tokens.len == 0 && owner.bytes.len == 0 && ws.accounting.result_bytes == 0);
        }
    }
}
fn exhausted_map() {
    for empty in [true, false] {
        var owner = goose_wire_tape::DocumentOwner {}; var ws = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_json::parse_document(if empty { "{}" } else { "{\"a\":1}" }, owner, ws));
        assert(goose_wire_workspace::reset(ws));
        let cursor, made = goose_wire_decode::make(goose_wire_tape::root(owner), ws);
        assert(made && goose_wire_decode::open(cursor, ws, true));
        let access = goose_wire_access::MapAccess { cursor };
        if !empty {
            let key, present = goose_wire_access::next_key(access, ws);
            assert(present && goose_wire_decode::ignored_any(key, ws) && goose_wire_access::finish_child(access, key, ws));
            let child, found = goose_wire_access::next_value(access, ws);
            assert(found && goose_wire_decode::ignored_any(child, ws) && goose_wire_access::finish_child(access, child, ws));
        }
        let end, more = goose_wire_access::next_key(access, ws);
        assert(!more && ws.error.category == goose_wire_error::Category.None);
        let invalid, accepted = goose_wire_access::next_value(access, ws);
        assert(!accepted && ws.error.category == goose_wire_error::Category.APIState);
    }
}
fn linear_access() {
    var owner = goose_wire_tape::DocumentOwner {}; var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document("{\"x\":7}", owner, ws) && goose_wire_workspace::reset(ws));
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(owner), ws);
    assert(made && goose_wire_decode::open(cursor, ws, true));
    let access = goose_wire_access::MapAccess { cursor };
    let invalid, accepted = goose_wire_access::next_value(access, ws);
    assert(!accepted && ws.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_json::parse_document("[7]", owner, ws) && goose_wire_workspace::reset(ws));
    let root, ok = goose_wire_decode::make(goose_wire_tape::root(owner), ws);
    assert(ok && goose_wire_decode::open(root, ws, false));
    let sequence = goose_wire_access::SeqAccess { root };
    let hint, hinted = goose_wire_access::size_hint(sequence, ws);
    assert(hinted && hint == 1);
    let child, found = goose_wire_access::next_element(sequence, ws);
    let number, read_number = goose_wire_decode::unsigned(child, ws, 8);
    assert(found && read_number && number == 7 && goose_wire_access::finish_child(sequence, child, ws));
    assert(!goose_wire_decode::check(child, ws) && ws.error.category == goose_wire_error::Category.APIState);
}
fn scoped_handles() {
    var owner = goose_wire_tape::DocumentOwner {}; var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document("\"a\\nb\"", owner, ws) && goose_wire_workspace::reset(ws));
    let text = goose_wire_access::Text { goose_wire_tape::root(owner) };
    let named = goose_wire_access::Identifier { goose_wire_tape::root(owner), true };
    let before = ws.accounting.result_bytes;
    {
        let bytes, readable = goose_wire_access::read_view(text, ws);
        let name, identified = goose_wire_access::name(named, ws);
        assert(readable && identified && bytes == "a\nb" && name == bytes);
        assert(bytes[0] .== owner.bytes[0] && name[0] .== owner.bytes[0]);
        assert(ws.accounting.result_bytes == before);
    }
    assert(goose_wire_tape::reset(owner, ws));
    let stale, readable = goose_wire_access::read_view(text, ws);
    assert(!readable && stale.len == 0 && ws.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_workspace::reset(ws));
    let stale_name, identified = goose_wire_access::name(named, ws);
    assert(!identified && stale_name.len == 0 && ws.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_workspace::reset(ws));
    let input, accepted = goose_wire_access::from_scalar(goose_wire_model::Token { kind: goose_wire_model::U8, next: 1, a: 7 }, owner, ws);
    let cursor, made = goose_wire_decode::make(input, ws);
    let numeric, read_numeric = goose_wire_access::identifier(cursor, ws);
    assert(accepted && made && read_numeric && goose_wire_tape::reset(owner, ws));
    let index, valid = goose_wire_access::index(numeric, ws);
    assert(!valid && index == 0 && ws.error.category == goose_wire_error::Category.APIState);
}
struct Reentrant { source: goose_wire_tape::ValueRef, calls: u64 = 0 }
recursive fn reenter<V>(state: Reentrant&, value: V, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    state.calls++;
    let cursor, made = goose_wire_decode::make(state.source, ws);
    return made && goose_wire_access::read_any(cursor, state, ws, reenter);
}
fn visitor_recursion_bound() {
    var source = goose_wire_tape::DocumentOwner {}; var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document("true", source, parse_ws));
    var ws = goose_wire_workspace::DecodeWorkspace {}; ws.limits.depth = 2;
    var state = Reentrant { goose_wire_tape::root(source) };
    let cursor, made = goose_wire_decode::make(state.source, ws);
    assert(made && !goose_wire_access::read_any(cursor, state, ws, reenter));
    assert(state.calls == 3 && ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(ws.frames.len == 0 && ws.cursors.len == 1 && ws.accounting.scratch_bytes == storage_size(goose_wire_workspace::CursorRecord {}));
}
fn main() {
    token_limits(); exhausted_map();
    primitive_matrix(); compound_matrix(); wire_and_misuse(); extensions(); identifiers_and_inputs(); linear_access(); scoped_handles(); visitor_recursion_bound();
    print("native width-specific visitors, linear compounds, enum payloads, identifiers and namespace rejection passed");
}
