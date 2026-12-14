import std;
import os;
import binary;
import model;
import workspace;
import tape;
import json_format;
import siphash;
import name_index;

fn declared_no_entropy() {
    assert(!goose_wire_siphash::host_key_initialized());
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_workspace::configure_name_profile(ws, goose_wire_model::DynamicNameProfile.BoundedSort));
    assert(goose_wire_json::parse_document("{\"\":0,\"a\":0,\"b\":0,\"c\":0,\"d\":0,\"e\":0,\"f\":0,\"g\":0,\"h\":0}", owner, ws));
    assert(ws.name_binding == 0 && ws.accounting.peak_components.duplicate_indexes == 72);
    assert(!goose_wire_siphash::host_key_initialized());
}
fn native_host_key() {
    assert(!goose_wire_siphash::host_key_initialized());
    var secret: u8[16] = [0; 16];
    assert(secure_random(secret));
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var owner = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_json::parse_document("{\"\":0,\"a\":0,\"b\":0,\"c\":0,\"d\":0,\"e\":0,\"f\":0,\"g\":0,\"h\":0}", owner, ws));
    assert(goose_wire_siphash::host_key_initialized());
    assert(ws.name_profile == goose_wire_model::DynamicNameProfile.HostSecret && ws.name_binding != 0);
    assert(ws.accounting.peak_components.duplicate_indexes == 116);
    let binding = ws.name_binding;
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_json::parse_document("null", owner, ws));
    assert(ws.name_binding == binding);
}
thread_fn native_worker(parent: i64) {
    assert(worker_id() >= 0 && worker_id() != parent);
    native_host_key();
}
thread_fn configured_worker(parent: i64, secret: u8[16]) {
    assert(worker_id() >= 0 && worker_id() != parent);
    assert(!goose_wire_siphash::host_key_initialized());
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_name_index::configure_host_key(ws, secret));
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, ws.limits, 0));
    let expected = goose_wire_siphash::hash24(binary::u64le(secret, 0), binary::u64le(secret, 8), "worker-bound");
    let hash, ok = goose_wire_name_index::hash("worker-bound", ws, 0);
    assert(ok && hash == expected);
    let binding = ws.name_binding;
    // A configured child's secret must not become its grandchild's key.
    assert(thread_wait(thread_spawn(native_worker, worker_id())));
    assert(goose_wire_siphash::host_key_initialized());
    assert(goose_wire_workspace::reset(ws));
    var owner = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_json::parse_document("{\"\":0,\"a\":0,\"b\":0,\"c\":0,\"d\":0,\"e\":0,\"f\":0,\"g\":0,\"h\":0}", owner, ws));
    assert(ws.name_binding == binding);
    let after, still_ok = goose_wire_name_index::hash("worker-bound", ws, 0);
    assert(still_ok && after == expected);
}
fn main() {
    assert(worker_id() == -1);
    declared_no_entropy();
    native_host_key();
    // Spawn copies Goose globals, but those copied keys are not initialized
    // for the actual child. Both automatic and explicit installation must work.
    assert(thread_wait(thread_spawn(native_worker, worker_id())));
    var secret: u8[16] = [0; 16];
    assert(secure_random(secret));
    assert(thread_wait(thread_spawn(configured_worker, worker_id(), secret)));
    print("native host name key conformance passed");
}
