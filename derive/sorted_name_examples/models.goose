namespace sorted_name_fixture;
import goose_wire.model;
import goose_wire.decode;
import goose_wire.workspace;

var hook_calls: u64 = 0;
var default_calls: u64 = 0;
fn read_a(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<u8> {
    hook_calls++;
    let value, accepted = goose_wire_decode::unsigned(cursor, ws, 8);
    if !accepted { return goose_wire_model::Option<u8>.None; }
    return goose_wire_model::Option<u8>.Some { value as u8 };
}
fn ready_default() -> bool { default_calls++; true }
struct Record {
    a: u8, b: u8, c: u8, d: u8, e: u8, f: u8, g: u8, h: u8, i: u8,
    ready: bool = ready_default()
}
