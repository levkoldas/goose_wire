namespace goose_wire_deflate;
import std;
import model;
import workspace;
import error;

// RFC 1951 §§3.2.5–7: https://www.rfc-editor.org/rfc/rfc1951#section-3.2.5
// The encoder uses the unique short spelling (285) for length 258.
let LENGTH_BASE: u16[29] = [3,4,5,6,7,8,9,10,11,13,15,17,19,23,27,31,35,43,51,59,67,83,99,115,131,163,195,227,258];
let LENGTH_BITS: u8[29] = [0,0,0,0,0,0,0,0,1,1,1,1,2,2,2,2,3,3,3,3,4,4,4,4,5,5,5,5,0];
let DIST_BASE: u16[30] = [1,2,3,4,5,7,9,13,17,25,33,49,65,97,129,193,257,385,513,769,1025,1537,2049,3073,4097,6145,8193,12289,16385,24577];
let DIST_BITS: u8[30] = [0,0,0,0,1,1,2,2,3,3,4,4,5,5,6,6,7,7,8,8,9,9,10,10,11,11,12,12,13,13];
let ORDER: u8[19] = [16,17,18,0,8,7,9,6,10,5,11,4,12,3,13,2,14,1,15];
let REPEAT_BITS: u8[3] = [2,3,7];

fn fixed_lengths(lengths: u8[:]) {
    for i in 144 { lengths[i] = 8; }
    for i in 144..256 { lengths[i] = 9; }
    for i in 256..280 { lengths[i] = 7; }
    for i in 280..288 { lengths[i] = 8; }
    for i in 288..320 { lengths[i] = 5; }
}
// Only Huffman codes are transmitted MSB first (§3.1.1).
fn reverse_code(value: u32, width: i64) -> u32 {
    var x = ((value & 0x5555) << 1) | ((value >> 1) & 0x5555);
    x = ((x & 0x3333) << 2) | ((x >> 2) & 0x3333);
    x = ((x & 0x0F0F) << 4) | ((x >> 4) & 0x0F0F);
    return (((x & 255) << 8) | (x >> 8)) >> (16 - width);
}

fn active(ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if ws.state != goose_wire_model::State.Active {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "compression requires an active workspace");
    }
    return goose_wire_workspace::work(ws, 1, 0);
}
// Public operations never charge I/O: the enclosing block or page owns it.
// The retained suffix is a byte spool; the caller releases it with its mark.
fn admit(ws: goose_wire_workspace::DecodeWorkspace&, current: i64, size: i64, at: u64) -> bool {
    return goose_wire_workspace::admit_native_bytes(ws, current as u64, size as u64, at) &&
        goose_wire_workspace::work(ws, size as u64, at) &&
        goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.ByteSpool, size as u64, at);
}
fn rollback(ws: goose_wire_workspace::DecodeWorkspace&, mark: goose_wire_workspace::Mark,
            out: u8[>..<]&, start: i64) -> bool {
    out.resize(start, 0);
    goose_wire_workspace::restore(ws, mark);
    return false;
}
fn append_bytes(out: u8[>..<]&, input: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&, at: u64) -> bool {
    var i = 0;
    while i < input.len {
        let count = min(input.len - i, 256);
        out.append(input[i..i + count]);
        if !goose_wire_workspace::cancellation_probe(ws, count as u64, at + i as u64) { return false; }
        i += count;
    }
    return true;
}
