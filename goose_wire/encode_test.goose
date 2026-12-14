import std;
import encode;
import model;
import error;
import workspace;
import tape;
import descriptor;
import unicode;
import direct_json;
import direct_binary;

fn failed_operation_binding<E>(encoder: E&, unrelated: E&) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(!goose_wire_encode::bound_to(encoder, ws));
    assert(goose_wire_encode::begin(encoder, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::text(encoder, ws, "payload"));
    assert(goose_wire_encode::bound_to(encoder, ws) && !goose_wire_encode::bound_to(unrelated, ws));
    assert(!goose_wire_workspace::fail(ws, goose_wire_error::Category.IO, 0, "transport failed"));
    assert(goose_wire_encode::bound_to(encoder, ws) && !goose_wire_encode::bound_to(unrelated, ws));
    assert(ws.error.category == goose_wire_error::Category.IO);
    assert(!goose_wire_encode::abort(encoder, ws));
    assert(ws.error.category == goose_wire_error::Category.IO);
    assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_encode::bound_to(encoder, ws));
}

fn wrong_owner() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var other = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_encode::begin(doc, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::SEQUENCE, true, 0, 0));
    assert(!goose_wire_encode::end_compound(other, ws));
    assert(ws.error.category == goose_wire_error::Category.APIState && other.tokens.len == 0);
    assert(!goose_wire_encode::abort(doc, ws));
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_encode::begin(other, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(other, ws, goose_wire_model::SEQUENCE, true, 1, 0));
    assert(goose_wire_encode::unit(other, ws) && goose_wire_encode::end_compound(other, ws));
    assert(goose_wire_encode::finish(other, ws));
    let published = goose_wire_tape::root(other);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_encode::begin(doc, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::SEQUENCE, true, 0, 0));
    assert(!goose_wire_encode::end_compound(other, ws) && ws.error.category == goose_wire_error::Category.APIState);
    assert(!goose_wire_encode::abort(doc, ws));
    assert(goose_wire_workspace::reset(ws));
    let token, valid = goose_wire_tape::read(published, ws);
    assert(valid && token.c == 1 && token.next == 2);
    // Sharing a ledger does not make another builder the frame's owner.
    assert(goose_wire_encode::begin(doc, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::SEQUENCE, true, 0, 0));
    assert(goose_wire_tape::begin(other, ws, goose_wire_model::Domain.Model, 0));
    assert(goose_wire_tape::append(other, ws, goose_wire_model::Token { kind: goose_wire_model::SEQUENCE }));
    assert(!goose_wire_encode::end_compound(other, ws) && ws.error.category == goose_wire_error::Category.APIState);
    assert(other.tokens[0].next == 0 && doc.tokens[0].next == 0);
    assert(goose_wire_tape::reset(other, ws) && !goose_wire_encode::abort(doc, ws));
}

fn main() {
    wrong_owner();
    var model_encoder = goose_wire_tape::DocumentOwner {}; var other_model = goose_wire_tape::DocumentOwner {};
    failed_operation_binding(model_encoder, other_model);
    var json_encoder = goose_wire_direct_json::Encoder {}; var other_json = goose_wire_direct_json::Encoder {};
    failed_operation_binding(json_encoder, other_json);
    var cbor_encoder = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::CBOR> {};
    var other_cbor = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::CBOR> {};
    failed_operation_binding(cbor_encoder, other_cbor);
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_encode::begin(doc, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::STRUCT, true, 2, 7));
    assert(goose_wire_encode::identity(doc, ws, 0, "User", ""));
    assert(goose_wire_encode::text(doc, ws, "id"));
    assert(goose_wire_encode::signed(doc, ws, goose_wire_model::I16, -7));
    assert(goose_wire_encode::text(doc, ws, "name"));
    assert(goose_wire_encode::text(doc, ws, "Ada"));
    assert(goose_wire_encode::end_compound(doc, ws));
    assert(goose_wire_encode::finish(doc, ws));
    assert(doc.domain == goose_wire_model::Domain.Model);
    assert(doc.tokens[0].kind == goose_wire_model::STRUCT && doc.tokens[0].c == 2);
    assert(doc.tokens[2].kind == goose_wire_model::I16);
    let identity, named = goose_wire_tape::annotation(goose_wire_tape::root(doc), ws);
    assert(named && identity.type_length == 4);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_encode::begin(doc, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::MAP, true, 1, 0));
    assert(goose_wire_encode::text(doc, ws, "key"));
    assert(!goose_wire_encode::end_compound(doc, ws));
    assert(ws.error.category == goose_wire_error::Category.InvalidLength);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_encode::begin(doc, ws, goose_wire_model::Limits {}));
    assert(!goose_wire_encode::signed(doc, ws, goose_wire_model::I8, 128));
    assert(ws.error.category == goose_wire_error::Category.Range);
    var encoded: u8[>..] = [];
    assert(goose_wire_unicode::append_scalar(encoded, 0x10000));
    let bmp: u8[3] = [0xEE, 0x80, 0x80];
    assert(goose_wire_unicode::validate(encoded));
    assert(goose_wire_unicode::compare_utf16(encoded, bmp) < 0);
    let overlong: u8[2] = [0xC0, 0x80];
    let surrogate: u8[3] = [0xED, 0xA0, 0x80];
    let outside: u8[4] = [0xF4, 0x90, 0x80, 0x80];
    assert(!goose_wire_unicode::validate(overlong));
    assert(!goose_wire_unicode::validate(surrogate));
    assert(!goose_wire_unicode::validate(outside));
    assert(!goose_wire_unicode::validate(encoded[..3]));
    print("model recording, protocol rejection and Unicode checks passed");
}
