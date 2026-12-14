namespace goose_wire_piece_graph;
import std;
import model;
import error;
import workspace;

// Linear directed-graph validation (Boost Graph DFS complexity reference:
// https://www.boost.org/doc/libs/latest/libs/graph/doc/depth_first_search.html).
// These builders allocate parents before children. Strictly forward parent
// edges prove acyclicity without a recursive/color stack. One incoming edge
// per non-root node additionally rejects sharing and disconnected components.
// O(V+E) time, O(V) pre-admitted reusable workspace scratch; no fresh owner.
fn prepare(ws: goose_wire_workspace::DecodeWorkspace&, root: u32, end: u32, count: u64) -> i64, bool {
    let base = ws.indices.len;
    if ws.error.category != goose_wire_error::Category.None { return base, false; }
    if root >= end || end as u64 > count {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, "invalid output piece graph range");
        return base, false;
    }
    let length = end as u64 - root as u64;
    if length > ws.limits.pieces {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "output piece validation exceeds piece limit");
        return base, false;
    }
    if !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata, length * 4, 0) { return base, false; }
    ws.indices.resize(base + length as i64, 0);
    ws.indices[base] = 1;
    return base, true;
}
fn span(ws: goose_wire_workspace::DecodeWorkspace&, offset: u64, length: u64, size: u64) -> bool {
    if !goose_wire_model::within(offset, length, size) {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, "output piece span exceeds its spool");
    }
    return true;
}
fn edge(ws: goose_wire_workspace::DecodeWorkspace&, base: i64, root: u32, end: u32,
        parent: u32, child: u32) -> bool {
    if !goose_wire_workspace::work(ws, 1, 0) { return false; }
    if child <= parent || child < root || child >= end {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, "output piece edge is cyclic or out of bounds");
    }
    let position = base + (child - root) as i64;
    if ws.indices[position] != 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, "output piece has repeated parents or sibling links");
    }
    ws.indices[position] = 1;
    return true;
}
fn complete(ws: goose_wire_workspace::DecodeWorkspace&, base: i64, root: u32, end: u32) -> bool {
    for position in base..(base + (end - root) as i64) {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        if ws.indices[position] != 1 {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, "output piece is disconnected from its root");
        }
    }
    return true;
}
