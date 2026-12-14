namespace derive_fixture;
import goose_wire.model;
import goose_wire.value;

var default_calls: u64 = 0;
fn default_active() -> bool { default_calls++; true }
struct Record {
    id: u64,
    display_name: u8[],
    active: bool = default_active(),
    scores: u16[]
}
struct Profile {
    id: u64,
    display_name: goose_wire_model::Text,
    active: bool = default_active(),
    labels: goose_wire_model::Text[]
}
struct BorrowedName { display_name: const u8[:] }
enum Scalar { SmallInteger { value: u8 }, Text { value: goose_wire_model::Text } }
enum Overlap { Integer { value: u64 }, SmallInteger { value: u8 } }
enum Event { Idle, Empty {}, Data { record: Record } }
struct Link { value: u8, next: Link? }
var container_calls: u64 = 0;
struct Container { before: u8[], id: u64, after: u8[] }
fn container_default() -> Container { container_calls++; Container { "left", 99, "right" } }
struct FlatInfo { code: u64 }
struct FlatOuter {
    id: u64,
    info: FlatInfo,
    extras: goose_wire_value::OrderedMap<goose_wire_model::Text, u64>
}
struct FlatShared {
    id: u64,
    extras: goose_wire_value::OrderedMap<goose_wire_model::Text, u64>,
    info: FlatInfo
}
struct FlatTwoMaps {
    left: goose_wire_value::OrderedMap<goose_wire_model::Text, u64>,
    right: goose_wire_value::OrderedMap<goose_wire_model::Text, u64>
}
enum Internal { Idle, Data { id: u64, label: goose_wire_model::Text } }
enum Adjacent { Idle, Data { id: u64 } }
enum Untagged { Unit, One { a: u64 }, Two { b: goose_wire_model::Text } }
struct PresenceCase {
    maybe: goose_wire_model::Presence<goose_wire_model::Option<u64>>,
    bytes: goose_wire_model::Bytes,
    count: u16
}
struct Borrowed { text: const u8[:] }
struct PathCase { values: goose_wire_model::Text[] }
struct BorrowedLength { length: u64 }
fn borrowed_length(wire: Borrowed) -> BorrowedLength { BorrowedLength { wire.text.len as u64 } }
enum BorrowedChoice {
    First { text: const u8[:], count: u64 },
    Second { text: const u8[:], count: goose_wire_model::Text }
}
struct BorrowedBytes { bytes: const u8[:] }
