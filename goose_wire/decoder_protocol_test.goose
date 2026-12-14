import std;
import model;
import error;
import workspace;
import tape;
import decode;
import json_format;

struct State { calls: u64 = 0 }
fn root_cursor(input: const u8[:], owner: goose_wire_tape::DocumentOwner&,
               parse_ws: goose_wire_workspace::DecodeWorkspace&, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_decode::Cursor {
    assert(goose_wire_json::parse_document(input, owner, parse_ws));
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(owner), ws);
    assert(made);
    return cursor;
}
fn consume_seed(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, state: State&) -> bool {
    state.calls++;
    return goose_wire_decode::consume(cursor, ws);
}
fn unread_seed(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, state: State&) -> bool {
    state.calls++;
    return true;
}
fn rejecting_seed(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, state: State&) -> bool {
    state.calls++;
    return false;
}
fn seed_guards(scenario: u8) {
    var owner = goose_wire_tape::DocumentOwner {};
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var state = State {};
    let cursor = root_cursor("7", owner, parse_ws, ws);
    if scenario == 0 {
        assert(goose_wire_decode::consume(cursor, ws));
        assert(!goose_wire_decode::with_seed(cursor, ws, state, consume_seed));
        assert(state.calls == 0 && ws.error.category == goose_wire_error::Category.APIState);
    } else if scenario == 1 {
        assert(goose_wire_workspace::reset(ws));
        assert(!goose_wire_decode::with_seed(cursor, ws, state, consume_seed));
        assert(state.calls == 0 && ws.error.category == goose_wire_error::Category.APIState);
    } else if scenario == 2 {
        assert(!goose_wire_decode::with_seed(cursor, ws, state, unread_seed));
        assert(state.calls == 1 && ws.error.category == goose_wire_error::Category.APIState);
    } else {
        assert(!goose_wire_decode::with_seed(cursor, ws, state, rejecting_seed));
        assert(state.calls == 1 && ws.error.category == goose_wire_error::Category.Conversion);
    }
}
fn child_protocol(reject_root: bool) {
    var owner = goose_wire_tape::DocumentOwner {};
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let cursor = root_cursor("[7]", owner, parse_ws, ws);
    assert(goose_wire_decode::open(cursor, ws, false));
    let child, available = goose_wire_decode::next_element(cursor, ws);
    assert(available);
    let value, accepted = goose_wire_decode::unsigned(child, ws, 8);
    assert(accepted && value == 7 && goose_wire_decode::value_complete(child, ws));
    assert(ws.state != goose_wire_model::State.Complete);
    if reject_root {
        assert(!goose_wire_decode::complete(child, ws));
        assert(ws.error.category == goose_wire_error::Category.APIState && ws.state != goose_wire_model::State.Complete);
    } else {
        assert(goose_wire_decode::finish_child(cursor, child, ws));
        assert(goose_wire_decode::close(cursor, ws) && goose_wire_decode::complete(cursor, ws));
        assert(ws.state == goose_wire_model::State.Complete);
    }
}
fn main() {
    for scenario in 0..4 { seed_guards(scenario as u8); }
    child_protocol(false);
    child_protocol(true);
    print("seed no-side-effect guards, rejection diagnostics and complete child/root consumption protocols passed");
}
