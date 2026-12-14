namespace goose_wire_derive_flatten_enum;
import std;
import .input;
import .graph;
import .policy;
import .emit;
import .enums;
import .flatten;
import .source_map;
import goose_wire.model;
import goose_wire.tape;

// Pinned serde 1.0.229 private/de.rs FlatMapAccess (3362-3368) borrows
// internal-tagged content instead of consuming the enclosing flatten bag:
// https://github.com/serde-rs/serde/blob/v1.0.229/serde/src/private/de.rs
// A linear retained-bag tag scan is O(m + v) name comparisons, O(1) selection
// storage. An enum borrows the frozen rows and owns only an independent packed
// claim overlay: inline through 64 rows, otherwise ceil(m / 32) workspace words.
struct Visit { type_id: u32, parent: u32 }
fn selected(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) -> bool {
    return goose_wire_derive_input::string(meta, graph.nodes[id].record, "kind") == "enum";
}
fn validate(graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32) -> bool {
    let node = graph.nodes[id];
    if goose_wire_derive_input::member(side, node.policy, "tag") == goose_wire_derive_input::ABSENT ||
       goose_wire_derive_input::member(side, node.policy, "content") != goose_wire_derive_input::ABSENT ||
       goose_wire_derive_input::truth(side, node.policy, "untagged") || goose_wire_derive_enums::identifier(side, node.policy) {
        return goose_wire_derive_graph::fail(graph, "flattened enums require an internally tagged object representation");
    }
    for shape in plan.shapes {
        if shape.type_id != id { continue; }
        if goose_wire_derive_policy::hook(side, shape.policy, "serialize_with").len != 0 ||
           goose_wire_derive_policy::hook(side, shape.policy, "deserialize_with").len != 0 {
            return goose_wire_derive_graph::fail(graph, "flattened internal variants require structural payloads, not a replacement variant codec");
        }
        if goose_wire_derive_enums::speculative(side, node, shape) || shape.transparent || shape.deny_unknown ||
           (shape.payload_kind != goose_wire_model::STRUCT && shape.field_count != 0) {
            return goose_wire_derive_graph::fail(graph, "flattened internal variants require unit or named struct payloads without speculative selection, transparent or deny_unknown_fields");
        }
    }
    var pending: Visit[>..] = [Visit { id, goose_wire_derive_input::ABSENT }];
    var at: i64 = 0;
    while at < pending.len {
        if !goose_wire_derive_graph::charge(graph) { return false; }
        let visit = pending[at];
        for shape in plan.shapes {
            if shape.type_id != visit.type_id { continue; }
            for i in shape.field_count {
                let field = plan.fields[shape.field_start + i];
                if !field.flatten || goose_wire_derive_input::string(meta, graph.nodes[field.type_id].record, "origin") == "goose_wire_value::OrderedMap" { continue; }
                var ancestor = at as u32;
                while ancestor != goose_wire_derive_input::ABSENT {
                    if !goose_wire_derive_graph::charge(graph) { return false; }
                    if pending[ancestor].type_id == field.type_id { return goose_wire_derive_graph::fail(graph, "recursive flatten expansion has no finite named-field mapping"); }
                    ancestor = pending[ancestor].parent;
                }
                pending.push(Visit { field.type_id, at as u32 });
            }
        }
        at++;
    }
    return true;
}
fn used(plan: goose_wire_derive_policy::Plan&, modes: const goose_wire_derive_flatten::Mode[:], id: u32, encode: bool) -> bool {
    for shape, index in plan.shapes {
        if !(if encode { modes[index].count } else { modes[index].read }) { continue; }
        for i in shape.field_count {
            let field = plan.fields[shape.field_start + i];
            if field.flatten && field.type_id == id && (if encode { field.serialize } else { field.deserialize }) { return true; }
        }
    }
    return false;
}
fn helpers(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, modes: const goose_wire_derive_flatten::Mode[:]) {
    for node, native_id in graph.nodes {
        let id = native_id as u32;
        if !selected(graph, meta, id) || (!used(plan, modes, id, true) && !used(plan, modes, id, false)) { continue; }
        goose_wire_derive_source_map::marker(out, node.record);
        if node.encode_needed && used(plan, modes, id, true) {
            format(out, "fn flat_enum_count_", id, "(value: "); goose_wire_derive_emit::type_name(out, graph, meta, id); out.append("&, ws: goose_wire_workspace::DecodeWorkspace&, flags: bool[>..]&) -> u64, bool {\n    match value {\n");
            for shape, index in plan.shapes {
                if shape.type_id != id { continue; }
                arm(out, meta, node, shape);
                if !goose_wire_derive_enums::enabled(side, shape.policy, true) { out.append("    goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownVariant, 0, \"variant is skipped for serialization\"); return 0, false;\n"); }
                else if shape.field_count == 0 { out.append("    return 1, true;\n"); }
                else { format(out, "    let count, ok = flat_count_", index, "(payload, ws, flags);\n    if !ok { return 0, false; }\n    if count >= ws.limits.members { goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, \"flattened enum member count exceeded\"); return 0, false; }\n    return count + 1, true;\n"); }
                out.append("    },\n");
            }
            out.append("    }\n}\n\n");
            format(out, "fn flat_enum_emit_", id, "<E>(doc: E&, ws: goose_wire_workspace::DecodeWorkspace&, value: "); goose_wire_derive_emit::type_name(out, graph, meta, id); out.append("&, flags: const bool[:], flag_index: i64&, names: goose_wire_capture::OutputName[>..]&) -> bool {\n    match value {\n");
            for shape, index in plan.shapes {
                if shape.type_id != id { continue; }
                arm(out, meta, node, shape);
                if !goose_wire_derive_enums::enabled(side, shape.policy, true) { out.append("    return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownVariant, 0, \"variant is skipped for serialization\");\n"); }
                else {
                    out.append("    if !flat_name(names, "); goose_wire_derive_input::literal(out, goose_wire_derive_input::string(side, node.policy, "tag")); out.append(", ws) { return false; }\n");
                    goose_wire_derive_enums::discriminator(out, graph, plan, meta, side, id, shape.variant, goose_wire_derive_input::string(side, node.policy, "tag"));
                    if shape.field_count == 0 { out.append("    return true;\n"); }
                    else { format(out, "    return flat_emit_", index, "_tracked(doc, ws, payload, flags, flag_index, names);\n"); }
                }
                out.append("    },\n");
            }
            out.append("    }\n}\n\n");
        }
        if !node.decode_needed || !used(plan, modes, id, false) { continue; }
        format(out, "fn flat_enum_select_", id, "<Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, bag: FlatBag&, include_claimed: bool) -> u32, i64 {\n    var tag_row: i64 = -1;\n    for row, ordinal in bag.rows {\n        if !include_claimed && flat_claimed(bag, ws, ordinal as u32, Failure) { continue; }\n        if !goose_wire_workspace::work(ws, 1, 0) { Failure(); }\n        if cursor.value.owner.tokens[row.key].kind != goose_wire_model::TEXT { continue; }\n        let key = name_at(cursor.value.owner, checked_name(cursor.value.owner, row.key, ws, Failure));\n        if !goose_wire_workspace::key_work(ws, key.len as u64 + 1, 0) { Failure(); }\n        if key == ");
        goose_wire_derive_input::literal(out, goose_wire_derive_input::string(side, node.policy, "tag"));
        out.append(" {\n            if tag_row >= 0 { goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, 0, key); Failure(); }\n            tag_row = ordinal;\n        }\n    }\n    if tag_row < 0 { goose_wire_workspace::fail(ws, goose_wire_error::Category.MissingField, 0, \"missing flattened enum tag\"); Failure(); }\n    let checked_tag_index = checked_name(cursor.value.owner, bag.rows[tag_row].value, ws, Failure);\n");
        goose_wire_derive_enums::select_variant(out, graph, plan, meta, side, id, false);
        for shape in plan.shapes {
            if shape.type_id == id && goose_wire_derive_input::truth(side, shape.policy, "other") { format(out, "    if selected_variant == 0xFFFFFFFF { selected_variant = ", shape.variant, "; }\n"); }
        }
        out.append("    if selected_variant == 0xFFFFFFFF { goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownVariant, 0, \"unknown flattened enum variant\"); Failure(); }\n    return selected_variant, tag_row;\n}\n\n");
        format(out, "fn flat_enum_read_", id, "<CaptureMatch, Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, parent: FlatBag&, borrowing: goose_wire_borrowed::Context) -> "); goose_wire_derive_emit::type_name(out, graph, meta, id); out.append(" {\n");
        format(out, "    let selected, row = flat_enum_select_", id, "(cursor, ws, parent, false, Failure);\n");
        out.append("    var bag = flat_trial(parent, ws, Failure);\n    defer goose_wire_presence::release(bag.claims, ws);\n    flat_claim(bag, ws, row as u32, \"flattened enum tag\", Failure);\n");
        for shape, index in plan.shapes {
            if shape.type_id != id || !goose_wire_derive_enums::enabled(side, shape.policy, false) { continue; }
            format(out, "    if selected == ", shape.variant, " {\n"); goose_wire_derive_enums::decode_scope(out, meta, shape);
            out.append("    return ");
            if shape.field_count == 0 { goose_wire_derive_emit::construct(out, graph, plan, meta, side, index as u32); }
            else { format(out, "flat_read_", index, "(cursor, ws, bag, borrowing, CaptureMatch, Failure)"); }
            out.append(";\n    }\n");
        }
        out.append("    goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, \"flattened enum selection is invalid\"); Failure();\n}\n\n");
        format(out, "fn flat_enum_known_", id, "<Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, bag: FlatBag&, key: const u8[:]) -> u32 {\n    if key == "); goose_wire_derive_input::literal(out, goose_wire_derive_input::string(side, node.policy, "tag")); out.append(" { return 0xFFFFFFFE; }\n");
        format(out, "    let selected, row = flat_enum_select_", id, "(cursor, ws, bag, true, Failure);\n");
        for shape, index in plan.shapes {
            if shape.type_id != id || shape.field_count == 0 || !goose_wire_derive_enums::enabled(side, shape.policy, false) { continue; }
            format(out, "    if selected == ", shape.variant, " { return capture_known_", index, "(cursor, ws, bag, key, Failure); }\n");
        }
        out.append("    return 0xFFFFFFFF;\n}\n\n");
    }
}
fn arm(out: u8[>..]&, meta: goose_wire_tape::DocumentOwner&, node: goose_wire_derive_graph::Node, shape: goose_wire_derive_policy::Shape) {
    out.append("    "); out.append(goose_wire_derive_input::string(meta, shape.record, "name"));
    if goose_wire_derive_input::string(meta, shape.record, "payload") != "unit" { out.append(if goose_wire_derive_input::string(meta, node.record, "storage") == "variable" { " &payload" } else { " payload" }); }
    out.append(" => {\n");
}
