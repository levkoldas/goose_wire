import std;
import tokens;
import model;
import encode;
import workspace;
import tape;
import integer;

fn make(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, kind: u8) {
    assert(goose_wire_encode::begin(doc, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::SEQUENCE, true, 1, 0));
    assert(goose_wire_encode::unsigned(doc, ws, kind, goose_wire_integer::UInt128 { 7, 0 }));
    assert(goose_wire_encode::end_compound(doc, ws));
    assert(goose_wire_encode::finish(doc, ws));
}
fn identified(doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, kind: u8, id: u64) {
    assert(goose_wire_encode::begin(doc, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(doc, ws, kind, true, 1, id));
    if kind != goose_wire_model::TAG { assert(goose_wire_encode::identity(doc, ws, 0, "Event", "Item")); }
    if kind == goose_wire_model::VARIANT_STRUCT { assert(goose_wire_encode::text(doc, ws, "value")); }
    assert(goose_wire_encode::boolean(doc, ws, true));
    assert(goose_wire_encode::end_compound(doc, ws) && goose_wire_encode::finish(doc, ws));
    assert(goose_wire_workspace::reset(ws));
}
fn main() {
    var left = goose_wire_tape::DocumentOwner {};
    var right = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    make(left, ws, goose_wire_model::U8);
    assert(goose_wire_workspace::reset(ws));
    make(right, ws, goose_wire_model::U16);
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_tokens::equal(goose_wire_tape::root(left), goose_wire_tape::root(right), ws));
    assert(goose_wire_workspace::reset(ws));
    make(right, ws, goose_wire_model::U8);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_tokens::equal(goose_wire_tape::root(left), goose_wire_tape::root(right), ws));
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_encode::begin(right, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::bytes(right, ws, "\x07"));
    assert(goose_wire_encode::finish(right, ws));
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_tokens::equal(goose_wire_tape::root(left), goose_wire_tape::root(right), ws));
    for kind in [goose_wire_model::VARIANT_NEWTYPE, goose_wire_model::VARIANT_TUPLE, goose_wire_model::VARIANT_STRUCT, goose_wire_model::TAG] {
        identified(left, ws, kind, 42);
        identified(right, ws, kind, 43);
        assert(!goose_wire_tokens::equal(goose_wire_tape::root(left), goose_wire_tape::root(right), ws));
        identified(right, ws, kind, 42);
        assert(goose_wire_tokens::equal(goose_wire_tape::root(left), goose_wire_tape::root(right), ws));
    }
    print("model token widths, sequences and explicit Bytes remain distinct");
}
