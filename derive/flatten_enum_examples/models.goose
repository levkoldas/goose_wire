namespace flatten_enum_fixture;
import std;
import goose_wire.model;
import goose_wire.value;
import goose_wire.capture;
import goose_wire.decode;
import goose_wire.workspace;

fn copied(bytes: const u8[:]) -> u8[>..] {
    var result: u8[>..] = [];
    result.append(bytes);
    return result;
}
var read_calls: u32 = 0;
fn read_label(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<goose_wire_model::Text>.. {
    read_calls++;
    let bytes, ok = goose_wire_decode::text(cursor, ws);
    if !ok || !goose_wire_workspace::reserve_result(ws, bytes.len as u64, 0) { return goose_wire_model::Option<goose_wire_model::Text>.None; }
    return goose_wire_model::Option<goose_wire_model::Text>.Some { goose_wire_model::Text { bytes: copied(bytes) } };
}

enum Event { Item { label_text: goose_wire_model::Text }, Pair { left_text: goose_wire_model::Text, right_text: goose_wire_model::Text }, Ready, Unknown }
struct Detail { title: goose_wire_model::Text }
struct Before {
    id: u8,
    event: Event..,
    detail: Detail,
    left: goose_wire_value::OrderedMap<goose_wire_model::Text, goose_wire_model::Text>,
    right: goose_wire_value::OrderedMap<goose_wire_model::Text, goose_wire_model::Text>
}
struct After {
    id: u8,
    left: goose_wire_value::OrderedMap<goose_wire_model::Text, goose_wire_model::Text>,
    right: goose_wire_value::OrderedMap<goose_wire_model::Text, goose_wire_model::Text>,
    detail: Detail,
    event: Event..
}
struct Captured { extras: goose_wire_capture::OwnedMembers, event: Event.., detail: Detail }
var predicates: u32 = 0;
fn omit_empty(value: goose_wire_model::Text&) -> bool { predicates++; return value.bytes.len == 0; }
struct Collision { event: Event.., label_text: goose_wire_model::Text }
