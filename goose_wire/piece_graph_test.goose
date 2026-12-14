import std;
import model;
import error;
import workspace;
import cbor;
import direct_binary;
import tape;

fn prefix(ws: goose_wire_workspace::DecodeWorkspace&) {
    assert(goose_wire_workspace::reserve(ws, 8, 0));
    ws.indices.push(123);
    ws.indices.push(456);
}
fn restored(ws: goose_wire_workspace::DecodeWorkspace&) {
    assert(ws.indices.len == 2 && ws.indices[0] == 123 && ws.indices[1] == 456);
    assert(ws.accounting.scratch_bytes == 8);
    assert(ws.accounting.scratch_components.normalization_metadata == 0);
}
fn cbor_graph(scenario: u8) {
    var output = goose_wire_cbor::Output {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    prefix(ws);
    output.spool.append("\x82\x01\x02");
    output.pieces.push(goose_wire_cbor::Piece { offset: 0, length: 1, start: 0, count: 2, size: 3 });
    output.pieces.push(goose_wire_cbor::Piece { offset: 1, length: 1, size: 1 });
    output.pieces.push(goose_wire_cbor::Piece { offset: 2, length: 1, size: 1 });
    output.children.push(1);
    output.children.push(2);
    if scenario == 1 { output.children[0] = 0; }
    else if scenario == 2 { output.children[1] = 1; }
    else if scenario == 3 { output.children[1] = 99; }
    else if scenario == 4 { output.pieces[1].offset = 0xFFFFFFFFFFFFFFFF; }
    else if scenario == 5 { output.pieces[0].count = 3; }
    else if scenario == 6 { output.pieces[2].size = 2; }
    else if scenario == 7 { output.pieces[0].count = 1; output.pieces[0].size = 2; }
    else if scenario == 8 {
        output.children.push(0);
        output.pieces[1].start = 2;
        output.pieces[1].count = 1;
        output.pieces[1].size = 4;
        output.pieces[0].size = 6;
    }
    let accepted = goose_wire_cbor::debug_validate_output(output, 0, 3, ws);
    assert(accepted == (scenario == 0));
    if !accepted { assert(ws.error.category == goose_wire_error::Category.InternalInvariant); }
    restored(ws);
}
fn binary_graph(scenario: u8) {
    var encoder = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::CBOR> {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    prefix(ws);
    encoder.spool.append("\x82\x01\x02");
    encoder.pieces.push(goose_wire_direct_binary::Piece { offset: 0, length: 1, first: 1, last: 2 });
    encoder.pieces.push(goose_wire_direct_binary::Piece { offset: 1, length: 1, next: 2 });
    encoder.pieces.push(goose_wire_direct_binary::Piece { offset: 2, length: 1 });
    if scenario == 1 { encoder.pieces[0].first = 0; encoder.pieces[0].last = 0; }
    else if scenario == 2 { encoder.pieces[2].next = 1; }
    else if scenario == 3 { encoder.pieces[1].first = 2; encoder.pieces[1].last = 2; }
    else if scenario == 4 { encoder.pieces[1].next = 99; }
    else if scenario == 5 { encoder.pieces[0].last = 1; }
    else if scenario == 6 { encoder.pieces[0].next = 1; }
    else if scenario == 7 { encoder.pieces[0].first = 0xFFFFFFFF; encoder.pieces[0].last = 0xFFFFFFFF; }
    else if scenario == 8 { encoder.pieces[2].offset = 0xFFFFFFFFFFFFFFFF; }
    else if scenario == 9 { encoder.pieces[2].first = 1; encoder.pieces[2].last = 1; }
    let accepted = goose_wire_direct_binary::debug_validate_pieces(encoder, ws);
    assert(accepted == (scenario == 0));
    if !accepted { assert(ws.error.category == goose_wire_error::Category.InternalInvariant); }
    restored(ws);
}
fn budget_cleanup() {
    var output = goose_wire_cbor::Output {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    prefix(ws);
    output.spool.append("\x82\x01\x02");
    output.pieces.push(goose_wire_cbor::Piece { length: 1, count: 2, size: 3 });
    output.pieces.push(goose_wire_cbor::Piece { offset: 1, length: 1, size: 1 });
    output.pieces.push(goose_wire_cbor::Piece { offset: 2, length: 1, size: 1 });
    output.children.push(1);
    output.children.push(2);
    ws.limits.work = ws.accounting.work + 3;
    assert(!goose_wire_cbor::debug_validate_output(output, 0, 3, ws));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.accounting.work <= ws.limits.work);
    assert(ws.accounting.peak_scratch_bytes == 20);
    restored(ws);
}
fn actual_builder() {
    var document = goose_wire_tape::DocumentOwner {};
    var parser_ws = goose_wire_workspace::DecodeWorkspace {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var output = goose_wire_cbor::Output {};
    assert(goose_wire_cbor::parse_document("\xA2\x62bb\x01\x61a\x82\x02\x03", document, parser_ws, goose_wire_model::Limits {}));
    assert(goose_wire_cbor::build_output(output, document, 0, ws, goose_wire_cbor::Options { deterministic: true }));
    let live = ws.accounting.scratch_bytes;
    assert(goose_wire_cbor::debug_validate_output(output, 0, document.tokens.len as u32, ws));
    assert(ws.accounting.scratch_bytes == live);
}
fn main() {
    for scenario in 0..9 { cbor_graph(scenario as u8); }
    for scenario in 0..10 { binary_graph(scenario as u8); }
    budget_cleanup();
    actual_builder();
    print("piece graph cycles, repeated parents, sibling loops, bounds, connectivity, cached sizes and budget cleanup passed");
}
