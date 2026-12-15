namespace goose_wire_direct_binary;
import std;
import binary;
import model;
import error;
import workspace;
import encode;
import integer;
import unicode;
import tape;
import cbor;
import cbor_keys;
import msgpack;
import postcard;
import piece_graph;

struct CBOR {}
struct MessagePack { named_structs: bool = true }
enum PostcardKeyPolicy { Scalar, Encoded }
struct Postcard { key_policy: PostcardKeyPolicy = PostcardKeyPolicy.Scalar }
fn format(profile: CBOR) -> goose_wire_model::Format { return goose_wire_model::Format.CBOR; }
fn format(profile: MessagePack) -> goose_wire_model::Format { return goose_wire_model::Format.MessagePack; }
fn format(profile: Postcard) -> goose_wire_model::Format { return goose_wire_model::Format.Postcard; }
fn named(profile: CBOR) -> bool { return true; }
fn named(profile: MessagePack) -> bool { return profile.named_structs; }
fn named(profile: Postcard) -> bool { return false; }
fn scalar_keys(profile: CBOR) -> bool { return false; }
fn scalar_keys(profile: MessagePack) -> bool { return false; }
fn scalar_keys(profile: Postcard) -> bool { return profile.key_policy == PostcardKeyPolicy.Scalar; }

