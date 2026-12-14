namespace resume_consumer_fixture;
import goose_wire.model;
import goose_wire.workspace;
import goose_wire.encode;
import goose_wire.integer;
import goose_wire.direct_json;
import goose_wire.error;

var default_calls: u64 = 0;
var hook_calls: u64 = 0;
var predicate_calls: u64 = 0;
var reject_value: bool = false;
var constructor_calls: u64 = 0;
var reject_constructor: bool = false;
fn enabled_default() -> bool { default_calls++; true }
fn omitted(value: bool) -> bool { predicate_calls++; !value }
fn value_hook(doc: goose_wire_direct_json::Encoder&, ws: goose_wire_workspace::DecodeWorkspace&, value: u16) -> bool {
    hook_calls++;
    if reject_value { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "fixture value rejection"); }
    return goose_wire_encode::unsigned(doc, ws, goose_wire_model::U16, goose_wire_integer::UInt128 { value as u64, 0 });
}
struct Child { value: u16, enabled: bool = enabled_default() }
struct Record { child: Child, values: u8[] }
enum Event {
    New { value: Record },
    Tuple { code: u8, items: u16[] },
    RawNew { value: Record },
    RawTuple { code: u8, items: u16[] }
}
enum Choice { Unit, Number { a: u64 }, Text { b: goose_wire_model::Text } }
struct BorrowedChild { text: const u8[:], number: u8 = 0 }
struct BorrowedRecord { child: BorrowedChild, items: BorrowedChild[], enabled: bool = enabled_default() }
root struct OwnedTarget { bytes: u8[>..] = [] }
fn construct_target(target: OwnedTarget&, wire: BorrowedChild&) -> bool {
    constructor_calls++;
    target.bytes.append(wire.text);
    !reject_constructor
}
root struct BorrowingTarget { text: const u8[:] = "" }
// Pass the fixed view carrier by value: retained slices belong to the external
// owner, not to the temporary wire wrapper that a wire reference would bound.
fn construct_borrowing_target(target: BorrowingTarget&, wire: BorrowedChild) -> bool {
    constructor_calls++;
    target.text = wire.text;
    !reject_constructor
}
