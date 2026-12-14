namespace flat_claim_fixture;
import goose_wire.model;
import goose_wire.value;
import goose_wire.capture;

struct Detail { known: goose_wire_model::Text }
enum Event { Item { payload: goose_wire_model::Text }, Ready }
struct Shared {
    id: u8,
    event: Event..,
    left: goose_wire_value::OrderedMap<goose_wire_model::Text, goose_wire_model::Text>,
    right: goose_wire_value::OrderedMap<goose_wire_model::Text, goose_wire_model::Text>,
    detail: Detail
}
struct Captured { extras: goose_wire_capture::OwnedMembers, event: Event.., detail: Detail, id: u8 }
struct Borrowed { extras: goose_wire_capture::BorrowedMembers, detail: Detail, id: u8 }
struct Inner { code: u8, detail: Detail }
struct Nested { id: u8, detail: Detail, child: Inner }
