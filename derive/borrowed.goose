namespace goose_wire_derive_borrowed;
import std;
import .input;
import .graph;
import .policy;
import .builtin;
import .conversion;
import .composition;
import .enums;
import .emit;
import .source_map;
import .capture;
import goose_wire.model;
import goose_wire.tape;

struct Dependency { parent: u32, next: u32 }
fn dependency(graph: goose_wire_derive_graph::Graph&, heads: u32[>..]&, edges: Dependency[>..]&, parent: u32, child: u32) -> bool {
    if child >= graph.nodes.len { return goose_wire_derive_graph::fail(graph, "borrow context dependency has no resolved native type"); }
    if !goose_wire_derive_graph::charge(graph) { return false; }
    edges.push(Dependency { parent, heads[child] });
    heads[child] = edges.len as u32 - 1;
    return true;
}
// This is a semantic decoder fixed point, not native-layout ownership. A from
// conversion can need a borrowed wire value while returning an entirely owned T.
fn analyze(graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) -> bool {
    var heads: u32[>..] = []; heads.resize(graph.nodes.len, 0xFFFFFFFF);
    var edges: Dependency[>..] = [];
    var pending: u32[>..] = [];
    var delegated: u32[>..] = [];
    var seen: bool[>..] = []; seen.resize(graph.nodes.len, false);
    for node, index in graph.nodes {
        let id = index as u32;
        if !node.decode_needed { continue; }
        if !goose_wire_derive_graph::charge(graph) { return false; }
        if goose_wire_derive_conversion::replaces(side, node.policy, false) {
            if !dependency(graph, heads, edges, id, goose_wire_derive_conversion::wire_type(graph, meta, side, id, false)) { return false; }
            continue;
        }
        let kind = goose_wire_derive_input::string(meta, node.record, "kind");
        let capture = goose_wire_derive_capture::kind(meta, node.record);
        if capture != 0 { graph.nodes[id].decode_borrows = capture == 2; continue; }
        let builtin = goose_wire_derive_builtin::semantic_kind(meta, node.record);
        if builtin == goose_wire_model::MAP {
            let types = goose_wire_derive_builtin::map_types(graph, meta, id);
            if !dependency(graph, heads, edges, id, types.key) || !dependency(graph, heads, edges, id, types.value) { return false; }
        } else if builtin == goose_wire_model::SOME || builtin == goose_wire_model::NEWTYPE {
            if !dependency(graph, heads, edges, id, goose_wire_derive_builtin::argument(meta, node.record, 0, 1)) { return false; }
        } else if builtin != 0 { continue; }
        else if kind == "struct" || kind == "enum" {
            for shape in plan.shapes {
                if shape.type_id != id || (kind == "enum" && !goose_wire_derive_enums::enabled(side, shape.policy, false)) { continue; }
                if goose_wire_derive_input::truth(side, shape.policy, "borrow") { graph.nodes[id].decode_borrows = true; }
                if goose_wire_derive_policy::hook(side, shape.policy, "deserialize_with").len != 0 {
                    if (node.ownership & 6) != 0 { graph.nodes[id].decode_borrows = true; }
                    continue;
                }
                for i in shape.field_count {
                    let field = plan.fields[shape.field_start + i];
                    if !field.deserialize { continue; }
                    if goose_wire_derive_input::truth(side, field.policy, "borrow") { graph.nodes[id].decode_borrows = true; }
                    if field.capture {
                        if goose_wire_derive_capture::kind(meta, graph.nodes[field.type_id].record) == 2 { graph.nodes[id].decode_borrows = true; }
                        continue;
                    }
                    if goose_wire_derive_policy::hook(side, field.policy, "deserialize_with").len != 0 {
                        if (graph.nodes[field.type_id].ownership & 6) != 0 { graph.nodes[id].decode_borrows = true; }
                        continue;
                    }
                    if goose_wire_derive_composition::selected(side, field.policy) {
                        // The existing walk enumerates delegated native codecs;
                        // it performs no effect/replayability assumption.
                        if !goose_wire_derive_composition::replay_dependencies(graph, meta, side, field, delegated, seen) { return false; }
                        for child in delegated {
                            if !dependency(graph, heads, edges, id, child) { return false; }
                            seen[child] = false;
                        }
                        delegated.resize(0, 0);
                    } else if goose_wire_derive_input::string(side, field.policy, "wire").len != 0 {
                        if goose_wire_derive_input::string(meta, graph.nodes[field.type_id].record, "kind") == "slice" { graph.nodes[id].decode_borrows = true; }
                    } else if !dependency(graph, heads, edges, id, field.type_id) { return false; }
                }
            }
        } else if kind == "slice" { graph.nodes[id].decode_borrows = true; }
        else {
            for i in node.edge_count { if !dependency(graph, heads, edges, id, graph.edges[node.edge_start + i]) { return false; } }
        }
    }
    for node, index in graph.nodes { if node.decode_borrows { pending.push(index as u32); } }
    var at: i64 = 0;
    while at < pending.len {
        var edge = heads[pending[at]]; at++;
        while edge != 0xFFFFFFFF {
            if !goose_wire_derive_graph::charge(graph) { return false; }
            let parent = edges[edge].parent;
            if !graph.nodes[parent].decode_borrows { graph.nodes[parent].decode_borrows = true; pending.push(parent); }
            edge = edges[edge].next;
        }
    }
    return true;
}
fn aliases(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, root: u32, in_place: bool) {
    goose_wire_derive_source_map::marker(out, graph.nodes[root].record);
    for mode in 3 {
        out.append("fn decode_");
        if mode == 1 { out.append("borrowed_"); } else if mode == 2 { out.append("retained_"); }
        if in_place { out.append("into_"); }
        goose_wire_derive_emit::public_name(out, graph, meta, root);
        out.append("(value: goose_wire_tape::ValueRef, ");
        if in_place { out.append("target: "); goose_wire_derive_emit::type_name(out, graph, meta, root); out.append("&, "); }
        if mode == 1 { out.append("lease: goose_wire_raw::InputLease&, "); }
        if mode != 0 { out.append("owner: goose_wire_borrowed::RetainedTextOwner&, "); }
        out.append("ws: goose_wire_workspace::DecodeWorkspace&");
        if mode == 1 { out.append(", base_offset: u64 = 0"); }
        out.append(") -> ");
        if in_place { out.append("UpdateOutcome"); }
        else { out.append("Outcome_"); goose_wire_derive_emit::public_name(out, graph, meta, root); }
        out.append(".. {\n    let borrowing: goose_wire_borrowed::Context = goose_wire_borrowed::Context.");
        if mode == 0 { out.append("None"); }
        else if mode == 1 { out.append("Input { lease, lease.identity, lease.epoch, owner, owner.identity, owner.epoch, base_offset }"); }
        else { out.append("Retained { owner, owner.identity, owner.epoch }"); }
        out.append(";\n    return decode_context_");
        if in_place { out.append("into_"); }
        goose_wire_derive_emit::public_name(out, graph, meta, root);
        out.append("(value, "); if in_place { out.append("target, "); }
        out.append("ws, borrowing);\n}\n\n");
    }
}
fn result_components_snapshot(out: u8[>..]&, name: const u8[:]) {
    out.append("    let "); out.append(name); out.append(" = ws.accounting.result_components;\n");
}
fn result_components_rollback(out: u8[>..]&, name: const u8[:], on_failure: const u8[:]) {
    out.append("        for component in [goose_wire_model::MemoryComponent.ByteSpool, goose_wire_model::MemoryComponent.DecodedText, goose_wire_model::MemoryComponent.DuplicateIndexes, goose_wire_model::MemoryComponent.NormalizationMetadata] {\n            let current_component = goose_wire_model::component(ws.accounting.result_components, component);\n            let saved_component = goose_wire_model::component("); out.append(name);
    out.append(", component);\n            if current_component < saved_component {\n                goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, \"decoder result component accounting crossed its scope\");\n                "); out.append(on_failure);
    out.append("\n            }\n            if current_component > saved_component && !goose_wire_workspace::release_component(ws, component, current_component - saved_component, true, 0) { "); out.append(on_failure);
    out.append(" }\n        }\n");
}
fn read_begin(out: u8[>..]&) {
    result_components_snapshot(out, "result_components_mark");
    out.append("    let result_mark = ws.accounting.result_bytes;\n    let retention, retention_ready = goose_wire_borrowed::checkpoint(borrowing, ws);\n    if !retention_ready { Failure(); }\n    var retention_live = true;\n");
}
fn read_failure(out: u8[>..]&) {
    out.append("        var retention_restored = true;\n        if retention_live {\n            retention_restored = goose_wire_borrowed::rollback(borrowing, retention, ws);\n            retention_live = false;\n        }\n");
    result_components_rollback(out, "result_components_mark", "Failure();");
    out.append("        if !retention_restored { Failure(); }\n");
}
fn read_finish(out: u8[>..]&, native_borrows: bool) {
    out.append("    if !goose_wire_decode::value_complete(cursor, ws) { failed(); }\n");
    if native_borrows {
        out.append("    let external_bytes, measured = goose_wire_borrowed::retained_delta(borrowing, retention, ws);\n    if !measured { failed(); }\n");
    } else {
        out.append("    let restored = goose_wire_borrowed::rollback(borrowing, retention, ws);\n    retention_live = false;\n    if !restored { failed(); }\n");
    }
    out.append("    let native_bytes = storage_size(value) as u64;\n");
    if native_borrows {
        out.append("    if external_bytes > 0xFFFFFFFFFFFFFFFF - native_bytes { goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, \"native result and retained payload size overflow\"); failed(); }\n    let desired_bytes = native_bytes + external_bytes;\n");
    } else { out.append("    let desired_bytes = native_bytes;\n"); }
    out.append("    if ws.accounting.result_bytes < result_mark { goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, \"decoder result accounting crossed its scope\"); failed(); }\n    let billed = ws.accounting.result_bytes - result_mark;\n    if desired_bytes > billed && !goose_wire_workspace::reserve_result(ws, desired_bytes - billed, 0) { failed(); }\n    if billed > desired_bytes && !goose_wire_workspace::release_result(ws, billed - desired_bytes, 0) { failed(); }\n");
    if native_borrows {
        out.append("    if !goose_wire_borrowed::commit(borrowing, retention, ws) { failed(); }\n    retention_live = false;\n");
    }
    out.append("    return value;\n");
}
fn publication_begin(out: u8[>..]&, in_place: bool) {
    out.append("    let publication, publication_ready = goose_wire_borrowed::publication_checkpoint(borrowing, ws);\n    if !publication_ready { failure(); }\n    fn bound_failure() {\n        goose_wire_decode::decorate_error(value, ws);\n        let closed = goose_wire_borrowed::");
    out.append(if in_place { "publish" } else { "rollback" });
    out.append("(borrowing, publication, ws);\n        if !closed { failure(); }\n        failure();\n    }\n");
}
