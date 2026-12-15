namespace goose_wire_encode;
import std;
import binary;
import model;
import error;
import workspace;
import tape;
import unicode;
import integer;

fn begin(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
         limits: goose_wire_model::Limits) -> bool {
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, limits, 0) { return false; }
    let intermediate = document.recording_target != goose_wire_model::Format.Model;
    let storage = if intermediate { goose_wire_tape::Storage.Scratch } else { goose_wire_tape::Storage.Result };
    if !goose_wire_tape::begin(document, ws, goose_wire_model::Domain.Model, 0, storage) { return false; }
    // The recorded tape has no source spans, but generated mapping choices
    // (notably enum tags) must see the actual destination.
    ws.format = document.recording_target;
    return true;
}
fn active(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if ws.state != goose_wire_model::State.Active || !bound_to(document, ws) || document.published ||
       document.domain != goose_wire_model::Domain.Model ||
       (ws.frames.len != 0 && ws.frames[ws.frames.len - 1].position != document.identity) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "recorder is not active");
    }
    return true;
}
fn accept(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !active(document, ws) { return false; }
    if ws.frames.len == 0 {
        if document.tokens.len != 0 {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "model operation already has a root");
        }
    } else {
        let frame .= ws.frames[ws.frames.len - 1];
        let members = goose_wire_model::associative(frame.kind);
        let limit = if members { ws.limits.members } else { ws.limits.elements };
        let count = if members { frame.count / 2 } else { frame.count };
        if count >= limit || (frame.mark != 0xFFFFFFFFFFFFFFFF && frame.count >= frame.mark) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "compound element count exceeded");
        }
        frame.count++;
    }
    return true;
}
fn scalar(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
          kind: u8, a: u64, b: u64) -> bool {
    if goose_wire_model::compound(kind) || kind == 0 || kind > goose_wire_model::F16 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "invalid scalar model operation");
    }
    if !accept(document, ws) { return false; }
    return goose_wire_tape::append(document, ws, goose_wire_model::Token {
        kind: kind, next: (document.tokens.len + 1) as u32, a: a, b: b
    });
}
fn boolean(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, value: bool) -> bool {
    return scalar(document, ws, goose_wire_model::BOOL, if value { 1 } else { 0 }, 0);
}
fn unsigned(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
            kind: u8, value: goose_wire_integer::UInt128) -> bool {
    if kind < goose_wire_model::U8 || kind > goose_wire_model::U128 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "expected unsigned integer operation");
    }
    let bits: u32 = if kind == goose_wire_model::U8 { 8 } else if kind == goose_wire_model::U16 { 16 }
        else if kind == goose_wire_model::U32 { 32 } else if kind == goose_wire_model::U64 { 64 } else { 128 };
    if bits < 128 && (value.hi != 0 || (bits < 64 && value.lo >> bits != 0)) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "unsigned model value exceeds width");
    }
    return scalar(document, ws, kind, value.lo, value.hi);
}
fn signed(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
          kind: u8, value: i64) -> bool {
    if kind < goose_wire_model::I8 || kind > goose_wire_model::I64 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "expected native signed integer operation");
    }
    let bits: u32 = if kind == goose_wire_model::I8 { 8 } else if kind == goose_wire_model::I16 { 16 }
        else if kind == goose_wire_model::I32 { 32 } else { 64 };
    if bits < 64 && (value < -(1 as i64 << (bits - 1)) || value > (1 as i64 << (bits - 1)) - 1) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "signed model value exceeds width");
    }
    return scalar(document, ws, kind, value as! u64, if value < 0 { 0xFFFFFFFFFFFFFFFF } else { 0 as u64 });
}
fn signed128(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
             value: goose_wire_integer::Int128) -> bool {
    return scalar(document, ws, goose_wire_model::I128, value.lo, value.hi);
}
fn float32(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, value: f32) -> bool {
    return scalar(document, ws, goose_wire_model::F32, binary::bits_of_f32(value), 0);
}
fn float64(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, value: f64) -> bool {
    return scalar(document, ws, goose_wire_model::F64, binary::bits_of_f64(value), 0);
}
fn character(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, value: u32) -> bool {
    if !goose_wire_model::is_scalar(value) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, 0, "Char requires a Unicode scalar");
    }
    return scalar(document, ws, goose_wire_model::CHAR, value, 0);
}
fn span(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
        kind: u8, value: const u8[:]) -> bool {
    if kind != goose_wire_model::TEXT && kind != goose_wire_model::BYTES {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "expected text or bytes operation");
    }
    if value.len as u64 > ws.limits.string_bytes {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "string byte limit exceeded");
    }
    if kind == goose_wire_model::TEXT && !goose_wire_unicode::validate_text(value, ws) { return false; }
    let offset = document.bytes.len as u64;
    if !goose_wire_tape::append_bytes(document, ws, value, 0, kind == goose_wire_model::TEXT) { return false; }
    return scalar(document, ws, kind, offset, value.len as u64);
}
fn text(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, value: const u8[:]) -> bool {
    return span(document, ws, goose_wire_model::TEXT, value);
}
fn bytes(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, value: const u8[:]) -> bool {
    return span(document, ws, goose_wire_model::BYTES, value);
}
fn unit(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return scalar(document, ws, goose_wire_model::UNIT, 0, 0);
}
fn none(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return scalar(document, ws, goose_wire_model::NONE, 0, 0);
}
// exact=false uses an advisory/unknown count, never an encoded length.
fn begin_compound(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
                  kind: u8, exact: bool, count: u64, identity: u64) -> bool {
    if !goose_wire_model::compound(kind) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "expected compound operation");
    }
    if goose_wire_model::associative(kind) && count > 0x7FFFFFFFFFFFFFFF {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "compound count overflow");
    }
    if !accept(document, ws) { return false; }
    let index = document.tokens.len as u32;
    if !goose_wire_tape::append(document, ws, goose_wire_model::Token { kind: kind, a: identity }) { return false; }
    let children = count * (if goose_wire_model::associative(kind) { 2 } else { 1 });
    return goose_wire_workspace::push_frame(ws, goose_wire_workspace::Frame {
        kind: kind, token: index, position: document.identity,
        mark: if exact { children } else { 0xFFFFFFFFFFFFFFFF }
    }, 0);
}
fn end_compound(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !active(document, ws) || ws.frames.len == 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "no active compound to close");
    }
    let frame = ws.frames[ws.frames.len - 1];
    if frame.token >= document.tokens.len || document.tokens[frame.token].kind != frame.kind ||
       document.tokens[frame.token].next != 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "model frame no longer refers to an open compound");
    }
    if (frame.mark != 0xFFFFFFFFFFFFFFFF && frame.mark != frame.count) ||
       (goose_wire_model::associative(frame.kind) && frame.count % 2 != 0) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "compound count or map alternation mismatch");
    }
    document.tokens[frame.token].next = document.tokens.len as u32;
    document.tokens[frame.token].c = frame.count / (if goose_wire_model::associative(frame.kind) { 2 } else { 1 });
    ws.frames.resize(ws.frames.len - 1, goose_wire_workspace::Frame {});
    ws.accounting.scratch_bytes -= 30;
    return true;
}
// Positional writers consume the descriptor ID, not the human-readable
// names. A variant's ordinal already occupies a; its type belongs in b.
fn typed_identity<E>(encoder: E&, ws: goose_wire_workspace::DecodeWorkspace&, index: u32,
                      descriptor: u32, type_name: const u8[:], variant_name: const u8[:]) -> bool {
    const if same<E, goose_wire_tape::DocumentOwner> {
        if goose_wire_model::positional_variants(ws.format) {
            if !active(encoder, ws) || index >= encoder.tokens.len {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "invalid positional model identity");
            }
            let kind = encoder.tokens[index].kind;
            if kind >= goose_wire_model::VARIANT_UNIT && kind <= goose_wire_model::VARIANT_STRUCT { encoder.tokens[index].b = descriptor; }
            else { encoder.tokens[index].a = descriptor; }
            return true;
        }
    }
    return identity(encoder, ws, index, type_name, variant_name);
}
fn identity(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
            index: u32, type_name: const u8[:], variant_name: const u8[:]) -> bool {
    if !goose_wire_unicode::validate_text(type_name, ws) ||
       !goose_wire_unicode::validate_text(variant_name, ws) { return false; }
    let type_offset = document.bytes.len as u64;
    if !goose_wire_tape::append_bytes(document, ws, type_name, 0) { return false; }
    let variant_offset = document.bytes.len as u64;
    if !goose_wire_tape::append_bytes(document, ws, variant_name, 0) { return false; }
    return goose_wire_tape::annotate(document, ws, goose_wire_tape::Annotation {
        token: index, type_offset: type_offset, type_length: type_name.len as u64,
        variant_offset: variant_offset, variant_length: variant_name.len as u64
    });
}
fn finish(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !active(document, ws) || ws.frames.len != 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "model root has unfinished children");
    }
    if !goose_wire_tape::finalize(document, ws) { return false; }
    ws.state = goose_wire_model::State.Complete;
    return true;
}

