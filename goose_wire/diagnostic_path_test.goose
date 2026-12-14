import std;
import model;
import error;
import workspace;
import tape;
import encode;
import decode;
import json_format;

fn nontext_key() {
    var doc = goose_wire_tape::DocumentOwner {};
    var building = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(doc, building, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(doc, building, goose_wire_model::MAP, true, 1, 0));
    let payload: u8[4096] = [255; 4096];
    assert(goose_wire_encode::bytes(doc, building, payload));
    assert(goose_wire_encode::text(doc, building, "bad"));
    assert(goose_wire_encode::end_compound(doc, building) && goose_wire_encode::finish(doc, building));
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let cursor, made = goose_wire_decode::make(goose_wire_tape::ValueRef { doc, doc.epoch, 2 }, ws);
    assert(made);
    let number, accepted = goose_wire_decode::unsigned128(cursor, ws);
    assert(!accepted && ws.error.category == goose_wire_error::Category.TypeMismatch);
    assert(ws.error.path.len == 1 && ws.error.path[0].kind == goose_wire_error::SegmentKind.Key);
    assert(ws.error.path[0].id == 0 && ws.error.path[0].excerpt == "kind=16 a=0 b=4096");
    var pointer: u8[>..] = [];
    assert(!goose_wire_error::json_pointer(pointer, ws.error) && pointer.len == 0);
    assert(goose_wire_tape::reset(doc, building));
    assert(ws.error.path[0].excerpt == "kind=16 a=0 b=4096");
}
fn variant(kind: u8) {
    var doc = goose_wire_tape::DocumentOwner {};
    var building = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(doc, building, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(doc, building, kind, true, 1, 17));
    if kind == goose_wire_model::VARIANT_STRUCT { assert(goose_wire_encode::text(doc, building, "field")); }
    let index = doc.tokens.len as u32;
    assert(goose_wire_encode::text(doc, building, "bad"));
    assert(goose_wire_encode::end_compound(doc, building) && goose_wire_encode::finish(doc, building));
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let cursor, made = goose_wire_decode::make(goose_wire_tape::ValueRef { doc, doc.epoch, index }, ws);
    assert(made);
    let number, accepted = goose_wire_decode::unsigned128(cursor, ws);
    assert(!accepted && ws.error.category == goose_wire_error::Category.TypeMismatch);
    assert(ws.error.path[0].kind == goose_wire_error::SegmentKind.Variant && ws.error.path[0].id == 17);
    var pointer: u8[>..] = [];
    assert(!goose_wire_error::json_pointer(pointer, ws.error) && pointer.len == 0);
    if kind == goose_wire_model::VARIANT_NEWTYPE { assert(ws.error.path.len == 1); }
    else if kind == goose_wire_model::VARIANT_TUPLE {
        assert(ws.error.path.len == 2 && ws.error.path[1].kind == goose_wire_error::SegmentKind.Index && ws.error.path[1].id == 0);
    } else {
        assert(ws.error.path.len == 2 && ws.error.path[1].kind == goose_wire_error::SegmentKind.Field && ws.error.path[1].excerpt == "field");
    }
}
fn main() {
    for suffix in ["a", "é", "ab"] {
        var input: u8[>..] = [];
        input.append("{\"");
        for i in 63 { input.push('x'); }
        input.append(suffix); input.append("\":?}");
        var doc = goose_wire_tape::DocumentOwner {};
        var ws = goose_wire_workspace::DecodeWorkspace {};
        assert(!goose_wire_json::parse_document(input, doc, ws));
        assert(ws.error.category == goose_wire_error::Category.Syntax && ws.error.path.len == 1);
        var pointer: u8[>..] = ['#'];
        assert(goose_wire_error::json_pointer(pointer, ws.error) == (suffix.len == 1));
        if suffix.len == 1 { assert(pointer.len == 66 && pointer[1] == '/' && pointer[65] == 'a'); }
        else { assert(pointer == "#" && ws.error.path[0].truncated); }
    }
    nontext_key();
    variant(goose_wire_model::VARIANT_NEWTYPE);
    variant(goose_wire_model::VARIANT_TUPLE);
    variant(goose_wire_model::VARIANT_STRUCT);
    print("bounded owned nontext-key descriptions and all payload variant paths passed");
}
