namespace resume_fixture;
import goose_wire.model;
import goose_wire.workspace;
import goose_wire.encode;
import goose_wire.integer;
import goose_wire.direct_json;
import goose_wire.value;
import goose_wire.error;

var hook_calls: u64 = 0;
var predicate_calls: u64 = 0;
var default_calls: u64 = 0;
fn omitted(value: u8) -> bool { predicate_calls++; value == 0 }
fn enabled_default() -> bool { default_calls++; true }
fn byte_hook(doc: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: u8) -> bool {
    hook_calls++;
    return goose_wire_encode::unsigned(doc, ws, goose_wire_model::U8, goose_wire_integer::UInt128 { value as u64, 0 });
}
struct Plain { id: u64, text: goose_wire_model::Text, values: u16[], enabled: bool = enabled_default() }
struct Hooks { first: u8, skipped: u8, last: u8 }
struct Link { bytes: u8[], next: Link? }
enum Inner { Unit, Data { bytes: u8[] } }
enum Outer { Wrapped { inner: Inner.., values: u16[] } }
struct FlatInfo { code: u8 }
struct Flat { id: u8, info: FlatInfo, extras: goose_wire_value::OrderedMap<goose_wire_model::Text, u8> }
enum Internal { Data { bytes: u8[] } }
enum Adjacent { Data { inner: Inner.. } }
enum Untagged { Data { bytes: u8[] } }
struct Converted { number: u8 }
fn into_number(value: Converted&) -> u16 { hook_calls++; value.number as u16 }
struct Wire { number: u8 }
struct Remote { private_number: u8 }
fn remote_number(value: Remote&) -> u8 { hook_calls++; value.private_number }
root struct Owner { numbers: u8[>..] = [] }
fn construct_owner(target: Owner&, wire: Wire&) -> bool { hook_calls++; target.numbers.push(wire.number); true }
struct Pair { number: u8, choice: goose_wire_model::Option<u16> }
struct Adapted {
    sequence: u32[],
    map: goose_wire_value::OrderedMap<u16, goose_wire_model::Option<u16>>,
    tuple: Pair,
    optional: goose_wire_model::Option<u16[]>..,
    tagged: goose_wire_model::Option<u8>,
    profile: u16
}
struct Rows { rows: Plain[] }
fn reject_byte(doc: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: u8) -> bool {
    hook_calls++;
    return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "fixture byte rejection");
}
struct Broken { value: u8 }
enum Failing { Data { items: Broken[] } }
struct MapFailure { entries: goose_wire_value::OrderedMap<goose_wire_model::Text, Broken> }
struct HiddenPayload { bytes: u32[] }
enum Mixed { Tagged { value: u8 }, Hidden { secret: HiddenPayload }, DecodeOnly { value: u8 }, EncodeOnly { value: u8 }, Plain { value: u8 } }
enum MixedAdjacent { Tagged { value: u8 }, Plain { value: u8 } }
enum Identifier { First, Second, Other }
