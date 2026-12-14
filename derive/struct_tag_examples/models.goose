namespace struct_tag_fixture;
import goose_wire.model;
import goose_wire.decode;
import goose_wire.workspace;
import goose_wire.capture;
import goose_wire.encode;
import goose_wire.integer;
import goose_wire.direct_json;
import goose_wire.direct_binary;
import goose_wire.tape;

struct Packet { first_value: u8, second_value: u16 }
struct Directional { value: u8 }
struct Empty {}
var decode_order: u64 = 0;
var default_calls: u64 = 0;
var predicate_calls: u64 = 0;
fn initial() -> u16 { default_calls++; return 11; }
fn first(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<u16> {
    decode_order = decode_order * 10 + 1;
    let value, ok = goose_wire_decode::unsigned(cursor, ws, 16);
    if !ok { return goose_wire_model::Option<u16>.None; }
    return goose_wire_model::Option<u16>.Some { value as u16 };
}
fn second(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<u16> {
    decode_order = decode_order * 10 + 2;
    let value, ok = goose_wire_decode::unsigned(cursor, ws, 16);
    if !ok { return goose_wire_model::Option<u16>.None; }
    return goose_wire_model::Option<u16>.Some { value as u16 };
}
fn write_u16_impl<E>(encoder: E&, ws: goose_wire_workspace::DecodeWorkspace&, value: u16) -> bool {
    return goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U16, goose_wire_integer::UInt128 { value as u64, 0 });
}
fn write_u16(encoder: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, value: u16) -> bool {
    return write_u16_impl(encoder, ws, value);
}
fn write_u16(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: u16) -> bool {
    return write_u16_impl(encoder, ws, value);
}
fn write_u16(encoder: goose_wire_direct_binary::Encoder<goose_wire_direct_binary::CBOR>&, ws: goose_wire_workspace::DecodeWorkspace&, value: u16) -> bool {
    return write_u16_impl(encoder, ws, value);
}
fn write_u16(encoder: goose_wire_direct_binary::Encoder<goose_wire_direct_binary::MessagePack>&, ws: goose_wire_workspace::DecodeWorkspace&, value: u16) -> bool {
    return write_u16_impl(encoder, ws, value);
}
fn write_u16(encoder: goose_wire_direct_binary::Encoder<goose_wire_direct_binary::Postcard>&, ws: goose_wire_workspace::DecodeWorkspace&, value: u16) -> bool {
    return write_u16_impl(encoder, ws, value);
}
fn omitted(value: u8) -> bool { predicate_calls++; return value == 0; }
struct Effects { first_value: u16 = initial(), second_value: u16 }
struct Omitted { value: u8, ignored: u8 = 0 }
struct Child { value: u16 }
struct FlatOuter { extras: goose_wire_capture::OwnedMembers, before: u16, child: Child, after: u8 }
struct Borrowed { text: const u8[:] }
root struct NativeRoot { value: u8 }
var getter_calls: u64 = 0;
var constructor_calls: u64 = 0;
struct Remote { secret: u16 }
struct RemoteWire { value: u16 }
fn remote_get(value: Remote&) -> u16 { getter_calls++; return value.secret; }
fn remote_construct(value: RemoteWire&) -> Remote { constructor_calls++; return Remote { value.value }; }
fn kept(value: u16) -> bool { predicate_calls++; return false; }
