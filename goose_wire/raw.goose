namespace goose_wire_raw;
import std;
import model;
import error;
import workspace;
import tape;
import json_format;

// The caller promises not to mutate bytes through ANY alias while this lease
// is active. Goose's lifetime checks alone do not provide that promise.
struct InputLease {
    bytes: const u8[:],
    identity: u64,
    epoch: u64 = 0,
    active: bool = true,
    retired: bool = false
}
struct RawJson {
    lease: InputLease&,
    epoch: u64,
    lease_identity: u64,
    start: u64,
    length: u64,
    profile: u64,
    relative_depth: u32,
    nodes: u64
}
// Frozen owned bytes remain caller-owned until their scope ends. Result-byte
// accounting records this operation's admitted copy, not a destructor ledger.
struct OwnedRawJson {
    profile: u64,
    relative_depth: u32,
    nodes: u64,
    bytes: const u8[]
}
enum OwnedOutcome { Value { value: OwnedRawJson }, Error { error: goose_wire_error::Error } }
fn invalidate(lease: InputLease&) -> bool {
    lease.active = false;
    if lease.epoch == 0xFFFFFFFFFFFFFFFF { lease.retired = true; return false; }
    lease.epoch++;
    return true;
}
fn valid(raw: RawJson) -> bool {
    raw.lease.active && !raw.lease.retired && raw.lease.identity != 0 &&
    raw.lease.identity == raw.lease_identity && raw.lease.epoch == raw.epoch &&
    raw.start <= raw.lease.bytes.len as u64 && raw.length <= raw.lease.bytes.len as u64 - raw.start
}
fn borrow(lease: InputLease&, start: u64, length: u64,
          ws: goose_wire_workspace::DecodeWorkspace&) -> RawJson, bool {
    var raw = RawJson { lease, lease.epoch, lease.identity, start, length, 1, 0, 0 };
    if !valid(raw) {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "invalid or inactive immutable source lease");
        return raw, false;
    }
    let validation = goose_wire_json::validate(lease.bytes[(start as i64)..((start + length) as i64)], ws);
    if !validation.valid { return raw, false; }
    raw.relative_depth = validation.max_depth;
    raw.nodes = validation.nodes;
    return raw, true;
}
fn owned(input: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> OwnedOutcome.. {
    let validation = goose_wire_json::validate(input, ws);
    if !validation.valid { return OwnedOutcome.Error { ws.error }; }
    // Frozen bytes are copied by the outcome construction below. Admit that
    // retained payload before copying; validation storage was scratch only.
    if !goose_wire_workspace::work(ws, input.len as u64, 0) ||
       !goose_wire_workspace::reserve_result(ws, input.len as u64, 0) {
        return OwnedOutcome.Error { ws.error };
    }
    return OwnedOutcome.Value { OwnedRawJson { 1, validation.max_depth, validation.nodes, input } };
}
fn write_checked(input: const u8[:], out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
                 depth: u32, options: goose_wire_json::WriteOptions) -> bool {
    var parser = goose_wire_json::Parser {};
    var document = goose_wire_tape::DocumentOwner {};
    let compact = options.style == goose_wire_json::Style.Compact;
    // One operation and one admission ledger: temporary tape bytes, frames,
    // names, and sorting indices all compete for the same scratch budget.
    if !goose_wire_json::begin(parser, document, ws, true, true, compact) { return false; }
    if depth > ws.limits.depth {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "raw JSON embedding depth exceeds limit");
    }
    parser.embedding_depth = depth;
    let parsed = goose_wire_json::feed(parser, input, true, document, ws);
    if parsed.status != goose_wire_json::Status.ValueComplete { return false; }
    let start = out.len;
    var ok = true;
    ws.state = goose_wire_model::State.Active;
    if compact {
        // A checked compact raw value preserves every lexical byte, including
        // surrounding whitespace. The validation stamp never bypasses checks.
        ok = goose_wire_json::emit(out, input, ws);
    } else {
        let saved = goose_wire_workspace::mark(ws);
        ok = goose_wire_json::write_value(goose_wire_tape::root(document), out, ws, options, depth);
        if !ok { goose_wire_json::write_error_path(document, ws); }
        if !goose_wire_workspace::restore(ws, saved) { ok = false; }
    }
    if !goose_wire_tape::reset(document, ws) { ok = false; }
    if !ok { out.resize(start, 0); return false; }
    ws.state = goose_wire_model::State.Complete;
    return true;
}
fn write(raw: RawJson, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
         depth: u32, options: goose_wire_json::WriteOptions) -> bool {
    if !valid(raw) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "stale raw JSON lease");
    }
    return write_checked(raw.lease.bytes[(raw.start as i64)..((raw.start + raw.length) as i64)], out, ws, depth, options);
}
fn write(raw: const OwnedRawJson&, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
         depth: u32, options: goose_wire_json::WriteOptions) -> bool {
    return write_checked(raw.bytes, out, ws, depth, options);
}