// Encoded pieces, not model tokens. Unknown lengths change only a header piece;
// neither values nor user codec hooks are replayed when the length becomes known.
struct Piece {
    offset: u64 = 0, length: u64 = 0,
    first: u32 = 0xFFFFFFFF, last: u32 = 0xFFFFFFFF,
    next: u32 = 0xFFFFFFFF,
    suppressed: bool = false, stop: bool = false, kind: u8 = 0
}
struct Frame {
    kind: u8 = 0, piece: u32 = 0, event: u32 = 0,
    count: u64 = 0, expected: u64 = 0xFFFFFFFFFFFFFFFF,
    declaration: u64 = 0, pending: bool = false, unknown: bool = false
}
root struct Encoder<P> {
    profile: P = default<P>(),
    output: u8[>..<] = [],
    output_start: i64 = 0,
    spool: u8[>..<] = [],
    pieces: Piece[>..<] = [],
    frames: Frame[>..<] = [],
    keybytes: u8[>..<] = [],
    wire_depth: u64 = 0,
    events: u32 = 0,
    pending_unit: u32 = 0xFFFFFFFF,
    named_unit_event: u32 = 0xFFFFFFFF,
    bound_identity: u64 = 0,
    bound_generation: u64 = 0,
    selected_profile: P = default<P>(),
    selected_limits: goose_wire_model::Limits = goose_wire_model::Limits {},
    name_profile: goose_wire_model::DynamicNameProfile = goose_wire_model::DynamicNameProfile.HostSecret,
    name_binding: u64 = 0,
    active: bool = false
}
fn active<P>(encoder: Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !encoder.active || ws.state != goose_wire_model::State.Active ||
       encoder.bound_identity != ws.identity || encoder.bound_generation != ws.generation ||
       encoder.profile != encoder.selected_profile || ws.limits != encoder.selected_limits ||
       encoder.name_profile != ws.name_profile || encoder.name_binding != ws.name_binding ||
       ws.format != format(encoder.selected_profile) || !ws.output_is_scratch {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "direct binary encoder is not active in this workspace");
    }
    return true;
}
fn variant(kind: u8) -> bool {
    return kind >= goose_wire_model::VARIANT_UNIT && kind <= goose_wire_model::VARIANT_STRUCT;
}
fn fields(kind: u8) -> bool { return kind == goose_wire_model::STRUCT || kind == goose_wire_model::VARIANT_STRUCT; }
fn suppressed<P>(encoder: Encoder<P>&) -> bool {
    if encoder.frames.len == 0 { return false; }
    let frame = encoder.frames[encoder.frames.len - 1];
    return fields(frame.kind) && frame.count % 2 == 0 && !named(encoder.profile);
}
fn new_piece<P>(encoder: Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&, kind: u8) -> u32, bool {
    if !active(encoder, ws) { return 0, false; }
    if encoder.pending_unit != 0xFFFFFFFF {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "variant identity must immediately follow its event");
        return 0, false;
    }
    if encoder.events == 0xFFFFFFFF || !goose_wire_workspace::admit_pieces(ws, encoder.pieces.len as u64, 1, 0) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "direct binary event or piece limit exceeded");
        return 0, false;
    }
    let omit = suppressed(encoder);
    if encoder.frames.len == 0 {
        if encoder.pieces.len != 0 {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "direct binary encoder already has a root");
            return 0, false;
        }
    } else {
        let frame = encoder.frames[encoder.frames.len - 1];
        if frame.pending {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "variant identity must precede its children");
            return 0, false;
        }
        let map = goose_wire_model::associative(frame.kind);
        let limit = if map { ws.limits.members } else { ws.limits.elements };
        if frame.count >= frame.expected ||
           (if map { frame.count % 2 == 0 && frame.count / 2 >= limit } else { frame.count >= limit }) {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "compound element count exceeded");
            return 0, false;
        }
        if fields(frame.kind) && frame.count % 2 == 0 && kind != goose_wire_model::TEXT {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.TypeMismatch, 0, "struct field name must be Text");
            return 0, false;
        }
    }
    if !goose_wire_workspace::test_failure(ws, goose_wire_model::TestFailurePoint.OutputPiece, 0) { return 0, false; }
    if !goose_wire_workspace::reserve(ws, 46, 0) { return 0, false; }
    if !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata,
        storage_size(Piece {}), false, 0) { return 0, false; }
    let index = encoder.pieces.len as u32;
    encoder.pieces.push(Piece { offset: encoder.spool.len as u64, suppressed: omit, kind: kind });
    if encoder.frames.len != 0 {
        let top = encoder.frames.len - 1;
        let parent = encoder.frames[top].piece;
        let previous = encoder.pieces[parent].last;
        if previous == 0xFFFFFFFF { encoder.pieces[parent].first = index; }
        else { encoder.pieces[previous].next = index; }
        encoder.pieces[parent].last = index;
        encoder.frames[top].count++;
    }
    encoder.events++;
    return index, true;
}
// Every encoded fragment is pre-admitted scratch. Only real nonsuppressed
// pieces contribute to buffered output volume; scratch is released at finish.
fn stored<P>(encoder: Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&, piece: u32, start: u64) -> bool {
    let length = encoder.spool.len as u64 - start;
    if !encoder.pieces[piece].suppressed {
        if !goose_wire_model::within(ws.accounting.output_bytes, length, ws.limits.output_bytes) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "direct binary output limit exceeded");
        }
        ws.accounting.output_bytes += length;
    }
    encoder.pieces[piece].offset = start;
    encoder.pieces[piece].length = length;
    return true;
}
fn payload<P>(encoder: Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&, kind: u8, value: const u8[:]) -> bool {
    let f = format(encoder.profile);
    if f == goose_wire_model::Format.CBOR {
        return goose_wire_cbor::emit_argument(encoder.spool, ws, if kind == goose_wire_model::TEXT { 3 } else { 2 }, value.len as u64) &&
               goose_wire_cbor::emit(encoder.spool, ws, value);
    }
    if f == goose_wire_model::Format.MessagePack {
        return goose_wire_msgpack::header(encoder.spool, kind, value.len as u64, ws) && goose_wire_msgpack::emit_bytes(encoder.spool, value, ws);
    }
    if !goose_wire_postcard::write_varint(encoder.spool, goose_wire_integer::from_u64(value.len as u64), ws) { return false; }
    for byte in value { if !goose_wire_postcard::write_byte(encoder.spool, byte, ws) { return false; } }
    return true;
}
fn scalar_bits<P>(encoder: Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&, kind: u8, a: u64, b: u64) -> bool {
    let f = format(encoder.profile);
    let token = goose_wire_model::Token { kind: kind, a: a, b: b };
    if !goose_wire_cbor_keys::validate_scalar(token, ws) { return false; }
    if (kind == goose_wire_model::BOOL || kind == goose_wire_model::F32 || kind == goose_wire_model::F64) && b != 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "invalid scalar high bits");
    }
    if kind >= goose_wire_model::I8 && kind <= goose_wire_model::U128 {
        let signed = kind <= goose_wire_model::I128;
        if f == goose_wire_model::Format.CBOR {
            if goose_wire_cbor::needs_bignum(token) && !goose_wire_workspace::output_depth(ws, encoder.wire_depth, 1) { return false; }
            let negative = signed && b >> 63 != 0;
            return goose_wire_cbor::emit_integer(encoder.spool, ws, goose_wire_integer::UInt128 {
                if negative { ~a } else { a }, if negative { ~b } else { b }
            }, negative);
        }
        if f == goose_wire_model::Format.MessagePack {
            if kind == goose_wire_model::I128 || kind == goose_wire_model::U128 {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "MessagePack 128-bit integers require an explicit adapter");
            }
            if signed { return goose_wire_msgpack::write_signed(encoder.spool, a as! i64, ws); }
            return goose_wire_msgpack::write_unsigned(encoder.spool, a, ws);
        }
        if kind == goose_wire_model::I8 || kind == goose_wire_model::U8 { return goose_wire_postcard::write_byte(encoder.spool, (a & 255) as u8, ws); }
        let bits = if signed { goose_wire_integer::zigzag_encode(goose_wire_integer::Int128 { a, b }) } else { goose_wire_integer::UInt128 { a, b } };
        return goose_wire_postcard::write_varint(encoder.spool, bits, ws);
    }
    if kind == goose_wire_model::CHAR {
        if a > 0x10FFFF || !goose_wire_model::is_scalar(a as u32) || b != 0 {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, 0, "Char requires a Unicode scalar");
        }
        var bytes: u8[..4] = [];
        if !goose_wire_unicode::append_scalar(bytes, a as u32) { return false; }
        if !goose_wire_workspace::admit_extent(ws, 0, bytes.len as u64, ws.limits.string_bytes, 0,
                "encoded character exceeds string byte limit") { return false; }
        return payload(encoder, ws, goose_wire_model::TEXT, bytes);
    }
    if kind == goose_wire_model::F32 || kind == goose_wire_model::F64 || kind == goose_wire_model::F16 {
        if f == goose_wire_model::Format.CBOR { return goose_wire_cbor::emit_float(encoder.spool, ws, token, false); }
        if kind == goose_wire_model::F16 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "half float requires an explicit representation adapter"); }
        let width: u32 = if kind == goose_wire_model::F32 { 4 } else { 8 };
        if f == goose_wire_model::Format.MessagePack {
            return goose_wire_msgpack::emit(encoder.spool, if width == 4 { 0xCA } else { 0xCB }, 1, ws) && goose_wire_msgpack::emit(encoder.spool, a, width, ws);
        }
        for i in width { if !goose_wire_postcard::write_byte(encoder.spool, ((a >> (i * 8)) & 255) as u8, ws) { return false; } }
        return true;
    }
    if kind == goose_wire_model::UNIT || kind == goose_wire_model::UNIT_STRUCT || kind == goose_wire_model::NONE || kind == goose_wire_model::NULL || kind == goose_wire_model::BOOL {
        if f == goose_wire_model::Format.MessagePack && kind == goose_wire_model::UNIT_STRUCT &&
           !goose_wire_workspace::output_depth(ws, encoder.wire_depth, 1) { return false; }
        if f == goose_wire_model::Format.CBOR { return goose_wire_cbor::emit_byte(encoder.spool, ws, if kind == goose_wire_model::BOOL { (0xF4 + a) as u8 } else { 0xF6 }); }
        if f == goose_wire_model::Format.MessagePack { return goose_wire_msgpack::emit(encoder.spool, if kind == goose_wire_model::BOOL { 0xC2 + a } else if kind == goose_wire_model::UNIT_STRUCT { 0x90 } else { 0xC0 }, 1, ws); }
        if kind == goose_wire_model::BOOL { return goose_wire_postcard::write_byte(encoder.spool, a as u8, ws); }
        if kind == goose_wire_model::NONE { return goose_wire_postcard::write_byte(encoder.spool, 0, ws); }
        if kind == goose_wire_model::NULL { return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "Postcard has no untyped null"); }
        return true;
    }
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "model scalar requires an explicit binary representation adapter");
}
fn header<P>(encoder: Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&, frame: Frame, count: u64) -> bool {
    let start = encoder.spool.len as u64;
    let f = format(encoder.profile);
    let kind = frame.kind;
    if f == goose_wire_model::Format.Postcard {
        if variant(kind) {
            if frame.declaration > 0xFFFFFFFF { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "Postcard variant index exceeds u32"); }
            if !goose_wire_postcard::write_varint(encoder.spool, goose_wire_integer::from_u64(frame.declaration), ws) { return false; }
        } else if kind == goose_wire_model::SOME {
            if !goose_wire_postcard::write_byte(encoder.spool, 1, ws) { return false; }
        } else if kind == goose_wire_model::SEQUENCE || kind == goose_wire_model::MAP {
            if !goose_wire_postcard::write_varint(encoder.spool, goose_wire_integer::from_u64(count), ws) { return false; }
        }
    } else if kind != goose_wire_model::SOME && kind != goose_wire_model::NEWTYPE && kind != goose_wire_model::VARIANT_NEWTYPE && kind != goose_wire_model::VARIANT_UNIT {
        let map = kind == goose_wire_model::MAP || (fields(kind) && named(encoder.profile));
        if f == goose_wire_model::Format.CBOR {
            if kind == goose_wire_model::TAG {
                if !goose_wire_cbor::emit_argument(encoder.spool, ws, 6, frame.declaration) { return false; }
            } else if frame.unknown {
                if !goose_wire_cbor::emit_byte(encoder.spool, ws, if map { 0xBF } else { 0x9F }) { return false; }
                // The break is written directly to the final output; no spool
                // byte is retained beyond the flag already charged in Piece.
                encoder.pieces[frame.piece].stop = true;
                if !goose_wire_model::within(ws.accounting.output_bytes, 1, ws.limits.output_bytes) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "direct binary output limit exceeded"); }
                ws.accounting.output_bytes++;
            } else if !goose_wire_cbor::emit_argument(encoder.spool, ws, if map { 5 } else { 4 }, count) { return false; }
        } else {
            if !goose_wire_msgpack::header(encoder.spool, if map { goose_wire_model::MAP } else { goose_wire_model::SEQUENCE }, count, ws) { return false; }
        }
    }
    return stored(encoder, ws, frame.piece, start);
}
// Drain uses caller-budgeted traversal frames and never recurses on wire depth.
fn drain<P, A>(encoder: Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&, root: u32, destination: A&, include_suppressed: bool) -> bool {
    var saved = goose_wire_workspace::mark(ws);
    let original = destination.len;
    if !goose_wire_workspace::reserve(ws, 30, 0) { return false; }
    if !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata,
        storage_size(goose_wire_workspace::Frame {}), false, 0) { return false; }
    ws.frames.push(goose_wire_workspace::Frame { token: root, mark: 0xFFFFFFFF });
    while ws.frames.len > saved.frames {
        let top = ws.frames.len - 1;
        let current = ws.frames[top];
        let piece = encoder.pieces[current.token];
        if current.state == 0 {
            if !piece.suppressed || (include_suppressed && current.token == root) {
                if !goose_wire_workspace::admit_native_bytes(ws, destination.len as u64, piece.length, 0) { return false; }
                if include_suppressed {
                    var at: u64 = 0;
                    while at < piece.length {
                        let count = min(piece.length - at, 256);
                        if !goose_wire_workspace::key_work(ws, count, 0) ||
                           !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.ByteSpool, count, 0) { return false; }
                        destination.append(encoder.spool[((piece.offset + at) as i64)..((piece.offset + at + count) as i64)]);
                        at += count;
                        if !goose_wire_workspace::cancellation_probe(ws, count, 0) { return false; }
                    }
                } else {
                    var at: u64 = 0;
                    while at < piece.length {
                        let count = min(piece.length - at, 256);
                        if !goose_wire_workspace::work(ws, count, 0) { return false; }
                        destination.append(encoder.spool[((piece.offset + at) as i64)..((piece.offset + at + count) as i64)]);
                        at += count;
                        if !goose_wire_workspace::cancellation_probe(ws, count, 0) { return false; }
                    }
                }
                ws.frames[top].mark = piece.first;
            }
            ws.frames[top].state = 1;
        } else if current.mark != 0xFFFFFFFF {
            let child = current.mark as u32;
            ws.frames[top].mark = encoder.pieces[child].next;
            if !goose_wire_workspace::reserve(ws, 30, 0) { return false; }
            if !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata,
                storage_size(goose_wire_workspace::Frame {}), false, 0) { return false; }
            ws.frames.push(goose_wire_workspace::Frame { token: child, mark: 0xFFFFFFFF });
        } else {
            if piece.stop {
                if !goose_wire_workspace::admit_native_bytes(ws, destination.len as u64, 1, 0) { return false; }
                if include_suppressed && (!goose_wire_workspace::key_work(ws, 1, 0) ||
                    !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.ByteSpool, 1, 0)) { return false; }
                destination.push(255);
            }
            ws.frames.pop();
            ws.accounting.scratch_bytes -= 30;
            if !goose_wire_workspace::release_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata,
                storage_size(goose_wire_workspace::Frame {}), false, 0) { return false; }
        }
    }
    if include_suppressed {
        let retained = (destination.len - original) as u64;
        saved.scratch_bytes += retained;
        saved.components.byte_spool += retained;
    }
    return goose_wire_workspace::restore(ws, saved);
}
// Explicit debug validation includes suppressed nodes; they still must belong
// to exactly one parent. No recursive walk or fresh scratch owner is needed.
fn debug_validate_pieces<P>(encoder: Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if encoder.pieces.len as u64 > 0xFFFFFFFF {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, "output piece index exceeds u32");
    }
    let saved = goose_wire_workspace::mark(ws);
    let end = encoder.pieces.len as u32;
    let base, admitted = goose_wire_piece_graph::prepare(ws, 0, end, encoder.pieces.len as u64);
    if !admitted { return false; }
    var ok = true;
    if encoder.pieces[0].next != 0xFFFFFFFF {
        ok = goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, "output root has a sibling");
    }
    for index in encoder.pieces.len {
        if !ok { break; }
        let piece .= encoder.pieces[index];
        if !goose_wire_workspace::work(ws, 1, 0) ||
           !goose_wire_piece_graph::span(ws, piece.offset, piece.length, encoder.spool.len as u64) { ok = false; break; }
        var child = piece.first;
        var last: u32 = 0xFFFFFFFF;
        while child != 0xFFFFFFFF {
            if !goose_wire_piece_graph::edge(ws, base, 0, end, index as u32, child) { ok = false; break; }
            last = child;
            child = encoder.pieces[child].next;
        }
        if ok && last != piece.last {
            ok = goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, "output last-child link is inconsistent");
        }
    }
    if ok { ok = goose_wire_piece_graph::complete(ws, base, 0, end); }
    if !goose_wire_workspace::restore(ws, saved) { return false; }
    return ok;
}
// Parse only retained key encodings, paired with synthetic nulls. Actual map
// values never enter a ModelTape, including values nested inside other values.
fn keys<P>(encoder: Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&, frame: Frame) -> bool {
    let saved = goose_wire_workspace::mark(ws);
    encoder.keybytes.resize(0, 0);
    let f = format(encoder.profile);
    if f == goose_wire_model::Format.CBOR {
        if !goose_wire_cbor::emit_argument(encoder.keybytes, ws, 5, frame.count / 2) { return false; }
    } else if f == goose_wire_model::Format.MessagePack {
        if !goose_wire_msgpack::header(encoder.keybytes, goose_wire_model::MAP, frame.count / 2, ws) { return false; }
    }
    var child = encoder.pieces[frame.piece].first;
    var previous_start: i64 = 0;
    var key_kind: u8 = 0;
    while child != 0xFFFFFFFF {
        let model_kind = encoder.pieces[child].kind;
        if f == goose_wire_model::Format.Postcard && scalar_keys(encoder.profile) && !fields(frame.kind) {
            if goose_wire_model::compound(model_kind) || model_kind == goose_wire_model::F32 ||
               model_kind == goose_wire_model::F64 || model_kind == goose_wire_model::F16 ||
               variant(model_kind) || (key_kind != 0 && key_kind != model_kind) {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "Postcard map key requires a lawful scalar relation or explicit encoded-key policy");
            }
            key_kind = model_kind;
        }
        let start = encoder.keybytes.len;
        if !drain(encoder, ws, child, encoder.keybytes, true) { return false; }
        let length = encoder.keybytes.len - start;
        if f == goose_wire_model::Format.Postcard {
            var at: i64 = 0;
            while at < previous_start {
                if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
                let size = ws.slots[saved.slots + at].end;
                let offset = ws.slots[saved.slots + at].start;
                if size as i64 == length {
                    let order, ok = goose_wire_cbor_keys::bytes_compare(
                        encoder.keybytes[(offset as i64)..(offset as i64 + length)], encoder.keybytes[start..], ws);
                    if !ok { return false; }
                    if order == 0 {
                        return goose_wire_workspace::normalization_collision(ws, 0, "duplicate Postcard map key encoding");
                    }
                }
                at++;
            }
            if start as u64 > 0xFFFFFFFF || length as u64 > 0xFFFFFFFF { return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "key encoding exceeds u32"); }
            if !goose_wire_workspace::reserve(ws, 13, 0) { return false; }
            if !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes,
                storage_size(goose_wire_workspace::Slot { 0, 0, 0, false }), false, 0) { return false; }
            ws.slots.push(goose_wire_workspace::Slot { 0, start as u32, length as u32, true });
            previous_start++;
        } else {
            if !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.ByteSpool, 1, 0) { return false; }
            encoder.keybytes.push(if f == goose_wire_model::Format.CBOR { 0xF6 } else { 0xC0 });
        }
        let value = encoder.pieces[child].next;
        child = encoder.pieces[value].next;
    }
    if f != goose_wire_model::Format.Postcard {
        var owner = goose_wire_tape::DocumentOwner {};
        if !goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Wire, 0, goose_wire_tape::Storage.Scratch) { return false; }
        var ok = true;
        if f == goose_wire_model::Format.CBOR {
            var cursor = goose_wire_cbor::Cursor {};
            ok = goose_wire_cbor::parse_raw(encoder.keybytes, cursor, owner, ws);
            if ok { var view = goose_wire_cbor_keys::SemanticKeyView {}; ok = goose_wire_cbor_keys::build(view, owner, ws); }
        } else {
            var position: u64 = 0;
            ok = goose_wire_msgpack::parse_value(encoder.keybytes, position, owner, ws);
            let base = ws.frames.len - (if ok { 1 } else { 0 });
            while ok && ws.frames.len > base {
                let top = ws.frames.len - 1;
                if ws.frames[top].count == 0 {
                    owner.tokens[ws.frames[top].token].next = owner.tokens.len as u32;
                    ws.frames.pop(); ws.accounting.scratch_bytes -= 30;
                } else {
                    ws.frames[top].count--;
                    ok = goose_wire_msgpack::parse_value(encoder.keybytes, position, owner, ws);
                }
            }
            if ok { ok = goose_wire_msgpack::semantic_keys(owner, ws, false, 0); }
        }
        if !ok && ws.error.category == goose_wire_error::Category.DuplicateField {
            ws.error.stage = goose_wire_error::Stage.Normalization;
        }
        // Key validation may allocate WireTape records, never ModelTape events.
        // Their admissions stay monotonic; only live retention is reclaimed.
        if !goose_wire_tape::reset(owner, ws) || !ok { return false; }
    }
    encoder.keybytes.resize(0, 0);
    return goose_wire_workspace::restore(ws, saved);
}

