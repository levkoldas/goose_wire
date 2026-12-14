namespace enum_policy_fixture;
import std;
import goose_wire.model;
import goose_wire.workspace;
import goose_wire.encode;
import goose_wire.decode;
import goose_wire.integer;
import goose_wire.direct_json;
enum FieldId { Name, Count, Unknown }
enum VariantId { Ready, Done }
enum Internal { Ready, Unknown, Data { x: u8 } }
enum Adjacent { Ready, Unknown, Data { x: u8 } }
enum Strict { Ready, Unknown }
enum Mixed { Ready, Data { x: u8 } }
enum Directions { Ready, Hidden, DecodeOnly, EncodeOnly }
enum Retry { First { bytes: u8[], required: u8 }, Later { bytes: u8[] } }
struct RetryOnly { bytes: u8[] }

enum Packed { Pair { high: u8, low: u8 }, Wrong, Unread, Signal }
struct Views { bytes: u8[2], number: u8, packed: Packed }
var writes: u32 = 0;
var reads: u32 = 0;
fn pack(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: Packed) -> bool {
    writes++;
    match value {
        Pair pair => { return goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U16, goose_wire_integer::UInt128 { pair.high as u64 * 256 + pair.low, 0 }); },
        Signal => { return goose_wire_encode::text(encoder, ws, "signal"); },
        _ => abort("wrong serializer dispatch"),
    }
}
fn unpack(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<Packed> {
    reads++;
    let n, ok = goose_wire_decode::unsigned(cursor, ws, 16);
    if !ok { return goose_wire_model::Option<Packed>.None; }
    return goose_wire_model::Option<Packed>.Some { Packed.Pair { (n >> 8) as u8, (n & 255) as u8 } };
}
fn unread(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<Packed> {
    return goose_wire_model::Option<Packed>.Some { Packed.Unread };
}

enum Inline { Byte { bytes: u8[] }, Empty }
fn write_byte(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: Inline..&) -> bool {
    match value {
        Byte &item => {
            assert(item.bytes.len == 1);
            return goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U8, goose_wire_integer::UInt128 { item.bytes[0], 0 });
        },
        Empty => abort("unit variant reached the byte encoder"),
    }
}
fn read_byte(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<Inline..>.. {
    let n, ok = goose_wire_decode::unsigned(cursor, ws, 8);
    if !ok || !goose_wire_workspace::reserve_result(ws, 1, 0) { return goose_wire_model::Option<Inline..>.None; }
    return goose_wire_model::Option<Inline..>.Some { Inline.Byte { bytes: [n as u8] } };
}
