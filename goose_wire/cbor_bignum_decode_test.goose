import std;
import model;
import error;
import workspace;
import tape;
import decode;
import cbor;

fn unsigned_value(input: const u8[:], low: u64, high: u64) {
    var owner = goose_wire_tape::DocumentOwner {};
    var parser_ws = goose_wire_workspace::DecodeWorkspace {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_cbor::parse_document(input, owner, parser_ws, goose_wire_model::Limits {}));
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(owner), ws);
    assert(made);
    let value, accepted = goose_wire_decode::unsigned128(cursor, ws);
    assert(accepted && value.lo == low && value.hi == high && goose_wire_decode::complete(cursor, ws));
}
fn signed_value(input: const u8[:], low: u64, high: u64) {
    var owner = goose_wire_tape::DocumentOwner {};
    var parser_ws = goose_wire_workspace::DecodeWorkspace {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_cbor::parse_document(input, owner, parser_ws, goose_wire_model::Limits {}));
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(owner), ws);
    assert(made);
    let value, accepted = goose_wire_decode::signed128(cursor, ws);
    assert(accepted && value.lo == low && value.hi == high && goose_wire_decode::complete(cursor, ws));
}
fn rejected(input: const u8[:], signed: bool, expected: goose_wire_error::Category) {
    var owner = goose_wire_tape::DocumentOwner {};
    var parser_ws = goose_wire_workspace::DecodeWorkspace {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_cbor::parse_document(input, owner, parser_ws, goose_wire_model::Limits {}));
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(owner), ws);
    assert(made);
    if signed {
        let value, accepted = goose_wire_decode::signed128(cursor, ws);
        assert(!accepted);
    } else {
        let value, accepted = goose_wire_decode::unsigned128(cursor, ws);
        assert(!accepted);
    }
    assert(ws.error.category == expected && ws.error.has_token);
}
fn main() {
    unsigned_value("\xC2\x40", 0, 0);
    unsigned_value("\xC2\x41\x02", 2, 0);
    unsigned_value("\xC2\x49\x01\0\0\0\0\0\0\0\0", 0, 1);
    signed_value("\xC3\x41\0", 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF);
    let maximum: u8[16] = [0xFF; 16];
    var bytes: u8[>..<] = [];
    bytes.append("\xC2\x50");
    bytes.append(maximum);
    unsigned_value(bytes, 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF);
    rejected(bytes, true, goose_wire_error::Category.Range);
    bytes.resize(0, 0);
    bytes.append("\xC2\x51\0");
    bytes.append(maximum);
    unsigned_value(bytes, 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF);
    var magnitude: u8[16] = [0xFF; 16];
    magnitude[0] = 0x7F;
    bytes.resize(0, 0);
    bytes.append("\xC3\x50");
    bytes.append(magnitude);
    signed_value(bytes, 0, 0x8000000000000000);
    rejected(bytes, false, goose_wire_error::Category.Range);
    rejected("\xD8\x2A\x41\x02", false, goose_wire_error::Category.TypeMismatch);
    rejected("\xF9\x3C\0", false, goose_wire_error::Category.TypeMismatch);
    print("typed CBOR bignum extrema, leading-zero magnitudes, sign/range and noncoercion passed");
}