fn goose_wire_encode::begin<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&, limits: goose_wire_model::Limits) -> bool {
    if encoder.active && (encoder.bound_identity != ws.identity || encoder.bound_generation == ws.generation) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "direct binary encoder already owns an operation");
    }
    if !goose_wire_workspace::begin(ws, goose_wire_direct_binary::format(encoder.profile), limits, 0) { return false; }
    ws.output_is_scratch = true;
    encoder.output_start = encoder.output.len;
    encoder.spool.resize(0, 0);
    encoder.pieces.resize(0, goose_wire_direct_binary::Piece {});
    encoder.frames.resize(0, goose_wire_direct_binary::Frame {});
    encoder.keybytes.resize(0, 0);
    encoder.events = 0;
    encoder.wire_depth = 0;
    encoder.pending_unit = 0xFFFFFFFF;
    encoder.named_unit_event = 0xFFFFFFFF;
    encoder.bound_identity = ws.identity;
    encoder.bound_generation = ws.generation;
    encoder.selected_profile = encoder.profile;
    encoder.selected_limits = limits;
    encoder.name_profile = ws.name_profile;
    encoder.name_binding = ws.name_binding;
    encoder.active = true;
    return true;
}
fn goose_wire_encode::position<P>(encoder: goose_wire_direct_binary::Encoder<P>&) -> u32 { return encoder.events; }
fn goose_wire_encode::collection_progress<P>(encoder: goose_wire_direct_binary::Encoder<P>&,
        ws: goose_wire_workspace::DecodeWorkspace&, parent: u32, count: u64) -> bool {
    if !goose_wire_direct_binary::active(encoder, ws) || encoder.pending_unit != 0xFFFFFFFF ||
       encoder.frames.len == 0 { return false; }
    let frame = encoder.frames[encoder.frames.len - 1];
    return frame.event == parent && frame.count == count;
}
fn goose_wire_encode::scalar<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&, kind: u8, a: u64, b: u64) -> bool {
    if goose_wire_model::compound(kind) || kind == 0 || kind > goose_wire_model::F16 || kind == goose_wire_model::TEXT || kind == goose_wire_model::BYTES {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "invalid direct scalar operation");
    }
    let index, ok = goose_wire_direct_binary::new_piece(encoder, ws, kind);
    if !ok { return false; }
    if kind == goose_wire_model::VARIANT_UNIT {
        encoder.pending_unit = index;
        if goose_wire_direct_binary::format(encoder.profile) == goose_wire_model::Format.Postcard {
            if a > 0xFFFFFFFF { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "Postcard variant index exceeds u32"); }
            if !goose_wire_postcard::write_varint(encoder.spool, goose_wire_integer::from_u64(a), ws) { return false; }
            return goose_wire_direct_binary::stored(encoder, ws, index, encoder.pieces[index].offset);
        }
        return true;
    }
    if !goose_wire_direct_binary::scalar_bits(encoder, ws, kind, a, b) { return false; }
    if kind == goose_wire_model::UNIT_STRUCT { encoder.named_unit_event = encoder.events - 1; }
    return goose_wire_direct_binary::stored(encoder, ws, index, encoder.pieces[index].offset);
}
fn goose_wire_encode::boolean<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&, value: bool) -> bool {
    return goose_wire_encode::scalar(encoder, ws, goose_wire_model::BOOL, if value { 1 } else { 0 }, 0);
}
fn goose_wire_encode::unsigned<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&, kind: u8, value: goose_wire_integer::UInt128) -> bool {
    if kind < goose_wire_model::U8 || kind > goose_wire_model::U128 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "expected unsigned integer operation"); }
    return goose_wire_encode::scalar(encoder, ws, kind, value.lo, value.hi);
}
fn goose_wire_encode::signed<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&, kind: u8, value: i64) -> bool {
    if kind < goose_wire_model::I8 || kind > goose_wire_model::I64 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "expected native signed integer operation"); }
    return goose_wire_encode::scalar(encoder, ws, kind, value as! u64, if value < 0 { 0xFFFFFFFFFFFFFFFF } else { 0 as u64 });
}
fn goose_wire_encode::signed128<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&, value: goose_wire_integer::Int128) -> bool { return goose_wire_encode::scalar(encoder, ws, goose_wire_model::I128, value.lo, value.hi); }
fn goose_wire_encode::float32<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&, value: f32) -> bool { return goose_wire_encode::scalar(encoder, ws, goose_wire_model::F32, binary::bits_of_f32(value), 0); }
fn goose_wire_encode::float64<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&, value: f64) -> bool { return goose_wire_encode::scalar(encoder, ws, goose_wire_model::F64, binary::bits_of_f64(value), 0); }
fn goose_wire_encode::character<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&, value: u32) -> bool { return goose_wire_encode::scalar(encoder, ws, goose_wire_model::CHAR, value, 0); }
fn goose_wire_encode::span<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&, kind: u8, value: const u8[:]) -> bool {
    if kind != goose_wire_model::TEXT && kind != goose_wire_model::BYTES { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "expected text or bytes operation"); }
    if value.len as u64 > ws.limits.string_bytes { return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "string byte limit exceeded"); }
    if kind == goose_wire_model::TEXT && !goose_wire_unicode::validate_text(value, ws) { return false; }
    let index, ok = goose_wire_direct_binary::new_piece(encoder, ws, kind);
    if !ok { return false; }
    if !goose_wire_direct_binary::payload(encoder, ws, kind, value) { return false; }
    return goose_wire_direct_binary::stored(encoder, ws, index, encoder.pieces[index].offset);
}
fn goose_wire_encode::text<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&, value: const u8[:]) -> bool { return goose_wire_encode::span(encoder, ws, goose_wire_model::TEXT, value); }
fn goose_wire_encode::bytes<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&, value: const u8[:]) -> bool { return goose_wire_encode::span(encoder, ws, goose_wire_model::BYTES, value); }
fn goose_wire_encode::unit<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { return goose_wire_encode::scalar(encoder, ws, goose_wire_model::UNIT, 0, 0); }
fn goose_wire_encode::none<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool { return goose_wire_encode::scalar(encoder, ws, goose_wire_model::NONE, 0, 0); }
fn goose_wire_encode::begin_compound<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&, kind: u8, exact: bool, count: u64, identity: u64) -> bool {
    if !goose_wire_model::compound(kind) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "expected compound operation"); }
    if kind == goose_wire_model::TAG && goose_wire_direct_binary::format(encoder.profile) != goose_wire_model::Format.CBOR {
        if !goose_wire_direct_binary::active(encoder, ws) { return false; }
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "CBOR tag requires a CBOR writer or conversion adapter");
    }
    let map = goose_wire_model::associative(kind);
    if map && count > 0x7FFFFFFFFFFFFFFF { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "compound count overflow"); }
    let wrapper = kind == goose_wire_model::SOME || kind == goose_wire_model::NEWTYPE || kind == goose_wire_model::VARIANT_NEWTYPE || kind == goose_wire_model::TAG;
    if exact && wrapper && count != 1 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "wrapper requires one child"); }
    if exact && count > (if map { ws.limits.members } else { ws.limits.elements }) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "compound count limit exceeded"); }
    if encoder.frames.len as u64 >= ws.limits.depth { return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "nesting depth exceeded"); }
    let format = goose_wire_direct_binary::format(encoder.profile);
    if format != goose_wire_model::Format.Postcard && goose_wire_direct_binary::variant(kind) &&
       !goose_wire_workspace::admit_extent(ws, 0, 1, ws.limits.members, 0, "variant wrapper exceeds member budget") { return false; }
    let nesting = goose_wire_model::compound_nesting(kind, format);
    if !goose_wire_workspace::output_depth(ws, encoder.wire_depth, nesting) { return false; }
    let event = encoder.events;
    let index, ok = goose_wire_direct_binary::new_piece(encoder, ws, kind);
    if !ok || !goose_wire_workspace::reserve(ws, 43, 0) { return false; }
    if !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata,
        storage_size(goose_wire_direct_binary::Frame {}), false, 0) { return false; }
    let frame = goose_wire_direct_binary::Frame {
        kind: kind, piece: index, event: event, declaration: identity,
        expected: if wrapper { 1 } else if exact { count * (if map { 2 } else { 1 }) } else { 0xFFFFFFFFFFFFFFFF },
        pending: goose_wire_direct_binary::variant(kind),
        unknown: !exact && !wrapper && (goose_wire_direct_binary::format(encoder.profile) != goose_wire_model::Format.Postcard || kind == goose_wire_model::SEQUENCE || kind == goose_wire_model::MAP)
    };
    encoder.frames.push(frame);
    encoder.wire_depth += nesting;
    ws.accounting.max_depth = max(ws.accounting.max_depth, encoder.frames.len as u32);
    if !frame.pending && (exact || goose_wire_direct_binary::format(encoder.profile) == goose_wire_model::Format.CBOR || wrapper) {
        return goose_wire_direct_binary::header(encoder, ws, frame, count);
    }
    return true;
}
fn goose_wire_encode::identity<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&, index: u32, type_name: const u8[:], variant_name: const u8[:]) -> bool {
    if !goose_wire_direct_binary::active(encoder, ws) { return false; }
    if !goose_wire_unicode::validate_text(type_name, ws) || !goose_wire_unicode::validate_text(variant_name, ws) { return false; }
    if type_name.len as u64 > ws.limits.string_bytes || variant_name.len as u64 > ws.limits.string_bytes { return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "model name limit exceeded"); }
    if encoder.named_unit_event == index && index + 1 == encoder.events {
        encoder.named_unit_event = 0xFFFFFFFF;
        return goose_wire_workspace::work(ws, type_name.len as u64, 0);
    }
    let unit = encoder.pending_unit != 0xFFFFFFFF;
    if index + 1 != encoder.events || (!unit && (encoder.frames.len == 0 || encoder.frames[encoder.frames.len - 1].event != index)) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "identity must immediately follow its model event");
    }
    let f = goose_wire_direct_binary::format(encoder.profile);
    if unit {
        let piece = encoder.pending_unit;
        encoder.pending_unit = 0xFFFFFFFF;
        if f == goose_wire_model::Format.Postcard { return true; }
        let start = encoder.spool.len as u64;
        if !goose_wire_direct_binary::payload(encoder, ws, goose_wire_model::TEXT, variant_name) { return false; }
        return goose_wire_direct_binary::stored(encoder, ws, piece, start);
    }
    let top = encoder.frames.len - 1;
    var frame = encoder.frames[top];
    if !frame.pending { return goose_wire_workspace::work(ws, type_name.len as u64 + variant_name.len as u64, 0); }
    encoder.frames[top].pending = false;
    if f == goose_wire_model::Format.Postcard {
        return goose_wire_direct_binary::header(encoder, ws, frame, 0);
    }
    let start = encoder.spool.len as u64;
    if f == goose_wire_model::Format.CBOR {
        if !goose_wire_cbor::emit_argument(encoder.spool, ws, 5, 1) { return false; }
    } else if !goose_wire_msgpack::header(encoder.spool, goose_wire_model::MAP, 1, ws) { return false; }
    if !goose_wire_direct_binary::payload(encoder, ws, goose_wire_model::TEXT, variant_name) { return false; }
    if !goose_wire_direct_binary::stored(encoder, ws, frame.piece, start) { return false; }
    // Reserve a distinct payload header so an unknown-length payload can be
    // finalized without replacing the already-emitted external variant name.
    if frame.kind == goose_wire_model::VARIANT_TUPLE || frame.kind == goose_wire_model::VARIANT_STRUCT {
        if !goose_wire_workspace::admit_pieces(ws, encoder.pieces.len as u64, 1, 0) ||
           !goose_wire_workspace::reserve(ws, 46, 0) { return false; }
        if !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata,
            storage_size(goose_wire_direct_binary::Piece {}), false, 0) { return false; }
        let payload = encoder.pieces.len as u32;
        encoder.pieces.push(goose_wire_direct_binary::Piece {});
        encoder.pieces[frame.piece].first = payload;
        encoder.pieces[frame.piece].last = payload;
        encoder.frames[top].piece = payload;
        frame.piece = payload;
        if frame.expected != 0xFFFFFFFFFFFFFFFF || f == goose_wire_model::Format.CBOR {
            return goose_wire_direct_binary::header(encoder, ws, frame, frame.expected / (if goose_wire_model::associative(frame.kind) { 2 } else { 1 }));
        }
    }
    return true;
}
fn goose_wire_encode::end_compound<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_direct_binary::active(encoder, ws) { return false; }
    if encoder.frames.len == 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "no active compound to close"); }
    let top = encoder.frames.len - 1;
    let frame = encoder.frames[top];
    if frame.pending || encoder.pending_unit != 0xFFFFFFFF { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "variant name metadata is required"); }
    let map = goose_wire_model::associative(frame.kind);
    if (frame.expected != 0xFFFFFFFFFFFFFFFF && frame.count != frame.expected) || (map && frame.count % 2 != 0) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "compound count or map alternation mismatch");
    }
    if map && !goose_wire_direct_binary::keys(encoder, ws, frame) { return false; }
    if frame.unknown && goose_wire_direct_binary::format(encoder.profile) != goose_wire_model::Format.CBOR {
        if !goose_wire_direct_binary::header(encoder, ws, frame, frame.count / (if map { 2 } else { 1 })) { return false; }
    }
    encoder.frames.pop();
    encoder.wire_depth -= goose_wire_model::compound_nesting(frame.kind, goose_wire_direct_binary::format(encoder.profile));
    ws.accounting.scratch_bytes -= 43;
    if !goose_wire_workspace::release_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata,
        storage_size(goose_wire_direct_binary::Frame {}), false, 0) { return false; }
    return true;
}
fn goose_wire_encode::finish<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_direct_binary::active(encoder, ws) { return false; }
    if encoder.frames.len != 0 || encoder.pieces.len == 0 || encoder.pending_unit != 0xFFFFFFFF {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "direct binary root is missing or unfinished");
    }
    let start = encoder.output.len;
    if !goose_wire_model::within(ws.accounting.result_bytes, ws.accounting.output_bytes, ws.limits.result_bytes) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "direct binary result limit exceeded");
    }
    let amount = ws.accounting.output_bytes;
    if !goose_wire_workspace::reserve_result(ws, amount, 0) { return false; }
    if !goose_wire_direct_binary::drain(encoder, ws, 0, encoder.output, false) {
        encoder.output.resize(start, 0);
        goose_wire_workspace::release_result(ws, amount, 0);
        return false;
    }
    let piece_count = encoder.pieces.len as u64;
    if !goose_wire_workspace::release_component_scratch(ws, goose_wire_model::MemoryComponent.ByteSpool,
        encoder.spool.len as u64, 0) ||
       !goose_wire_workspace::release_scratch(ws, piece_count * 46, 0) ||
       !goose_wire_workspace::release_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata,
        piece_count * storage_size(goose_wire_direct_binary::Piece {}), false, 0) { return false; }
    encoder.spool.resize(0, 0);
    encoder.pieces.resize(0, goose_wire_direct_binary::Piece {});
    encoder.keybytes.resize(0, 0);
    encoder.active = false;
    ws.state = goose_wire_model::State.Complete;
    return true;
}

