import std;
import capture;
import model;
import error;
import workspace;
import tape;
import value;
import encode;
import decode;
import borrowed;
import raw;
import json_format;
import cbor;
import msgpack;
import direct_json;
import direct_binary;

enum OwnedOutcome { Value { value: goose_wire_capture::OwnedMembers }, Error { error: goose_wire_error::Error } }
enum BorrowedOutcome { Value { value: goose_wire_capture::BorrowedMembers }, Error { error: goose_wire_error::Error } }
fn known(name: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> u32 {
    if !goose_wire_workspace::key_work(ws, name.len as u64 + 1, 0) { return 0xFFFFFFFF; }
    return if name == "id" { 0 } else { 0xFFFFFFFF };
}
fn owned(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> OwnedOutcome.. {
    fn failure() { return OwnedOutcome.Error { copy(ws.error) } from owned; }
    return OwnedOutcome.Value { goose_wire_capture::read_owned(cursor, ws, known, failure) };
}
fn borrowed(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> BorrowedOutcome.. {
    fn failure() { return BorrowedOutcome.Error { copy(ws.error) } from borrowed; }
    return BorrowedOutcome.Value { goose_wire_capture::read_borrowed(cursor, ws, known, failure) };
}
fn key_equals<T>(entry: const T&, expected: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let bytes, ok = goose_wire_capture::key(entry, ws);
    return ok && bytes == expected;
}
fn entry_at<K>(entries: const goose_wire_value::Entry<K, goose_wire_value::FrozenValue>[]&, wanted: i64) -> const goose_wire_value::Entry<K, goose_wire_value::FrozenValue>& {
    for &entry, index in entries {
        if index == wanted { return entry; }
    }
    abort("missing captured fixture member");
}
fn capture_roundtrip() {
    var document = goose_wire_tape::DocumentOwner {};
    var parsews = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document("{\"id\":3,\"z\":[true,null,1.25],\"\":{\"a\":7}}", document, parsews));
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(document), ws);
    assert(made);
    match owned(cursor, ws) {
        Error failed => abort(failed.error.detail),
        Value result => {
            assert(result.value.entries.len == 2);
            assert(entry_at(result.value.entries, 0).key.bytes == "z" && entry_at(result.value.entries, 1).key.bytes == "");
            assert(entry_at(result.value.entries, 0).value.tokens[0].kind == goose_wire_model::SEQUENCE);
            assert(ws.accounting.result_bytes > 0 && ws.accounting.retained_tokens == 7);
            assert(ws.accounting.result_components.decoded_text == 2);
            assert(ws.accounting.scratch_components.duplicate_indexes == 0);
            var recorder = goose_wire_tape::DocumentOwner {};
            var recordws = goose_wire_workspace::DecodeWorkspace {};
            assert(goose_wire_encode::begin(recorder, recordws, goose_wire_model::Limits {}));
            var annotation: i64 = 0;
            for index in entry_at(result.value.entries, 0).value.tokens.len {
                assert(goose_wire_capture::emit_token(recorder, recordws, entry_at(result.value.entries, 0).value, index as u32, annotation));
            }
            assert(recordws.frames.len == 1 && recorder.tokens[0].next == 0);
            assert(goose_wire_encode::end_compound(recorder, recordws) && goose_wire_encode::finish(recorder, recordws));
            assert(recorder.tokens.len == 4 && recorder.tokens[0].c == 3);
            assert(goose_wire_tape::reset(document, parsews));
            var encoder = goose_wire_direct_json::Encoder {};
            var outputws = goose_wire_workspace::DecodeWorkspace {};
            assert(goose_wire_encode::begin(encoder, outputws, goose_wire_model::Limits {}));
            assert(goose_wire_encode::begin_compound(encoder, outputws, goose_wire_model::MAP, true, 2, 0));
            var names = goose_wire_capture::OutputNames {};
            assert(goose_wire_capture::emit_members(encoder, outputws, result.value, names));
            goose_wire_capture::release_names(names, outputws);
            assert(goose_wire_encode::end_compound(encoder, outputws) && goose_wire_encode::finish(encoder, outputws));
            assert(encoder.output == "{\"z\":[true,null,1.25],\"\":{\"a\":7}}");
            assert(outputws.accounting.model_tokens == 0);
            var collisionws = goose_wire_workspace::DecodeWorkspace {};
            var occupied = goose_wire_capture::OutputNames {};
            assert(goose_wire_capture::admit_name(occupied, "z", collisionws));
            assert(!goose_wire_capture::admit_members(collisionws, result.value, occupied));
            goose_wire_capture::release_names(occupied, collisionws);
            assert(collisionws.error.category == goose_wire_error::Category.DuplicateField);
            assert(collisionws.error.path.len == 1 && collisionws.error.path[0].kind == goose_wire_error::SegmentKind.Key);
            assert(collisionws.error.path[0].excerpt == "z");
        }
    }
}
fn strict_and_budgeted() {
    var document = goose_wire_tape::DocumentOwner {};
    var buildws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(document, buildws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(document, buildws, goose_wire_model::MAP, true, 2, 0));
    for i in 2 { assert(goose_wire_encode::text(document, buildws, "") && goose_wire_encode::boolean(document, buildws, true)); }
    assert(goose_wire_encode::end_compound(document, buildws) && goose_wire_encode::finish(document, buildws));
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(document), ws);
    assert(made);
    match owned(cursor, ws) {
        Value result => abort("capture accepted duplicate empty decoded names"),
        Error failed => assert(failed.error.category == goose_wire_error::Category.DuplicateField)
    }
    assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_components.duplicate_indexes == 0);
    var valid = goose_wire_tape::DocumentOwner {};
    var parsews = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document("{\"id\":1,\"unknown\":true}", valid, parsews));
    var limited = goose_wire_workspace::DecodeWorkspace {};
    limited.limits.result_bytes = 0;
    let limited_cursor, valid_cursor = goose_wire_decode::make(goose_wire_tape::root(valid), limited);
    assert(valid_cursor);
    match owned(limited_cursor, limited) {
        Value result => abort("capture exceeded its result budget"),
        Error failed => assert(failed.error.category == goose_wire_error::Category.LimitExceeded)
    }
    var ignored = goose_wire_workspace::DecodeWorkspace {};
    let ignored_cursor, opened = goose_wire_decode::make(goose_wire_tape::root(valid), ignored);
    assert(opened && goose_wire_decode::ignored_any(ignored_cursor, ignored));
    assert(ignored.accounting.result_bytes == 0 && ignored.accounting.retained_tokens == 0);
    var escaped = goose_wire_tape::DocumentOwner {};
    var escapedws = goose_wire_workspace::DecodeWorkspace {};
    assert(!goose_wire_json::parse_document("{\"unknown\":1,\"\\u0075nknown\":2}", escaped, escapedws));
    assert(escapedws.error.category == goose_wire_error::Category.DuplicateField);
}
fn retained_names() {
    let input = "{\"id\":1,\"\\u007a\":7,\"plain\":true}";
    var document = goose_wire_tape::DocumentOwner {};
    var parsews = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(input, document, parsews));
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var lease = goose_wire_raw::InputLease { bytes: input, identity: 31 };
    var owner = goose_wire_borrowed::RetainedTextOwner {};
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(document), ws);
    assert(made);
    let bound, bound_ok = goose_wire_borrowed::bind_input(cursor, lease, owner, ws);
    assert(bound_ok);
    match borrowed(bound, ws) {
        Error failed => abort(failed.error.detail),
        Value result => {
            assert(result.value.entries.len == 2);
            assert(key_equals(entry_at(result.value.entries, 0), "z", ws) && key_equals(entry_at(result.value.entries, 1), "plain", ws));
            assert(owner.used == 1);
            assert(goose_wire_tape::reset(document, parsews));
            assert(key_equals(entry_at(result.value.entries, 0), "z", ws) && entry_at(result.value.entries, 1).value.tokens[0].kind == goose_wire_model::BOOL);
            assert(goose_wire_raw::invalidate(lease));
            var expired_input = goose_wire_workspace::DecodeWorkspace {};
            assert(!key_equals(entry_at(result.value.entries, 1), "plain", expired_input));
            assert(expired_input.error.category == goose_wire_error::Category.APIState);
            assert(key_equals(entry_at(result.value.entries, 0), "z", ws));
            goose_wire_borrowed::retire(owner);
            var expired_owner = goose_wire_workspace::DecodeWorkspace {};
            assert(!key_equals(entry_at(result.value.entries, 0), "z", expired_owner));
            assert(expired_owner.error.category == goose_wire_error::Category.APIState);
        }
    }
}
fn retained_only_names() {
    var document = goose_wire_tape::DocumentOwner {};
    var parsews = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document("{\"id\":1,\"z\":7,\"plain\":true}", document, parsews));
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_borrowed::RetainedTextOwner {};
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(document), ws);
    assert(made);
    let bound, bound_ok = goose_wire_borrowed::bind_retained(cursor, owner, ws);
    assert(bound_ok);
    match borrowed(bound, ws) {
        Error failed => abort(failed.error.detail),
        Value result => {
            assert(owner.used == 6 && result.value.entries.len == 2);
            assert(goose_wire_tape::reset(document, parsews));
            assert(goose_wire_workspace::reset(ws));
            assert(key_equals(entry_at(result.value.entries, 0), "z", ws) && key_equals(entry_at(result.value.entries, 1), "plain", ws));
            var encoder = goose_wire_direct_json::Encoder {};
            var outputws = goose_wire_workspace::DecodeWorkspace {};
            var names = goose_wire_capture::OutputNames {};
            assert(goose_wire_encode::begin(encoder, outputws, goose_wire_model::Limits {}));
            assert(goose_wire_encode::begin_compound(encoder, outputws, goose_wire_model::MAP, true, 2, 0));
            assert(goose_wire_capture::emit_members(encoder, outputws, result.value, names));
            goose_wire_capture::release_names(names, outputws);
            assert(goose_wire_encode::end_compound(encoder, outputws) && goose_wire_encode::finish(encoder, outputws));
            assert(encoder.output == "{\"z\":7,\"plain\":true}");
            var preflight = goose_wire_capture::OutputNames {};
            var checked = goose_wire_workspace::DecodeWorkspace {};
            assert(goose_wire_capture::admit_members(checked, result.value, preflight));
            goose_wire_borrowed::retire(owner);
            assert(!goose_wire_capture::admit_name(preflight, "z", checked));
            assert(checked.error.category == goose_wire_error::Category.APIState);
            goose_wire_capture::release_names(preflight, checked);
            assert(checked.accounting.scratch_bytes == 0);
        }
    }
}
fn binary_values() {
    for cbor in [true, false] {
        var document = goose_wire_tape::DocumentOwner {};
        var parsews = goose_wire_workspace::DecodeWorkspace {};
        if cbor { assert(goose_wire_cbor::parse_document("\xA2\x62id\x01\x61x\xD8\x2A\xF0", document, parsews, goose_wire_model::Limits {})); }
        else { assert(goose_wire_msgpack::parse_document("\x82\xA2id\x01\xA1x\xD4\x02\xFF", document, parsews, goose_wire_msgpack::Options {})); }
        var ws = goose_wire_workspace::DecodeWorkspace {};
        let cursor, made = goose_wire_decode::make(goose_wire_tape::root(document), ws);
        assert(made);
        match owned(cursor, ws) {
            Error failed => abort(failed.error.detail),
            Value result => {
                assert(result.value.entries.len == 1);
                if cbor {
                    assert(entry_at(result.value.entries, 0).value.tokens[0].kind == goose_wire_model::TAG);
                    var encoder = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::CBOR> {};
                    var outputws = goose_wire_workspace::DecodeWorkspace {};
                    assert(goose_wire_encode::begin(encoder, outputws, goose_wire_model::Limits {}));
                    assert(goose_wire_capture::replay(encoder, outputws, entry_at(result.value.entries, 0).value));
                    assert(goose_wire_encode::finish(encoder, outputws) && encoder.output == "\xD8\x2A\xF0");
                    assert(outputws.accounting.model_tokens == 0);
                } else {
                    assert(entry_at(result.value.entries, 0).value.tokens[0].kind == goose_wire_model::EXTENSION);
                    assert(entry_at(result.value.entries, 0).value.tokens[0].flags == 2);
                    var encoder = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::MessagePack> {};
                    var outputws = goose_wire_workspace::DecodeWorkspace {};
                    assert(goose_wire_encode::begin(encoder, outputws, goose_wire_model::Limits {}));
                    assert(goose_wire_capture::replay(encoder, outputws, entry_at(result.value.entries, 0).value));
                    assert(goose_wire_encode::finish(encoder, outputws) && encoder.output == "\xD4\x02\xFF");
                    assert(outputws.accounting.model_tokens == 0);
                }
            }
        }
    }
}
fn wide_names() {
    var input: u8[>..] = [];
    for i in 1024 { format(input, "field", 100000 + i); }
    for reverse in [false, true] {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        ws.limits.key_work = 150000;
        var names = goose_wire_capture::OutputNames {};
        for i in 1024 {
            let at = (if reverse { 1023 - i } else { i }) * 11;
            assert(goose_wire_capture::admit_name(names, input[at..at + 11], ws));
        }
        assert(ws.accounting.scratch_bytes == ws.accounting.scratch_components.duplicate_indexes);
        assert(!goose_wire_capture::admit_name(names, "field100511", ws));
        assert(ws.error.category == goose_wire_error::Category.DuplicateField);
        goose_wire_capture::release_names(names, ws);
        assert(ws.accounting.scratch_bytes == 0 && ws.accounting.scratch_components.duplicate_indexes == 0);
    }
}
fn mixed_names() {
    // Exercise both double rotations with keys that differ only after a
    // complete comparison block. Every displaced key must remain findable.
    var input: u8[>..] = [];
    for i in 17 {
        for j in 64 { input.push('a'); }
        format(input, "suffix", 100 + i);
    }
    for wanted in 17 {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var names = goose_wire_capture::OutputNames {};
        assert(goose_wire_capture::admit_name(names, "", ws));
        for i in 17 {
            let at = (i * 7 % 17) * 73;
            assert(goose_wire_capture::admit_name(names, input[at..at + 73], ws));
        }
        let at = wanted * 73;
        assert(!goose_wire_capture::admit_name(names, input[at..at + 73], ws));
        assert(ws.error.category == goose_wire_error::Category.DuplicateField);
        goose_wire_capture::release_names(names, ws);
        assert(ws.accounting.scratch_bytes == 0);
    }
}
fn main() {
    wide_names();
    mixed_names();
    capture_roundtrip();
    strict_and_budgeted();
    retained_names();
    retained_only_names();
    binary_values();
    print("explicit owned/borrowed unknown capture, residual order, strict names, exact dynamic replay and result budgets passed");
}
