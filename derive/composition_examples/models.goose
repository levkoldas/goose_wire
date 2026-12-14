namespace composition_fixture;
import std;
import goose_wire.model;
import goose_wire.value;

struct Pair { number: u16, flag: bool }
enum State { Ready, Busy, Other }
struct Label { number: u16 }
var display_calls: u64 = 0;
var parse_calls: u64 = 0;
fn display(value: Label&) -> goose_wire_model::Text {
    display_calls++;
    var bytes: u8[>..] = []; format(bytes, value.number);
    return goose_wire_model::Text { bytes: bytes };
}
fn parse(value: goose_wire_model::Text&) -> goose_wire_model::Option<Label> {
    parse_calls++;
    let number, ok = parse_uint(value.bytes);
    if !ok || number > 65535 { return goose_wire_model::Option<Label>.None; }
    return goose_wire_model::Option<Label>.Some { value: Label { number as u16 } };
}
struct Record {
    numbers: u64[],
    optional_bytes: goose_wire_model::Option<goose_wire_model::Bytes>..,
    dictionary: goose_wire_value::OrderedMap<u64, goose_wire_model::Option<u64>>,
    pair: Pair,
    tagged: goose_wire_model::Option<u16>,
    tagged_nullable: goose_wire_model::Option<goose_wire_model::Option<u16>>,
    state: State,
    strict_state: State,
    fork: goose_wire_model::Bytes,
    hexadecimal: u8[2],
    checked: u64,
    label: Label,
    raw: u8[],
    explicit_bytes: u8[],
    compact: u8[u8]
}

struct KeyPolicy {
    dictionary: goose_wire_value::OrderedMap<u64, goose_wire_model::Option<u64>>
}

struct Nullable {
    value: goose_wire_model::Option<goose_wire_model::Option<u16>>
}

struct CustomNullable {
    value: goose_wire_model::Option<Label>
}
struct NullableWrapper {
    inner: Nullable
}

struct EnumBoundary {
    value: State
}
