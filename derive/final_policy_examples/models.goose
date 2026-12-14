namespace final_policy_fixture;
import goose_wire.model;
import goose_wire.error;
import goose_wire.workspace;
import goose_wire.decode;
import goose_wire.encode;
import goose_wire.integer;
import goose_wire.tape;
import goose_wire.direct_json;

struct PresenceField { value: goose_wire_model::Presence<goose_wire_model::Option<u16>> }
struct PresenceSequence { values: goose_wire_model::Presence<goose_wire_model::Option<u16>>[2] }
enum External {
    Idle,
    Number { value: u16 },
    Pair { first: u8, second: u16 },
    Named { enabled: bool, count: u16 }
}

var read_order: u64 = 0;
fn read_first(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<u16> {
    read_order = read_order * 10 + 1;
    let value, accepted = goose_wire_decode::unsigned(cursor, ws, 16);
    if !accepted { return goose_wire_model::Option<u16>.None; }
    return goose_wire_model::Option<u16>.Some { value as u16 };
}
fn read_second(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<u16> {
    read_order = read_order * 10 + 2;
    let value, accepted = goose_wire_decode::unsigned(cursor, ws, 16);
    if !accepted { return goose_wire_model::Option<u16>.None; }
    return goose_wire_model::Option<u16>.Some { value as u16 };
}
struct First { first: u16 }
struct Second { second: u16 }
struct FlatClaims { id: u8, left: First, right: Second }
struct FlatReverse { id: u8, right: Second, left: First }

var default_calls: u64 = 0;
var hook_calls: u64 = 0;
fn next_default() -> u16 { default_calls++; 99 }
fn model_hook(encoder: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, value: u16) -> bool {
    hook_calls++;
    return goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U16, goose_wire_integer::UInt128 { value as u64, 0 });
}
fn model_hook(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: u16) -> bool {
    hook_calls++;
    return goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U16, goose_wire_integer::UInt128 { value as u64, 0 });
}
fn read_counted(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<u16> {
    let value, accepted = goose_wire_decode::unsigned(cursor, ws, 16);
    if !accepted { return goose_wire_model::Option<u16>.None; }
    return goose_wire_model::Option<u16>.Some { value as u16 };
}
struct Counted { z: u16 = next_default(), a: u16 = next_default() }
struct BorrowedName { name: const u8[:] }
root struct CounterLog { values: u16[>..] = [] }
fn append_counts(target: CounterLog&, wire: Counted&) -> bool {
    target.values.push(wire.z);
    target.values.push(wire.a);
    return true;
}

var unread_calls: u32 = 0;
var trailing_calls: u32 = 0;
var complete_calls: u32 = 0;
var later_calls: u32 = 0;
fn unread_value(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<u16> {
    unread_calls++;
    return goose_wire_model::Option<u16>.Some { 7 };
}
fn first_element(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<u16> {
    if !goose_wire_decode::open(cursor, ws, false) { return goose_wire_model::Option<u16>.None; }
    let child, opened = goose_wire_decode::next_element(cursor, ws);
    if !opened { return goose_wire_model::Option<u16>.None; }
    let value, read = goose_wire_decode::unsigned(child, ws, 16);
    if !read || !goose_wire_decode::finish_child(cursor, child, ws) { return goose_wire_model::Option<u16>.None; }
    return goose_wire_model::Option<u16>.Some { value as u16 };
}
fn trailing_value(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<u16> {
    trailing_calls++;
    return first_element(cursor, ws);
}
fn complete_value(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<u16> {
    complete_calls++;
    let value = first_element(cursor, ws);
    match value {
        None => { return goose_wire_model::Option<u16>.None; },
        Some => {
            if !goose_wire_decode::skip_remaining(cursor, ws) { return goose_wire_model::Option<u16>.None; }
            return value;
        }
    }
}
fn later_value(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<u16> {
    later_calls++;
    let value, read = goose_wire_decode::unsigned(cursor, ws, 16);
    if !read { return goose_wire_model::Option<u16>.None; }
    return goose_wire_model::Option<u16>.Some { value as u16 };
}
enum ReplayUnread { First { value: u16 }, Later { value: u16 } }
enum ReplayTrailing { First { value: u16 }, Later { value: u16 } }
enum ReplayComplete { First { value: u16 }, Later { value: u16 } }
var range_calls: u32 = 0;
fn at_least_ten(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<u16> {
    range_calls++;
    let value, read = goose_wire_decode::unsigned(cursor, ws, 16);
    if !read { return goose_wire_model::Option<u16>.None; }
    if value < 10 {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "expected at least ten");
        return goose_wire_model::Option<u16>.None;
    }
    return goose_wire_model::Option<u16>.Some { value as u16 };
}
enum ReplayReject { AtLeastTen { value: u16 }, Later { value: u16 } }

struct PositionMatrix {
    before: goose_wire_model::Text,
    const first: u16,
    between: goose_wire_model::Text,
    bounded: u16[..4],
    let second: u8,
    after: goose_wire_model::Text
}
fn read_third(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<u16> {
    read_order = read_order * 10 + 3;
    let value, accepted = goose_wire_decode::unsigned(cursor, ws, 16);
    if !accepted { return goose_wire_model::Option<u16>.None; }
    return goose_wire_model::Option<u16>.Some { value as u16 };
}
struct OrderedHooks { first: u16, second: u16, third: u16 }

