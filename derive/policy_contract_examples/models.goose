namespace policy_contract_fixture;
import goose_wire.model;
import goose_wire.workspace;
import goose_wire.error;
import goose_wire.encode;
import goose_wire.decode;
import goose_wire.integer;
import goose_wire.direct_json;

struct Directional { value: u16 }
enum RenamedFields { First { first_value: u8, second_value: u16 }, Second { third_value: u8 } }

var both_calls: u64 = 0;
var input_calls: u64 = 0;
var output_calls: u64 = 0;
fn both_default() -> goose_wire_model::Text { both_calls++; goose_wire_model::Text { "hidden-owned" } }
fn input_default() -> u16 { input_calls++; 23 }
fn output_default() -> goose_wire_model::Text { output_calls++; goose_wire_model::Text { "retained-default" } }
struct Skips {
    keep: u8,
    both: goose_wire_model::Text = both_default(),
    input_only: u16 = input_default(),
    output_only: goose_wire_model::Text = output_default()
}
struct Transparent { value: u16 }

var paired_writes: u64 = 0;
var paired_reads: u64 = 0;
var direct_reads: u64 = 0;
var paired_workspace: u64 = 0;
var paired_work_enter: u64 = 0;
var paired_work_leave: u64 = 0;
var direct_workspace: u64 = 0;
var direct_work_enter: u64 = 0;
var direct_work_leave: u64 = 0;
fn paired_encode(encoder: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: u16) -> bool {
    paired_writes++;
    if value > 65525 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "shifted value exceeds u16"); }
    return goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U16, goose_wire_integer::UInt128 { value as u64 + 10, 0 });
}
fn paired_decode(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<u16> {
    paired_reads++;
    paired_workspace = ws.identity;
    paired_work_enter = ws.accounting.work;
    if !goose_wire_workspace::work(ws, 1, 0) { return goose_wire_model::Option<u16>.None; }
    let number, accepted = goose_wire_decode::unsigned(cursor, ws, 16);
    paired_work_leave = ws.accounting.work;
    if !accepted { return goose_wire_model::Option<u16>.None; }
    if number < 10 {
        goose_wire_decode::fail_value(cursor, ws, goose_wire_error::Category.Conversion, "shifted wire value is below ten");
        return goose_wire_model::Option<u16>.None;
    }
    return goose_wire_model::Option<u16>.Some { (number - 10) as u16 };
}
fn decode_even(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<u16> {
    direct_reads++;
    direct_workspace = ws.identity;
    direct_work_enter = ws.accounting.work;
    if !goose_wire_workspace::work(ws, 1, 0) { return goose_wire_model::Option<u16>.None; }
    let number, accepted = goose_wire_decode::unsigned(cursor, ws, 16);
    direct_work_leave = ws.accounting.work;
    if !accepted { return goose_wire_model::Option<u16>.None; }
    if number & 1 != 0 {
        goose_wire_decode::fail_value(cursor, ws, goose_wire_error::Category.Conversion, "even wire value required");
        return goose_wire_model::Option<u16>.None;
    }
    return goose_wire_model::Option<u16>.Some { (number / 2) as u16 };
}
struct Custom { paired: u16, decoded: u16 }

struct UnicodeNames { composed: u8, decomposed: u8 }
enum UnicodeInternal { Data { value: u8 } }
enum UnicodeAdjacent { Data { value: u8 } }
