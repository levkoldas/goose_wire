namespace goose_wire_zstd;
import std;
import workspace;
import model;
import error;
import zstd_encode;
import zstd_decode;

// Page/column codec, not an operation boundary. The enclosing format owns
// input/output accounting and restores its workspace mark after consuming
// the appended scratch suffix. Failure rolls back only this call's suffix.
// max_output bounds only the decoded suffix, not tables or literal scratch.
fn transfer(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, encode: bool,
            max_output: i64 = 0x7FFFFFFFFFFFFFFF) -> bool {
    if ws.state != goose_wire_model::State.Active {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "Zstd requires an active workspace");
    }
    let start = out.len;
    let saved = goose_wire_workspace::mark(ws);
    let ok = if encode { goose_wire_zstd_encode::frame(input, out, ws) }
        else { goose_wire_zstd_decode::frames(input, out, ws, max_output) };
    if ok { return true; }
    out.resize(start, 0);
    if !goose_wire_workspace::restore(ws, saved) { return false; }
    return false;
}
fn compress(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    return transfer(input, out, ws, true);
}
fn decompress(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
              max_output: i64 = 0x7FFFFFFFFFFFFFFF) -> bool {
    return transfer(input, out, ws, false, max_output);
}