fn position(document: goose_wire_tape::DocumentOwner&) -> u32 {
    return document.tokens.len as u32;
}

// Ownership only: cancellation must remain possible after an earlier error.
fn bound_to(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return !document.retired && document.billing_workspace != 0 &&
        document.billing_workspace == ws.identity && document.billing_generation == ws.generation;
}

fn abort(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if document.published || document.billing_workspace != ws.identity || document.billing_generation != ws.generation {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "cannot abort an unrelated or completed model operation");
    }
    if !goose_wire_tape::reset(document, ws) ||
       !goose_wire_workspace::restore(ws, goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 }) { return false; }
    let category = if ws.error.category == goose_wire_error::Category.None { goose_wire_error::Category.Cancelled } else { ws.error.category };
    return goose_wire_workspace::fail(ws, category, 0, "model operation aborted");
}

fn is_human_readable(document: goose_wire_tape::DocumentOwner&) -> bool { return document.model_human_readable; }

// The parent event identifies this exact collection even if a callback closes
// and replaces a frame at the same depth. Nested children may emit many events.
fn collection_progress(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&,
        parent: u32, count: u64) -> bool {
    if !active(document, ws) || ws.frames.len == 0 { return false; }
    let frame = ws.frames[ws.frames.len - 1];
    return frame.token == parent && frame.count == count;
}
fn collection_child<E>(encoder: E&, ws: goose_wire_workspace::DecodeWorkspace&, generation: u64,
        parent: u32, count: u64, accepted: bool) -> bool {
    if !accepted || ws.generation != generation || !collection_progress(encoder, ws, parent, count) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "collection callback must complete exactly one child");
    }
    return true;
}

