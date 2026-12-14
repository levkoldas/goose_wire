namespace goose_wire_derive_capture;
import std;
import .input;
import .graph;
import .policy;
import .emit;
import .source_map;
import .diagnostics;
import goose_wire.model;
import goose_wire.tape;

fn selected(side: goose_wire_tape::DocumentOwner&, policy: u32) -> bool { goose_wire_derive_input::truth(side, policy, "capture") }
fn kind(meta: goose_wire_tape::DocumentOwner&, record: u32) -> u8 {
    if goose_wire_derive_input::string(meta, record, "kind") != "struct" { return 0; }
    let origin = goose_wire_derive_input::string(meta, record, "origin");
    return if origin == "goose_wire_capture::OwnedMembers" { 1 } else if origin == "goose_wire_capture::BorrowedMembers" { 2 } else { 0 };
}
fn has_fields(plan: goose_wire_derive_policy::Plan&, side: goose_wire_tape::DocumentOwner&, index: u32) -> bool {
    let shape = plan.shapes[index];
    for i in shape.field_count { if selected(side, plan.fields[shape.field_start + i].policy) { return true; } }
    return false;
}
fn validate(graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) -> bool {
    for shape in plan.shapes {
        var count: u32 = 0;
        var first_capture = goose_wire_derive_diagnostics::Site {};
        for i in shape.field_count {
            let field = plan.fields[shape.field_start + i];
            if !selected(side, field.policy) { continue; }
            var site = goose_wire_derive_policy::field_site(field, false);
            site.policy_token = goose_wire_derive_input::member(side, field.policy, "capture");
            count++;
            if count != 1 {
                return goose_wire_derive_diagnostics::fail_two(graph, meta, side, "a named shape can have only one explicit unknown-member capture consumer", first_capture, site);
            }
            first_capture = site;
            if kind(meta, graph.nodes[field.type_id].record) == 0 { return goose_wire_derive_graph::fail(graph, "capture requires goose_wire_capture::OwnedMembers or goose_wire_capture::BorrowedMembers"); }
            if shape.transparent || shape.deny_unknown || shape.payload_kind != goose_wire_model::STRUCT {
                return goose_wire_derive_graph::fail(graph, "capture requires a named struct mapping without transparent or deny_unknown_fields");
            }
            if field.flatten { return goose_wire_derive_graph::fail(graph, "capture is a distinct residual consumer, not a flattened map"); }
            for key in ["rename", "alias", "wire", "default", "serialize_with", "deserialize_with", "with", "as"] {
                if goose_wire_derive_input::member(side, field.policy, key) != goose_wire_derive_input::ABSENT {
                    return goose_wire_derive_graph::fail(graph, "capture names and dynamic values cannot use a field replacement, naming or default policy");
                }
            }
        }
    }
    return true;
}
fn field_read(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
              meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, field: goose_wire_derive_policy::Field,
              index: u32, flattened: bool = false, matcher: const u8[:] = "") {
    format(out, "capture_read_", field.record, "(cursor, ws, ");
    if flattened { out.append("bag, "); }
    out.append("borrowing, ");
    if matcher.len != 0 { out.append(matcher); }
    else if flattened { out.append("CaptureMatch"); }
    else { format(out, "field_", index); }
    out.append(", Failure)");
}
fn write_shape(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
               meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, index: u32,
               tag_name: const u8[:] = "\xFF", payload_only: bool = false) {
    let shape = plan.shapes[index];
    out.append("    var names: goose_wire_capture::OutputName[>..] = [];\n    defer ws.accounting.scratch_bytes -= names.len as u64 * goose_wire_capture::output_name_size();\n");
    out.append(if tag_name == "\xFF" { "    var count: u64 = 0;\n" } else { "    var count: u64 = 1;\n" });
    for i in shape.field_count {
        let field = plan.fields[shape.field_start + i];
        if !field.serialize { continue; }
        let predicate = goose_wire_derive_input::string(side, field.policy, "skip_serializing_if");
        if predicate.len != 0 {
            format(out, "    let omit_", i, ", ready_", i, " = omit_", field.record, "(value.");
            out.append(goose_wire_derive_input::string(meta, field.record, "name"));
            format(out, ", ws);\n    if !ready_", i, " { return false; }\n");
        }
        format(out, "    let emit_", i, " = ");
        if field.presence {
            format(out, "presence_present_", field.type_id, "(value."); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.push(')');
            if predicate.len != 0 { out.append(" && "); }
        }
        if predicate.len != 0 { format(out, "!omit_", i); }
        else if !field.presence { out.append("true"); }
        format(out, ";\n    if emit_", i, " {\n    let add = ");
        if selected(side, field.policy) {
            out.append("value."); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.append(".entries.len as u64");
        } else { out.append("1 as u64"); }
        out.append(";\n    if !goose_wire_model::within(count, add, ws.limits.members) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, \"captured output member count exceeded\"); }\n    count += add;\n    }\n");
    }
    // Admit actual output names before writing: skipped fields do not reserve a
    // name, and captured entries do not silently override renamed known fields.
    if tag_name != "\xFF" {
        out.append("    if !goose_wire_capture::admit_name(names, "); goose_wire_derive_input::literal(out, tag_name); out.append(", ws) { return false; }\n");
    }
    for capture in [false, true] {
    for i in shape.field_count {
        let field = plan.fields[shape.field_start + i];
        if !field.serialize || selected(side, field.policy) != capture { continue; }
        format(out, "    if emit_", i, " {\n");
        goose_wire_derive_emit::field_path(out, meta, field);
        if selected(side, field.policy) {
            out.append("    if !goose_wire_capture::admit_members(ws, value."); out.append(goose_wire_derive_input::string(meta, field.record, "name"));
            out.append(", names) { return false; }\n");
        } else {
            out.append("    if !goose_wire_capture::admit_name(names, "); goose_wire_derive_input::literal(out, goose_wire_derive_policy::span(plan, field.output_start, field.output_size)); out.append(", ws) { return false; }\n");
        }
        goose_wire_derive_emit::path_end(out);
        out.append("    }\n");
    }
    }
    begin_mapping(out, graph, plan, meta, side, index, payload_only);
    if tag_name != "\xFF" {
        out.append("    if !goose_wire_encode::text(doc, ws, "); goose_wire_derive_input::literal(out, tag_name); out.append(") { return false; }\n    if !goose_wire_encode::text(doc, ws, ");
        var tag: u8[>..] = [];
        goose_wire_derive_emit::wire_name(tag, graph, plan, meta, side, shape.type_id, shape.variant);
        goose_wire_derive_input::literal(out, tag); out.append(") { return false; }\n");
    }
    for i in shape.field_count {
        let field = plan.fields[shape.field_start + i];
        if !field.serialize { continue; }
        format(out, "    if emit_", i, " {\n");
        goose_wire_derive_emit::field_path(out, meta, field);
        if selected(side, field.policy) {
            out.append("    for &entry, ordinal in value."); out.append(goose_wire_derive_input::string(meta, field.record, "name"));
            out.append(".entries { if !goose_wire_capture::emit_entry(doc, ws, entry, ordinal as u64) { return false; } }\n");
        } else {
            out.append("    if !goose_wire_encode::text(doc, ws, "); goose_wire_derive_input::literal(out, goose_wire_derive_policy::span(plan, field.output_start, field.output_size)); out.append(") { return false; }\n");
            goose_wire_derive_emit::field_write(out, graph, meta, side, field, "value", true);
        }
        goose_wire_derive_emit::path_end(out);
        out.append("    }\n");
    }
    end_mapping(out, shape, payload_only);
}
fn writer(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) {
    out.append("    var names: goose_wire_capture::OutputName[>..] = [];\n    defer ws.accounting.scratch_bytes -= names.len as u64 * goose_wire_capture::output_name_size();\n    if !goose_wire_capture::admit_members(ws, value, names) { return false; }\n    if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::MAP, true, value.entries.len as u64, 0) { return false; }\n    for &entry, ordinal in value.entries { if !goose_wire_capture::emit_entry(doc, ws, entry, ordinal as u64) { return false; } }\n    return goose_wire_encode::end_compound(doc, ws);\n");
}
fn reader(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) {
    out.append("    let result = ");
    out.append(if kind(meta, graph.nodes[id].record) == 2 { "goose_wire_capture::read_borrowed" } else { "goose_wire_capture::read_owned" });
    out.append("(cursor, ws, goose_wire_capture::unclaimed, Failure);\n    if !goose_wire_decode::consume(cursor, ws) { Failure(); }\n    return result;\n");
}
fn helpers(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) {
    for shape in plan.shapes {
        if !graph.nodes[shape.type_id].decode_needed { continue; }
        for i in shape.field_count {
            let field = plan.fields[shape.field_start + i];
            if !field.capture || !field.deserialize { continue; }
            for residual in [false, true] {
                goose_wire_derive_source_map::marker(out, field.record);
                format(out, "fn capture_read_", field.record, if residual { "<B, Match, Failure>" } else { "<Match, Failure>" }, "(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&");
                if residual { out.append(", bag: B&"); }
                out.append(", borrowing: goose_wire_borrowed::Context) -> "); goose_wire_derive_emit::type_name(out, graph, meta, field.type_id); out.append(" {\n");
                goose_wire_derive_emit::read_path(out, "Field", field.index as u64, goose_wire_derive_input::string(meta, field.record, "name"));
                if residual { out.append("    fn claimed(ordinal: u32, claim_ws: goose_wire_workspace::DecodeWorkspace&) -> bool {\n        let present, ok = goose_wire_presence::contains(bag.claims, claim_ws, ordinal);\n        if !ok { Failure(); }\n        return present;\n    }\n"); }
                out.append("    return ");
                out.append(if kind(meta, graph.nodes[field.type_id].record) == 2 { "goose_wire_capture::read_borrowed" } else { "goose_wire_capture::read_owned" });
                out.append(if residual { "_residual(cursor, ws, bag.rows, claimed, Match, Failure);\n}\n\n" } else { "(cursor, ws, Match, Failure);\n}\n\n" });
            }
        }
    }
}
// Dynamic named members are a map even when MessagePack selects positional
// ordinary structs. External variants wrap that map as a newtype payload.
fn begin_mapping(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
                 meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, index: u32, payload_only: bool) {
    let shape = plan.shapes[index];
    if shape.variant >= 0 && !payload_only {
        out.append("    let token = goose_wire_encode::position(doc);\n");
        format(out, "    if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::VARIANT_NEWTYPE, true, 1, ", shape.variant, ") { return false; }\n    if !goose_wire_encode::identity(doc, ws, token, ");
        var type_name: u8[>..] = [];
        goose_wire_derive_emit::wire_name(type_name, graph, plan, meta, side, shape.type_id);
        goose_wire_derive_input::literal(out, type_name); out.append(", ");
        var variant_name: u8[>..] = [];
        goose_wire_derive_emit::wire_name(variant_name, graph, plan, meta, side, shape.type_id, shape.variant);
        goose_wire_derive_input::literal(out, variant_name); out.append(") { return false; }\n");
    }
    out.append("    if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::MAP, true, count, 0) { return false; }\n");
}
fn end_mapping(out: u8[>..]&, shape: goose_wire_derive_policy::Shape, payload_only: bool) {
    if shape.variant >= 0 && !payload_only { out.append("    if !goose_wire_encode::end_compound(doc, ws) { return false; }\n"); }
    out.append("    return goose_wire_encode::end_compound(doc, ws);\n");
}
