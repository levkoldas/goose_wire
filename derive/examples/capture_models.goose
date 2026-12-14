namespace capture_fixture;
import std;
import goose_wire.capture;
import goose_wire.model;
import goose_wire.value;

struct Owned { extras: goose_wire_capture::OwnedMembers, id: u8, hidden: u8 = 0 }
struct Borrowed { id: u8, extras: goose_wire_capture::BorrowedMembers }
struct Roundtrip { known_id: u8, extras: goose_wire_capture::OwnedMembers }
struct Detail { known: u8 }
struct Shared {
    extras: goose_wire_capture::OwnedMembers,
    id: u8,
    shared: goose_wire_value::OrderedMap<goose_wire_model::Text, u8>,
    detail: Detail
}
struct Child { extras: goose_wire_capture::OwnedMembers, known: u8 }
struct Nested { id: u8, child: Child }
enum Tagged { Item { id: u8, extras: goose_wire_capture::OwnedMembers } }
enum External { Item { id: u8, extras: goose_wire_capture::OwnedMembers } }
var predicates: u64 = 0;
fn omit_zero(value: u8) -> bool { predicates++; return value == 0; }
