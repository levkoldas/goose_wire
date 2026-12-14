namespace goose_wire_derive_flatten;
import std;
import .input;
import .graph;
import .policy;
import .emit;
import .builtin;
import .enums;
import .source_map;
import .capture;
import .flatten_enum;
import .struct_tag;
import .diagnostics;
import goose_wire.model;
import goose_wire.tape;

struct Mode { count: bool = false, plain: bool = false, tracked: bool = false, read: bool = false }
struct Visit { shape: u32, next: u32 = 0 }
fn has_fields(plan: goose_wire_derive_policy::Plan&, index: u32) -> bool {
    let shape = plan.shapes[index];
    for i in shape.field_count { if plan.fields[shape.field_start + i].flatten { return true; } }
    return false;
}
fn map(meta: goose_wire_tape::DocumentOwner&, record: u32) -> bool { goose_wire_derive_input::string(meta, record, "origin") == "goose_wire_value::OrderedMap" }
fn child_shape(plan: goose_wire_derive_policy::Plan&, field: goose_wire_derive_policy::Field) -> u32 { goose_wire_derive_emit::shape_for(plan, field.type_id) }
fn validate(graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) -> bool {
    for root, root_index in plan.shapes {
        if !has_fields(plan, root_index as u32) { continue; }
        if root.transparent || root.deny_unknown { return goose_wire_derive_graph::fail(graph, "flatten cannot be combined with transparent or deny_unknown_fields"); }
        var stack: Visit[>..<] = [];
        stack.push(Visit { root_index as u32 });
        var outputs: u32[>..] = [];
        var inputs: u32[>..] = [];
        var captures: u32 = 0;
        var first_capture = goose_wire_derive_diagnostics::Site {};
        while stack.len != 0 {
            if !goose_wire_derive_graph::charge(graph) { return false; }
            let visit = stack[stack.len - 1];
            let shape = plan.shapes[visit.shape];
            if visit.next >= shape.field_count { stack.resize(stack.len - 1, Visit { 0 }); continue; }
            stack[stack.len - 1].next++;
            let field_index = shape.field_start + visit.next;
            let field = plan.fields[field_index];
            if field.capture {
                var site = goose_wire_derive_policy::field_site(field, false);
                site.policy_token = goose_wire_derive_input::member(side, field.policy, "capture");
                captures++;
                if captures > 1 {
                    return goose_wire_derive_diagnostics::fail_two(graph, meta, side, "a flattened named scope can have only one explicit capture consumer", first_capture, site);
                }
                first_capture = site;
                continue;
            }
            if field.flatten {
                if goose_wire_derive_capture::kind(meta, graph.nodes[field.type_id].record) != 0 {
                    return goose_wire_derive_graph::fail(graph, "retained member bags require explicit capture:true; they are not flattened shared-view maps");
                }
                if goose_wire_derive_emit::has_default(meta, side, field) && field.deserialize { return goose_wire_derive_graph::fail(graph, "active flattened fields resolve defaults in their nested fields; move the default policy to those fields or skip deserialization explicitly"); }
                if goose_wire_derive_input::string(side, field.policy, "wire").len != 0 ||
                   goose_wire_derive_input::member(side, field.policy, "rename") != goose_wire_derive_input::ABSENT ||
                   goose_wire_derive_input::member(side, field.policy, "alias") != goose_wire_derive_input::ABSENT ||
                   goose_wire_derive_policy::hook(side, field.policy, "serialize_with").len != 0 ||
                   goose_wire_derive_policy::hook(side, field.policy, "deserialize_with").len != 0 {
                    return goose_wire_derive_graph::fail(graph, "flatten requires the structural named-map codec, not field renaming or a replacement value codec");
                }
                if map(meta, graph.nodes[field.type_id].record) { continue; }
                if goose_wire_derive_flatten_enum::selected(graph, meta, field.type_id) {
                    if !goose_wire_derive_flatten_enum::validate(graph, plan, meta, side, field.type_id) { return false; }
                    continue;
                }
                let target = child_shape(plan, field);
                if target == goose_wire_derive_input::ABSENT || plan.shapes[target].transparent || plan.shapes[target].deny_unknown {
                    return goose_wire_derive_graph::fail(graph, "flatten requires a named struct or OrderedMap; deny_unknown_fields and transparent child mappings are incompatible");
                }
                for ancestor in stack { if ancestor.shape == target { return goose_wire_derive_graph::fail(graph, "recursive flatten expansion has no finite named-field mapping"); } }
                stack.push(Visit { target });
                continue;
            }
            if field.serialize {
                let name = goose_wire_derive_policy::span(plan, field.output_start, field.output_size);
                for previous in outputs {
                    if !goose_wire_derive_graph::charge(graph, name.len as u64 + 1) { return false; }
                    let other = plan.fields[previous];
                    if goose_wire_derive_policy::span(plan, other.output_start, other.output_size) == name {
                        return goose_wire_derive_diagnostics::fail_two(graph, meta, side, "flattened output names collide after naming policies",
                            goose_wire_derive_policy::field_site(other, true), goose_wire_derive_policy::field_site(field, true));
                    }
                }
                outputs.push(field_index);
            }
            if field.deserialize {
                for i in shape.name_count {
                    let accepted_index = shape.name_start + i;
                    let accepted = plan.accepted[accepted_index];
                    if accepted.field != field.index { continue; }
                    let name = goose_wire_derive_policy::span(plan, accepted.start, accepted.size);
                    for previous in inputs {
                        if !goose_wire_derive_graph::charge(graph, name.len as u64 + 1) { return false; }
                        let other = plan.accepted[previous];
                        if goose_wire_derive_policy::span(plan, other.start, other.size) == name {
                            return goose_wire_derive_diagnostics::fail_two(graph, meta, side, "flattened accepted names or aliases are ambiguous", other.site, accepted.site);
                        }
                    }
                    inputs.push(accepted_index);
                }
            }
        }
    }
    return true;
}
fn has_map(plan: goose_wire_derive_policy::Plan&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, root: u32) -> bool {
    var pending: u32[>..] = [];
    pending.push(root);
    var at: i64 = 0;
    while at < pending.len {
        let shape = plan.shapes[pending[at]]; at++;
        for i in shape.field_count {
            let field = plan.fields[shape.field_start + i];
            if field.capture && field.serialize { return true; }
            if !field.flatten || !field.serialize { continue; }
            if map(meta, graph.nodes[field.type_id].record) { return true; }
            if goose_wire_derive_flatten_enum::selected(graph, meta, field.type_id) { return true; }
            pending.push(child_shape(plan, field));
        }
    }
    return false;
}
fn write_shape(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
               meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, index: u32,
               tag_name: const u8[:] = "\xFF", payload_only: bool = false) {
    let shape = plan.shapes[index];
    let tracked = has_map(plan, graph, meta, index);
    out.append("    var flags: bool[>..] = [];\n    defer ws.accounting.scratch_bytes -= flags.len as u64;\n");
    format(out, "    let child_count, counted = flat_count_", index, "(value, ws, flags);\n    if !counted { return false; }\n");
    if tag_name == "\xFF" { out.append("    let count = child_count;\n"); }
    else { out.append("    if child_count >= ws.limits.members { return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, \"flattened field count exceeded\"); }\n    let count = child_count + 1;\n"); }
    goose_wire_derive_capture::begin_mapping(out, graph, plan, meta, side, index, payload_only);
    out.append("    var flag_index: i64 = 0;\n");
    if tracked { out.append("    var names: goose_wire_capture::OutputName[>..] = [];\n    defer ws.accounting.scratch_bytes -= names.len as u64 * goose_wire_capture::output_name_size();\n"); }
    if tag_name != "\xFF" {
        if tracked { out.append("    if !flat_name(names, "); goose_wire_derive_input::literal(out, tag_name); out.append(", ws) { return false; }\n"); }
        out.append("    if !goose_wire_encode::text(doc, ws, "); goose_wire_derive_input::literal(out, tag_name); out.append(") { return false; }\n    if !goose_wire_encode::text(doc, ws, ");
        var tag: u8[>..] = [];
        goose_wire_derive_emit::wire_name(tag, graph, plan, meta, side, shape.type_id, shape.variant);
        goose_wire_derive_input::literal(out, tag); out.append(") { return false; }\n");
    }
    format(out, "    if !flat_emit_", index, if tracked { "_tracked" } else { "" }, "(doc, ws, value, flags, flag_index");
    if tracked { out.append(", names"); }
    out.append(") { return false; }\n");
    goose_wire_derive_capture::end_mapping(out, shape, payload_only);
}
fn read_shape(out: u8[>..]&, index: u32, matcher: const u8[:] = "") {
    out.append("    let rows = flat_bag(cursor, ws, Failure);\n    defer ws.accounting.scratch_bytes -= rows.len as u64 * storage_size(FlatEntry { 0, 0, 0, 0 });\n    var claims, admitted = goose_wire_presence::open(ws, rows.len as u32);\n    if !admitted { Failure(); }\n    var bag = FlatBag { rows, claims };\n    defer goose_wire_presence::release(bag.claims, ws);\n");
    if matcher.len != 0 { out.append("    flat_reserved(cursor, ws, bag, "); out.append(matcher); out.append(", Failure);\n"); }
    format(out, "    fn capture_match(key: const u8[:], match_ws: goose_wire_workspace::DecodeWorkspace&) -> u32 { return capture_known_", index, "(cursor, match_ws, bag, key, Failure); }\n    return flat_read_", index, "(cursor, ws, bag, borrowing, capture_match, Failure);\n");
}
fn field_read(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
              meta: goose_wire_tape::DocumentOwner&, field: goose_wire_derive_policy::Field) {
    format(out, "flat_field_", field.record, "(cursor, ws, bag, borrowing, CaptureMatch, Failure)");
}
fn field_helper(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
                 meta: goose_wire_tape::DocumentOwner&, field: goose_wire_derive_policy::Field) {
    goose_wire_derive_source_map::marker(out, field.record);
    format(out, "fn flat_field_", field.record, "<CaptureMatch, Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, bag: FlatBag&, borrowing: goose_wire_borrowed::Context) -> ");
    goose_wire_derive_emit::type_name(out, graph, meta, field.type_id); out.append(" {\n");
    goose_wire_derive_emit::read_path(out, "Field", field.index as u64, goose_wire_derive_input::string(meta, field.record, "name"));
    out.append("    return ");
    if map(meta, graph.nodes[field.type_id].record) {
        goose_wire_derive_emit::constructor_name(out, graph, meta, field.type_id);
        format(out, " { entries: flat_map_", field.type_id, "(cursor, ws, bag, borrowing, Failure) }");
    } else if goose_wire_derive_flatten_enum::selected(graph, meta, field.type_id) {
        format(out, "flat_enum_read_", field.type_id, "(cursor, ws, bag, borrowing, CaptureMatch, Failure)");
    } else { format(out, "flat_read_", child_shape(plan, field), "(cursor, ws, bag, borrowing, CaptureMatch, Failure)"); }
    out.append(";\n}\n\n");
}
fn helpers(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
           meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) -> bool {
    var modes: Mode[>..] = [];
    modes.resize(plan.shapes.len, Mode {});
    var pending: u32[>..] = [];
    for shape, index in plan.shapes {
        if !has_fields(plan, index as u32) { continue; }
        let node = graph.nodes[shape.type_id];
        if node.encode_needed && goose_wire_derive_enums::enabled(side, shape.policy, true) {
            modes[index].count = true;
            if has_map(plan, graph, meta, index as u32) { modes[index].tracked = true; } else { modes[index].plain = true; }
        }
        if node.decode_needed && goose_wire_derive_enums::enabled(side, shape.policy, false) { modes[index].read = true; }
        if modes[index].count || modes[index].read { pending.push(index as u32); }
    }
    if pending.len == 0 { return true; }
    var at: i64 = 0;
    while at < pending.len {
        let id = pending[at]; at++;
        let shape = plan.shapes[id];
        for i in shape.field_count {
            if !goose_wire_derive_graph::charge(graph) { return false; }
            let field = plan.fields[shape.field_start + i];
            if !field.flatten || map(meta, graph.nodes[field.type_id].record) { continue; }
            if goose_wire_derive_flatten_enum::selected(graph, meta, field.type_id) {
                for variant, variant_index in plan.shapes {
                    if variant.type_id != field.type_id || variant.field_count == 0 { continue; }
                    let before = modes[variant_index];
                    if field.serialize && modes[id].count && goose_wire_derive_enums::enabled(side, variant.policy, true) { modes[variant_index].count = true; modes[variant_index].tracked = true; }
                    if field.deserialize && modes[id].read && goose_wire_derive_enums::enabled(side, variant.policy, false) { modes[variant_index].read = true; }
                    if before.count != modes[variant_index].count || before.tracked != modes[variant_index].tracked || before.read != modes[variant_index].read { pending.push(variant_index as u32); }
                }
                continue;
            }
            let child = child_shape(plan, field);
            let before = modes[child];
            if field.serialize && modes[id].count { modes[child].count = true; modes[child].plain = before.plain || modes[id].plain; modes[child].tracked = before.tracked || modes[id].tracked; }
            if field.deserialize && modes[id].read { modes[child].read = true; }
            if before.count != modes[child].count || before.plain != modes[child].plain || before.tracked != modes[child].tracked || before.read != modes[child].read { pending.push(child); }
        }
    }
    goose_wire_derive_source_map::clear(out);
    runtime(out);
    var maps: u32[>..] = [];
    for shape, index in plan.shapes {
        let mode = modes[index];
        goose_wire_derive_source_map::marker(out, shape.record);
        if mode.count { count_helper(out, graph, plan, meta, side, index as u32); }
        if mode.plain { emit_helper(out, graph, plan, meta, side, index as u32, false); }
        if mode.tracked { emit_helper(out, graph, plan, meta, side, index as u32, true); }
        if mode.read {
            capture_matcher(out, graph, plan, meta, side, index as u32);
            read_helper(out, graph, plan, meta, side, index as u32);
            for i in shape.field_count {
                let field = plan.fields[shape.field_start + i];
                if !field.flatten || !field.deserialize { continue; }
                field_helper(out, graph, plan, meta, field);
                if !map(meta, graph.nodes[field.type_id].record) { continue; }
                var seen = false; for previous in maps { if previous == field.type_id { seen = true; } }
                if !seen { maps.push(field.type_id); map_helper(out, graph, meta, field.type_id); }
            }
        }
    }
    goose_wire_derive_flatten_enum::helpers(out, graph, plan, meta, side, modes);
    return true;
}
fn parameter_type(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, index: u32) {
    let shape = plan.shapes[index];
    let spelling = goose_wire_derive_input::string(meta, graph.nodes[shape.type_id].record, "spelling");
    if shape.variant < 0 { out.append(spelling); out.push('&'); }
    else {
        goose_wire_derive_emit::constructor_name(out, graph, meta, shape.type_id);
        out.push('.'); out.append(goose_wire_derive_input::string(meta, shape.record, "name"));
        if goose_wire_derive_input::string(meta, graph.nodes[shape.type_id].record, "storage") == "variable" { out.push('&'); }
    }
}
fn count_helper(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, index: u32) {
    let shape = plan.shapes[index];
    format(out, "fn flat_count_", index, "(value: "); parameter_type(out, graph, plan, meta, index);
    out.append(", ws: goose_wire_workspace::DecodeWorkspace&, flags: bool[>..]&) -> u64, bool {\n    var count: u64 = 0;\n");
    for i in shape.field_count {
        let field = plan.fields[shape.field_start + i]; if !field.serialize { continue; }
        out.append("    {\n");
        let predicate = goose_wire_derive_input::string(side, field.policy, "skip_serializing_if");
        if predicate.len != 0 || field.presence {
            if predicate.len != 0 { format(out, "    let omit, ready = omit_", field.record, "(value."); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.append(", ws);\n    if !ready { return 0, false; }\n"); }
            out.append("    let include = ");
            if field.presence {
                format(out, "presence_present_", field.type_id, "(value."); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.push(')');
                if predicate.len != 0 { out.append(" && "); }
            }
            if predicate.len != 0 { out.append("!omit"); }
            out.append(";\n    if !goose_wire_workspace::reserve(ws, 1, 0) { return 0, false; }\n    flags.push(include);\n    if include {\n");
        }
        if field.flatten {
            out.append("    let mark = ws.path.len;\n    if !model_path(ws, goose_wire_error::SegmentKind.Field, ");
            format(out, field.index, ", "); goose_wire_derive_input::literal(out, goose_wire_derive_input::string(meta, field.record, "name"));
            out.append(") { return 0, false; }\n    defer model_path_pop(ws, mark);\n");
        }
        if field.capture { out.append("    let add = value."); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.append(".entries.len as u64;\n"); }
        else if !field.flatten { out.append("    let add: u64 = 1;\n"); }
        else if map(meta, graph.nodes[field.type_id].record) { out.append("    let add = value."); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.append(".entries.len as u64;\n"); }
        else if goose_wire_derive_flatten_enum::selected(graph, meta, field.type_id) {
            format(out, "    let add, ok = flat_enum_count_", field.type_id, "(value."); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.append(", ws, flags);\n    if !ok { return 0, false; }\n");
        }
        else {
            let tagged = goose_wire_derive_struct_tag::selected(meta, side, graph.nodes[field.type_id]);
            format(out, "    let ", if tagged { "child_fields" } else { "add" }, ", ok = flat_count_", child_shape(plan, field), "(value."); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.append(", ws, flags);\n    if !ok { return 0, false; }\n");
            if tagged { out.append("    if child_fields >= ws.limits.members { goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, \"flattened tagged child member count exceeded\"); return 0, false; }\n    let add = child_fields + 1;\n"); }
        }
        out.append("    if !goose_wire_model::within(count, add, ws.limits.members) { goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, \"flattened field count exceeded\"); return 0, false; }\n    count += add;\n");
        if predicate.len != 0 || field.presence { out.append("    }\n"); }
        out.append("    }\n");
    }
    out.append("    return count, true;\n}\n\n");
}
fn emit_helper(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, index: u32, tracked: bool) {
    let shape = plan.shapes[index];
    format(out, "fn flat_emit_", index, if tracked { "_tracked" } else { "" }, "<E>(doc: E&, ws: goose_wire_workspace::DecodeWorkspace&, value: "); parameter_type(out, graph, plan, meta, index);
    out.append(", flags: const bool[:], flag_index: i64&"); if tracked { out.append(", names: goose_wire_capture::OutputName[>..]&"); } out.append(") -> bool {\n");
    for i in shape.field_count {
        let field = plan.fields[shape.field_start + i]; if !field.serialize { continue; }
        out.append("    {\n");
        let predicate = goose_wire_derive_input::string(side, field.policy, "skip_serializing_if");
        if predicate.len != 0 || field.presence { out.append("    let include = flags[flag_index]; flag_index++;\n    if include {\n"); }
        if field.capture {
            goose_wire_derive_emit::field_path(out, meta, field);
            out.append("    if !goose_wire_capture::emit_members(doc, ws, value."); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.append(", names) { return false; }\n");
            goose_wire_derive_emit::path_end(out);
        } else if !field.flatten {
            goose_wire_derive_emit::field_path(out, meta, field);
            if tracked { out.append("    if !flat_name(names, "); goose_wire_derive_input::literal(out, goose_wire_derive_policy::span(plan, field.output_start, field.output_size)); out.append(", ws) { return false; }\n"); }
            out.append("    if !goose_wire_encode::text(doc, ws, "); goose_wire_derive_input::literal(out, goose_wire_derive_policy::span(plan, field.output_start, field.output_size)); out.append(") { return false; }\n");
            goose_wire_derive_emit::field_write(out, graph, meta, side, field, "value", true);
            goose_wire_derive_emit::path_end(out);
        } else if map(meta, graph.nodes[field.type_id].record) {
            goose_wire_derive_emit::field_path(out, meta, field);
            let types = goose_wire_derive_builtin::map_types(graph, meta, field.type_id);
            out.append("    for &entry, index in value."); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.append(".entries {\n    let mark = ws.path.len;\n    if !model_path(ws, goose_wire_error::SegmentKind.Key, index as u64, ");
            out.append(if goose_wire_derive_builtin::semantic_kind(meta, graph.nodes[types.key].record) == goose_wire_model::TEXT { "entry.key.bytes" } else { "\"\"" });
            out.append(") { return false; }\n    defer model_path_pop(ws, mark);\n");
            if tracked && goose_wire_derive_builtin::semantic_kind(meta, graph.nodes[types.key].record) == goose_wire_model::TEXT { out.append("        if !flat_name(names, entry.key.bytes, ws) { return false; }\n"); }
            format(out, "        if !write_", types.key, "(doc, ws, entry.key) || !write_", types.value, "(doc, ws, entry.value) { return false; }\n    }\n");
            goose_wire_derive_emit::path_end(out);
        } else if goose_wire_derive_flatten_enum::selected(graph, meta, field.type_id) {
            goose_wire_derive_emit::field_path(out, meta, field);
            format(out, "    if !flat_enum_emit_", field.type_id, "(doc, ws, value."); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.append(", flags, flag_index, names) { return false; }\n");
            goose_wire_derive_emit::path_end(out);
        } else {
            goose_wire_derive_emit::field_path(out, meta, field);
            if goose_wire_derive_struct_tag::selected(meta, side, graph.nodes[field.type_id]) { goose_wire_derive_struct_tag::flat_write(out, graph, plan, meta, side, field.type_id, tracked); }
            format(out, "    if !flat_emit_", child_shape(plan, field), if tracked { "_tracked" } else { "" }, "(doc, ws, value."); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.append(", flags, flag_index"); if tracked { out.append(", names"); } out.append(") { return false; }\n");
            goose_wire_derive_emit::path_end(out);
        }
        if predicate.len != 0 || field.presence { out.append("    }\n"); }
        out.append("    }\n");
    }
    out.append("    return true;\n}\n\n");
}
fn read_helper(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, index: u32) {
    let shape = plan.shapes[index];
    format(out, "fn flat_read_", index, "<CaptureMatch, Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, bag: FlatBag&, borrowing: goose_wire_borrowed::Context) -> "); goose_wire_derive_emit::type_name(out, graph, meta, shape.type_id); out.append(" {\n");
    tagged_preflight(out, graph, plan, meta, side, index);
    format(out, "    let slots = flat_prepare(cursor, ws, bag, ", shape.field_count, ", field_", index, ", Failure);\n    defer ws.accounting.scratch_bytes -= ", shape.field_count * 4, ";\n");
    for i in shape.field_count {
        let field = plan.fields[shape.field_start + i];
        if field.flatten || field.capture || !field.deserialize || goose_wire_derive_emit::has_default(meta, side, field) { continue; }
        format(out, "    if slots[", field.index, "] == 0xFFFFFFFF {\n"); goose_wire_derive_emit::read_path(out, "Field", field.index as u64, goose_wire_derive_input::string(meta, field.record, "name"));
        out.append("    goose_wire_workspace::fail(ws, goose_wire_error::Category.MissingField, 0, "); goose_wire_derive_input::literal(out, goose_wire_derive_policy::span(plan, field.input_start, field.input_size)); out.append("); Failure(); }\n");
    }
    goose_wire_derive_emit::container_default(out, graph, meta, side, shape);
    out.append("    return "); goose_wire_derive_emit::construct(out, graph, plan, meta, side, index, true, "CaptureMatch"); out.append(";\n}\n\n");
}
fn map_helper(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) {
    let types = goose_wire_derive_builtin::map_types(graph, meta, id);
    goose_wire_derive_source_map::marker(out, graph.nodes[id].record);
    format(out, "fn flat_map_", id, "<Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, bag: FlatBag&, borrowing: goose_wire_borrowed::Context) -> ("); goose_wire_derive_emit::type_name(out, graph, meta, types.entry); out.append(")[] {\n    var entries: ("); goose_wire_derive_emit::type_name(out, graph, meta, types.entry); out.append(")[>..] = [];\n    for row, ordinal in bag.rows {\n        if flat_claimed(bag, ws, ordinal as u32, Failure) { continue; }\n        let key_index = row.key;\n        let value_index = row.value;\n");
    goose_wire_derive_builtin::read_entry(out, graph, meta, types);
    out.append("    }\n    return entries;\n}\n\n");
}
fn runtime(out: u8[>..]&) {
    // Rows are frozen once by the root owner. Every consumer receives only this
    // scalar header by reference; trial headers borrow the same immutable rows.
    // Presence masks use workspace offsets, never pointers into growable indices.
    out.append("struct FlatEntry { key: u32, key_end: u32, value: u32, value_end: u32 }\nstruct FlatBag { rows: const FlatEntry[:], claims: goose_wire_presence::Mask }\n\n");
    out.append("fn flat_claimed<Failure>(bag: FlatBag&, ws: goose_wire_workspace::DecodeWorkspace&, ordinal: u32) -> bool {\n    let present, ok = goose_wire_presence::contains(bag.claims, ws, ordinal);\n    if !ok { Failure(); }\n    return present;\n}\n\n");
    out.append("fn flat_claim<Failure>(bag: FlatBag&, ws: goose_wire_workspace::DecodeWorkspace&, ordinal: u32, key: const u8[:]) {\n    if !goose_wire_presence::claim(bag.claims, ws, ordinal, key) { Failure(); }\n}\n\n");
    out.append("fn flat_trial<Failure>(parent: FlatBag&, ws: goose_wire_workspace::DecodeWorkspace&) -> FlatBag {\n    if !goose_wire_presence::check(parent.claims, ws, 0) { Failure(); }\n    var claims, admitted = goose_wire_presence::open(ws, parent.claims.count);\n    if !admitted { Failure(); }\n    var transferred = false;\n    defer { if !transferred { goose_wire_presence::release(claims, ws); } }\n    claims.inline_bits = parent.claims.inline_bits;\n    for i in claims.words {\n        if !goose_wire_workspace::work(ws, 1, 0) { Failure(); }\n        ws.indices[claims.base + i as i64] = ws.indices[parent.claims.base + i as i64];\n    }\n    transferred = true;\n    return FlatBag { parent.rows, claims };\n}\n\n");
    out.append("fn flat_name(names: goose_wire_capture::OutputName[>..]&, key: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {\n    return goose_wire_capture::admit_name(names, key, ws);\n}\n\n");
    out.append("fn flat_bag<Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> const FlatEntry[] {\n    let token, ok = goose_wire_decode::peek(cursor, ws); if !ok { Failure(); }\n    if token.kind != goose_wire_model::MAP && token.kind != goose_wire_model::STRUCT && token.kind != goose_wire_model::VARIANT_STRUCT { goose_wire_decode::mismatch(ws, goose_wire_model::MAP, token.kind); Failure(); }\n    let entry_bytes = storage_size(FlatEntry { 0, 0, 0, 0 });\n    if token.c > 0xFFFFFFFF || token.c > ws.limits.members || token.c > 0xFFFFFFFFFFFFFFFF / entry_bytes { goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, \"flatten member bag capacity exceeded\"); Failure(); }\n    let reserved_bytes = token.c * entry_bytes;\n    if !goose_wire_workspace::reserve(ws, reserved_bytes, 0) { Failure(); }\n    var transferred = false;\n    defer { if !transferred { ws.accounting.scratch_bytes -= reserved_bytes; } }\n    var result: FlatEntry[>..] = [];\n    var position = cursor.value.index + 1;\n    while position < token.next {\n        if !goose_wire_workspace::work(ws, 1, 0) { Failure(); }\n        let value = cursor.value.owner.tokens[position].next;\n        if result.len as u64 >= token.c || value <= position || value >= token.next { goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, \"flatten member key range is invalid\"); Failure(); }\n        let end = cursor.value.owner.tokens[value].next;\n        if end <= value || end > token.next { goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, \"flatten member value range is invalid\"); Failure(); }\n        result.push(FlatEntry { position, value, value, end });\n        position = end;\n    }\n    if result.len as u64 != token.c { goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, \"flatten member count mismatch\"); Failure(); }\n    if !goose_wire_decode::consume(cursor, ws) { Failure(); }\n    transferred = true;\n    return result;\n}\n\n");
    out.append("fn flat_prepare<Match, Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, bag: FlatBag&, count: u32) -> u32[>..] {\n    if !goose_wire_workspace::reserve(ws, count as u64 * 4, 0) { Failure(); }\n    var transferred = false;\n    defer { if !transferred { ws.accounting.scratch_bytes -= count as u64 * 4; } }\n    var slots: u32[>..] = []; slots.resize(count as i64, 0xFFFFFFFF);\n    for row, ordinal in bag.rows {\n        if flat_claimed(bag, ws, ordinal as u32, Failure) { continue; }\n        if cursor.value.owner.tokens[row.key].kind != goose_wire_model::TEXT { continue; }\n        let key = name_at(cursor.value.owner, checked_name(cursor.value.owner, row.key, ws, Failure));\n        let field = Match(key, ws);\n        if ws.error.category != goose_wire_error::Category.None { Failure(); }\n        if field == 0xFFFFFFFF { continue; }\n        if field == 0xFFFFFFFE { flat_claim(bag, ws, ordinal as u32, key, Failure); continue; }\n        if field >= count { goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, \"flatten field ID is out of bounds\"); Failure(); }\n        if slots[field] != 0xFFFFFFFF { goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, 0, key); Failure(); }\n        flat_claim(bag, ws, ordinal as u32, key, Failure);\n        slots[field] = row.value;\n    }\n    transferred = true;\n    return slots;\n}\n\n");
    out.append("fn flat_reserved<Match, Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, bag: FlatBag&) {\n    for row, ordinal in bag.rows {\n        if flat_claimed(bag, ws, ordinal as u32, Failure) { continue; }\n        if cursor.value.owner.tokens[row.key].kind != goose_wire_model::TEXT { continue; }\n        let key = name_at(cursor.value.owner, checked_name(cursor.value.owner, row.key, ws, Failure));\n        let field = Match(key, ws);\n        if ws.error.category != goose_wire_error::Category.None { Failure(); }\n        if field == 0xFFFFFFFE { flat_claim(bag, ws, ordinal as u32, key, Failure); }\n    }\n}\n\n");
}
fn capture_matcher(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, index: u32) {
    let shape = plan.shapes[index];
    format(out, "fn capture_known_", index, "<Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, bag: FlatBag&, key: const u8[:]) -> u32 {\n");
    if shape.variant < 0 && goose_wire_derive_struct_tag::selected(meta, side, graph.nodes[shape.type_id]) { goose_wire_derive_struct_tag::flat_known(out, graph, side, shape.type_id); }
    format(out, "    let direct = field_", index, "(key, ws);\n    if direct != 0xFFFFFFFF || ws.error.category != goose_wire_error::Category.None { return direct; }\n");
    for i in shape.field_count {
        let field = plan.fields[shape.field_start + i];
        if !field.flatten || !field.deserialize || map(meta, graph.nodes[field.type_id].record) { continue; }
        if goose_wire_derive_flatten_enum::selected(graph, meta, field.type_id) {
            format(out, "    if flat_enum_known_", field.type_id, "(cursor, ws, bag, key, Failure) != 0xFFFFFFFF || ws.error.category != goose_wire_error::Category.None { return 0xFFFFFFFE; }\n");
        } else {
            format(out, "    if capture_known_", child_shape(plan, field), "(cursor, ws, bag, key, Failure) != 0xFFFFFFFF || ws.error.category != goose_wire_error::Category.None { return 0xFFFFFFFE; }\n");
        }
    }
    out.append("    return 0xFFFFFFFF;\n}\n\n");
}
fn tagged_preflight(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, index: u32) {
    var pending: u32[>..] = [index];
    var at: i64 = 0;
    while at < pending.len {
        let shape = plan.shapes[pending[at]]; at++;
        for i in shape.field_count {
            let field = plan.fields[shape.field_start + i];
            if !field.flatten || !field.deserialize || map(meta, graph.nodes[field.type_id].record) || goose_wire_derive_flatten_enum::selected(graph, meta, field.type_id) { continue; }
            if goose_wire_derive_struct_tag::selected(meta, side, graph.nodes[field.type_id]) { goose_wire_derive_struct_tag::flat_read(out, graph, plan, meta, side, field.type_id); }
            pending.push(child_shape(plan, field));
        }
    }
}
