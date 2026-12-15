namespace goose_wire_derive_emit;
import std;
import .input;
import .graph;
import .policy;
import .builtin;
import .flatten;
import .enums;
import .conversion;
import .composition;
import .source_map;
import .borrowed;
import .capture;
import .struct_tag;
import goose_wire.model;
import goose_wire.tape;

fn type_name(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) {
    out.append(goose_wire_derive_input::string(meta, graph.nodes[id].record, "spelling"));
}
fn constructor_name(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) {
    goose_wire_derive_input::nominal(out, meta, graph.nodes[id].record) { argument => type_name(out, graph, meta, argument); };
}
fn public_name(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) {
    goose_wire_derive_input::symbol(out, goose_wire_derive_input::string(meta, graph.nodes[id].record, "spelling"));
}
fn shape_for(plan: goose_wire_derive_policy::Plan&, id: u32, variant: i64 = -1) -> u32 {
    for item, index in plan.shapes { if item.type_id == id && item.variant == variant { return index as u32; } }
    return goose_wire_derive_input::ABSENT;
}
fn wire_name(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
             meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32,
             variant: i64 = -1, encode: bool = true) -> bool {
    let node = graph.nodes[id];
    let item_policy = if variant < 0 { node.policy } else { plan.shapes[shape_for(plan, id, variant)].policy };
    let name = goose_wire_derive_policy::directional(side, item_policy, "rename", encode);
    if goose_wire_derive_policy::specified(side, item_policy, "rename", encode) { out.append(name); return true; }
    if variant < 0 { out.append(goose_wire_derive_input::string(meta, node.record, "origin")); return true; }
    let item = plan.shapes[shape_for(plan, id, variant)];
    return goose_wire_derive_policy::rename(out, goose_wire_derive_input::string(meta, item.record, "name"), goose_wire_derive_policy::directional(side, node.policy, "rename_all", encode), true);
}
fn scalar_kind(out: u8[>..]&, meta: goose_wire_tape::DocumentOwner&, record: u32) {
    let storage = goose_wire_derive_input::string(meta, record, "storage");
    out.append("goose_wire_model::");
    if storage == "varint" { out.append("I64"); }
    else { for c in storage { out.push(goose_wire_derive_policy::upper(c)); } }
}
fn native_default(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) {
    let record = graph.nodes[id].record;
    let kind = goose_wire_derive_input::string(meta, record, "kind");
    if goose_wire_derive_input::string(meta, record, "placement") == "fixed" {
        out.append("default<"); type_name(out, graph, meta, id); out.append(">()");
    } else if kind == "array" { out.append("[]"); }
    else if kind == "integer" { out.push('0'); }
    else if kind == "struct" { constructor_name(out, graph, meta, id); out.append(" { .. }"); }
    else if kind == "variant" {
        let parent, ok = goose_wire_derive_input::integer(meta, record, "enum");
        if ok { constructor_name(out, graph, meta, parent as u32); out.push('.'); out.append(goose_wire_derive_input::string(meta, record, "name")); out.append(" { .. }"); }
    }
    else {
        let variants = goose_wire_derive_input::member(meta, record, "variants");
        let first = variants + 1;
        constructor_name(out, graph, meta, id); out.push('.'); out.append(goose_wire_derive_input::string(meta, first, "name"));
        if goose_wire_derive_input::string(meta, first, "payload") != "unit" { out.append(" { .. }"); }
    }
}
fn default_value(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&,
                side: goose_wire_tape::DocumentOwner&, field: goose_wire_derive_policy::Field) {
    if field.container_default {
        out.append("copy(defaults."); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.push(')');
        return;
    }
    let policy_default = goose_wire_derive_input::member(side, field.policy, "default");
    if goose_wire_derive_input::kind(side, policy_default) == goose_wire_model::TEXT {
        out.append(goose_wire_derive_input::text(side, policy_default)); out.append("()"); return;
    }
    if field.auto_missing {
        constructor_name(out, graph, meta, field.type_id); out.append(".Missing");
        return;
    }
    let declared = goose_wire_derive_input::member(meta, field.record, "default");
    if goose_wire_derive_input::kind(meta, declared) != goose_wire_model::MAP {
        let registered = goose_wire_derive_input::member(side, graph.nodes[field.type_id].policy, "default");
        if goose_wire_derive_input::kind(side, registered) == goose_wire_model::TEXT {
            out.append(goose_wire_derive_input::text(side, registered)); out.append("()");
        } else {
            native_default(out, graph, meta, field.type_id);
        }
        return;
    }
    out.append(goose_wire_derive_input::string(meta, declared, "helper_name"));
    let arguments = goose_wire_derive_input::member(meta, declared, "type_arguments");
    if arguments != goose_wire_derive_input::ABSENT && meta.tokens[arguments].c != 0 {
        out.push('<');
        var at = arguments + 1;
        var first = true;
        while at < meta.tokens[arguments].next {
            let id, ok = goose_wire_derive_input::number(meta, at);
            if ok { if !first { out.append(", "); } type_name(out, graph, meta, id as u32); first = false; }
            at = meta.tokens[at].next;
        }
        out.push('>');
    }
    out.append("()");
}
fn default_call(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&,
                side: goose_wire_tape::DocumentOwner&, field: goose_wire_derive_policy::Field) {
    format(out, "default_field_", field.record, "(ws, ");
    if field.container_default { out.append("defaults, "); }
    out.append("Failure)");
}
fn has_default(meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, field: goose_wire_derive_policy::Field) -> bool {
    return field.capture || field.container_default || field.auto_missing || goose_wire_derive_input::member(side, field.policy, "default") != goose_wire_derive_input::ABSENT ||
           goose_wire_derive_input::kind(meta, goose_wire_derive_input::member(meta, field.record, "default")) == goose_wire_model::MAP;
}
fn path_begin(out: u8[>..]&, scope: const u8[:], kind: const u8[:], id: u64, name: const u8[:]) {
    out.append("    {\n    let "); out.append(scope); out.append(" = ws.path.len;\n    if !model_path(ws, goose_wire_error::SegmentKind."); out.append(kind);
    format(out, ", ", id, ", "); goose_wire_derive_input::literal(out, name); out.append(") { return false; }\n    defer model_path_pop(ws, "); out.append(scope); out.append(");\n");
}
fn path_end(out: u8[>..]&) { out.append("    }\n"); }
fn field_path(out: u8[>..]&, meta: goose_wire_tape::DocumentOwner&, field: goose_wire_derive_policy::Field) {
    var scope: u8[>..] = []; format(scope, "path_field_", field.record);
    path_begin(out, scope, "Field", field.index as u64, goose_wire_derive_input::string(meta, field.record, "name"));
}
fn read_path(out: u8[>..]&, kind: const u8[:], id: u64, name: const u8[:]) {
    out.append("    let path_mark = ws.path.len;\n    if !model_path(ws, goose_wire_error::SegmentKind."); out.append(kind);
    format(out, ", ", id, ", "); goose_wire_derive_input::literal(out, name);
    out.append(") { Failure(); }\n    defer model_path_pop(ws, path_mark);\n");
}
fn predicates(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) {
    for shape in plan.shapes {
        let node = graph.nodes[shape.type_id];
        if !node.encode_needed || !goose_wire_derive_enums::enabled(side, shape.policy, true) || goose_wire_derive_conversion::replaces(side, node.policy, true) { continue; }
        for i in shape.field_count {
            let field = plan.fields[shape.field_start + i];
            let predicate = goose_wire_derive_input::string(side, field.policy, "skip_serializing_if");
            if !field.serialize || predicate.len == 0 { continue; }
            goose_wire_derive_source_map::marker(out, field.record);
            format(out, "fn omit_", field.record, "(value: "); type_name(out, graph, meta, field.type_id);
            let kind = goose_wire_derive_input::string(meta, graph.nodes[field.type_id].record, "kind");
            if kind != "reference" && kind != "slice" { out.push('&'); }
            out.append(", ws: goose_wire_workspace::DecodeWorkspace&) -> bool, bool {\n    let mark = ws.path.len;\n    if !model_path(ws, goose_wire_error::SegmentKind.Field, ");
            format(out, field.index, ", "); goose_wire_derive_input::literal(out, goose_wire_derive_input::string(meta, field.record, "name"));
            out.append(") { return false, false; }\n    defer model_path_pop(ws, mark);\n    if !goose_wire_workspace::test_failure(ws, goose_wire_model::TestFailurePoint.Conversion, 0) { return false, false; }\n    let omitted = ");
            out.append(predicate); out.append("(value);\n    if ws.error.category != goose_wire_error::Category.None { return false, false; }\n    return omitted, true;\n}\n\n");
        }
    }
}
fn field_write(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&,
               side: goose_wire_tape::DocumentOwner&, field: goose_wire_derive_policy::Field, base: const u8[:], scoped: bool = false) {
    goose_wire_derive_source_map::marker(out, field.record);
    if !scoped { field_path(out, meta, field); }
    let adapter = goose_wire_derive_policy::hook(side, field.policy, "serialize_with");
    let wire = goose_wire_derive_input::string(side, field.policy, "wire");
    if adapter.len != 0 { out.append("        if !goose_wire_workspace::test_failure(ws, goose_wire_model::TestFailurePoint.Conversion, 0) { return false; }\n"); }
    out.append("        if !");
    if goose_wire_derive_composition::selected(side, field.policy) { format(out, "composition_write_", field.record); }
    else if adapter.len != 0 { out.append(adapter); }
    else if wire.len != 0 { out.append("goose_wire_encode::"); out.append(wire); }
    else { format(out, "write_", field.type_id); }
    out.append("(doc, ws, "); out.append(base); out.push('.'); out.append(goose_wire_derive_input::string(meta, field.record, "name"));
    out.append(") { ");
    if adapter.len != 0 { out.append("if ws.error.category == goose_wire_error::Category.None { goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"custom serializer returned false without a diagnostic\"); } "); }
    out.append("return false; }\n");
    if !scoped { path_end(out); }
}
fn write_shape(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
               meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, index: u32,
               tag_name: const u8[:] = "\xFF", payload_only: bool = false) {
    let item = plan.shapes[index];
    if goose_wire_derive_capture::has_fields(plan, side, index) && !goose_wire_derive_flatten::has_fields(plan, index) { goose_wire_derive_capture::write_shape(out, graph, plan, meta, side, index, tag_name, payload_only); return; }
    if item.payload_kind != goose_wire_model::STRUCT {
        let wrapped = item.variant >= 0 && !payload_only;
        if wrapped || item.payload_kind == goose_wire_model::TUPLE {
            out.append("    let token = goose_wire_encode::position(doc);\n");
            format(out, "    if !goose_wire_encode::begin_compound(doc, ws, ", if wrapped { goose_wire_derive_policy::variant_kind(item) } else { item.payload_kind }, ", true, ", item.field_count, ", ", if wrapped { item.variant } else { 0 }, ") { return false; }\n");
            if wrapped {
                format(out, "    if !goose_wire_encode::typed_identity(doc, ws, token, model_type_", item.type_id, ", ");
                var type_wire: u8[>..] = []; wire_name(type_wire, graph, plan, meta, side, item.type_id); goose_wire_derive_input::literal(out, type_wire);
                out.append(", "); var variant_wire: u8[>..] = []; wire_name(variant_wire, graph, plan, meta, side, item.type_id, item.variant); goose_wire_derive_input::literal(out, variant_wire);
                out.append(") { return false; }\n");
            }
        }
        for i in item.field_count { field_write(out, graph, meta, side, plan.fields[item.field_start + i], "value"); }
        out.append(if wrapped || item.payload_kind == goose_wire_model::TUPLE { "    return goose_wire_encode::end_compound(doc, ws);\n" } else { "    return true;\n" });
        return;
    }
    if goose_wire_derive_flatten::has_fields(plan, index) { goose_wire_derive_flatten::write_shape(out, graph, plan, meta, side, index, tag_name, payload_only); return; }
    if item.transparent {
        for i in item.field_count { let field = plan.fields[item.field_start + i]; if field.serialize { field_write(out, graph, meta, side, field, "value"); } }
        out.append("    return true;\n");
        return;
    }
    out.append(if tag_name == "\xFF" { "    var count: u64 = 0;\n" } else { "    var count: u64 = 1;\n" });
    for i in item.field_count {
        let field = plan.fields[item.field_start + i];
        if !field.serialize { continue; }
        let predicate = goose_wire_derive_input::string(side, field.policy, "skip_serializing_if");
        if predicate.len != 0 {
            format(out, "    let omit_", i, ", ready_", i, " = omit_", field.record, "(value.");
            out.append(goose_wire_derive_input::string(meta, field.record, "name")); format(out, ", ws);\n    if !ready_", i, " { return false; }\n");
        }
        format(out, "    let emit_", i, " = ");
        if field.presence {
            format(out, "presence_present_", field.type_id, "(value."); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.push(')');
            if predicate.len != 0 { out.append(" && "); }
        }
        if predicate.len != 0 { format(out, "!omit_", i); }
        else if !field.presence { out.append("true"); }
        format(out, ";\n    if emit_", i, " { count++; }\n");
    }
    if tag_name != "\xFF" && item.variant >= 0 && payload_only {
        out.append("    if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::MAP, true, count, 0) { return false; }\n");
    } else {
        out.append("    let token = goose_wire_encode::position(doc);\n    if !goose_wire_encode::begin_compound(doc, ws, ");
        out.append(if item.variant < 0 || payload_only { "goose_wire_model::STRUCT" } else { "goose_wire_model::VARIANT_STRUCT" });
        format(out, ", true, count, ", if item.variant < 0 { 0 } else { item.variant }, ") { return false; }\n");
        format(out, "    if !goose_wire_encode::typed_identity(doc, ws, token, model_type_", item.type_id, ", ");
        var name: u8[>..] = [];
        wire_name(name, graph, plan, meta, side, item.type_id);
        goose_wire_derive_input::literal(out, name);
        out.append(", ");
        var variant_name: u8[>..] = [];
        if item.variant >= 0 && !payload_only { wire_name(variant_name, graph, plan, meta, side, item.type_id, item.variant); }
        goose_wire_derive_input::literal(out, variant_name);
        out.append(") { return false; }\n");
    }
    if tag_name != "\xFF" {
        out.append("    if !goose_wire_encode::text(doc, ws, "); goose_wire_derive_input::literal(out, tag_name); out.append(") { return false; }\n");
        var tag_value: u8[>..] = [];
        wire_name(tag_value, graph, plan, meta, side, item.type_id, item.variant, true);
        out.append("    if !goose_wire_encode::text(doc, ws, "); goose_wire_derive_input::literal(out, tag_value); out.append(") { return false; }\n");
    }
    for i in item.field_count {
        let field = plan.fields[item.field_start + i];
        if !field.serialize { continue; }
        format(out, "    if emit_", i, " {\n");
        field_path(out, meta, field);
        out.append("        if !goose_wire_encode::text(doc, ws, ");
        goose_wire_derive_input::literal(out, goose_wire_derive_policy::span(plan, field.output_start, field.output_size));
        out.append(") { return false; }\n");
        field_write(out, graph, meta, side, field, "value", true);
        path_end(out);
        out.append("    }\n");
    }
    out.append("    return goose_wire_encode::end_compound(doc, ws);\n");
}
fn writers(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
           meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) -> bool {
    for node, id in graph.nodes {
        if !node.encode_needed { continue; }
        let record = node.record;
        let kind = goose_wire_derive_input::string(meta, record, "kind");
        goose_wire_derive_source_map::marker(out, record);
        if node.cyclic { out.append("recursive "); }
        format(out, "fn write_", id, "<E>(doc: E&, ws: goose_wire_workspace::DecodeWorkspace&, value: ");
        type_name(out, graph, meta, id as u32);
        if kind != "reference" && kind != "slice" { out.push('&'); }
        out.append(") -> bool {\n");
        // A model tape normally erases transparent wrappers. Binary schema
        // readers retain them, so mirror those exact boundaries on write.
        let delegated = goose_wire_derive_conversion::replaces(side, node.policy, true) ||
            (kind == "struct" && goose_wire_derive_input::truth(side, node.policy, "transparent")) ||
            (kind == "reference" && !goose_wire_derive_input::truth(meta, record, "optional"));
        if delegated && (goose_wire_derive_policy::selected_format(side, "bincode") || goose_wire_derive_policy::selected_format(side, "borsh")) {
            out.append("    const if same<E, goose_wire_tape::DocumentOwner> {\n        if goose_wire_model::positional_variants(ws.format) {\n");
            format(out, "            return goose_wire_encode::begin_compound(doc, ws, goose_wire_model::NEWTYPE, true, 1, model_type_", id, ") && write_content_", id, "(doc, ws, value) && goose_wire_encode::end_compound(doc, ws);\n        }\n    }\n    return write_content_", id, "(doc, ws, value);\n}\n");
            if node.cyclic { out.append("recursive "); }
            format(out, "fn write_content_", id, "<E>(doc: E&, ws: goose_wire_workspace::DecodeWorkspace&, value: ");
            type_name(out, graph, meta, id as u32);
            if kind != "reference" && kind != "slice" { out.push('&'); }
            out.append(") -> bool {\n");
        }
        if goose_wire_derive_conversion::replaces(side, node.policy, true) {
            if !goose_wire_derive_conversion::writer(out, graph, plan, meta, side, id as u32) { return false; }
        } else if goose_wire_derive_capture::kind(meta, record) != 0 { goose_wire_derive_capture::writer(out, graph, meta, id as u32); }
        else if goose_wire_derive_builtin::is_builtin(meta, record) { goose_wire_derive_builtin::writer(out, graph, meta, id as u32); }
        else if kind == "enum" && goose_wire_derive_enums::selected(side, node.policy) {
            if !goose_wire_derive_enums::writer(out, graph, plan, meta, side, id as u32) { return false; }
        } else if kind == "boolean" { out.append("    return goose_wire_encode::boolean(doc, ws, value);\n"); }
        else if kind == "integer" {
            let signed = goose_wire_derive_input::truth(meta, record, "signed");
            out.append(if signed { "    return goose_wire_encode::signed(doc, ws, " } else { "    return goose_wire_encode::unsigned(doc, ws, " });
            scalar_kind(out, meta, record);
            out.append(if signed { ", value as i64);\n" } else { ", goose_wire_integer::UInt128 { value as u64, 0 });\n" });
        } else if kind == "float" {
            out.append("    return goose_wire_encode::float"); out.append(if goose_wire_derive_input::string(meta, record, "storage") == "f32" { "32" } else { "64" }); out.append("(doc, ws, value);\n");
        } else if kind == "array" || kind == "slice" {
            let child, ok = goose_wire_derive_input::integer(meta, record, "element");
            if ok {
                out.append("    if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::SEQUENCE, true, value.len as u64, 0) { return false; }\n    for &element, index in value {\n    let mark = ws.path.len;\n    if !model_path(ws, goose_wire_error::SegmentKind.Index, index as u64, \"\") { return false; }\n    defer model_path_pop(ws, mark);\n");
                format(out, "        if !write_", child, "(doc, ws, element) { return false; }\n    }\n    return goose_wire_encode::end_compound(doc, ws);\n");
            }
        } else if kind == "struct" {
            if goose_wire_derive_struct_tag::selected(meta, side, node) {
                if !goose_wire_derive_struct_tag::writer(out, graph, plan, meta, side, id as u32) { return false; }
            } else { write_shape(out, graph, plan, meta, side, shape_for(plan, id as u32)); }
        }
        else if kind == "reference" {
            let child, ok = goose_wire_derive_input::integer(meta, record, "pointee");
            if ok {
                if goose_wire_derive_input::truth(meta, record, "optional") {
                    out.append("    if value == null { return goose_wire_encode::none(doc, ws); }\n    if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::SOME, true, 1, 0) { return false; }\n");
                    format(out, "    if !write_", child, "(doc, ws, value) { return false; }\n    return goose_wire_encode::end_compound(doc, ws);\n");
                } else { format(out, "    return write_", child, "(doc, ws, value);\n"); }
            }
        }
        out.append("}\n\n");
        goose_wire_derive_builtin::presence_helper(out, graph, meta, id as u32);
    }
    return true;
}
fn field_read(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&,
              side: goose_wire_tape::DocumentOwner&, field: goose_wire_derive_policy::Field, slot: bool) {
    format(out, "read_field_", field.record, "(cursor, ws, ");
    if slot { format(out, "slots[", field.index, "]"); }
    else { out.append("delegated_index"); }
    out.append(", borrowing, Failure)");
}
fn construct(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
             meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, index: u32,
             flattened: bool = false, matcher: const u8[:] = "") {
    let item = plan.shapes[index];
    if item.variant < 0 { constructor_name(out, graph, meta, item.type_id); }
    else {
        constructor_name(out, graph, meta, item.type_id);
        out.push('.'); out.append(goose_wire_derive_input::string(meta, item.record, "name"));
    }
    out.append(" {\n");
    for i in item.field_count {
        let field = plan.fields[item.field_start + i];
        out.append("        "); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.append(": ");
        if !field.deserialize { default_call(out, graph, meta, side, field); }
        else if field.capture { goose_wire_derive_capture::field_read(out, graph, plan, meta, side, field, index, flattened, if flattened { "CaptureMatch" } else { matcher }); }
        else if field.flatten { goose_wire_derive_flatten::field_read(out, graph, plan, meta, field); }
        else if item.transparent { field_read(out, graph, meta, side, field, false); }
        else if has_default(meta, side, field) {
            format(out, "if slots[", field.index, "] == 0xFFFFFFFF { "); default_call(out, graph, meta, side, field);
            out.append(" } else { "); field_read(out, graph, meta, side, field, true); out.append(" }");
        } else { field_read(out, graph, meta, side, field, true); }
        out.append(",\n");
    }
    out.append("    }");
}
fn positions(out: u8[>..]&, plan: goose_wire_derive_policy::Plan&, item: goose_wire_derive_policy::Shape) {
    out.append("[");
    var first = true;
    for i in item.field_count {
        let field = plan.fields[item.field_start + i];
        if !field.deserialize || field.capture { continue; }
        if !first { out.append(", "); } first = false;
        format(out, field.index, " as u32");
    }
    out.append("]");
}
fn read_shape(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
              meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, index: u32,
              matcher: const u8[:] = "") {
    let item = plan.shapes[index];
    if goose_wire_derive_flatten::has_fields(plan, index) { goose_wire_derive_flatten::read_shape(out, index, matcher); return; }
    if !item.transparent {
        if item.payload_kind != goose_wire_model::NEWTYPE {
            if item.field_count > 0 && item.field_count <= 64 {
                format(out, "    var slots: u32[..", item.field_count, "] = [];\n");
            } else { out.append("    var slots: u32[>..] = [];\n"); }
        }
        if item.payload_kind == goose_wire_model::NEWTYPE {
            out.append("    let slots = [cursor.value.index];\n    if !goose_wire_decode::consume(cursor, ws) { Failure(); }\n");
        } else if item.payload_kind == goose_wire_model::TUPLE {
            out.append("    let token, valid = goose_wire_decode::peek(cursor, ws);\n    if !valid { Failure(); }\n");
            format(out, "    prepare_positions(cursor, ws, token, slots, ", item.field_count, ", ");
            positions(out, plan, item);
            format(out, ", Failure);\n    defer ws.accounting.scratch_bytes -= ", item.field_count * 4, ";\n");
        } else {
            format(out, "    prepare(cursor, ws, slots, ", item.field_count, ", ", if item.deny_unknown { "true" } else { "false" }, ", ");
            positions(out, plan, item); out.append(", ");
            if matcher.len != 0 { out.append(matcher); } else { format(out, "field_", index); }
            format(out, ", Failure);\n    defer ws.accounting.scratch_bytes -= ", item.field_count * 4, ";\n");
        }
        var ordinal: u64 = 0;
        for i in item.field_count {
            let field = plan.fields[item.field_start + i];
            if field.deserialize && !field.capture && !has_default(meta, side, field) {
                format(out, "    if slots[", field.index, "] == 0xFFFFFFFF {\n");
                let positional = item.payload_kind == goose_wire_model::TUPLE;
                read_path(out, if positional { "Index" } else { "Field" },
                    if positional { ordinal } else { field.index as u64 },
                    if positional { "" } else { goose_wire_derive_input::string(meta, field.record, "name") });
                out.append(if positional { "        goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, " }
                    else { "        goose_wire_workspace::fail(ws, goose_wire_error::Category.MissingField, 0, " });
                goose_wire_derive_input::literal(out, goose_wire_derive_policy::span(plan, field.input_start, field.input_size));
                out.append("); Failure();\n    }\n");
            }
            if field.deserialize && !field.capture { ordinal++; }
        }
    }
    container_default(out, graph, meta, side, item);
    if item.transparent { goose_wire_derive_conversion::delegated_index(out); }
    out.append("    return "); construct(out, graph, plan, meta, side, index, false, matcher); out.append(";\n");
}
fn container_default(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&,
                     side: goose_wire_tape::DocumentOwner&, item: goose_wire_derive_policy::Shape) {
    let rule = goose_wire_derive_input::member(side, item.policy, "default");
    if rule == goose_wire_derive_input::ABSENT { return; }
    out.append("    if !goose_wire_workspace::test_failure(ws, goose_wire_model::TestFailurePoint.Conversion, 0) { Failure(); }\n");
    out.append("    let defaults = ");
    if goose_wire_derive_input::kind(side, rule) == goose_wire_model::TEXT { out.append(goose_wire_derive_input::text(side, rule)); out.append("()"); }
    else { native_default(out, graph, meta, item.type_id); }
    out.append(";\n");
}
fn readers(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
           meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) -> bool {
    field_readers(out, graph, plan, meta, side);
    for node, id in graph.nodes {
        if node.span_needed { span_reader(out, graph, meta, id as u32); }
        if !node.decode_needed { continue; }
        let record = node.record;
        let kind = goose_wire_derive_input::string(meta, record, "kind");
        goose_wire_derive_source_map::marker(out, record);
        if goose_wire_derive_conversion::caller_owned(graph, meta, side, id as u32) {
            format(out, "fn read_owner_", id, "<Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, target: ");
            type_name(out, graph, meta, id as u32); out.append("&, borrowing: goose_wire_borrowed::Context) -> bool {\n");
            if !goose_wire_derive_conversion::owner_reader(out, graph, meta, side, id as u32) { return false; }
            out.append("}\n\n");
            continue;
        }
        if kind == "reference" || kind == "function" || goose_wire_derive_input::string(meta, record, "placement") == "root" { continue; }
        format(out, "fn read_at_", id, "<Failure>(parent: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, index: u32, borrowing: goose_wire_borrowed::Context) -> ");
        type_name(out, graph, meta, id as u32);
        format(out, " {\n    fn failed() { goose_wire_decode::decorate_error(goose_wire_tape::ValueRef { parent.value.owner, parent.value.epoch, index }, ws); Failure(); }\n    let cursor = field_cursor(parent, ws, index, failed);\n    return read_", id, "(cursor, ws, borrowing, failed);\n}\n\n");
        format(out, "fn read_", id, "<Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, borrowing: goose_wire_borrowed::Context) -> ");
        type_name(out, graph, meta, id as u32);
        out.append(" {\n");
        // Primitive reads consume one token without acquiring retention
        // tickets or result components. Only the final native value is billed.
        let scalar = (kind == "integer" || kind == "boolean" || kind == "float") &&
            !goose_wire_derive_conversion::replaces(side, node.policy, false);
        if !scalar { goose_wire_derive_borrowed::read_begin(out); }
        out.append("    fn failed() {\n        goose_wire_decode::decorate_error(cursor.value, ws);\n");
        let expecting = goose_wire_derive_input::string(side, node.policy, "expecting");
        if expecting.len != 0 {
            out.append("        if ws.error.category == goose_wire_error::Category.TypeMismatch && ws.error.has_token && ws.error.token == cursor.value.index { ws.error.detail.resize(0, 0); ws.error.detail.append(");
            goose_wire_derive_input::literal(out, expecting); out.append("); }\n");
        }
        if !scalar { goose_wire_derive_borrowed::read_failure(out); }
        format(out, "        Failure();\n    }\n    let value = read_body_", id, "(cursor, ws, borrowing, failed);\n");
        if scalar {
            out.append("    if !goose_wire_decode::value_complete(cursor, ws) || !goose_wire_workspace::reserve_result(ws, storage_size(value) as u64, 0) { failed(); }\n    return value;\n");
        } else { goose_wire_derive_borrowed::read_finish(out, (node.ownership & 6) != 0); }
        format(out, "}\n\nfn read_body_", id, "<Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, borrowing: goose_wire_borrowed::Context) -> ");
        type_name(out, graph, meta, id as u32);
        out.append(" {\n");
        if goose_wire_derive_conversion::replaces(side, node.policy, false) {
            if !goose_wire_derive_conversion::reader(out, graph, meta, side, id as u32) { return false; }
        } else if goose_wire_derive_capture::kind(meta, record) != 0 { goose_wire_derive_capture::reader(out, graph, meta, id as u32); }
        else if goose_wire_derive_builtin::is_builtin(meta, record) { goose_wire_derive_builtin::reader(out, graph, meta, id as u32); }
        else if kind == "enum" && goose_wire_derive_enums::selected(side, node.policy) {
            if !goose_wire_derive_enums::reader(out, graph, plan, meta, side, id as u32) { return false; }
        } else if kind == "boolean" { out.append("    let value, ok = goose_wire_decode::boolean(cursor, ws);\n    if !ok { Failure(); }\n    return value;\n"); }
        else if kind == "integer" {
            let bits, bits_ok = goose_wire_derive_input::integer(meta, record, "bits");
            let signed = goose_wire_derive_input::truth(meta, record, "signed");
            if bits_ok {
                out.append(if signed { "    let value, ok = goose_wire_decode::signed(cursor, ws, " } else { "    let value, ok = goose_wire_decode::unsigned(cursor, ws, " });
                format(out, bits, ");\n    if !ok { Failure(); }\n    return value as "); type_name(out, graph, meta, id as u32); out.append(";\n");
            }
        } else if kind == "float" {
            out.append("    let value, ok = goose_wire_decode::float"); out.append(if goose_wire_derive_input::string(meta, record, "storage") == "f32" { "32" } else { "64" }); out.append("(cursor, ws);\n    if !ok { Failure(); }\n    return value;\n");
        } else if kind == "array" {
            let child, child_ok = goose_wire_derive_input::integer(meta, record, "element");
            if child_ok {
                out.append("    let token, ok = goose_wire_decode::peek(cursor, ws);\n    if !ok { Failure(); }\n    if token.kind != goose_wire_model::SEQUENCE && token.kind != goose_wire_model::TUPLE { goose_wire_decode::mismatch(ws, goose_wire_model::SEQUENCE, token.kind); Failure(); }\n");
                let array_kind = goose_wire_derive_input::string(meta, record, "array_kind");
                let extent, extent_ok = goose_wire_derive_input::integer(meta, record, "extent");
                if extent_ok && (array_kind == "fixed" || array_kind == "limited") {
                    format(out, "    if token.c ", if array_kind == "fixed" { "!=" } else { ">" }, " ", extent, " { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"array extent mismatch\"); Failure(); }\n");
                }
                length_check(out, meta, record, "token.c");
                out.append("    if !goose_wire_decode::consume(cursor, ws) { Failure(); }\n");
                if array_kind == "fixed" && extent_ok {
                    out.append("    var position = cursor.value.index + 1;\n    return [\n");
                    for i in extent { format(out, "        array_element_", child, "(cursor, ws, position, ", i, ", borrowing, Failure)", if i + 1 < extent { "," } else { "" }, "\n"); }
                    out.append("    ];\n");
                } else {
                    out.append("    var result: ("); type_name(out, graph, meta, child as u32); out.append(")[>..] = [];\n    var position = cursor.value.index + 1;\n    while position < token.next {\n");
                    format(out, "        result.push(array_element_", child, "(cursor, ws, position, result.len as u64, borrowing, Failure));\n    }\n    return result;\n");
                }
            }
        } else if kind == "struct" {
            if goose_wire_derive_struct_tag::selected(meta, side, node) {
                if !goose_wire_derive_struct_tag::reader(out, graph, plan, meta, side, id as u32) { return false; }
            } else { read_shape(out, graph, plan, meta, side, shape_for(plan, id as u32)); }
        }
        out.append("}\n\n");
        format(out, "fn array_element_", id, "<Failure>(parent: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, position: u32&, ordinal: u64, borrowing: goose_wire_borrowed::Context) -> ");
        type_name(out, graph, meta, id as u32);
        format(out, " {\n    let path_mark = ws.path.len;\n    if !model_path(ws, goose_wire_error::SegmentKind.Index, ordinal, \"\") { Failure(); }\n    defer model_path_pop(ws, path_mark);\n    let index = position;\n    let next, advanced = goose_wire_decode::sequence_next(parent, index, ordinal, ws);\n    if !advanced { Failure(); }\n    position = next;\n    return read_at_", id, "(parent, ws, index, borrowing, Failure);\n}\n\n");
        if goose_wire_derive_builtin::is_builtin(meta, record) { goose_wire_derive_builtin::extra_helpers(out, graph, meta, id as u32); }
        if kind == "enum" {
            for item, index in plan.shapes {
                if item.type_id != id as u32 || !goose_wire_derive_enums::enabled(side, item.policy, false) ||
                   goose_wire_derive_policy::hook(side, item.policy, "deserialize_with").len != 0 ||
                   goose_wire_derive_input::string(meta, item.record, "payload") == "unit" { continue; }
                goose_wire_derive_source_map::marker(out, item.record);
                format(out, "fn read_variant_", id, "_", item.variant, "<Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, borrowing: goose_wire_borrowed::Context) -> "); type_name(out, graph, meta, id as u32); out.append(" {\n");
                read_path(out, "Variant", item.variant as u64, goose_wire_derive_input::string(meta, item.record, "name"));
                read_shape(out, graph, plan, meta, side, index as u32); out.append("}\n\n");
            }
        }
    }
    return true;
}
fn span_reader(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) {
    let record = graph.nodes[id].record;
    format(out, "fn read_span_", id, "<Failure>(parent: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, index: u32, kind: u8, borrowing: goose_wire_borrowed::Context) -> ");
    type_name(out, graph, meta, id);
    out.append(" {\n    let cursor = field_cursor(parent, ws, index, Failure);\n    let token, valid = goose_wire_decode::peek(cursor, ws);\n    if !valid { Failure(); }\n");
    if goose_wire_derive_input::string(meta, record, "kind") == "array" && graph.nodes[id].decode_needed {
        format(out, "    if kind == goose_wire_model::BYTES && token.kind == goose_wire_model::SEQUENCE && goose_wire_model::json_family(cursor.value.owner.format) { return read_", id, "(cursor, ws, borrowing, Failure); }\n");
    } else if goose_wire_derive_input::string(meta, record, "kind") == "slice" {
        out.append("    let native, ok = goose_wire_borrowed::decode_span(cursor, ws, kind, borrowing);\n    if !ok { Failure(); }\n    let bytes = native.bytes;\n");
        length_check(out, meta, record, "bytes.len as u64");
        out.append("    return bytes;\n}\n\n");
        return;
    }
    out.append("    var available = false;\n    var length: u64 = 0;\n    {\n        let bytes, ok = goose_wire_decode::span(cursor, ws, kind);\n        available = ok;\n        length = bytes.len as u64;\n    }\n    if !available { Failure(); }\n");
    let extent, extent_ok = goose_wire_derive_input::integer(meta, record, "extent");
    let array_kind = goose_wire_derive_input::string(meta, record, "array_kind");
    if extent_ok && (array_kind == "fixed" || array_kind == "limited") { format(out, "    if length ", if array_kind == "fixed" { "!=" } else { ">" }, " ", extent, " { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"span extent mismatch\"); Failure(); }\n"); }
    length_check(out, meta, record, "length");
    if array_kind == "fixed" && extent_ok {
        format(out, "    if !goose_wire_workspace::reserve_result(ws, ", extent, ", 0) || !goose_wire_workspace::work(ws, length, 0) { Failure(); }\n    var result: ");
        type_name(out, graph, meta, id); out.append(" = default<"); type_name(out, graph, meta, id);
        out.append(">();\n    for byte, i in name_at(cursor.value.owner, cursor.value.index) { result[i] = byte; }\n    return result;\n}\n\n");
    } else {
        out.append("    if !goose_wire_workspace::reserve_result(ws, ");
        if array_kind == "limited" && extent_ok { format(out, extent + 4); }
        else if array_kind == "limited" { out.append("length + 8"); }
        else {
            let storage = goose_wire_derive_input::string(meta, record, "length_storage");
            if storage == "varint" {
                out.append("length + native_length_size(length)");
            } else {
                format(out, "length + ", if storage == "u8" { 1 } else if storage == "u16" { 2 } else if storage == "u64" { 8 } else { 4 });
            }
        }
        out.append(", 0) { Failure(); }\n    return owned_bytes(name_at(cursor.value.owner, cursor.value.index), ws, Failure);\n}\n\n");
    }
}
fn field_readers(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
                 meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) {
    for item in plan.shapes {
        if !graph.nodes[item.type_id].decode_needed || !goose_wire_derive_enums::enabled(side, item.policy, false) ||
           goose_wire_derive_policy::hook(side, item.policy, "deserialize_with").len != 0 ||
           goose_wire_derive_conversion::replaces(side, graph.nodes[item.type_id].policy, false) { continue; }
        for i in item.field_count {
            let field = plan.fields[item.field_start + i];
            if field.capture && field.deserialize { continue; }
            if !field.deserialize || has_default(meta, side, field) {
                goose_wire_derive_source_map::marker(out, field.record);
                format(out, "fn default_field_", field.record, "<Failure>(ws: goose_wire_workspace::DecodeWorkspace&");
                if field.container_default { out.append(", defaults: "); type_name(out, graph, meta, item.type_id); out.push('&'); }
                out.append(") -> "); type_name(out, graph, meta, field.type_id); out.append(" {\n");
                read_path(out, "Field", field.index as u64, goose_wire_derive_input::string(meta, field.record, "name"));
                if field.container_default {
                    out.append("    if !goose_wire_workspace::reserve_result(ws, storage_size(defaults."); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.append(") as u64, 0) { Failure(); }\n");
                } else if !field.auto_missing { out.append("    if !goose_wire_workspace::test_failure(ws, goose_wire_model::TestFailurePoint.Conversion, 0) { Failure(); }\n"); }
                let nonzero = goose_wire_derive_builtin::semantic_kind(meta, graph.nodes[field.type_id].record) == goose_wire_derive_builtin::NONZERO;
                out.append(if nonzero { "    let value = " } else { "    return " });
                default_value(out, graph, meta, side, field);
                if nonzero {
                    out.append(";\n    if !goose_wire_model::is_nonzero(value.value) { goose_wire_workspace::fail(ws, goose_wire_error::Category.Range, 0, \"NonZero requires a nonzero integer\"); Failure(); }\n    return value");
                }
                out.append(";\n}\n\n");
            }
            if !field.deserialize { continue; }
            goose_wire_derive_source_map::marker(out, field.record);
            format(out, "fn read_field_", field.record, "<Failure>(parent: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, index: u32, borrowing: goose_wire_borrowed::Context) -> ");
            type_name(out, graph, meta, field.type_id);
            out.append(" {\n");
            read_path(out, "Field", field.index as u64, goose_wire_derive_input::string(meta, field.record, "name"));
            let wire = goose_wire_derive_input::string(side, field.policy, "wire");
            let adapter = goose_wire_derive_policy::hook(side, field.policy, "deserialize_with");
            if goose_wire_derive_composition::selected(side, field.policy) {
                format(out, "    let cursor = field_cursor(parent, ws, index, Failure);\n    return composition_read_", field.record, "(cursor, ws, borrowing, Failure);\n");
            } else if adapter.len != 0 {
                out.append("    let cursor = field_cursor(parent, ws, index, Failure);\n");
                goose_wire_derive_borrowed::read_begin(out);
                out.append("    fn failed() {\n        goose_wire_decode::decorate_error(cursor.value, ws);\n");
                goose_wire_derive_borrowed::read_failure(out);
                out.append("        Failure();\n    }\n    if !goose_wire_workspace::test_failure(ws, goose_wire_model::TestFailurePoint.Conversion, 0) { failed(); }\n    let result = ");
                out.append(adapter); out.append("(cursor, ws");
                if (graph.nodes[field.type_id].ownership & 6) != 0 { out.append(", borrowing"); }
                out.append(");\n    if ws.error.category != goose_wire_error::Category.None { failed(); }\n    if !goose_wire_decode::check(cursor, ws) { failed(); }\n    fn accepted() -> ");
                type_name(out, graph, meta, field.type_id);
                out.append(" {\n    match result {\n        Some payload => {\n            if ws.cursors[cursor.slot].phase != 3 { goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"custom decoder did not consume its value\"); failed(); }\n");
                if goose_wire_derive_input::string(meta, graph.nodes[field.type_id].record, "placement") == "fixed" {
                    out.append("            return payload.value;\n");
                } else {
                    out.append("            let copy_bytes = storage_size(payload.value) as u64;\n            if !goose_wire_workspace::reserve_result(ws, copy_bytes, 0) { failed(); }\n            return copy(payload.value);\n");
                }
                out.append("        },\n        None => { goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, \"custom decoder rejected the value\"); failed(); },\n    }\n    }\n    let value = accepted();\n");
                goose_wire_derive_borrowed::read_finish(out, (graph.nodes[field.type_id].ownership & 6) != 0);
            } else if wire.len != 0 {
                format(out, "    return read_span_", field.type_id, "(parent, ws, index, ", if wire == "text" { "goose_wire_model::TEXT" } else { "goose_wire_model::BYTES" }, ", borrowing, Failure);\n");
            } else { format(out, "    return read_at_", field.type_id, "(parent, ws, index, borrowing, Failure);\n"); }
            out.append("}\n\n");
        }
    }
}
fn length_check(out: u8[>..]&, meta: goose_wire_tape::DocumentOwner&, record: u32, expression: const u8[:]) {
    if goose_wire_derive_input::string(meta, record, "array_kind") != "sized" { return; }
    let storage = goose_wire_derive_input::string(meta, record, "length_storage");
    let maximum: u64 = if storage == "u8" { 255 } else if storage == "u16" { 65535 } else if storage == "u32" { 4294967295 } else { 0x7FFFFFFFFFFFFFFF };
    out.append("    if "); out.append(expression); format(out, " > ", maximum, " { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"array count exceeds native length storage\"); Failure(); }\n");
}
