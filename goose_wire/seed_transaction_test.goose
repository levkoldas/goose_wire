import std;
import api;
import decode;
import descriptor;
import model;
import error;
import workspace;

root struct State { values: u16[>..<] = [], calls: u64 = 0 }
fn append_values(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, state: State&) -> bool {
    state.calls++;
    if !goose_wire_decode::open(cursor, ws, false) { return false; }
    loop {
        let item, have = goose_wire_decode::next_element(cursor, ws);
        if !have { break; }
        let value, accepted = goose_wire_decode::unsigned(item, ws, 16);
        if !accepted || !goose_wire_decode::finish_child(cursor, item, ws) { return false; }
        if !goose_wire_workspace::reserve_result(ws, 2, 0) { return false; }
        state.values.push(value as u16);
    }
    return goose_wire_decode::close(cursor, ws);
}
// Caller-selected transaction: only fields owned by this seed are reverted;
// errors/work/peaks remain observable. No arbitrary root assignment or default T.
fn transactional_values(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, state: State&) -> bool {
    let length = state.values.len;
    let calls = state.calls;
    let bill = ws.accounting.result_bytes;
    if append_values(cursor, ws, state) { return true; }
    state.values.resize(length, 0);
    state.calls = calls;
    if !goose_wire_workspace::release_result(ws, ws.accounting.result_bytes - bill, 0) { return false; }
    return false;
}
fn main() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    var decode_ws = goose_wire_workspace::DecodeWorkspace {};
    var state = State {};
    state.values.push(999);
    assert(!goose_wire_api::decode_with_seed("[7,70000]", goose_wire_model::Format.JSON, state, graph, 0,
        parse_ws, decode_ws, goose_wire_api::Options {}, append_values));
    assert(state.values.len == 2 && state.values[0] == 999 && state.values[1] == 7 && state.calls == 1);
    assert(decode_ws.error.category == goose_wire_error::Category.Range && decode_ws.accounting.result_bytes == 2);
    assert(decode_ws.accounting.scratch_bytes == 0 && decode_ws.cursors.len == 0 && decode_ws.path.len == 0);
    assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(decode_ws));
    let work_before = decode_ws.accounting.work;
    assert(!goose_wire_api::decode_with_seed("[8,70000]", goose_wire_model::Format.JSON, state, graph, 0,
        parse_ws, decode_ws, goose_wire_api::Options {}, transactional_values));
    assert(state.values.len == 2 && state.values[1] == 7 && state.calls == 1);
    assert(decode_ws.error.category == goose_wire_error::Category.Range && decode_ws.accounting.result_bytes == 0);
    assert(decode_ws.accounting.work > work_before && decode_ws.accounting.peak_result_bytes == 2);
    assert(decode_ws.accounting.scratch_bytes == 0 && decode_ws.cursors.len == 0 && decode_ws.path.len == 0);
    assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(decode_ws));
    assert(goose_wire_api::decode_with_seed("[8,9]", goose_wire_model::Format.JSON, state, graph, 0,
        parse_ws, decode_ws, goose_wire_api::Options {}, transactional_values));
    assert(state.values.len == 4 && state.values[2] == 8 && state.values[3] == 9 && state.calls == 2);
    assert(decode_ws.accounting.scratch_bytes == 0 && decode_ws.cursors.len == 0 && decode_ws.path.len == 0);
    print("root-owned nontransactional committed prefix and explicit transactional rollback/commit passed");
}
