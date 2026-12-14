namespace partition_fixture;
import goose_wire.model;
import goose_wire.decode;
import goose_wire.workspace;
import goose_wire.encode;
import goose_wire.integer;
import goose_wire.direct_json;
import goose_wire.direct_binary;

fn write_number_impl<E>(encoder: E&, ws: goose_wire_workspace::DecodeWorkspace&, value: u32) -> bool {
    return goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U32, goose_wire_integer::UInt128 { value as u64, 0 });
}
fn write_boolean_impl<E>(encoder: E&, ws: goose_wire_workspace::DecodeWorkspace&, value: bool) -> bool {
    return goose_wire_encode::boolean(encoder, ws, value);
}
fn write_number(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: u32) -> bool {
    return write_number_impl(encoder, ws, value);
}
fn write_number(encoder: goose_wire_direct_binary::Encoder<goose_wire_direct_binary::CBOR>&, ws: goose_wire_workspace::DecodeWorkspace&, value: u32) -> bool {
    return write_number_impl(encoder, ws, value);
}
fn write_number(encoder: goose_wire_direct_binary::Encoder<goose_wire_direct_binary::MessagePack>&, ws: goose_wire_workspace::DecodeWorkspace&, value: u32) -> bool {
    return write_number_impl(encoder, ws, value);
}
fn write_number(encoder: goose_wire_direct_binary::Encoder<goose_wire_direct_binary::Postcard>&, ws: goose_wire_workspace::DecodeWorkspace&, value: u32) -> bool {
    return write_number_impl(encoder, ws, value);
}
fn write_boolean(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: bool) -> bool {
    return write_boolean_impl(encoder, ws, value);
}
fn write_boolean(encoder: goose_wire_direct_binary::Encoder<goose_wire_direct_binary::CBOR>&, ws: goose_wire_workspace::DecodeWorkspace&, value: bool) -> bool {
    return write_boolean_impl(encoder, ws, value);
}
fn write_boolean(encoder: goose_wire_direct_binary::Encoder<goose_wire_direct_binary::MessagePack>&, ws: goose_wire_workspace::DecodeWorkspace&, value: bool) -> bool {
    return write_boolean_impl(encoder, ws, value);
}
fn write_boolean(encoder: goose_wire_direct_binary::Encoder<goose_wire_direct_binary::Postcard>&, ws: goose_wire_workspace::DecodeWorkspace&, value: bool) -> bool {
    return write_boolean_impl(encoder, ws, value);
}

var hook_calls: u64 = 0;
var hook_workspace: u64 = 0;
fn read_number(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<u32> {
    hook_calls++;
    hook_workspace = ws.identity;
    let number, accepted = goose_wire_decode::unsigned(cursor, ws, 32);
    if !accepted { return goose_wire_model::Option<u32>.None; }
    return goose_wire_model::Option<u32>.Some { number as u32 };
}
// Deliberately incompatible scalar reader: its Boolean wire field is a real
// typed failure after read_number has successfully consumed the first field.
fn read_boolean_as_number(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<bool> {
    let number, accepted = goose_wire_decode::unsigned(cursor, ws, 32);
    if !accepted { return goose_wire_model::Option<bool>.None; }
    return goose_wire_model::Option<bool>.Some { number != 0 };
}
struct Record { number: u32, text: goose_wire_model::Text, values: u32[], tail: u32 }
struct Mismatch { number: u32, text: goose_wire_model::Text, values: u32[], tail: bool }
