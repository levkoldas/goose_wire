namespace acceptance_contract_fixture;
import goose_wire.model;
import goose_wire.workspace;
import goose_wire.encode;
import goose_wire.integer;
import goose_wire.direct_json;
import .identity_one;
import .identity_two;
import .dependency;

struct Leaf { number: u16 }
struct Root {
    first: u16,
    second: u16,
    leaf: Leaf,
    hooked: u16
}
struct Unused { value: bool }
struct Box<T> { value: T }
fn good_hook(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: u16) -> bool {
    return goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U16, goose_wire_integer::UInt128 { value as u64, 0 });
}
fn bad_hook(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: bool) -> bool {
    return goose_wire_encode::boolean(encoder, ws, value);
}
