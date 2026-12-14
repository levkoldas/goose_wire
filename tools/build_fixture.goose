namespace build_manifest_fixture;
import goose_wire.model;
import goose_wire.workspace;
import goose_wire.integer;
import goose_wire.encode;
import goose_wire.decode;
import goose_wire.direct_json;
import goose_wire.capture;

struct Plain { value: u16 = 1 }
struct Flat { inner: Plain }
struct Presence { value: goose_wire_model::Presence<u16> }
struct Captured { members: goose_wire_capture::OwnedMembers }
struct Borrowed { text: const u8[:] }
var omit_calls: u64 = 0;
var encode_calls: u64 = 0;
var decode_calls: u64 = 0;
fn omit(value: u16) -> bool { omit_calls++; value == 0 }
fn encode_value(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: u16) -> bool {
    encode_calls++;
    return goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U16, goose_wire_integer::from_u64(value));
}
fn decode_value(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<u16> {
    decode_calls++;
    let value, ok = goose_wire_decode::unsigned(cursor, ws, 16);
    if !ok { return goose_wire_model::Option<u16>.None; }
    return goose_wire_model::Option<u16>.Some { value as u16 };
}
