import std;
import model;
import error;
import workspace;
import tape;
import decode;
import raw;
import borrowed;
import json_format;
import cbor;

struct Person { name: goose_wire_borrowed::BorrowedText }
fn json_text(input: const u8[:], copied: bool) {
    var lease = goose_wire_raw::InputLease { input, 17 };
    var retained = goose_wire_borrowed::RetainedTextOwner {};
    var document = goose_wire_tape::DocumentOwner {};
    var parsews = goose_wire_workspace::DecodeWorkspace {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(input, document, parsews));
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(document), ws);
    assert(made);
    let name, accepted = goose_wire_borrowed::decode_text(cursor, lease, retained, ws);
    assert(accepted && goose_wire_decode::complete(cursor, ws));
    let person = Person { name };
    match person.name.span {
        Input span => { assert(!copied && span.start == 1 && span.length == 3); },
        Retained span => { assert(copied && span.start == 0 && span.length == 3); },
    }
    assert(goose_wire_tape::reset(document, parsews));
    let text, readable = goose_wire_borrowed::text(person.name, ws);
    assert(readable && text == "Ada");
    assert(retained.bytes.len == (if copied { 3 } else { 0 }));
    assert(ws.accounting.result_bytes == (if copied { 3 } else { 0 }));
    assert(goose_wire_raw::invalidate(lease));
    let after_input, valid_input = goose_wire_borrowed::text(person.name, ws);
    assert(valid_input == copied);
    if copied {
        assert(after_input == "Ada");
        goose_wire_borrowed::retire(retained);
        let expired, still_valid = goose_wire_borrowed::text(person.name, ws);
        assert(!still_valid && expired.len == 0 && ws.error.category == goose_wire_error::Category.APIState);
    } else { assert(ws.error.category == goose_wire_error::Category.APIState); }
}
fn chunked_bytes() {
    // The break marker equals the decoded byte: it must not be mistaken for
    // a contiguous payload span simply because a suffix compares equal.
    let input = "\x5F\x41\xFF\xFF";
    var lease = goose_wire_raw::InputLease { input, 18 };
    var retained = goose_wire_borrowed::RetainedTextOwner {};
    var document = goose_wire_tape::DocumentOwner {};
    var parsews = goose_wire_workspace::DecodeWorkspace {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_cbor::parse_document(input, document, parsews, goose_wire_model::Limits {}));
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(document), ws);
    assert(made);
    let value, accepted = goose_wire_borrowed::decode_bytes(cursor, lease, retained, ws);
    assert(accepted);
    match value.span { Input span => { assert(false); }, Retained span => { assert(span.length == 1); }, }
    assert(goose_wire_raw::invalidate(lease));
    let data, readable = goose_wire_borrowed::bytes(value, ws);
    assert(readable && data == "\xFF");
}
fn replaced_owners() {
    let input = "\x82\x63Ada\x42hi";
    var lease = goose_wire_raw::InputLease { input, 21 };
    var retained = goose_wire_borrowed::RetainedTextOwner {};
    var document = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_cbor::parse_document(input, document, ws, goose_wire_model::Limits {}));
    assert(goose_wire_workspace::reset(ws));
    let root, made = goose_wire_decode::make(goose_wire_tape::root(document), ws);
    assert(made && goose_wire_decode::open(root, ws, false));
    let first, found = goose_wire_decode::next_element(root, ws);
    assert(found);
    let name, named = goose_wire_borrowed::decode_text(first, lease, retained, ws);
    assert(named && goose_wire_decode::finish_child(root, first, ws));
    let second, present = goose_wire_decode::next_element(root, ws);
    assert(present);
    let data, read = goose_wire_borrowed::decode_bytes(second, lease, retained, ws);
    assert(read && goose_wire_decode::finish_child(root, second, ws) && goose_wire_decode::close(root, ws));
    assert(retained.used == 0);
    lease = goose_wire_raw::InputLease { "\x82\x63Bob\x42no", 22 };
    let stale_name, valid_name = goose_wire_borrowed::text(name, ws);
    assert(!valid_name && stale_name.len == 0 && ws.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_workspace::reset(ws));
    let stale_data, valid_data = goose_wire_borrowed::bytes(data, ws);
    assert(!valid_data && stale_data.len == 0 && ws.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_workspace::reset(ws));
    let owned, copied = goose_wire_borrowed::retain_content("Ada", retained, ws);
    assert(copied);
    retained.identity = goose_wire_model::issue_identity();
    let stale_copy, valid_copy = goose_wire_borrowed::view(owned, ws);
    assert(!valid_copy && stale_copy.bytes.len == 0 && ws.error.category == goose_wire_error::Category.APIState);
}
fn stale_cursor() {
    let input = "\"A\\u0064a\"";
    var lease = goose_wire_raw::InputLease { input, 19 };
    var retained = goose_wire_borrowed::RetainedTextOwner {};
    var document = goose_wire_tape::DocumentOwner {};
    var parsews = goose_wire_workspace::DecodeWorkspace {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(input, document, parsews));
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(document), ws);
    assert(made);
    let first, accepted = goose_wire_borrowed::decode_text(cursor, lease, retained, ws);
    assert(accepted && retained.bytes == "Ada");
    let second, repeated = goose_wire_borrowed::decode_text(cursor, lease, retained, ws);
    assert(!repeated && retained.bytes == "Ada" && ws.accounting.result_bytes == 3);
    assert(ws.error.category == goose_wire_error::Category.APIState);
}
fn main() {
    json_text("\"Ada\"", false);
    json_text("\"A\\u0064a\"", true);
    chunked_bytes();
    replaced_owners();
    stale_cursor();
    print("borrowed input/retained provenance, owner lifetimes and stale cursor fixtures passed");
}
