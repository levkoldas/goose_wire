namespace goose_wire_capture_primitives;
import std;
import model;
import error;
import workspace;
import tape;
import encode;
import number;
import direct_json;
import direct_binary;
import cbor;
import msgpack;

// Model extensions use flags for the signed extension code; a/b are the byte
// arena span, never c. Nontext payloads must not be billed as DecodedText.
fn valid_simple(code: u64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if code > 255 || (code >= 24 && code < 32) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Syntax, 0, "reserved CBOR simple value");
    }
    return true;
}
fn valid_extension(code: i8, bytes: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if bytes.len as u64 > ws.limits.string_bytes {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "extension payload byte limit exceeded");
    }
    if code == -1 {
        let timestamp, valid = goose_wire_msgpack::timestamp(bytes, ws, 0);
        return valid;
    }
    return true;
}
fn goose_wire_encode::decimal(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, text: const u8[:]) -> bool {
    let scanned, valid = goose_wire_number::scan(text, ws);
    if !valid { return false; }
    let offset = document.bytes.len as u64;
    return goose_wire_tape::append_bytes(document, ws, text, 0) &&
        goose_wire_encode::scalar(document, ws, goose_wire_model::DECIMAL, offset, text.len as u64);
}
fn goose_wire_encode::simple(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, code: u64) -> bool {
    return goose_wire_capture_primitives::valid_simple(code, ws) && goose_wire_encode::scalar(document, ws, goose_wire_model::SIMPLE, code, 0);
}
fn goose_wire_encode::extension(document: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, code: i8, bytes: const u8[:]) -> bool {
    if !goose_wire_capture_primitives::valid_extension(code, bytes, ws) { return false; }
    let offset = document.bytes.len as u64;
    if !goose_wire_tape::append_bytes(document, ws, bytes, 0) ||
       !goose_wire_encode::scalar(document, ws, goose_wire_model::EXTENSION, offset, bytes.len as u64) { return false; }
    document.tokens[document.tokens.len - 1].flags = code as! u8;
    return true;
}
fn goose_wire_encode::decimal(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, text: const u8[:]) -> bool {
    if !goose_wire_direct_json::active(encoder, ws) { return false; }
    let scanned, valid = goose_wire_number::scan(text, ws);
    if !valid { return false; }
    // Direct JSON begin rejects JCS/binary64 profiles; this is the exact same
    // ordinary-number spelling path as json_format::write_decimal.
    return goose_wire_direct_json::accept(encoder, ws, goose_wire_model::DECIMAL) &&
        goose_wire_direct_json::emit(encoder, ws, text);
}
fn goose_wire_encode::simple(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, code: u64) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "JSON has no native simple value");
}
fn goose_wire_encode::extension(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, code: i8, bytes: const u8[:]) -> bool {
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "JSON extensions require an explicit representation adapter");
}
fn goose_wire_encode::decimal<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&, text: const u8[:]) -> bool {
    if !goose_wire_direct_binary::active(encoder, ws) { return false; }
    let target = goose_wire_direct_binary::format(encoder.profile);
    if target == goose_wire_model::Format.Postcard {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "Postcard decimal requires an explicit representation adapter");
    }
    let scanned, valid = goose_wire_number::scan(text, ws);
    if !valid { return false; }
    let token, exact = goose_wire_number::integer_token(text, target);
    if !exact {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "decimal requires an explicit numeric projection policy");
    }
    return goose_wire_encode::scalar(encoder, ws, token.kind, token.a, token.b);
}
fn goose_wire_encode::simple<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&, code: u64) -> bool {
    if !goose_wire_direct_binary::active(encoder, ws) { return false; }
    if goose_wire_direct_binary::format(encoder.profile) != goose_wire_model::Format.CBOR {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "destination has no native CBOR simple value");
    }
    if !goose_wire_capture_primitives::valid_simple(code, ws) { return false; }
    let index, admitted = goose_wire_direct_binary::new_piece(encoder, ws, goose_wire_model::SIMPLE);
    return admitted && goose_wire_cbor::emit_argument(encoder.spool, ws, 7, code) &&
        goose_wire_direct_binary::stored(encoder, ws, index, encoder.pieces[index].offset);
}
fn goose_wire_encode::extension<P>(encoder: goose_wire_direct_binary::Encoder<P>&, ws: goose_wire_workspace::DecodeWorkspace&, code: i8, bytes: const u8[:]) -> bool {
    if !goose_wire_direct_binary::active(encoder, ws) { return false; }
    if goose_wire_direct_binary::format(encoder.profile) != goose_wire_model::Format.MessagePack {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "destination extensions require an explicit representation adapter");
    }
    if bytes.len as u64 > ws.limits.string_bytes {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "extension payload byte limit exceeded");
    }
    var timestamp = goose_wire_msgpack::Timestamp { 0, 0 };
    if code == -1 {
        let parsed, valid = goose_wire_msgpack::timestamp(bytes, ws, 0);
        if !valid { return false; }
        timestamp = parsed;
    }
    let index, admitted = goose_wire_direct_binary::new_piece(encoder, ws, goose_wire_model::EXTENSION);
    if !admitted { return false; }
    if code == -1 {
        if !goose_wire_msgpack::write_timestamp(encoder.spool, timestamp, ws) { return false; }
    } else if !goose_wire_msgpack::header(encoder.spool, goose_wire_model::EXTENSION, bytes.len as u64, ws) ||
        !goose_wire_msgpack::emit(encoder.spool, (code as! u8) as u64, 1, ws) ||
        !goose_wire_msgpack::emit_bytes(encoder.spool, bytes, ws) { return false; }
    return goose_wire_direct_binary::stored(encoder, ws, index, encoder.pieces[index].offset);
}
