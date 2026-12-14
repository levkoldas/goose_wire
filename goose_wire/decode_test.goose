import std;
import model;
import error;
import workspace;
import tape;
import encode;
import decode;
import json_format;

fn retained_integer_limits() {
    var doc = goose_wire_tape::DocumentOwner {};
    var parsews = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(" 123", doc, parsews));
    for signed in [false, true] {
        for mode in 0..3 {
            var ws = goose_wire_workspace::DecodeWorkspace {};
            ws.limits.numeric_bytes = if mode == 1 { 2 } else { 3 };
            // One unit reserves the cursor before conversion of three digits.
            ws.limits.work = if mode == 2 { 3 } else { 4 };
            let cursor, made = goose_wire_decode::make(goose_wire_tape::root(doc), ws);
            assert(made);
            let before = ws.accounting.work;
            if signed {
                let number, accepted = goose_wire_decode::signed(cursor, ws, 8);
                assert(accepted == (mode == 0) && (!accepted || number == 123));
            } else {
                let number, accepted = goose_wire_decode::unsigned(cursor, ws, 8);
                assert(accepted == (mode == 0) && (!accepted || number == 123));
            }
            if mode == 0 {
                assert(goose_wire_decode::complete(cursor, ws) && ws.accounting.work == before + 3);
            } else {
                assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.accounting.work == before);
                assert(ws.error.has_token && ws.error.offset == 1 && ws.cursors[cursor.slot].phase == 0);
            }
        }
    }
}
fn main() {
    retained_integer_limits();
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_encode::begin(doc, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::MAP, true, 1, 0));
    assert(goose_wire_encode::text(doc, ws, "a"));
    assert(goose_wire_encode::signed(doc, ws, goose_wire_model::I16, -7));
    assert(goose_wire_encode::end_compound(doc, ws));
    assert(goose_wire_encode::finish(doc, ws));
    assert(goose_wire_workspace::reset(ws));
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(doc), ws);
    assert(made && goose_wire_decode::open(cursor, ws, true));
    let key, found_key = goose_wire_decode::next_key(cursor, ws);
    assert(found_key);
    let name, text_ok = goose_wire_decode::text(key, ws);
    assert(text_ok && name == "a");
    assert(goose_wire_decode::finish_child(cursor, key, ws));
    let value, found_value = goose_wire_decode::next_value(cursor, ws);
    assert(found_value);
    let number, number_ok = goose_wire_decode::signed(value, ws, 8);
    assert(number_ok && number == -7);
    assert(goose_wire_decode::finish_child(cursor, value, ws));
    assert(goose_wire_decode::close(cursor, ws));
    assert(goose_wire_decode::complete(cursor, ws));
    assert(!goose_wire_decode::check(key, ws));
    assert(ws.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_workspace::reset(ws));
    let second, second_ok = goose_wire_decode::make(goose_wire_tape::root(doc), ws);
    assert(second_ok && goose_wire_decode::open(second, ws, true));
    let invalid, accepted = goose_wire_decode::next_value(second, ws);
    assert(!accepted && ws.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_workspace::reset(ws));
    let third, third_ok = goose_wire_decode::make(goose_wire_tape::root(doc), ws);
    assert(third_ok && goose_wire_decode::open(third, ws, true));
    assert(!goose_wire_decode::close(third, ws));
    assert(ws.error.category == goose_wire_error::Category.APIState);
    print("linear cursor, key/value order and typed integer checks passed");
}
