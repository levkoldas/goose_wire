namespace transaction_fixture;
import goose_wire.model;
import goose_wire.workspace;
import goose_wire.decode;
import goose_wire.error;
import goose_wire.borrowed;
import os;

// Application effect owned by this example's explicit transaction adapter.
var application_counter: u64 = 0;
enum FailureMode { None, APIState, Cancelled, IO, InternalInvariant }
var failure_mode: FailureMode = FailureMode.None;
var blocked_path: u8[>..] = [];
var observed_workspace: u64 = 0;
var observed_work: u64 = 0;
fn transactional_value(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<u8> {
    application_counter++;
    observed_workspace = ws.identity; observed_work = ws.accounting.work;
    match failure_mode {
        APIState => {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "transaction fixture fatal callback");
            return goose_wire_model::Option<u8>.None;
        },
        Cancelled => {
            ws.cancelled = true;
            assert(!goose_wire_workspace::cancellation_probe(ws, 0, 0));
            return goose_wire_model::Option<u8>.None;
        },
        IO => {
            var bytes: u8[>..] = [];
            assert(!::read_file(blocked_path, bytes));
            goose_wire_decode::fail_value(cursor, ws, goose_wire_error::Category.IO, "transaction callback source read failed");
            return goose_wire_model::Option<u8>.None;
        },
        InternalInvariant => {
            assert(!goose_wire_workspace::cancellation_probe(ws, goose_wire_model::CANCELLATION_PROBE_WORK + 1, 0));
            return goose_wire_model::Option<u8>.None;
        },
        None => {}
    }
    if !goose_wire_decode::open(cursor, ws, false) { return goose_wire_model::Option<u8>.None; }
    var total: u64 = 0;
    loop {
        let item, have = goose_wire_decode::next_element(cursor, ws);
        if !have { break; }
        let value, accepted = goose_wire_decode::unsigned(item, ws, 8);
        if !accepted || !goose_wire_decode::finish_child(cursor, item, ws) { return goose_wire_model::Option<u8>.None; }
        if value > 255 - total {
            goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "transactional numeric array sum exceeds u8");
            return goose_wire_model::Option<u8>.None;
        }
        total += value;
    }
    if !goose_wire_decode::close(cursor, ws) { return goose_wire_model::Option<u8>.None; }
    return goose_wire_model::Option<u8>.Some { total as u8 };
}
enum Choice {
    First { value: u8, text: goose_wire_model::Text, required: bool },
    Second { value: u8, text: goose_wire_model::Text }
}
struct BorrowedHook { text: const u8[:] }
fn read_borrowed(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, borrowing: goose_wire_borrowed::Context) -> goose_wire_model::Option<const u8[:]> {
    let value, accepted = goose_wire_borrowed::decode_span(cursor, ws, goose_wire_model::TEXT, borrowing);
    if !accepted { return goose_wire_model::Option<const u8[:]> .None; }
    return goose_wire_model::Option<const u8[:]> .Some { value.bytes };
}
// A real static interning decoder is legal Goose, but does not implement the
// generator's explicit-owner native-borrow hook signature.
fn read_interned_without_context(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_model::Option<const u8[:]> {
    let value, accepted = goose_wire_decode::text(cursor, ws);
    if !accepted { return goose_wire_model::Option<const u8[:]> .None; }
    if value == "red" { return goose_wire_model::Option<const u8[:]> .Some { "red" }; }
    if value == "blue" { return goose_wire_model::Option<const u8[:]> .Some { "blue" }; }
    goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "unknown interned color");
    return goose_wire_model::Option<const u8[:]> .None;
}