fn goose_wire_encode::bound_to<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return encoder.bound_identity != 0 && encoder.bound_identity == ws.identity && encoder.bound_generation == ws.generation;
}

fn goose_wire_encode::abort<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !encoder.active || encoder.bound_identity != ws.identity || encoder.bound_generation != ws.generation ||
       encoder.output.len < encoder.output_start {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "cannot abort an unrelated or completed binary operation");
    }
    encoder.output.resize(encoder.output_start, 0);
    encoder.spool.resize(0, 0);
    encoder.pieces.resize(0, goose_wire_direct_binary::Piece {});
    encoder.frames.resize(0, goose_wire_direct_binary::Frame {});
    encoder.wire_depth = 0;
    encoder.keybytes.resize(0, 0);
    if !goose_wire_workspace::restore(ws, goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 }) { return false; }
    encoder.active = false;
    let category = if ws.error.category == goose_wire_error::Category.None { goose_wire_error::Category.Cancelled } else { ws.error.category };
    return goose_wire_workspace::fail(ws, category, 0, "binary operation aborted");
}

fn goose_wire_encode::output_complete<P>(encoder: goose_wire_direct_binary::Encoder<P>&) -> bool { return !encoder.active; }
fn goose_wire_encode::output_view<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&) -> const u8[:], bool {
    if encoder.bound_identity != ws.identity || encoder.bound_generation != ws.generation ||
       encoder.selected_limits != ws.limits || encoder.profile != encoder.selected_profile ||
       encoder.name_profile != ws.name_profile || encoder.name_binding != ws.name_binding ||
       ws.format != goose_wire_direct_binary::format(encoder.selected_profile) ||
       encoder.output_start < 0 || encoder.output_start > encoder.output.len ||
       ws.error.category != goose_wire_error::Category.None ||
       (ws.state != goose_wire_model::State.Active && ws.state != goose_wire_model::State.Suspended && ws.state != goose_wire_model::State.Complete) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "invalid binary output lease");
        return encoder.output[..0], false;
    }
    return encoder.output[encoder.output_start..], true;
}

fn goose_wire_encode::is_human_readable<P>(encoder: goose_wire_direct_binary::Encoder<P>&) -> bool { return false; }
