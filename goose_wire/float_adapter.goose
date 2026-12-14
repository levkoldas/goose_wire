namespace goose_wire_float_adapter;
import std;
import binary;
import error;
import workspace;

// Ordinary typed readers use IEEE rounding. These opt-in adapters additionally
// require a bit-exact round trip, including signed zero and NaN payloads.
fn narrow_lossless(value: f64, ws: goose_wire_workspace::DecodeWorkspace&) -> f32, bool {
    let source = binary::bits_of_f64(value);
    let narrowed = value as f32;
    if binary::bits_of_f64(narrowed as f64) != source {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "lossless f64-to-f32 conversion changed the value");
        return 0, false;
    }
    return narrowed, true;
}
fn widen_lossless(value: f32, ws: goose_wire_workspace::DecodeWorkspace&) -> f64, bool {
    let source = binary::bits_of_f32(value);
    let widened = value as f64;
    if binary::bits_of_f32(widened as f32) != source {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, "lossless f32-to-f64 conversion changed the value");
        return 0, false;
    }
    return widened, true;
}
