namespace goose_wire_direct_json;
import std;
import binary;
import model;
import error;
import workspace;
import unicode;
import integer;
import number;
import json_format;
import avl;

// Names are compared after the one deterministic JSON escaping pass. Thus all
// decoded Text keys, including names unknown to generated codecs, share a table.
struct Key { offset: u64 = 0, length: u64 = 0, left: u32 = 0, right: u32 = 0, height: u8 = 1 }
root struct Encoder {
    output: u8[>..<] = [],
    options: goose_wire_json::WriteOptions = goose_wire_json::WriteOptions {},
    keys: Key[>..<] = [],
    events: u32 = 0,
    depth: u64 = 0,
    workspace_id: u64 = 0,
    generation: u64 = 0,
    limits: goose_wire_model::Limits = goose_wire_model::Limits {},
    selected_options: goose_wire_json::WriteOptions = goose_wire_json::WriteOptions {},
    last_kind: u8 = 0,
    last_index: u32 = 0,
    identity_open: bool = false,
    variant_pending: bool = false,
    complete: bool = false
}
fn active(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if ws.state != goose_wire_model::State.Active || encoder.complete ||
       encoder.workspace_id != ws.identity || encoder.generation != ws.generation ||
       encoder.limits != ws.limits || encoder.selected_options != encoder.options ||
       ws.format != goose_wire_model::Format.JSON {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "direct JSON encoder is not active in this workspace");
    }
    return true;
}
fn ready_event(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !active(encoder, ws) { return false; }
    if encoder.variant_pending {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "variant identity must immediately follow its model event");
    }
    encoder.identity_open = false;
    return goose_wire_workspace::work(ws, 1, 0);
}
fn admit(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, amount: u64) -> bool {
    if !goose_wire_workspace::admit_native_bytes(ws, encoder.output.len as u64, amount, 0) { return false; }
    if !goose_wire_model::within(ws.accounting.result_bytes, amount, ws.limits.result_bytes) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "direct JSON result budget exceeded");
    }
    return true;
}
fn emit(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, text: const u8[:]) -> bool {
    let start = encoder.output.len;
    if !goose_wire_workspace::reserve_result(ws, text.len as u64, 0) { return false; }
    if !goose_wire_json::emit(encoder.output, text, ws) {
        encoder.output.resize(start, 0);
        goose_wire_workspace::release_result(ws, text.len as u64, 0);
        return false;
    }
    return true;
}
fn emit_byte(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, byte: u8) -> bool {
    let text: u8[1] = [byte];
    return emit(encoder, ws, text);
}
fn newline(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, depth: u64) -> bool {
    if encoder.options.style != goose_wire_json::Style.Pretty { return true; }
    if encoder.options.indent != 0 && depth > ws.limits.output_bytes / encoder.options.indent {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "JSON indentation budget exceeded");
    }
    if !emit_byte(encoder, ws, '\n') { return false; }
    for i in (depth * encoder.options.indent) as i64 {
        if !emit_byte(encoder, ws, ' ') { return false; }
    }
    return true;
}
fn string(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, text: const u8[:]) -> bool {
    if text.len as u64 > ws.limits.string_bytes {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "JSON string byte budget exceeded");
    }
    if !goose_wire_unicode::validate_text(text, ws) { return false; }
    let size, fits = goose_wire_unicode::json_string_size_checked(text, ws);
    if !fits { return false; }
    if !admit(encoder, ws, size) ||
       !goose_wire_model::within(ws.accounting.output_bytes, size, ws.limits.output_bytes) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "escaped JSON string budget exceeded");
    }
    if !goose_wire_workspace::work(ws, size, 0) { return false; }
    if !goose_wire_workspace::reserve_result(ws, size, 0) { return false; }
    let start = encoder.output.len;
    if !goose_wire_unicode::append_json_string_cancellable(encoder.output, text, ws) {
        encoder.output.resize(start, 0);
        goose_wire_workspace::release_result(ws, size, 0);
        return false;
    }
    ws.accounting.output_bytes += size;
    return true;
}
fn wrapper(kind: u8) -> bool {
    kind == goose_wire_model::SOME || kind == goose_wire_model::NEWTYPE || kind == goose_wire_model::VARIANT_NEWTYPE
}
fn named(kind: u8) -> bool {
    kind == goose_wire_model::UNIT_STRUCT || kind == goose_wire_model::NEWTYPE || kind == goose_wire_model::TUPLE_STRUCT ||
    kind == goose_wire_model::STRUCT || goose_wire_json::variant_kind(kind)
}
fn accept(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, kind: u8) -> bool {
    if !ready_event(encoder, ws) { return false; }
    if encoder.events == 0xFFFFFFFF {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "model event index exceeds u32");
    }
    if ws.frames.len == 0 {
        if encoder.events != 0 {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "JSON operation already has a root");
        }
    } else {
        let frame .= ws.frames[ws.frames.len - 1];
        let members = goose_wire_model::associative(frame.kind);
        let limit = if members { ws.limits.members } else { ws.limits.elements };
        let count = if members { frame.count / 2 } else { frame.count };
        if count >= limit || (frame.mark != 0xFFFFFFFFFFFFFFFF && frame.count >= frame.mark) ||
           (wrapper(frame.kind) && frame.count >= 1) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "JSON compound count exceeded");
        }
        if members {
            if frame.count % 2 == 0 {
                if kind != goose_wire_model::TEXT {
                    return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "JSON object keys must be Text");
                }
                if frame.count != 0 && !emit_byte(encoder, ws, ',') { return false; }
                if !newline(encoder, ws, encoder.depth) { return false; }
            } else {
                if !emit_byte(encoder, ws, ':') { return false; }
                if encoder.options.style == goose_wire_json::Style.Pretty && !emit_byte(encoder, ws, ' ') { return false; }
            }
        } else if goose_wire_json::sequence_kind(frame.kind) {
            if frame.count != 0 && !emit_byte(encoder, ws, ',') { return false; }
            if !newline(encoder, ws, encoder.depth) { return false; }
        }
        frame.count++;
    }
    encoder.last_index = encoder.events;
    encoder.events++;
    encoder.last_kind = kind;
    encoder.identity_open = named(kind);
    return true;
}
fn remember_key(encoder: Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, start: u64) -> bool {
    // Each key consumes one u32 event. The low half of position is the
    // rollback mark; the high half is this object's one-based AVL root.
    let top = ws.frames.len - 1;
    let mark = ws.frames[top].position & 0xFFFFFFFF;
    var id = (ws.frames[top].position >> 32) as u32;
    var path = goose_wire_avl::Path {};
    while id != 0 {
        let key = encoder.keys[id - 1];
        let order, ok = goose_wire_avl::compare(encoder.output[(start as i64)..],
            encoder.output[(key.offset as i64)..((key.offset + key.length) as i64)], ws, 0);
        if !ok { return false; }
        if order == 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, 0, "duplicate decoded JSON object name"); }
        goose_wire_avl::descend(path, id, order > 0);
        id = if order > 0 { key.right } else { key.left };
    }
    let node = Key { start, encoder.output.len as u64 - start };
    if !goose_wire_workspace::key_work(ws, path.parents.len as u64, 0) ||
       !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, storage_size(node), 0) { return false; }
    encoder.keys.push(node);
    let root = goose_wire_avl::attach(encoder.keys, path);
    ws.frames[top].position = (root as u64 << 32) | mark;
    return true;
}
// The destination is untouched unless a complete typed operation succeeds.
// F has the same (value, backend, workspace) contract as a generated codec.
fn write<V, F, A>(encoder: Encoder&, value: const V&, out: A&,
                  ws: goose_wire_workspace::DecodeWorkspace&, limits: goose_wire_model::Limits = goose_wire_model::Limits {}) -> bool {
    if !goose_wire_encode::begin(encoder, ws, limits) { return false; }
    if !F(value, encoder, ws) {
        if ws.state == goose_wire_model::State.Active {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "typed codec failed without an error");
        }
        return false;
    }
    if !goose_wire_encode::finish(encoder, ws) { return false; }
    out.append(encoder.output);
    return true;
}

