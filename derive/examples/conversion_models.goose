namespace conversion_fixture;
import goose_wire.model;
import goose_wire.value;

struct Converted { value: u8 }
fn from_byte(value: u8) -> Converted { Converted { value } }
fn into_word(value: Converted&) -> u16 { value.value as u16 }
struct Checked { value: u8 }
fn checked_byte(value: u8) -> goose_wire_model::Option<Checked> {
    if value == 0 { return goose_wire_model::Option<Checked>.None; }
    return goose_wire_model::Option<Checked>.Some { Checked { value } };
}
fn checked_into(value: Checked) -> u8 { value.value }
struct Wire { visible: u8 }
struct External { secret: u8 }
fn external_get(value: External&) -> u8 { value.secret }
fn external_construct(wire: Wire&) -> External { External { wire.visible } }
root struct Owner { values: u8[>..] = [] }
fn owner_construct(target: Owner&, wire: Wire&) -> bool {
    if wire.visible == 0 { return false; }
    target.values.push(wire.visible);
    return true;
}
fn wrong_argument(value: bool) -> Converted { Converted { if value { 1 } else { 0 } } }
fn wrong_result(value: u8) -> bool { value != 0 }
fn wrong_getter(value: External&) -> bool { value.secret != 0 }
struct FlatSource { code: u8, child: u16 }
struct FlatInner { child: u16 }
struct FlatWire { code: u8, inner: FlatInner }
var flat_projection_calls: u64 = 0;
fn project_flat(value: FlatSource&) -> FlatWire {
    flat_projection_calls++;
    return FlatWire { value.code, FlatInner { value.child } };
}
struct RemoteFlat {
    code: u8,
    inner: FlatInner,
    extras: goose_wire_value::OrderedMap<goose_wire_model::Text, u8>
}
struct RemoteWire {
    code: u8,
    inner: FlatInner,
    extras: goose_wire_value::OrderedMap<goose_wire_model::Text, u8>
}
struct Combined { owned: FlatSource, borrowed: RemoteFlat }
var remote_getter_calls: u64 = 0;
var remote_predicate_calls: u64 = 0;
var nested_predicate_calls: u64 = 0;
fn remote_code(value: RemoteFlat&) -> u8 { remote_getter_calls++; value.code }
fn remote_inner(value: RemoteFlat&) -> FlatInner& { remote_getter_calls++; value.inner }
fn remote_extras(value: RemoteFlat&) -> goose_wire_value::OrderedMap<goose_wire_model::Text, u8>& { remote_getter_calls++; value.extras }
fn skip_code(value: u8) -> bool { remote_predicate_calls++; value == 0 }
fn skip_child(value: u16) -> bool { nested_predicate_calls++; value == 0 }
fn remote_flat(key: const u8[:], code: u8, child: u16) -> RemoteFlat {
    var bytes: u8[>..] = [];
    bytes.append(key);
    return RemoteFlat { code, FlatInner { child },
        goose_wire_value::OrderedMap<goose_wire_model::Text, u8> {
            entries: [goose_wire_value::Entry<goose_wire_model::Text, u8> { goose_wire_model::Text { bytes: bytes }, 5 }]
        }
    };
}