// Known-size iterable conveniences. Element/key/value callbacks emit one
// ordinary value each; they neither begin nor finish the surrounding root.
// A single pass: O(elements) plus callback work, no intermediate model/copy.
fn collect_compound<C, E, Element>(values: const C&, encoder: E&,
        ws: goose_wire_workspace::DecodeWorkspace&, kind: u8) -> bool {
    let generation = ws.generation;
    let parent = position(encoder);
    if !begin_compound(encoder, ws, kind, true, values.len as u64, 0) { return false; }
    for value, index in values {
        if !collection_child(encoder, ws, generation, parent, index as u64 + 1,
                Element(value, encoder, ws)) { return false; }
    }
    return end_compound(encoder, ws);
}
fn collect_sequence<C, E, Element>(values: const C&, encoder: E&,
        ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return collect_compound(values, encoder, ws, goose_wire_model::SEQUENCE, Element);
}
fn collect_tuple<C, E, Element>(values: const C&, encoder: E&,
        ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return collect_compound(values, encoder, ws, goose_wire_model::TUPLE, Element);
}
// Entries expose key/value, as goose_wire_value::OrderedMap.entries does.
fn collect_map<C, E, Key, Value>(entries: const C&, encoder: E&,
        ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let generation = ws.generation;
    let parent = position(encoder);
    if !begin_compound(encoder, ws, goose_wire_model::MAP, true, entries.len as u64, 0) { return false; }
    for entry, index in entries {
        let count = index as u64 * 2;
        if !collection_child(encoder, ws, generation, parent, count + 1, Key(entry.key, encoder, ws)) ||
           !collection_child(encoder, ws, generation, parent, count + 2, Value(entry.value, encoder, ws)) { return false; }
    }
    return end_compound(encoder, ws);
}
// Format returns Option<Text> and owns any allocations inside the trusted
// custom hook. Native text admission validates UTF-8/limits before emission.
// None propagates its diagnostic, or supplies Conversion if none was supplied.
fn display_to_text<T, E, Format>(value: const T&, encoder: E&,
        ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_workspace::test_failure(ws, goose_wire_model::TestFailurePoint.Conversion, 0) { return false; }
    match Format(value, ws) {
        None => { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "display conversion failed"); },
        Some formatted => { return text(encoder, ws, formatted.value.bytes); },
    }
}