fn goose_wire_encode::begin(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&,
                       limits: goose_wire_model::Limits) -> bool {
    if encoder.workspace_id != 0 && !encoder.complete &&
       (encoder.workspace_id != ws.identity || encoder.generation == ws.generation) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "direct JSON encoder already owns an operation");
    }
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.JSON, limits, 3) { return false; }
    if encoder.options.style == goose_wire_json::Style.JCS || encoder.options.decimal_binary64 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "direct JSON supports only compact and pretty model output; use the buffered JCS writer");
    }
    encoder.output.resize(0, 0);
    encoder.keys.clear();
    encoder.events = 0;
    encoder.depth = 0;
    encoder.workspace_id = ws.identity;
    encoder.generation = ws.generation;
    encoder.limits = limits;
    encoder.selected_options = encoder.options;
    encoder.identity_open = false;
    encoder.variant_pending = false;
    encoder.complete = false;
    return true;
}
fn goose_wire_encode::position(encoder: goose_wire_direct_json::Encoder&) -> u32 { return encoder.events; }
fn goose_wire_encode::collection_progress(encoder: goose_wire_direct_json::Encoder&,
        ws: goose_wire_workspace::DecodeWorkspace&, parent: u32, count: u64) -> bool {
    if !goose_wire_direct_json::active(encoder, ws) || encoder.variant_pending || ws.frames.len == 0 { return false; }
    let frame = ws.frames[ws.frames.len - 1];
    return frame.token == parent && frame.count == count;
}
fn goose_wire_encode::scalar(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&,
                        kind: u8, a: u64, b: u64) -> bool {
    if !goose_wire_direct_json::active(encoder, ws) { return false; }
    var text: u8[..128] = [];
    if kind >= goose_wire_model::I8 && kind <= goose_wire_model::I128 {
        if kind != goose_wire_model::I128 {
            let value = a as! i64;
            let bits: u32 = if kind == goose_wire_model::I8 { 8 } else if kind == goose_wire_model::I16 { 16 }
                else if kind == goose_wire_model::I32 { 32 } else { 64 };
            if b != (if value < 0 { 0xFFFFFFFFFFFFFFFF } else { 0 as u64 }) ||
               (bits < 64 && (value < -(1 as i64 << (bits - 1)) || value > (1 as i64 << (bits - 1)) - 1)) {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "signed model value exceeds width");
            }
        }
        goose_wire_integer::append_decimal(text, goose_wire_integer::Int128 { a, b });
    } else if kind >= goose_wire_model::U8 && kind <= goose_wire_model::U128 {
        let bits: u32 = if kind == goose_wire_model::U8 { 8 } else if kind == goose_wire_model::U16 { 16 }
            else if kind == goose_wire_model::U32 { 32 } else if kind == goose_wire_model::U64 { 64 } else { 128 };
        if bits < 128 && (b != 0 || (bits < 64 && a >> bits != 0)) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "unsigned model value exceeds width");
        }
        goose_wire_integer::append_decimal(text, goose_wire_integer::UInt128 { a, b });
    } else if kind == goose_wire_model::BOOL {
        if a > 1 || b != 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "invalid Boolean payload"); }
        text.append(if a != 0 { "true" } else { "false" });
    } else if kind == goose_wire_model::F16 || kind == goose_wire_model::F32 || kind == goose_wire_model::F64 {
        if b != 0 || (kind == goose_wire_model::F16 && a > 0xFFFF) || (kind == goose_wire_model::F32 && a > 0xFFFFFFFF) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "floating-point payload exceeds width");
        }
        var finite = false;
        if kind == goose_wire_model::F16 { finite = goose_wire_number::append_f32(text, goose_wire_number::widen_half(a as u16)); }
        else if kind == goose_wire_model::F32 { finite = goose_wire_number::append_f32(text, binary::f32_of_bits(a as u32)); }
        else { finite = goose_wire_number::append_f64(text, binary::f64_of_bits(a)); }
        if !finite { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "JSON cannot encode nonfinite floats"); }
    } else if kind == goose_wire_model::CHAR {
        if b != 0 || a > 0x10FFFF || !goose_wire_model::is_scalar(a as u32) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, 0, "Char requires a Unicode scalar");
        }
        if !goose_wire_unicode::append_scalar(text, a as u32) { return false; }
    } else if kind == goose_wire_model::NONE || kind == goose_wire_model::UNIT || kind == goose_wire_model::UNIT_STRUCT {
        text.append("null");
    } else if kind != goose_wire_model::VARIANT_UNIT {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "operation has no direct JSON scalar representation");
    }
    if ((kind >= goose_wire_model::I8 && kind <= goose_wire_model::F64) || kind == goose_wire_model::F16) &&
       text.len as u64 > ws.limits.numeric_bytes {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "JSON numeric byte budget exceeded");
    }
    if !goose_wire_direct_json::accept(encoder, ws, kind) { return false; }
    if kind == goose_wire_model::VARIANT_UNIT { encoder.variant_pending = true; return true; }
    if kind == goose_wire_model::CHAR { return goose_wire_direct_json::string(encoder, ws, text); }
    return goose_wire_direct_json::emit(encoder, ws, text);
}
fn goose_wire_encode::boolean(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: bool) -> bool {
    return goose_wire_encode::scalar(encoder, ws, goose_wire_model::BOOL, if value { 1 } else { 0 }, 0);
}
fn goose_wire_encode::unsigned(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&,
                          kind: u8, value: goose_wire_integer::UInt128) -> bool {
    if kind < goose_wire_model::U8 || kind > goose_wire_model::U128 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "expected unsigned integer operation");
    }
    return goose_wire_encode::scalar(encoder, ws, kind, value.lo, value.hi);
}
fn goose_wire_encode::signed(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, kind: u8, value: i64) -> bool {
    if kind < goose_wire_model::I8 || kind > goose_wire_model::I64 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "expected native signed integer operation");
    }
    return goose_wire_encode::scalar(encoder, ws, kind, value as! u64, if value < 0 { 0xFFFFFFFFFFFFFFFF } else { 0 as u64 });
}
fn goose_wire_encode::signed128(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: goose_wire_integer::Int128) -> bool {
    return goose_wire_encode::scalar(encoder, ws, goose_wire_model::I128, value.lo, value.hi);
}
fn goose_wire_encode::float32(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: f32) -> bool {
    return goose_wire_encode::scalar(encoder, ws, goose_wire_model::F32, binary::bits_of_f32(value), 0);
}
fn goose_wire_encode::float64(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: f64) -> bool {
    return goose_wire_encode::scalar(encoder, ws, goose_wire_model::F64, binary::bits_of_f64(value), 0);
}
fn goose_wire_encode::character(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: u32) -> bool {
    return goose_wire_encode::scalar(encoder, ws, goose_wire_model::CHAR, value, 0);
}
fn goose_wire_encode::span(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, kind: u8, value: const u8[:]) -> bool {
    if !goose_wire_direct_json::active(encoder, ws) { return false; }
    if kind != goose_wire_model::TEXT && kind != goose_wire_model::BYTES {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "expected Text or Bytes operation");
    }
    if value.len as u64 > ws.limits.string_bytes {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "string byte budget exceeded");
    }
    if !goose_wire_direct_json::accept(encoder, ws, kind) { return false; }
    if kind == goose_wire_model::TEXT {
        let start = encoder.output.len as u64;
        if !goose_wire_direct_json::string(encoder, ws, value) { return false; }
        if ws.frames.len != 0 {
            let frame = ws.frames[ws.frames.len - 1];
            if goose_wire_model::associative(frame.kind) && frame.count % 2 == 1 {
                return goose_wire_direct_json::remember_key(encoder, ws, start);
            }
        }
        return true;
    }
    if value.len as u64 > ws.limits.elements || !goose_wire_model::within(encoder.depth, 1, ws.limits.depth) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "JSON byte array element or depth budget exceeded");
    }
    ws.accounting.max_depth = max(ws.accounting.max_depth, (encoder.depth + 1) as u32);
    if !goose_wire_direct_json::emit_byte(encoder, ws, '[') { return false; }
    for byte, i in value {
        if i != 0 && !goose_wire_direct_json::emit_byte(encoder, ws, ',') { return false; }
        if !goose_wire_direct_json::newline(encoder, ws, encoder.depth + 1) { return false; }
        var text: u8[..3] = [];
        format(text, byte);
        if !goose_wire_direct_json::emit(encoder, ws, text) { return false; }
    }
    if value.len != 0 && !goose_wire_direct_json::newline(encoder, ws, encoder.depth) { return false; }
    return goose_wire_direct_json::emit_byte(encoder, ws, ']');
}
fn goose_wire_encode::text(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: const u8[:]) -> bool {
    return goose_wire_encode::span(encoder, ws, goose_wire_model::TEXT, value);
}
fn goose_wire_encode::bytes(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: const u8[:]) -> bool {
    return goose_wire_encode::span(encoder, ws, goose_wire_model::BYTES, value);
}
fn goose_wire_encode::unit(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return goose_wire_encode::scalar(encoder, ws, goose_wire_model::UNIT, 0, 0);
}
fn goose_wire_encode::none(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return goose_wire_encode::scalar(encoder, ws, goose_wire_model::NONE, 0, 0);
}
fn goose_wire_encode::begin_compound(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&,
                                kind: u8, exact: bool, count: u64, identity: u64) -> bool {
    if !goose_wire_direct_json::active(encoder, ws) { return false; }
    if !goose_wire_json::map_kind(kind) && !goose_wire_json::sequence_kind(kind) && !goose_wire_direct_json::wrapper(kind) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "operation has no direct JSON compound representation");
    }
    let members = goose_wire_model::associative(kind);
    if members && count > 0x7FFFFFFFFFFFFFFF {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "compound count overflow");
    }
    if goose_wire_json::variant_kind(kind) && !goose_wire_workspace::admit_extent(ws, 0, 1, ws.limits.members, 0,
            "JSON variant wrapper exceeds member budget") { return false; }
    if exact && ((goose_wire_direct_json::wrapper(kind) && count != 1) || count > (if members { ws.limits.members } else { ws.limits.elements })) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "invalid exact compound count");
    }
    let depth = goose_wire_model::compound_nesting(kind, goose_wire_model::Format.JSON);
    if !goose_wire_workspace::output_depth(ws, encoder.depth, depth) { return false; }
    if !goose_wire_direct_json::accept(encoder, ws, kind) { return false; }
    let children = count * (if members { 2 } else { 1 });
    if !goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame {
        kind: kind, token: encoder.last_index, mark: if exact { children } else { 0xFFFFFFFFFFFFFFFF },
        position: encoder.keys.len as u64
    }, 0) { return false; }
    encoder.depth += depth;
    if goose_wire_json::variant_kind(kind) { encoder.variant_pending = true; return true; }
    if members { return goose_wire_direct_json::emit_byte(encoder, ws, '{'); }
    if goose_wire_json::sequence_kind(kind) { return goose_wire_direct_json::emit_byte(encoder, ws, '['); }
    return true;
}
fn goose_wire_encode::identity(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&,
                          index: u32, type_name: const u8[:], variant_name: const u8[:]) -> bool {
    if !goose_wire_direct_json::active(encoder, ws) { return false; }
    if !encoder.identity_open || index != encoder.last_index {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "identity must immediately follow its named model event");
    }
    if type_name.len as u64 > ws.limits.string_bytes || variant_name.len as u64 > ws.limits.string_bytes {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "model name byte budget exceeded");
    }
    if !goose_wire_unicode::validate_text(type_name, ws) || !goose_wire_unicode::validate_text(variant_name, ws) { return false; }
    encoder.identity_open = false;
    encoder.variant_pending = false;
    if encoder.last_kind == goose_wire_model::VARIANT_UNIT { return goose_wire_direct_json::string(encoder, ws, variant_name); }
    if goose_wire_json::variant_kind(encoder.last_kind) {
        let outer_depth = encoder.depth - goose_wire_model::compound_nesting(encoder.last_kind, goose_wire_model::Format.JSON) + 1;
        if !goose_wire_direct_json::emit_byte(encoder, ws, '{') || !goose_wire_direct_json::newline(encoder, ws, outer_depth) ||
           !goose_wire_direct_json::string(encoder, ws, variant_name) || !goose_wire_direct_json::emit_byte(encoder, ws, ':') { return false; }
        if encoder.options.style == goose_wire_json::Style.Pretty && !goose_wire_direct_json::emit_byte(encoder, ws, ' ') { return false; }
        if encoder.last_kind == goose_wire_model::VARIANT_STRUCT { return goose_wire_direct_json::emit_byte(encoder, ws, '{'); }
        if encoder.last_kind == goose_wire_model::VARIANT_TUPLE { return goose_wire_direct_json::emit_byte(encoder, ws, '['); }
    }
    return true;
}
fn goose_wire_encode::end_compound(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_direct_json::ready_event(encoder, ws) { return false; }
    if ws.frames.len == 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "no active JSON compound to close");
    }
    let frame = ws.frames[ws.frames.len - 1];
    if (frame.mark != 0xFFFFFFFFFFFFFFFF && frame.mark != frame.count) ||
       (goose_wire_model::associative(frame.kind) && frame.count % 2 != 0) || (goose_wire_direct_json::wrapper(frame.kind) && frame.count != 1) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "compound count or map alternation mismatch");
    }
    if goose_wire_json::map_kind(frame.kind) || goose_wire_json::sequence_kind(frame.kind) {
        if frame.count != 0 && !goose_wire_direct_json::newline(encoder, ws, encoder.depth - 1) { return false; }
        if !goose_wire_direct_json::emit_byte(encoder, ws, if goose_wire_json::map_kind(frame.kind) { '}' } else { ']' }) { return false; }
    }
    encoder.depth -= goose_wire_model::compound_nesting(frame.kind, goose_wire_model::Format.JSON);
    if goose_wire_json::variant_kind(frame.kind) {
        if !goose_wire_direct_json::newline(encoder, ws, encoder.depth) || !goose_wire_direct_json::emit_byte(encoder, ws, '}') { return false; }
    }
    let mark = frame.position & 0xFFFFFFFF;
    let removed = (encoder.keys.len as u64 - mark) * storage_size(goose_wire_direct_json::Key {});
    encoder.keys.resize(mark as i64, goose_wire_direct_json::Key {});
    ws.frames.resize(ws.frames.len - 1, goose_wire_workspace::Frame {});
    return goose_wire_workspace::release_component_scratch(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, removed, 0) &&
        goose_wire_workspace::release_scratch(ws, storage_size(frame), 0);
}
fn goose_wire_encode::finish(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_direct_json::ready_event(encoder, ws) { return false; }
    if encoder.events == 0 || ws.frames.len != 0 || encoder.depth != 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "JSON root is absent or has unfinished children");
    }
    encoder.complete = true;
    ws.state = goose_wire_model::State.Complete;
    return true;
}

fn goose_wire_encode::bound_to(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return encoder.workspace_id != 0 && encoder.workspace_id == ws.identity && encoder.generation == ws.generation;
}

fn goose_wire_encode::abort(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if encoder.workspace_id != ws.identity || encoder.generation != ws.generation || encoder.complete {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "cannot abort an unrelated or completed JSON operation");
    }
    if !goose_wire_workspace::release_result(ws, encoder.output.len as u64, 0) { return false; }
    encoder.output.resize(0, 0);
    encoder.keys.clear();
    if !goose_wire_workspace::restore(ws, goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 }) { return false; }
    encoder.complete = true;
    let category = if ws.error.category == goose_wire_error::Category.None { goose_wire_error::Category.Cancelled } else { ws.error.category };
    return goose_wire_workspace::fail(ws, category, 0, "JSON operation aborted");
}

fn goose_wire_encode::output_complete(encoder: goose_wire_direct_json::Encoder&) -> bool { return encoder.complete; }
fn goose_wire_encode::output_view(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&) -> const u8[:], bool {
    if encoder.workspace_id != ws.identity || encoder.generation != ws.generation ||
       encoder.limits != ws.limits || encoder.options != encoder.selected_options ||
       ws.format != goose_wire_model::Format.JSON || ws.error.category != goose_wire_error::Category.None ||
       (ws.state != goose_wire_model::State.Active && ws.state != goose_wire_model::State.Suspended && ws.state != goose_wire_model::State.Complete) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "invalid JSON output lease");
        return encoder.output[..0], false;
    }
    return encoder.output, true;
}

fn goose_wire_encode::is_human_readable(encoder: goose_wire_direct_json::Encoder&) -> bool { return true; }
