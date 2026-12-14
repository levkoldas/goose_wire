namespace goose_wire_derive_resume;
import std;
import .input;
import .graph;
import .policy;
import .emit;
import .builtin;
import .flatten;
import .conversion;
import .composition;
import .enums;
import .source_map;
import .capture;
import .struct_tag;
import .flatten_enum;
import .descriptors;
import goose_wire.descriptor;
import goose_wire.model;
import goose_wire.tape;

// Defunctionalized continuations: Reynolds, Definitional Interpreters (1972),
// https://doi.org/10.1145/800194.805852 . Design section 18 supplies the wire
// suspension contract. Continuations keep integer access paths; callable
// snapshots live in explicit caller-owned typed pools. Typed dispatch rewalks
// the path and unwinds completely before returning to the sink; no language
// activation survives WouldBlock.
fn parameter(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) {
    if !goose_wire_derive_input::truth(meta, graph.nodes[id].record, "const") { out.append("const "); }
    goose_wire_derive_emit::type_name(out, graph, meta, id);
    let kind = goose_wire_derive_input::string(meta, graph.nodes[id].record, "kind");
    if kind != "reference" && kind != "slice" { out.push('&'); }
}
fn pop(out: u8[>..]&) { out.append("    return resume_pop(state, ws);\n"); }
fn advance(out: u8[>..]&, pc: u32) { format(out, "    state.frames[depth].pc = ", pc, ";\n    return true;\n"); }
fn call(out: u8[>..]&, child: u32, expression: const u8[:]) {
    format(out, "resume_step_", child, "("); out.append(expression); out.append(", state, depth + 1, doc, ws)");
}
fn push(out: u8[>..]&, child: u32, pc: u32, flat: bool = false, payload: bool = false) {
    format(out, "    state.frames[depth].pc = ", pc, ";\n    return resume_push(state, ws, ", child, ", ", if flat { "true" } else { "false" }, ", ", if flat { "state.frames[depth].flag_cursor" } else { "-1" }, ", ", if flat { "state.frames[depth].name_scope" } else { "-1" }, ", ResumeKind.", if payload { "Payload" } else { "Value" }, ");\n");
}
fn runtime(out: u8[>..]&) {
    goose_wire_derive_source_map::clear(out);
    out.append("\nenum ResumeKind { Value, Payload, Composition, Members, Replay }\nstruct ResumeFrame {\n    kind: ResumeKind = ResumeKind.Value, location: u32 = 0, adapter: u32 = 0xFFFFFFFF, pc: u32 = 0, index: i64 = 0, capture_bytes: u64 = 0,\n    flag_mark: i64 = 0, flag_cursor: i64 = -1,\n    name_mark: i64 = 0, byte_mark: i64 = 0, name_scope: i64 = -1,\n    flat: bool = false, names_ready: bool = false\n}\n// Replay locations are token indices, adapters are subtree end bounds, and\n// flag_cursor is the annotation cursor. No variable value reference is stored.\nstruct ResumeName { start: i64, size: i64 }\n");
    out.append("fn resume_push<S>(state: S&, ws: goose_wire_workspace::DecodeWorkspace&, location: u32, flat: bool = false, flags: i64 = -1, names: i64 = -1, kind: ResumeKind = ResumeKind.Value, adapter: u32 = 0xFFFFFFFF) -> bool {\n    if state.frames.len >= ws.limits.depth as i64 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, \"generated encode frame depth exceeded\"); }\n    let names_ready = flat && state.frames.len != 0 && state.frames[state.frames.len - 1].names_ready;\n    if !goose_wire_workspace::reserve(ws, storage_size(ResumeFrame {}) as u64, 0) { return false; }\n    state.frames.push(ResumeFrame { kind: kind, location: location, adapter: adapter, flag_mark: state.flags.len, flag_cursor: flags, name_mark: state.names.len, byte_mark: state.name_bytes.len, name_scope: names, flat: flat, names_ready: names_ready });\n    return true;\n}\n");
    out.append("fn resume_pop<S>(state: S&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {\n    let frame = state.frames[state.frames.len - 1];\n    let flags = if frame.flat { 0 } else { state.flags.len - frame.flag_mark };\n    let names = if frame.flat { 0 } else { state.names.len - frame.name_mark };\n    let bytes = if frame.flat { 0 } else { state.name_bytes.len - frame.byte_mark };\n    if !goose_wire_workspace::release_scratch(ws, storage_size(frame) as u64 + flags as u64 + names as u64 * storage_size(ResumeName { 0, 0 }) as u64 + bytes as u64, 0) { return false; }\n    if !frame.flat {\n        state.flags.resize(frame.flag_mark, false);\n        state.names.resize(frame.name_mark, ResumeName { 0, 0 });\n        state.name_bytes.resize(frame.byte_mark, 0);\n    }\n    state.frames.resize(state.frames.len - 1, ResumeFrame {});\n    if state.frames.len != 0 && (frame.flat || (frame.kind == ResumeKind.Replay && state.frames[state.frames.len - 1].kind == ResumeKind.Replay)) { state.frames[state.frames.len - 1].flag_cursor = frame.flag_cursor; }\n    return true;\n}\n");
    out.append("fn resume_name<S>(state: S&, ws: goose_wire_workspace::DecodeWorkspace&, depth: i64, key: const u8[:]) -> bool {\n    let scope = state.frames[depth].name_scope;\n    if scope < 0 || state.frames[depth].names_ready { return true; }\n    for previous in state.names[scope..] {\n        if !goose_wire_workspace::work(ws, min(previous.size, key.len) as u64 + 1, 0) { return false; }\n        if state.name_bytes[previous.start..previous.start + previous.size] == key { return goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, 0, key); }\n    }\n    if !goose_wire_workspace::reserve(ws, storage_size(ResumeName { 0, 0 }) as u64 + key.len as u64, 0) { return false; }\n    state.names.push(ResumeName { state.name_bytes.len, key.len });\n    state.name_bytes.append(key);\n    return true;\n}\n");
}
fn capture_runtime(out: u8[>..]&) {
    out.append("recursive fn resume_replay<E,S>(source: const goose_wire_value::FrozenValue&, state: S&, depth: i64, doc: E&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {\n    let location = state.frames[depth].location;\n    if state.frames[depth].kind != ResumeKind.Replay || location >= source.tokens.len as u64 || state.frames[depth].adapter > source.tokens.len as u64 {\n    return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"invalid captured replay access path\"); }\n    let next = source.tokens[location as i64].next;\n    let compound = goose_wire_model::compound(source.tokens[location as i64].kind);\n    if next <= location || next > state.frames[depth].adapter || (!compound && next != location + 1) {\n    return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"captured replay subtree changed\"); }\n    let pc = state.frames[depth].pc;\n    if pc == 0 {\n    var annotation = state.frames[depth].flag_cursor;\n    if !goose_wire_capture::emit_token(doc, ws, source, location, annotation) { return false; }\n    state.frames[depth].flag_cursor = annotation;\n    if compound { state.frames[depth].pc = 1; state.frames[depth].index = location as i64 + 1; return true; }\n    return resume_pop(state, ws);\n    }\n    let index = state.frames[depth].index;\n    if pc == 1 {\n    if index == next as i64 {\n    if !goose_wire_encode::end_compound(doc, ws) { return false; }\n    return resume_pop(state, ws);\n    }\n    if index < location as i64 + 1 || index >= next as i64 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"captured replay child index changed\"); }\n    state.frames[depth].pc = 2;\n    return resume_push(state, ws, index as u32, false, state.frames[depth].flag_cursor, -1, ResumeKind.Replay, next);\n    }\n    if pc == 2 {\n    if index < location as i64 + 1 || index >= next as i64 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"captured replay child index changed\"); }\n    if state.frames.len > depth + 1 { return resume_replay(source, state, depth + 1, doc, ws); }\n    state.frames[depth].index = source.tokens[index].next as i64;\n    state.frames[depth].pc = 1;\n    return true;\n    }\n    return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"invalid captured replay continuation\");\n}\n");
    out.append("recursive fn resume_members<E,S,B>(value: B&, state: S&, depth: i64, doc: E&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {\n    let pc = state.frames[depth].pc;\n    if state.frames[depth].kind != ResumeKind.Value && state.frames[depth].kind != ResumeKind.Members { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"invalid captured member frame\"); }\n    if pc == 0 {\n    if !state.frames[depth].flat {\n    if value.entries.len as u64 > ws.limits.members { return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, \"captured member count exceeded\"); }\n    state.frames[depth].name_scope = state.names.len;\n    for &entry, ordinal in value.entries {\n    let key_path_mark = ws.path.len;\n    defer model_path_pop(ws, key_path_mark);\n    if !goose_wire_capture::entry_path(entry, ordinal as u64, ws) { return false; }\n    {\n    let name, readable = goose_wire_capture::key(entry, ws);\n    if !readable { return false; }\n    if !resume_name(state, ws, depth, name) { return false; }\n    }\n    }\n    state.frames[depth].names_ready = true;\n    if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::MAP, true, value.entries.len as u64, 0) { return false; }\n    }\n    state.frames[depth].pc = 1;\n    return true;\n    }\n    if pc == 1 && state.frames[depth].index == value.entries.len {\n    if !state.frames[depth].flat && !goose_wire_encode::end_compound(doc, ws) { return false; }\n    return resume_pop(state, ws);\n    }\n    for &entry, ordinal in value.entries {\n    if !goose_wire_workspace::work(ws, 1, 0) { return false; }\n    if ordinal != state.frames[depth].index { continue; }\n    let key_path_mark = ws.path.len;\n    defer model_path_pop(ws, key_path_mark);\n    if !goose_wire_capture::entry_path(entry, ordinal as u64, ws) { return false; }\n    if pc == 1 {\n    {\n    let name, readable = goose_wire_capture::key(entry, ws);\n    if !readable { return false; }\n    if !goose_wire_encode::text(doc, ws, name) { return false; }\n    }\n    state.frames[depth].pc = 2;\n    return true;\n    }\n    if pc == 2 {\n    if entry.value.tokens.len == 0 || entry.value.tokens.len as u64 > 0xFFFFFFFF || entry.value.tokens[0].next as u64 != entry.value.tokens.len as u64 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"captured value has no complete root\"); }\n    state.frames[depth].pc = 3;\n    return resume_push(state, ws, 0, false, 0, -1, ResumeKind.Replay, entry.value.tokens.len as u32);\n    }\n    if pc == 3 {\n    if state.frames.len > depth + 1 { return resume_replay(entry.value, state, depth + 1, doc, ws); }\n    state.frames[depth].index++;\n    state.frames[depth].pc = 1;\n    return true;\n    }\n    }\n    return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"invalid captured member continuation\");\n}\n");
}
fn name_steps(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, index: u32) {
    let shape = plan.shapes[index];
    format(out, "fn resume_names_", index, "<S,V>(value: V&, state: S&, depth: i64, ws: goose_wire_workspace::DecodeWorkspace&, flags: i64&) -> bool {\n");
    for i in shape.field_count {
        let field = plan.fields[shape.field_start + i]; if !field.serialize { continue; }
        // Ordinary names were already admitted during counting. Non-text
        // map keys have no field-name comparison in this preflight pass.
        let map = field.flatten && goose_wire_derive_flatten::map(meta, graph.nodes[field.type_id].record);
        if !field.capture && (!field.flatten || (map &&
           goose_wire_derive_builtin::semantic_kind(meta, graph.nodes[goose_wire_derive_builtin::map_types(graph, meta, field.type_id).key].record) != goose_wire_model::TEXT)) {
            out.append("    flags++;\n");
            continue;
        }
        out.append("    {\n    let include = state.flags[flags]; flags++;\n    if include {\n");
        if field.capture || map {
            goose_wire_derive_emit::field_path(out, meta, field);
            out.append("    for &entry, ordinal in value."); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.append(".entries {\n    let key_path_mark = ws.path.len;\n    defer model_path_pop(ws, key_path_mark);\n");
            if field.capture {
                out.append("    if !goose_wire_capture::entry_path(entry, ordinal as u64, ws) { return false; }\n    {\n    let name, readable = goose_wire_capture::key(entry, ws);\n    if !readable { return false; }\n    if !resume_name(state, ws, depth, name) { return false; }\n    }\n");
            } else { out.append("    if !model_path(ws, goose_wire_error::SegmentKind.Key, ordinal as u64, entry.key.bytes) || !resume_name(state, ws, depth, entry.key.bytes) { return false; }\n"); }
            out.append("    }\n");
            goose_wire_derive_emit::path_end(out);
        } else {
            goose_wire_derive_emit::field_path(out, meta, field);
            if goose_wire_derive_flatten_enum::selected(graph, meta, field.type_id) {
                format(out, "    if !resume_names_enum_", field.type_id, "(value."); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.append(", state, depth, ws, flags) { return false; }\n");
            } else {
                format(out, "    if !resume_names_", goose_wire_derive_flatten::child_shape(plan, field), "(value."); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.append(", state, depth, ws, flags) { return false; }\n");
            }
            goose_wire_derive_emit::path_end(out);
        }
        out.append("    }\n    }\n");
    }
    out.append("    return true;\n}\n");
}
fn enum_flat_helpers(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32) {
    let node = graph.nodes[id];
    goose_wire_derive_source_map::marker(out, node.record);
    format(out, "fn resume_count_enum_", id, "<S>(value: "); parameter(out, graph, meta, id);
    out.append(", state: S&, ws: goose_wire_workspace::DecodeWorkspace&, depth: i64) -> u64, bool {\n    match value {\n");
    for shape, index in plan.shapes {
        if shape.type_id != id { continue; }
        goose_wire_derive_flatten_enum::arm(out, meta, node, shape);
        out.append("    let variant_path_mark = ws.path.len;\n    if !model_path(ws, goose_wire_error::SegmentKind.Variant, "); format(out, shape.variant, ", "); goose_wire_derive_input::literal(out, goose_wire_derive_input::string(meta, shape.record, "name")); out.append(") { return 0, false; }\n    defer model_path_pop(ws, variant_path_mark);\n");
        if !goose_wire_derive_enums::enabled(side, shape.policy, true) { out.append("    goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownVariant, 0, \"variant is skipped for serialization\"); return 0, false;\n"); }
        else {
            out.append("    if !resume_name(state, ws, depth, "); goose_wire_derive_input::literal(out, goose_wire_derive_input::string(side, node.policy, "tag")); out.append(") { return 0, false; }\n");
            if shape.field_count == 0 { out.append("    return 1, true;\n"); }
            else { format(out, "    let count, ok = resume_count_", index, "(payload, state, ws, depth);\n    if !ok { return 0, false; }\n    if count >= ws.limits.members { goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, \"flattened enum member count exceeded\"); return 0, false; }\n    return count + 1, true;\n"); }
        }
        out.append("    },\n");
    }
    out.append("    }\n}\n");
    format(out, "fn resume_names_enum_", id, "<S>(value: "); parameter(out, graph, meta, id);
    out.append(", state: S&, depth: i64, ws: goose_wire_workspace::DecodeWorkspace&, flags: i64&) -> bool {\n    match value {\n");
    for shape, index in plan.shapes {
        if shape.type_id != id { continue; }
        goose_wire_derive_flatten_enum::arm(out, meta, node, shape);
        goose_wire_derive_emit::path_begin(out, "variant_path", "Variant", shape.variant as u64, goose_wire_derive_input::string(meta, shape.record, "name"));
        if !goose_wire_derive_enums::enabled(side, shape.policy, true) { out.append("    return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownVariant, 0, \"variant is skipped for serialization\");\n"); }
        else if shape.field_count == 0 { out.append("    return true;\n"); }
        else { format(out, "    return resume_names_", index, "(payload, state, depth, ws, flags);\n"); }
        goose_wire_derive_emit::path_end(out);
        out.append("    },\n");
    }
    out.append("    }\n}\n");
}
fn counts(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) {
    var names_needed: bool[>..] = [];
    names_needed.resize(plan.shapes.len, false);
    var enums_needed: bool[>..] = [];
    enums_needed.resize(graph.nodes.len, false);
    for shape, index in plan.shapes {
        if !graph.nodes[shape.type_id].encode_needed { continue; }
        if goose_wire_derive_flatten::has_map(plan, graph, meta, index as u32) { names_needed[index] = true; }
        for i in shape.field_count {
            let field = plan.fields[shape.field_start + i];
            if !field.serialize || !field.flatten || goose_wire_derive_flatten::map(meta, graph.nodes[field.type_id].record) { continue; }
            if goose_wire_derive_flatten_enum::selected(graph, meta, field.type_id) { enums_needed[field.type_id] = true; }
            else { names_needed[goose_wire_derive_flatten::child_shape(plan, field)] = true; }
        }
    }
    for shape, index in plan.shapes { if enums_needed[shape.type_id] { names_needed[index] = true; } }
    for shape, index in plan.shapes {
        if shape.payload_kind != goose_wire_model::STRUCT { continue; }
        if !graph.nodes[shape.type_id].encode_needed || goose_wire_derive_builtin::is_builtin(meta, graph.nodes[shape.type_id].record) || goose_wire_derive_conversion::replaces(side, graph.nodes[shape.type_id].policy, true) || (shape.variant >= 0 && !goose_wire_derive_enums::enabled(side, shape.policy, true)) { continue; }
        if goose_wire_derive_policy::hook(side, shape.policy, "serialize_with").len != 0 { continue; }
        goose_wire_derive_source_map::marker(out, shape.record);
        format(out, "fn resume_count_", index, "<S,V>(value: V&, state: S&, ws: goose_wire_workspace::DecodeWorkspace&, depth: i64) -> u64, bool {\n    var count: u64 = 0;\n");
        if goose_wire_derive_struct_tag::selected(meta, side, graph.nodes[shape.type_id]) {
            out.append("    count = 1;\n    if !resume_name(state, ws, depth, ");
            goose_wire_derive_input::literal(out, goose_wire_derive_input::string(side, graph.nodes[shape.type_id].policy, "tag"));
            out.append(") { return 0, false; }\n");
        }
        for i in shape.field_count {
            let field = plan.fields[shape.field_start + i]; if !field.serialize { continue; }
            out.append("    {\n    let field_path_mark = ws.path.len;\n    if !model_path(ws, goose_wire_error::SegmentKind.Field, "); format(out, field.index, ", "); goose_wire_derive_input::literal(out, goose_wire_derive_input::string(meta, field.record, "name")); out.append(") { return 0, false; }\n    defer model_path_pop(ws, field_path_mark);\n    if !goose_wire_workspace::reserve(ws, 1, 0) { return 0, false; }\n");
            let predicate = goose_wire_derive_input::string(side, field.policy, "skip_serializing_if");
            if predicate.len != 0 { out.append("    if !goose_wire_workspace::test_failure(ws, goose_wire_model::TestFailurePoint.Conversion, 0) { return 0, false; }\n    let omit = "); out.append(predicate); out.append("(value."); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.append(");\n"); }
            out.append("    let include = ");
            if field.presence { format(out, "presence_present_", field.type_id, "(value."); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.append(")"); if predicate.len != 0 { out.append(" && "); } }
            if predicate.len != 0 { out.append("!omit"); }
            else if !field.presence { out.append("true"); }
            out.append(";\n    state.flags.push(include);\n    if include {\n");
            if !field.flatten && !field.capture {
                out.append("    if !resume_name(state, ws, depth, "); goose_wire_derive_input::literal(out, goose_wire_derive_policy::span(plan, field.output_start, field.output_size)); out.append(") { return 0, false; }\n");
            }
            if field.capture { out.append("    let add = value."); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.append(".entries.len as u64;\n"); }
            else if !field.flatten { out.append("    let add: u64 = 1;\n"); }
            else if goose_wire_derive_flatten::map(meta, graph.nodes[field.type_id].record) { out.append("    let add = value."); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.append(".entries.len as u64;\n"); }
            else if goose_wire_derive_flatten_enum::selected(graph, meta, field.type_id) { format(out, "    let add, ok = resume_count_enum_", field.type_id, "(value."); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.append(", state, ws, depth);\n    if !ok { return 0, false; }\n"); }
            else { format(out, "    let add, ok = resume_count_", goose_wire_derive_flatten::child_shape(plan, field), "(value."); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.append(", state, ws, depth);\n    if !ok { return 0, false; }\n"); }
            out.append("    if !goose_wire_model::within(count, add, ws.limits.members) { goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, \"generated struct field count exceeded\"); return 0, false; }\n    count += add;\n    }\n    }\n");
        }
        out.append("    return count, true;\n}\n\n");
        if names_needed[index] { name_steps(out, graph, plan, meta, side, index as u32); }
    }
    for node, id in graph.nodes { if node.encode_needed && enums_needed[id] { enum_flat_helpers(out, graph, plan, meta, side, id as u32); } }
}
fn field_value(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, field: goose_wire_derive_policy::Field) {
    goose_wire_derive_source_map::marker(out, field.record);
    let adapter = goose_wire_derive_policy::hook(side, field.policy, "serialize_with");
    let wire = goose_wire_derive_input::string(side, field.policy, "wire");
    if adapter.len != 0 { goose_wire_derive_conversion::callback_guard(out); }
    out.append("    if !"); out.append(if adapter.len != 0 { adapter } else { "goose_wire_encode::" });
    if adapter.len == 0 { out.append(wire); }
    out.append("(doc, ws, value."); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.append(") {\n");
    if adapter.len != 0 { out.append("    if ws.error.category == goose_wire_error::Category.None { goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"custom serializer returned false without a diagnostic\"); }\n"); }
    out.append("    return false;\n    }\n");
}
fn shape_step(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, index: u32, native: bool = false) {
    let shape = plan.shapes[index]; let node = graph.nodes[shape.type_id];
    let untagged = shape.variant >= 0 && goose_wire_derive_enums::speculative(side, node, shape);
    let payload_only = !native && shape.variant >= 0 && (goose_wire_derive_input::member(side, node.policy, "tag") != goose_wire_derive_input::ABSENT || untagged);
    let enum_internal = payload_only && !untagged && goose_wire_derive_input::member(side, node.policy, "content") == goose_wire_derive_input::ABSENT;
    let internal = enum_internal || goose_wire_derive_struct_tag::selected(meta, side, node);
    let tag = if internal { goose_wire_derive_input::string(side, node.policy, "tag") } else { "" };
    let dynamic = goose_wire_derive_flatten::has_fields(plan, index) || goose_wire_derive_capture::has_fields(plan, side, index);
    let tracked = goose_wire_derive_flatten::has_map(plan, graph, meta, index);
    // Keep positional variants distinct from named struct payloads (Serde data
    // model: https://serde.rs/data-model.html), including unwrapped payloads.
    let positional = shape.payload_kind != goose_wire_model::STRUCT;
    let direct_payload = if positional { shape.payload_kind == goose_wire_model::NEWTYPE && payload_only } else { shape.transparent };
    let named = !positional && !shape.transparent;
    goose_wire_derive_source_map::marker(out, shape.record);
    format(out, "recursive fn resume_shape_", if native { "native_" } else { "" }, index, "<E,S,V>(value: V&, state: S&, depth: i64, doc: E&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {\n    if (state.frames[depth].kind == ResumeKind.Value && state.frames[depth].location != ", shape.type_id, ") || (state.frames[depth].kind == ResumeKind.Payload && state.frames[depth].location != ", graph.nodes.len as u32 + index, ") { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"generated payload access path changed\"); }\n    let pc = state.frames[depth].pc;\n    if pc == 0 {\n");
    if direct_payload {
        out.append("    state.frames[depth].pc = 3;\n    return true;\n");
    } else {
        out.append("    if !state.frames[depth].flat {\n");
        if tracked {
            out.append("    state.frames[depth].name_scope = state.names.len;\n");
            if enum_internal { out.append("    if !resume_name(state, ws, depth, "); goose_wire_derive_input::literal(out, tag); out.append(") { return false; }\n"); }
        }
        if positional { format(out, "    let count: u64 = ", shape.field_count, ";\n"); }
        else {
            out.append("    let flags = state.flags.len;\n");
            format(out, "    let counted_members, ok = resume_count_", index, "(value, state, ws, depth);\n    if !ok { return false; }\n    state.frames[depth].flag_cursor = flags;\n");
            if enum_internal { out.append("    if counted_members >= ws.limits.members { return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, \"internal tag exceeds the field count budget\"); }\n"); }
            out.append("    let count = counted_members"); if dynamic && enum_internal { out.append(" + 1"); } out.append(";\n");
        }
        if tracked {
            format(out, "    var names_cursor = state.frames[depth].flag_cursor;\n    if !resume_names_", index, "(value, state, depth, ws, names_cursor) { return false; }\n    state.frames[depth].names_ready = true;\n");
        }
        if dynamic { goose_wire_derive_capture::begin_mapping(out, graph, plan, meta, side, index, payload_only); }
        else if enum_internal {
            out.append("    if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::MAP, true, count + 1, 0) { return false; }\n");
        }
        else {
        out.append("    let token = goose_wire_encode::position(doc);\n    if !goose_wire_encode::begin_compound(doc, ws, ");
        format(out, if shape.variant >= 0 && !payload_only { goose_wire_derive_policy::variant_kind(shape) } else { shape.payload_kind });
        format(out, ", true, count, ", if shape.variant >= 0 && !payload_only { shape.variant } else { 0 }, ") { return false; }\n");
        if !positional || !payload_only {
            out.append("    if !goose_wire_encode::identity(doc, ws, token, ");
            var type_wire: u8[>..] = []; goose_wire_derive_emit::wire_name(type_wire, graph, plan, meta, side, shape.type_id); goose_wire_derive_input::literal(out, type_wire); out.append(", ");
            var variant_wire: u8[>..] = []; if shape.variant >= 0 && !payload_only { goose_wire_derive_emit::wire_name(variant_wire, graph, plan, meta, side, shape.type_id, shape.variant); } goose_wire_derive_input::literal(out, variant_wire);
            out.append(") { return false; }\n");
        }
        }
        out.append("    }\n"); advance(out, if internal { 1 } else { 3 });
    }
    out.append("    }\n");
    if internal {
        out.append("    if pc == 1 {\n    if !resume_name(state, ws, depth, "); goose_wire_derive_input::literal(out, tag); out.append(") || !goose_wire_encode::text(doc, ws, "); goose_wire_derive_input::literal(out, tag); out.append(") { return false; }\n"); advance(out, 2); out.append("    }\n    if pc == 2 {\n    if !goose_wire_encode::text(doc, ws, ");
        var wire: u8[>..] = []; goose_wire_derive_emit::wire_name(wire, graph, plan, meta, side, shape.type_id, shape.variant); goose_wire_derive_input::literal(out, wire); out.append(") { return false; }\n"); advance(out, 3); out.append("    }\n");
    }
    var ordinal: u32 = 0;
    for i in shape.field_count {
        let field = plan.fields[shape.field_start + i]; if !field.serialize { continue; }
        let base = 3 + ordinal * 3; ordinal++;
        var expression: u8[>..] = []; expression.append("value."); expression.append(goose_wire_derive_input::string(meta, field.record, "name"));
        format(out, "    if pc == ", base, " {\n");
        if named { format(out, "    let include = state.flags[state.frames[depth].flag_cursor];\n    state.frames[depth].flag_cursor++;\n    if !include { state.frames[depth].pc = ", base + 3, "; return true; }\n"); }
        goose_wire_derive_emit::field_path(out, meta, field);
        if !field.flatten && !field.capture && named {
            out.append("    if !resume_name(state, ws, depth, "); goose_wire_derive_input::literal(out, goose_wire_derive_policy::span(plan, field.output_start, field.output_size)); out.append(") || !goose_wire_encode::text(doc, ws, "); goose_wire_derive_input::literal(out, goose_wire_derive_policy::span(plan, field.output_start, field.output_size)); out.append(") { return false; }\n");
        }
        advance(out, base + 1); goose_wire_derive_emit::path_end(out); format(out, "    }\n    if pc == ", base + 1, " {\n");
        goose_wire_derive_emit::field_path(out, meta, field);
        let custom = field.capture || goose_wire_derive_policy::hook(side, field.policy, "serialize_with").len != 0 || goose_wire_derive_input::string(side, field.policy, "wire").len != 0;
        if field.capture {
            format(out, "    state.frames[depth].pc = ", base + 2, ";\n    return resume_push(state, ws, ", field.type_id, ", true, state.frames[depth].flag_cursor, state.frames[depth].name_scope, ResumeKind.Members);\n");
        }
        else if goose_wire_derive_composition::selected(side, field.policy) { composition_push(out, field.record, goose_wire_derive_composition::child(side, field.policy, "as"), base + 2); }
        else if custom { field_value(out, graph, meta, side, field); advance(out, base + 3); }
        else { let payload = field.flatten && !goose_wire_derive_flatten::map(meta, graph.nodes[field.type_id].record) && !goose_wire_derive_flatten_enum::selected(graph, meta, field.type_id); push(out, if payload { graph.nodes.len as u32 + goose_wire_derive_flatten::child_shape(plan, field) } else { field.type_id }, base + 2, field.flatten, payload); }
        goose_wire_derive_emit::path_end(out); out.append("    }\n");
        if field.capture {
            format(out, "    if pc == ", base + 2, " {\n    if state.frames.len > depth + 1 {\n");
            goose_wire_derive_emit::field_path(out, meta, field);
            out.append("    return resume_members("); out.append(expression); out.append(", state, depth + 1, doc, ws);\n");
            goose_wire_derive_emit::path_end(out); out.append("    }\n"); advance(out, base + 3); out.append("    }\n");
        }
        if !custom {
            format(out, "    if pc == ", base + 2, " {\n    if state.frames.len > depth + 1 {\n");
            goose_wire_derive_emit::field_path(out, meta, field); out.append("    return ");
            if goose_wire_derive_composition::selected(side, field.policy) { composition_call(out, field.record, goose_wire_derive_composition::child(side, field.policy, "as"), expression); }
            else if field.flatten && !goose_wire_derive_flatten::map(meta, graph.nodes[field.type_id].record) && !goose_wire_derive_flatten_enum::selected(graph, meta, field.type_id) {
                format(out, "resume_shape_", goose_wire_derive_flatten::child_shape(plan, field), "("); out.append(expression); out.append(", state, depth + 1, doc, ws)");
            } else { call(out, field.type_id, expression); }
            out.append(";\n"); goose_wire_derive_emit::path_end(out); out.append("    }\n"); advance(out, base + 3); out.append("    }\n");
        }
    }
    format(out, "    if pc == ", 3 + ordinal * 3, " {\n");
    if !direct_payload {
        out.append("    if !state.frames[depth].flat && !goose_wire_encode::end_compound(doc, ws) { return false; }\n");
        if dynamic && shape.variant >= 0 && !payload_only { out.append("    if !state.frames[depth].flat && !goose_wire_encode::end_compound(doc, ws) { return false; }\n"); }
    }
    pop(out); out.append("    }\n    return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"invalid generated shape continuation\");\n}\n\n");
}
fn collection(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32, map: bool, field: u32 = 0xFFFFFFFF, item: u32 = 0xFFFFFFFF, key: u32 = 0xFFFFFFFF, value: u32 = 0xFFFFFFFF) {
    let record = graph.nodes[id].record;
    let child, child_ok = goose_wire_derive_input::integer(meta, record, "element");
    let types = goose_wire_derive_builtin::map_types(graph, meta, id);
    let fixed = if map { goose_wire_derive_input::string(meta, graph.nodes[types.entry].record, "placement") == "fixed" }
        else { child_ok && goose_wire_derive_input::string(meta, graph.nodes[child as u32].record, "placement") == "fixed" };
    let text_key = map && goose_wire_derive_builtin::semantic_kind(meta, graph.nodes[types.key].record) == goose_wire_model::TEXT;
    out.append("    if pc == 0 {\n    if !state.frames[depth].flat && !goose_wire_encode::begin_compound(doc, ws, "); out.append(if map { "goose_wire_model::MAP" } else { "goose_wire_model::SEQUENCE" }); out.append(", true, value"); out.append(if map { ".entries.len" } else { ".len" }); out.append(" as u64, 0) { return false; }\n"); advance(out, 1); out.append("    }\n    if pc == 1 {\n    if state.frames[depth].index == value"); out.append(if map { ".entries.len" } else { ".len" }); out.append(" {\n    if !state.frames[depth].flat && !goose_wire_encode::end_compound(doc, ws) { return false; }\n"); pop(out); out.append("    }\n");
    if text_key {
        out.append("    if state.frames[depth].flat {\n");
        if fixed {
            goose_wire_derive_composition::write_path_begin(out, "Key", "state.frames[depth].index as u64", "value.entries[state.frames[depth].index].key.bytes", true);
            out.append("    if !resume_name(state, ws, depth, value.entries[state.frames[depth].index].key.bytes) { return false; }\n");
            goose_wire_derive_composition::write_path_end(out);
        } else {
            out.append("    for &entry, index in value.entries {\n    if !goose_wire_workspace::work(ws, 1, 0) { return false; }\n    if index == state.frames[depth].index {\n");
            goose_wire_derive_composition::write_path_begin(out, "Key", "index as u64", "entry.key.bytes", true);
            out.append("    if !resume_name(state, ws, depth, entry.key.bytes) { return false; }\n");
            goose_wire_derive_composition::write_path_end(out); out.append("    break;\n    }\n    }\n");
        }
        out.append("    }\n");
    }
    goose_wire_derive_composition::write_path_begin(out, if map { "Key" } else { "Index" }, "state.frames[depth].index as u64", "");
    if map { child_push(out, types.key, 2, field, key); }
    else if child_ok { child_push(out, child as u32, 2, field, item); }
    goose_wire_derive_composition::write_path_end(out);
    out.append("    }\n    if pc == 2 {\n    if state.frames.len > depth + 1 {\n");
    if map { collection_dispatch(out, types.key, fixed, "value.entries", ".key", field, key, text_key); }
    else if child_ok { collection_dispatch(out, child as u32, fixed, "value", "", field, item); }
    out.append("    }\n");
    if map {
        goose_wire_derive_composition::write_path_begin(out, "Key", "state.frames[depth].index as u64", "");
        child_push(out, types.value, 3, field, value); goose_wire_derive_composition::write_path_end(out);
    } else { out.append("    state.frames[depth].index++;\n"); advance(out, 1); }
    out.append("    }\n");
    if map {
        out.append("    if pc == 3 {\n    if state.frames.len > depth + 1 {\n");
        collection_dispatch(out, types.value, fixed, "value.entries", ".value", field, value, text_key);
        out.append("    }\n    state.frames[depth].index++;\n"); advance(out, 1); out.append("    }\n");
    }
}
fn collection_dispatch(out: u8[>..]&, type_id: u32, fixed: bool, collection: const u8[:], member: const u8[:], field: u32, at: u32, text_key: bool = false) {
    var expression: u8[>..] = []; var label: u8[>..] = [];
    if fixed {
        expression.append(collection); expression.append("[state.frames[depth].index]"); expression.append(member);
        if text_key { label.append(collection); label.append("[state.frames[depth].index].key.bytes"); }
        goose_wire_derive_composition::write_path_begin(out, if member.len == 0 { "Index" } else { "Key" }, "state.frames[depth].index as u64", label, text_key);
        out.append("    return "); child_call(out, type_id, expression, field, at); out.append(";\n"); goose_wire_derive_composition::write_path_end(out);
    } else {
        expression.append("element"); expression.append(member);
        out.append("    for &element, index in "); out.append(collection); out.append(" {\n    if !goose_wire_workspace::work(ws, 1, 0) { return false; }\n    if index == state.frames[depth].index {\n");
        goose_wire_derive_composition::write_path_begin(out, if member.len == 0 { "Index" } else { "Key" }, "index as u64", if text_key { "element.key.bytes" } else { "" }, text_key);
        out.append("    return "); child_call(out, type_id, expression, field, at); out.append(";\n"); goose_wire_derive_composition::write_path_end(out);
        out.append("    }\n    }\n    return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"generated collection access path changed\");\n");
    }
}
fn option(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32, kind: u8, field: u32 = 0xFFFFFFFF, item: u32 = 0xFFFFFFFF) {
    let child = goose_wire_derive_builtin::argument(meta, graph.nodes[id].record, 0, 1);
    out.append("    match value {\n    "); out.append(if kind == goose_wire_model::SOME { "None => {\n" } else { "Missing => {\n" });
    goose_wire_derive_emit::path_begin(out, "option_path", "Variant", 0, if kind == goose_wire_model::SOME { "None" } else { "Missing" });
    out.append(if kind == goose_wire_model::SOME { "    if !goose_wire_encode::none(doc, ws) { return false; }\n" } else { "    return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, \"Missing presence has no scalar encoding\");\n" });
    if kind == goose_wire_model::SOME { pop(out); } goose_wire_derive_emit::path_end(out); out.append("    },\n");
    out.append(if kind == goose_wire_model::SOME { "    Some" } else { "    Present" }); out.append(if goose_wire_derive_input::string(meta, graph.nodes[id].record, "storage") == "variable" { " &payload => {\n" } else { " payload => {\n" });
    goose_wire_derive_emit::path_begin(out, "option_path", "Variant", 1, if kind == goose_wire_model::SOME { "Some" } else { "Present" });
    out.append("    if pc == 0 {\n"); if kind == goose_wire_model::SOME { out.append("    if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::SOME, true, 1, 0) { return false; }\n"); } advance(out, 1); out.append("    }\n    if pc == 1 {\n"); child_push(out, child, 2, field, item); out.append("    }\n    if pc == 2 {\n    if state.frames.len > depth + 1 { return "); child_call(out, child, "payload.value", field, item); out.append("; }\n"); if kind == goose_wire_model::SOME { out.append("    if !goose_wire_encode::end_compound(doc, ws) { return false; }\n"); } pop(out); out.append("    }\n"); goose_wire_derive_emit::path_end(out); out.append("    },\n    }\n");
}
fn enum_step(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32) {
    let node = graph.nodes[id];
    let tag = goose_wire_derive_input::string(side, node.policy, "tag");
    let adjacent = goose_wire_derive_input::member(side, node.policy, "content") != goose_wire_derive_input::ABSENT;
    out.append("    match value {\n");
    for shape, index in plan.shapes {
        if shape.type_id != id { continue; }
        let untagged = goose_wire_derive_enums::speculative(side, node, shape);
        let external = !untagged && goose_wire_derive_input::member(side, node.policy, "tag") == goose_wire_derive_input::ABSENT;
        let unit = goose_wire_derive_input::string(meta, shape.record, "payload") == "unit";
        out.append("    "); out.append(goose_wire_derive_input::string(meta, shape.record, "name"));
        if !unit { out.append(if goose_wire_derive_input::string(meta, node.record, "storage") == "variable" { " &payload" } else { " payload" }); }
        out.append(" => {\n");
        goose_wire_derive_emit::path_begin(out, "variant_path", "Variant", shape.variant as u64, goose_wire_derive_input::string(meta, shape.record, "name"));
        if !goose_wire_derive_enums::enabled(side, shape.policy, true) {
            out.append("    return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownVariant, 0, \"variant is skipped for serialization\");\n");
            goose_wire_derive_emit::path_end(out); out.append("    },\n"); continue;
        }
        let hook = goose_wire_derive_policy::hook(side, shape.policy, "serialize_with");
        if hook.len != 0 {
            goose_wire_derive_enums::write_custom(out, graph, plan, meta, side, shape, hook);
            pop(out);
            goose_wire_derive_emit::path_end(out); out.append("    },\n"); continue;
        }
        if !untagged && (!external || goose_wire_derive_enums::identifier(side, node.policy)) {
            out.append("    if ws.format == goose_wire_model::Format.Postcard {\n");
            if unit { goose_wire_derive_enums::native_header(out, graph, plan, meta, side, shape, true); }
            else {
                out.append("    if pc == 0 {\n");
                push(out, graph.nodes.len as u32 + index as u32, 1, false, true);
                format(out, "    }\n    if state.frames.len > depth + 1 { return resume_shape_native_", index, "(payload, state, depth + 1, doc, ws); }\n");
            }
            pop(out); out.append("    }\n");
        }
        if goose_wire_derive_enums::identifier(side, node.policy) {
            out.append("    if !goose_wire_encode::text(doc, ws, ");
            var name: u8[>..] = []; goose_wire_derive_emit::wire_name(name, graph, plan, meta, side, id, shape.variant); goose_wire_derive_input::literal(out, name);
            out.append(") { return false; }\n"); pop(out);
            goose_wire_derive_emit::path_end(out); out.append("    },\n"); continue;
        }
        if unit && external {
            goose_wire_derive_enums::native_header(out, graph, plan, meta, side, shape, true);
            pop(out);
        } else if unit && untagged { out.append("    if !goose_wire_encode::unit(doc, ws) { return false; }\n"); pop(out); }
        else {
            let wrapper = !untagged && (adjacent || unit);
            if wrapper {
                format(out, "    if pc == 0 {\n    if !state.frames[depth].flat && !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::MAP, true, ", if unit { 1 } else { 2 }, ", 0) { return false; }\n"); advance(out, 1); out.append("    }\n    if pc == 1 {\n    if !goose_wire_encode::text(doc, ws, "); goose_wire_derive_input::literal(out, tag); out.append(") { return false; }\n"); advance(out, 2); out.append("    }\n    if pc == 2 {\n    if !goose_wire_encode::text(doc, ws, "); var wire: u8[>..] = []; goose_wire_derive_emit::wire_name(wire, graph, plan, meta, side, id, shape.variant); goose_wire_derive_input::literal(out, wire); out.append(") { return false; }\n"); advance(out, if unit { 6 } else { 3 }); out.append("    }\n");
                if !unit { out.append("    if pc == 3 {\n    if !goose_wire_encode::text(doc, ws, "); goose_wire_derive_input::literal(out, goose_wire_derive_input::string(side, node.policy, "content")); out.append(") { return false; }\n"); advance(out, 4); out.append("    }\n"); }
            }
            if !unit {
                format(out, "    if pc == ", if wrapper { 4 } else { 0 }, " {\n    state.frames[depth].pc = 5;\n    return resume_push(state, ws, ", graph.nodes.len as u32 + index as u32, ", state.frames[depth].flat, if state.frames[depth].flat { state.frames[depth].flag_cursor } else { -1 }, if state.frames[depth].flat { state.frames[depth].name_scope } else { -1 }, ResumeKind.Payload);\n    }\n    if pc == 5 {\n    if state.frames.len > depth + 1 { return resume_shape_", index, "(payload, state, depth + 1, doc, ws); }\n"); advance(out, 6); out.append("    }\n");
            }
            out.append("    if pc == 6 {\n"); if wrapper { out.append("    if !state.frames[depth].flat && !goose_wire_encode::end_compound(doc, ws) { return false; }\n"); } pop(out); out.append("    }\n");
        }
        goose_wire_derive_emit::path_end(out);
        out.append("    },\n");
    }
    out.append("    }\n");
}
fn steps(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) {
    for node, index in graph.nodes {
        if !node.encode_needed { continue; }
        let id = index as u32; let kind = goose_wire_derive_input::string(meta, node.record, "kind"); let builtin = goose_wire_derive_builtin::semantic_kind(meta, node.record);
        goose_wire_derive_source_map::marker(out, node.record);
        format(out, "recursive fn resume_step_", id, "<E,S>(value: "); parameter(out, graph, meta, id); out.append(", state: S&, depth: i64, doc: E&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {\n");
        format(out, "    if state.frames[depth].kind != ResumeKind.Value || state.frames[depth].location != ", id, " { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"generated input access path changed\"); }\n    if !goose_wire_workspace::work(ws, 1, 0) { return false; }\n    let pc = state.frames[depth].pc;\n");
        if goose_wire_derive_conversion::replaces(side, node.policy, true) { conversion_step(out, graph, plan, meta, side, id); }
        else if goose_wire_derive_capture::kind(meta, node.record) != 0 { out.append("    return resume_members(value, state, depth, doc, ws);\n"); }
        else if builtin == goose_wire_model::SOME || builtin == goose_wire_model::NEWTYPE { option(out, graph, meta, id, builtin); }
        else if builtin == goose_wire_model::MAP || kind == "array" || kind == "slice" { collection(out, graph, meta, id, builtin == goose_wire_model::MAP); }
        else if builtin != 0 || kind == "boolean" || kind == "integer" || kind == "float" { format(out, "    if !write_", id, "(doc, ws, value) { return false; }\n"); pop(out); }
        else if kind == "struct" { format(out, "    return resume_shape_", goose_wire_derive_emit::shape_for(plan, id), "(value, state, depth, doc, ws);\n"); }
        else if kind == "enum" { enum_step(out, graph, plan, meta, side, id); }
        else if kind == "reference" {
            let child, ok = goose_wire_derive_input::integer(meta, node.record, "pointee"); let optional = goose_wire_derive_input::truth(meta, node.record, "optional");
            if optional {
                out.append("    if value == null {\n"); goose_wire_derive_emit::path_begin(out, "reference_path", "Variant", 0, "None");
                out.append("    if !goose_wire_encode::none(doc, ws) { return false; }\n"); pop(out); goose_wire_derive_emit::path_end(out); out.append("    }\n");
                goose_wire_derive_emit::path_begin(out, "reference_path", "Variant", 1, "Some");
            }
            if ok {
                out.append("    if pc == 0 {\n"); if optional { out.append("    if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::SOME, true, 1, 0) { return false; }\n"); } advance(out, 1); out.append("    }\n    if pc == 1 {\n"); push(out, child as u32, 2); out.append("    }\n    if pc == 2 {\n    if state.frames.len > depth + 1 { return "); call(out, child as u32, "value"); out.append("; }\n"); if optional { out.append("    if !goose_wire_encode::end_compound(doc, ws) { return false; }\n"); } pop(out); out.append("    }\n");
            }
            if optional { goose_wire_derive_emit::path_end(out); }
        }
        if goose_wire_derive_conversion::replaces(side, node.policy, true) || builtin == goose_wire_model::SOME || builtin == goose_wire_model::NEWTYPE || builtin == goose_wire_model::MAP || (kind != "struct" && builtin == 0 && kind != "boolean" && kind != "integer" && kind != "float") { out.append("    return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"invalid generated value continuation\");\n"); }
        out.append("}\n\n");
    }
    for shape, index in plan.shapes {
        let node = graph.nodes[shape.type_id];
        if !node.encode_needed || goose_wire_derive_builtin::is_builtin(meta, node.record) ||
           goose_wire_derive_conversion::replaces(side, node.policy, true) ||
           (shape.variant >= 0 && (!goose_wire_derive_enums::enabled(side, shape.policy, true) ||
            goose_wire_derive_input::string(meta, shape.record, "payload") == "unit" ||
            goose_wire_derive_policy::hook(side, shape.policy, "serialize_with").len != 0)) { continue; }
        shape_step(out, graph, plan, meta, side, index as u32);
        if shape.variant >= 0 && !goose_wire_derive_enums::speculative(side, node, shape) &&
           goose_wire_derive_input::member(side, node.policy, "tag") != goose_wire_derive_input::ABSENT {
            shape_step(out, graph, plan, meta, side, index as u32, true);
        }
    }
}
// Scope native projection storage to the codecs this root can actually call.
// This removes unreachable storage, not lifetime dependencies. Within one root,
// borrowed snapshots retain the recorded origin of state.value's component;
// they must not be approximated as borrowing every owning projection sibling.
// Mirror dispatch's policy edges rather than following the nominal graph:
// conversions use their surrogate, and adapters delegate only identity leaves.
fn encoder_scope(graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, root: u32, seen: bool[>..]&, pending: u32[>..]&) -> bool {
    if seen.len == 0 { seen.resize(graph.nodes.len, false); }
    for id in pending { seen[id] = false; }
    pending.resize(0, 0);
    fn add(id: u32) -> bool {
        if id >= graph.nodes.len { return goose_wire_derive_graph::fail(graph, "resume encoder dependency has no resolved compiler type"); }
        if !seen[id] { seen[id] = true; pending.push(id); }
        return true;
    }
    fn bounds(policy: u32) -> bool {
        let bound = goose_wire_derive_input::member(side, policy, "bound");
        let values = goose_wire_derive_input::member(side, bound, "serialize");
        if goose_wire_derive_input::kind(side, values) != goose_wire_model::SEQUENCE { return true; }
        var at = values + 1;
        while at < side.tokens[values].next {
            if !goose_wire_derive_graph::charge(graph) || !add(goose_wire_derive_conversion::type_id(graph, meta, goose_wire_derive_input::text(side, at))) { return false; }
            at = side.tokens[at].next;
        }
        return true;
    }
    if !add(root) { return false; }
    var position: i64 = 0;
    while position < pending.len {
        if !goose_wire_derive_graph::charge(graph) { return false; }
        let id = pending[position]; position++;
        let node = graph.nodes[id];
        if !bounds(node.policy) { return false; }
        if goose_wire_derive_conversion::replaces(side, node.policy, true) {
            if !add(goose_wire_derive_conversion::wire_type(graph, meta, side, id, true)) { return false; }
            continue;
        }
        if goose_wire_derive_capture::kind(meta, node.record) != 0 { continue; }
        let builtin = goose_wire_derive_builtin::semantic_kind(meta, node.record);
        if builtin == goose_wire_model::SOME || builtin == goose_wire_model::NEWTYPE {
            if !add(goose_wire_derive_builtin::argument(meta, node.record, 0, 1)) { return false; }
            continue;
        }
        if builtin == goose_wire_model::MAP {
            let types = goose_wire_derive_builtin::map_types(graph, meta, id);
            if !add(types.key) || !add(types.value) { return false; }
            continue;
        }
        if builtin != 0 { continue; }
        let kind = goose_wire_derive_input::string(meta, node.record, "kind");
        if kind == "struct" || kind == "enum" {
            for shape in plan.shapes {
                if shape.type_id != id || (shape.variant >= 0 && !goose_wire_derive_enums::enabled(side, shape.policy, true)) { continue; }
                if !bounds(shape.policy) { return false; }
                if goose_wire_derive_policy::hook(side, shape.policy, "serialize_with").len != 0 { continue; }
                for i in shape.field_count {
                    if !goose_wire_derive_graph::charge(graph) { return false; }
                    let field = plan.fields[shape.field_start + i];
                    if !field.serialize { continue; }
                    if !bounds(field.policy) { return false; }
                    if field.capture { continue; }
                    if goose_wire_derive_composition::selected(side, field.policy) {
                        // This helper follows delegated codec leaves in either
                        // direction; it does not inspect decode defaults/hooks.
                        if !goose_wire_derive_composition::replay_dependencies(graph, meta, side, field, pending, seen) { return false; }
                    } else if goose_wire_derive_policy::hook(side, field.policy, "serialize_with").len == 0 &&
                              goose_wire_derive_input::string(side, field.policy, "wire").len == 0 {
                        if !add(field.type_id) { return false; }
                    }
                }
            }
        } else {
            for i in node.edge_count {
                if !goose_wire_derive_graph::charge(graph) || !add(graph.edges[node.edge_start + i]) { return false; }
            }
        }
    }
    return true;
}
fn encoders(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) -> bool {
    goose_wire_derive_source_map::clear(out);
    out.append("fn resume_release_scratch<S>(state: S&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {\n    let bytes = state.frames.len as u64 * storage_size(ResumeFrame {}) as u64 + state.flags.len as u64 + state.names.len as u64 * storage_size(ResumeName { 0, 0 }) as u64 + state.name_bytes.len as u64 + state.projection_bytes;\n    if !goose_wire_workspace::release_scratch(ws, bytes, 0) { return false; }\n    state.frames.clear(); state.flags.clear(); state.names.clear(); state.name_bytes.clear();\n    return true;\n}\n");
    var scope: bool[>..] = [];
    var pending: u32[>..] = [];
    for root in graph.roots {
        if !graph.nodes[root].serialize { continue; }
        if !encoder_scope(graph, plan, meta, side, root, scope, pending) { return false; }
        goose_wire_derive_source_map::marker(out, graph.nodes[root].record);
        var symbol: u8[>..] = []; goose_wire_derive_emit::public_name(symbol, graph, meta, root);
        out.append("// JSON checkpoints expose the append-only encoded prefix. Binary backends\n// currently retain encoded-root output until finish; frames are still native.\nroot struct EncodeState_"); out.append(symbol); out.append("<E> {\n    value: "); parameter(out, graph, meta, root);
        out.append(",\n    progress: goose_wire_stream::DrainState = goose_wire_stream::DrainState {},\n    // Scratch keeps offsets/values only. Grow-shrink storage prevents the\n    // frozen input from borrowing these buffers while a resume reclaims them.\n    frames: ResumeFrame[>..<] = [], flags: bool[>..<] = [],\n    names: ResumeName[>..<] = [], name_bytes: u8[>..<] = [], projection_bytes: u64 = 0,\n    state: goose_wire_model::State = goose_wire_model::State.Ready,\n    workspace_id: u64 = 0, workspace_generation: u64 = 0,\n    limits: goose_wire_model::Limits = goose_wire_model::Limits {}, options_id: u64 = 0,\n");
        for id in pending {
            if !goose_wire_derive_conversion::replaces(side, graph.nodes[id].policy, true) { continue; }
            format(out, "    projection_", id, ": ResumeProjection_", id, "[>..] = [],\n");
        }
        out.append("}\n");
        out.append("fn resume_release<E>(state: EncodeState_"); out.append(symbol); out.append("<E>&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {\n    if !resume_release_scratch(state, ws) { return false; }\n");
        for id in pending {
            if goose_wire_derive_conversion::replaces(side, graph.nodes[id].policy, true) { format(out, "    state.projection_", id, ".clear();\n"); }
        }
        out.append("    state.projection_bytes = 0;\n    return true;\n}\n");
        out.append("fn encode_resume_"); out.append(symbol); out.append("<E,S,F>(state: EncodeState_"); out.append(symbol); out.append("<E>&, encoder: E&, ws: goose_wire_workspace::DecodeWorkspace&, sink: goose_wire_stream::SinkLease<S>&, limits: goose_wire_model::Limits) -> goose_wire_stream::DrainStatus {\n");
        out.append("    if state.state == goose_wire_model::State.Ready {\n    if !goose_wire_encode::begin(encoder, ws, limits) { state.state = ws.state; return goose_wire_stream::DrainStatus.Error; }\n    state.workspace_id = ws.identity; state.workspace_generation = ws.generation;\n    state.limits = limits; state.options_id = ws.options_id;\n    state.state = goose_wire_model::State.Active;\n");
        format(out, "    if !resume_push(state, ws, ", root, ") { goose_wire_encode::abort(encoder, ws); state.state = ws.state; return goose_wire_stream::DrainStatus.Error; }\n    }\n");
        out.append("    if state.workspace_id != ws.identity || state.workspace_generation != ws.generation || state.options_id != ws.options_id || state.limits != limits || state.limits != ws.limits || !goose_wire_encode::bound_to(encoder, ws) {\n    goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"generated encoder workspace, owner or options changed\"); return goose_wire_stream::DrainStatus.Error;\n    }\n    if state.state != goose_wire_model::State.Active && state.state != goose_wire_model::State.Suspended && state.state != goose_wire_model::State.Complete {\n    goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"generated encoder is terminal\"); return goose_wire_stream::DrainStatus.Error;\n    }\n    loop {\n    let drained = goose_wire_stream::checkpoint(state.progress, encoder, ws, sink, F);\n    if drained == goose_wire_stream::DrainStatus.NeedOutput { state.state = goose_wire_model::State.Suspended; return drained; }\n    if drained == goose_wire_stream::DrainStatus.Error {\n    resume_release(state, ws); goose_wire_encode::abort(encoder, ws); state.state = ws.state; return drained;\n    }\n    if goose_wire_encode::output_complete(encoder) { state.state = goose_wire_model::State.Complete; return goose_wire_stream::DrainStatus.Complete; }\n    state.state = goose_wire_model::State.Active;\n    var success = false;\n    if state.frames.len == 0 { success = goose_wire_encode::finish(encoder, ws); }\n    else { success = ");
        format(out, "resume_step_", root, "(state.value, state, 0, encoder, ws); }\n");
        out.append("    if !success {\n    if ws.error.category == goose_wire_error::Category.None { goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"generated encoder transition failed without a diagnostic\"); }\n    resume_release(state, ws); goose_wire_encode::abort(encoder, ws); state.state = ws.state;\n    return goose_wire_stream::DrainStatus.Error;\n    }\n    }\n}\n");
        out.append("fn cancel_encode_"); out.append(symbol); out.append("<E>(state: EncodeState_"); out.append(symbol); out.append("<E>&, encoder: E&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {\n    if state.workspace_id != ws.identity || state.workspace_generation != ws.generation || state.options_id != ws.options_id || state.limits != ws.limits || !goose_wire_encode::bound_to(encoder, ws) || (state.state != goose_wire_model::State.Active && state.state != goose_wire_model::State.Suspended) {\n    return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"invalid generated encoder cancellation\");\n    }\n    goose_wire_stream::cancel(state.progress, ws);\n    if !resume_release(state, ws) { state.state = ws.state; return false; }\n    goose_wire_encode::abort(encoder, ws);\n    state.state = goose_wire_model::State.Cancelled;\n    return false;\n}\n\n");
    }
    return true;
}
fn selected_format(side: goose_wire_tape::DocumentOwner&, name: const u8[:]) -> bool {
    let formats = goose_wire_derive_input::member(side, 0, "formats");
    if formats == goose_wire_derive_input::ABSENT { return false; }
    var at = formats + 1;
    while at < side.tokens[formats].next {
        if goose_wire_derive_input::text(side, at) == name { return true; }
        at = side.tokens[at].next;
    }
    return false;
}
fn decoder_state(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, root: u32, owned: bool) {
    goose_wire_derive_source_map::marker(out, graph.nodes[root].record);
    var symbol: u8[>..] = []; goose_wire_derive_emit::public_name(symbol, graph, meta, root);
    out.append("// Atomic typed decoding retains the validated root, then constructs once.\n// Value borrows caller state. Borrowed text/bytes use the explicit caller's\n// grow-only retained owner, never a slice of parser/document scratch.\n");
    out.append("enum DecodePoll_"); out.append(symbol); out.append(" { NeedInput { consumed: u64 }, Value { consumed: u64, value: "); goose_wire_derive_emit::type_name(out, graph, meta, root); out.append("& }, Error { consumed: u64, error: goose_wire_error::Error } }\n");
    out.append("root struct DecodeState_"); out.append(symbol); out.append("<P> {\n    parser: P&,\n    descriptor: goose_wire_descriptor::DescriptorGraph? = null,\n");
    if goose_wire_derive_input::string(meta, graph.nodes[root].record, "kind") == "array" {
        out.append("    construction: goose_wire_workspace::Mark = goose_wire_workspace::Mark { 0, 0, 0, 0, 0, 0, 0, 0 },\n");
    }
    if graph.nodes[root].decode_borrows { out.append("    retained_id: u64 = 0, retained_epoch: u64 = 0,\n"); }
    if owned { out.append("    target: "); goose_wire_derive_emit::type_name(out, graph, meta, root); out.append("&,\n    outcomes: UpdateOutcome..[>..] = [],\n"); }
    else { out.append("    outcomes: Outcome_"); out.append(symbol); out.append("..[>..] = [],\n"); }
    out.append("    state: goose_wire_model::State = goose_wire_model::State.Ready,\n    generation: u64 = 0, operation: u64 = 0,\n    workspace_id: u64 = 0, workspace_generation: u64 = 0,\n    codec_id: u64 = 0, codec_generation: u64 = 0, codec_options_id: u64 = 0,\n    owner_id: u64 = 0, owner_epoch: u64 = 0, options_id: u64 = 0,\n    limits: goose_wire_model::Limits = goose_wire_model::Limits {}, codec_limits: goose_wire_model::Limits = goose_wire_model::Limits {},\n    exact: bool = true, saved_exact: bool = true,\n    source: goose_wire_model::Format = goose_wire_model::Format.Model\n}\n");
    // Keep syntax-owner mutation outside the state that will retain the native
    // outcome. Stored owner references otherwise merge their projected roots
    // with state during lifetime checking (MayAliasRoots, implementation §5.2).
    out.append("fn decode_construct_"); out.append(symbol);
    out.append("(document: goose_wire_tape::DocumentOwner&, parsews: goose_wire_workspace::DecodeWorkspace&, codecws: goose_wire_workspace::DecodeWorkspace&");
    if owned { out.append(", target: "); goose_wire_derive_emit::type_name(out, graph, meta, root); out.push('&'); }
    if graph.nodes[root].decode_borrows { out.append(", retained: goose_wire_borrowed::RetainedTextOwner&"); }
    out.append(") -> "); out.append(if owned { "UpdateOutcome" } else { "Outcome_" }); if !owned { out.append(symbol); }
    out.append(".. {\n    let outcome = decode_");
    if graph.nodes[root].decode_borrows { out.append("retained_"); }
    if owned { out.append("into_"); }
    out.append(symbol); out.append("(goose_wire_tape::root(document), ");
    if owned { out.append("target, "); }
    if graph.nodes[root].decode_borrows { out.append("retained, "); }
    out.append("codecws);\n");
    if owned || (graph.nodes[root].ownership & 6) == 0 {
        out.append("    if !goose_wire_tape::reset(document, parsews) && codecws.error.category == goose_wire_error::Category.None {\n    return ");
        out.append(if owned { "UpdateOutcome" } else { "Outcome_" }); if !owned { out.append(symbol); }
        out.append(".Error { error: copy(parsews.error) };\n    }\n");
    }
    out.append("    return outcome;\n}\n");
    out.append("fn decode_poll_"); out.append(symbol); out.append("<P>(state: DecodeState_"); out.append(symbol); out.append("<P>&, codecws: goose_wire_workspace::DecodeWorkspace&, consumed: u64) -> DecodePoll_"); out.append(symbol); out.append(".. {\n    for &outcome in state.outcomes {\n    match outcome {\n    ");
    out.append(if owned { "Value" } else { "Value &payload" }); out.append(" => { return DecodePoll_"); out.append(symbol); out.append(".Value { consumed: consumed, value: "); out.append(if owned { "state.target" } else { "payload.value" }); out.append(" }; },\n    Error &failed => { return DecodePoll_"); out.append(symbol); out.append(".Error { consumed: consumed, error: copy(failed.error) }; },\n    }\n    }\n    goose_wire_workspace::fail(codecws, goose_wire_error::Category.InternalInvariant, 0, \"generated decoder has no terminal outcome\");\n    return DecodePoll_"); out.append(symbol); out.append(".Error { consumed: consumed, error: copy(codecws.error) };\n}\n");
    if graph.nodes[root].decode_borrows {
        out.append("fn decode_retained_binding_"); out.append(symbol); out.append("<P>(state: DecodeState_"); out.append(symbol); out.append("<P>&, retained: goose_wire_borrowed::RetainedTextOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {\n    return goose_wire_borrowed::context_valid(goose_wire_borrowed::Context.Retained { retained, state.retained_id, state.retained_epoch }, ws);\n}\n");
    }
    out.append("fn decode_binding_"); out.append(symbol); out.append("<P>(state: DecodeState_"); out.append(symbol); out.append("<P>&, document: goose_wire_tape::DocumentOwner&, codecws: goose_wire_workspace::DecodeWorkspace&");
    if graph.nodes[root].decode_borrows { out.append(", retained: goose_wire_borrowed::RetainedTextOwner&"); }
    out.append(", ws: goose_wire_workspace::DecodeWorkspace&, source: goose_wire_model::Format");
    if graph.nodes[root].decode_borrows { out.append(", check_retained: bool = true"); }
    out.append(") -> bool {\n    return state.operation == state.generation && state.workspace_id == ws.identity && state.workspace_generation == ws.generation && state.owner_id == document.identity && state.owner_epoch == document.epoch && state.options_id == ws.options_id && state.limits == ws.limits && state.codec_id == codecws.identity && state.codec_generation == codecws.generation && state.codec_options_id == codecws.options_id && state.codec_limits == codecws.limits && state.exact == state.saved_exact && state.parser.exact == state.saved_exact && state.source == source");
    if graph.nodes[root].decode_borrows { out.append(" && state.retained_id == retained.identity && (!check_retained || decode_retained_binding_"); out.append(symbol); out.append("(state, retained, ws))"); }
    out.append(";\n}\n");
}
fn decoder_format(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, root: u32, name: const u8[:], parser: const u8[:], source: const u8[:], owned: bool) {
    let sequence = goose_wire_derive_input::string(meta, graph.nodes[root].record, "kind") == "array";
    goose_wire_derive_source_map::marker(out, graph.nodes[root].record);
    var symbol: u8[>..] = []; goose_wire_derive_emit::public_name(symbol, graph, meta, root);
    var outcome: u8[>..] = [];
    if owned { outcome.append("UpdateOutcome"); } else { outcome.append("Outcome_"); outcome.append(symbol); }
    let postcard = name == "postcard"; let json = name == "json";
    out.append("fn begin_decode_"); out.append(name); out.push('_'); out.append(symbol); out.append("(state: DecodeState_"); out.append(symbol); out.push('<'); out.append(parser); out.append("::Parser>&, document: goose_wire_tape::DocumentOwner&, codecws: goose_wire_workspace::DecodeWorkspace&");
    if graph.nodes[root].decode_borrows { out.append(", retained: goose_wire_borrowed::RetainedTextOwner&"); }
    out.append(", ws: goose_wire_workspace::DecodeWorkspace&");
    if postcard { out.append(", graph: goose_wire_descriptor::DescriptorGraph&"); }
    out.append(", exact: bool = true");
    if name == "msgpack" { out.append(", options: goose_wire_msgpack::Options = goose_wire_msgpack::Options {}"); }
    out.append(") -> bool {\n    if state.state != goose_wire_model::State.Ready || codecws.state != goose_wire_model::State.Ready || codecws.identity == ws.identity {\n    return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"generated decoding requires ready independent workspaces\");\n    }\n");
    if sequence {
        out.append("    if codecws.slots.len != 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"array construction requires empty slots\"); }\n    state.construction = goose_wire_workspace::mark(codecws);\n");
    }
    if graph.nodes[root].decode_borrows {
        out.append("    state.retained_id = retained.identity; state.retained_epoch = retained.epoch;\n    if !decode_retained_binding_"); out.append(symbol); out.append("(state, retained, ws) { state.state = ws.state; return false; }\n");
    }
    if postcard { out.append("    state.descriptor .= graph;\n"); }
    out.append("    if !"); out.append(parser); out.append("::begin(state.parser, ");
    if postcard { out.append("graph, descriptor_"); out.append(symbol); out.append("(), "); }
    out.append("document, ws, exact");
    if json { out.append(", false"); }
    if name == "msgpack" { out.append(", options"); }
    out.append(") { state.state = ws.state; return false; }\n    state.operation = state.generation;\n    state.workspace_id = ws.identity; state.workspace_generation = ws.generation;\n    state.codec_id = codecws.identity; state.codec_generation = codecws.generation; state.codec_options_id = codecws.options_id;\n    state.owner_id = document.identity; state.owner_epoch = document.epoch;\n    state.options_id = ws.options_id; state.limits = ws.limits; state.codec_limits = codecws.limits;\n    state.exact = exact; state.saved_exact = exact;\n    state.source = goose_wire_model::Format."); out.append(source); out.append(";\n    state.state = goose_wire_model::State.Active;\n    return true;\n}\n");
    out.append("fn feed_decode_"); out.append(name); out.push('_'); out.append(symbol); out.append("(state: DecodeState_"); out.append(symbol); out.push('<'); out.append(parser); out.append("::Parser>&, input: const u8[:], final: bool, document: goose_wire_tape::DocumentOwner&, codecws: goose_wire_workspace::DecodeWorkspace&");
    if graph.nodes[root].decode_borrows { out.append(", retained: goose_wire_borrowed::RetainedTextOwner&"); }
    out.append(", ws: goose_wire_workspace::DecodeWorkspace&");
    if postcard { out.append(", graph: goose_wire_descriptor::DescriptorGraph&"); }
    out.append(") -> DecodePoll_"); out.append(symbol); out.append(".. {\n");
    if postcard { out.append("    if state.descriptor .!= graph {\n    goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"generated decoder descriptor owner changed\");\n    return DecodePoll_"); out.append(symbol); out.append(".Error { consumed: 0, error: copy(ws.error) };\n    }\n"); }
    out.append("    if !decode_binding_"); out.append(symbol); out.append("(state, document, codecws, "); if graph.nodes[root].decode_borrows { out.append("retained, "); } out.append("ws, goose_wire_model::Format."); out.append(source); out.append(") {\n    goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"generated decoder owner or options changed\");\n    return DecodePoll_"); out.append(symbol); out.append(".Error { consumed: 0, error: copy(ws.error) };\n    }\n    if state.state == goose_wire_model::State.Complete || state.state == goose_wire_model::State.Failed || state.state == goose_wire_model::State.Cancelled { return decode_poll_"); out.append(symbol); out.append("(state, codecws, 0); }\n    if state.state != goose_wire_model::State.Active && state.state != goose_wire_model::State.Suspended {\n    goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"generated decoder was not begun\");\n    return DecodePoll_"); out.append(symbol); out.append(".Error { consumed: 0, error: copy(ws.error) };\n    }\n    let result = "); out.append(parser); out.append("::feed(state.parser, input, final, ");
    if postcard { out.append("graph, "); }
    out.append("document, ws);\n");
    if sequence {
        var bounds = goose_wire_descriptor::TypeDescriptor { root, goose_wire_model::SEQUENCE };
        goose_wire_derive_descriptors::bounds(bounds, meta, graph.nodes[root].record);
        format(out, "    codecws.format = ws.format;\n    if result.status != ", parser, "::Status.Error && !goose_wire_decode::stage_sequence(document, ws, codecws, ", bounds.max_length, ") {\n");
        format(out, "    ws.error = codecws.error; ws.state = codecws.state;\n    if result.status == ", parser, "::Status.NeedInput && !goose_wire_workspace::restore(ws, state.parser.saved) { state.state = ws.state; }\n    }\n");
    }
    format(out, "    if result.status == ", parser, "::Status.NeedInput && ws.error.category == goose_wire_error::Category.None {\n    state.state = goose_wire_model::State.Suspended;\n    return DecodePoll_", symbol, ".NeedInput { consumed: result.consumed };\n    }\n    if result.status == ", parser, "::Status.Error || ws.error.category != goose_wire_error::Category.None {\n");
    if sequence { out.append("    if !goose_wire_workspace::restore(codecws, state.construction) { ws.state = codecws.state; }\n"); }
    out.append("    state.state = ws.state;\n    goose_wire_tape::reset(document, ws); state.owner_epoch = document.epoch;\n    state.outcomes.push("); out.append(outcome); out.append(".Error { error: copy(ws.error) });\n    return decode_poll_"); out.append(symbol); out.append("(state, codecws, result.consumed);\n    }\n    state.outcomes.push(decode_construct_"); out.append(symbol); out.append("(document, ws, codecws");
    if owned { out.append(", state.target"); }
    if graph.nodes[root].decode_borrows { out.append(", retained"); }
    out.append("));\n    state.state = codecws.state;\n    state.codec_options_id = codecws.options_id;\n");
    if sequence {
        out.append("    if !goose_wire_workspace::restore(codecws, state.construction) { state.state = codecws.state; return DecodePoll_"); out.append(symbol); out.append(".Error { consumed: result.consumed, error: copy(codecws.error) }; }\n");
    }
    out.append("    state.owner_epoch = document.epoch;\n");
    if owned || (graph.nodes[root].ownership & 6) == 0 { out.append("    if ws.error.category != goose_wire_error::Category.None && codecws.error.category == goose_wire_error::Category.None { state.state = ws.state; }\n"); }
    out.append("    return decode_poll_"); out.append(symbol); out.append("(state, codecws, result.consumed);\n}\n");
    out.append("fn cancel_decode_"); out.append(name); out.push('_'); out.append(symbol); out.append("(state: DecodeState_"); out.append(symbol); out.push('<'); out.append(parser); out.append("::Parser>&, document: goose_wire_tape::DocumentOwner&, codecws: goose_wire_workspace::DecodeWorkspace&");
    if graph.nodes[root].decode_borrows { out.append(", retained: goose_wire_borrowed::RetainedTextOwner&"); }
    out.append(", ws: goose_wire_workspace::DecodeWorkspace&");
    if postcard { out.append(", graph: goose_wire_descriptor::DescriptorGraph&"); }
    out.append(") -> bool {\n    if !decode_binding_"); out.append(symbol); out.append("(state, document, codecws, "); if graph.nodes[root].decode_borrows { out.append("retained, "); } out.append("ws, goose_wire_model::Format."); out.append(source);
    if graph.nodes[root].decode_borrows { out.append(", false"); }
    out.append(") || (state.state != goose_wire_model::State.Active && state.state != goose_wire_model::State.Suspended) {\n    return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"invalid generated decoder cancellation\");\n    }\n");
    if postcard { out.append("    if state.descriptor .!= graph { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"generated decoder descriptor owner changed\"); }\n"); }
    if graph.nodes[root].decode_borrows {
        out.append("    // An expired result owner must not strand unfinished syntax scratch.\n    if !decode_retained_binding_"); out.append(symbol); out.append("(state, retained, ws) { state.state = ws.state; }\n");
    }
    if sequence { out.append("    if !goose_wire_workspace::restore(codecws, state.construction) { state.state = codecws.state; return false; }\n"); }
    if json {
        out.append("    goose_wire_json::fail(state.parser, document, ws, goose_wire_error::Category.Cancelled, \"generated decoding cancelled\");\n    if !goose_wire_workspace::restore(ws, state.parser.saved) { return false; }\n");
    } else { out.append("    "); out.append(parser); out.append("::cancel(state.parser, "); if postcard { out.append("graph, "); } out.append("document, ws);\n"); }
    out.append("    state.outcomes.push("); out.append(outcome); out.append(".Error { error: copy(ws.error) });\n    state.state = ws.state;\n    if !goose_wire_tape::reset(document, ws) { return false; }\n    state.owner_epoch = document.epoch;\n    return false;\n}\n\n");
}
fn decoders(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) {
    for root in graph.roots {
        if !graph.nodes[root].deserialize { continue; }
        let owned = goose_wire_derive_conversion::caller_owned(graph, meta, side, root);
        decoder_state(out, graph, meta, root, owned);
        if selected_format(side, "json") { decoder_format(out, graph, meta, root, "json", "goose_wire_json", "JSON", owned); }
        if selected_format(side, "cbor") { decoder_format(out, graph, meta, root, "cbor", "goose_wire_cbor_stream", "CBOR", owned); }
        if selected_format(side, "msgpack") { decoder_format(out, graph, meta, root, "msgpack", "goose_wire_msgpack_stream", "MessagePack", owned); }
        if selected_format(side, "postcard") { decoder_format(out, graph, meta, root, "postcard", "goose_wire_postcard_stream", "Postcard", owned); }
    }
}
fn emit(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) -> bool {
    goose_wire_derive_source_map::clear(out);
    let runtime_crate = goose_wire_derive_policy::crate_name(graph, side);
    var captured = false;
    for node in graph.nodes { if node.encode_needed && goose_wire_derive_capture::kind(meta, node.record) != 0 { captured = true; } }
    for shape in plan.shapes {
        if !graph.nodes[shape.type_id].encode_needed { continue; }
        for i in shape.field_count { let field = plan.fields[shape.field_start + i]; if field.capture && field.serialize { captured = true; } }
    }
    if captured { format(out, "import ", runtime_crate, ".capture;\n"); }
    format(out, "import ", runtime_crate, ".stream;\n");
    for root in graph.roots {
        if graph.nodes[root].deserialize && (graph.nodes[root].decode_borrows || item_root(graph, meta, side, root)) { format(out, "import ", runtime_crate, ".borrowed;\n"); break; }
    }
    if selected_format(side, "json") { format(out, "import ", runtime_crate, ".json_format;\nimport ", runtime_crate, ".json_items;\n"); }
    if selected_format(side, "cbor") || selected_format(side, "msgpack") || selected_format(side, "postcard") {
        format(out, "import ", runtime_crate, ".binary_items;\n");
    }
    if selected_format(side, "cbor") { format(out, "import ", runtime_crate, ".cbor_stream;\n"); }
    if selected_format(side, "msgpack") { format(out, "import ", runtime_crate, ".msgpack;\nimport ", runtime_crate, ".msgpack_stream;\n"); }
    if selected_format(side, "postcard") { format(out, "import ", runtime_crate, ".postcard_stream;\n"); }
    runtime(out);
    if captured { capture_runtime(out); }
    if !projections(out, graph, plan, meta, side) { return false; }
    counts(out, graph, plan, meta, side);
    steps(out, graph, plan, meta, side);
    compositions(out, graph, plan, meta, side);
    if !encoders(out, graph, plan, meta, side) { return false; }
    decoders(out, graph, meta, side);
    for name in ["json", "cbor", "msgpack", "postcard"] {
        if selected_format(side, name) { array_items(out, graph, meta, side, name); }
    }
    goose_wire_derive_source_map::clear(out);
    return true;
}
// Resume inputs are readonly. Retained views must use readonly slots even when
// the callable's result shape is const-generic; owned results stay owned.
fn projection_type(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, callable: u32) {
    let result = goose_wire_derive_conversion::item_type(graph, meta, callable, "results", 0);
    let kind = goose_wire_derive_input::string(meta, graph.nodes[result].record, "kind");
    if kind == "reference" || kind == "slice" { parameter(out, graph, meta, result); }
    else { goose_wire_derive_emit::type_name(out, graph, meta, result); }
}
fn projections(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) -> bool {
    for node, id in graph.nodes {
        if !node.encode_needed || !goose_wire_derive_conversion::replaces(side, node.policy, true) { continue; }
        goose_wire_derive_source_map::marker(out, node.record);
        let wire = goose_wire_derive_conversion::wire_type(graph, meta, side, id as u32, true);
        format(out, "struct ResumeProjection_", id, " {\n");
        if !goose_wire_derive_conversion::has(side, node.policy, "remote") {
            let callable = goose_wire_derive_conversion::resolved_call(graph, meta, side, id as u32, true);
            if callable == goose_wire_derive_input::ABSENT { return false; }
            out.append("    value: "); projection_type(out, graph, meta, callable); out.append(",\n}\n");
            continue;
        }
        let shape = plan.shapes[goose_wire_derive_emit::shape_for(plan, wire)];
        for i in shape.field_count {
            let field = plan.fields[shape.field_start + i]; if !field.serialize { continue; }
            let getter = goose_wire_derive_conversion::getter_record(graph, meta, side, id as u32, field.record);
            if getter == goose_wire_derive_input::ABSENT { return false; }
            out.append("    "); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.append(": ");
            projection_type(out, graph, meta, getter); out.append(",\n");
        }
        out.append("}\n");
    }
    for node, id in graph.nodes {
        if node.encode_needed && goose_wire_derive_conversion::replaces(side, node.policy, true) {
            projection_capture(out, graph, plan, meta, side, id as u32);
        }
    }
    return true;
}
// This is a nonrecursive leaf: getters and projection construction finish
// before dispatch enters another resume step. Fixed aggregate literals still
// store reference fields while being constructed, even as a push argument, so
// that construction must not belong to the recursive dispatch activation.
fn projection_capture(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32) {
    let node = graph.nodes[id]; let remote = goose_wire_derive_conversion::has(side, node.policy, "remote");
    let wire = goose_wire_derive_conversion::wire_type(graph, meta, side, id, true);
    let shape_index = goose_wire_derive_emit::shape_for(plan, wire);
    goose_wire_derive_source_map::marker(out, node.record);
    format(out, "fn resume_capture_", id, "<S>(value: "); parameter(out, graph, meta, id);
    out.append(", state: S&, depth: i64, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {\n");
    if remote {
        let shape = plan.shapes[shape_index];
        for i in shape.field_count {
            let field = plan.fields[shape.field_start + i]; if !field.serialize { continue; }
            let getter = goose_wire_derive_conversion::getter_record(graph, meta, side, id, field.record);
            goose_wire_derive_source_map::marker(out, field.record);
            format(out, "    let capture_path_", i, " = ws.path.len;\n    if !model_path(ws, goose_wire_error::SegmentKind.Field, ", field.index, ", "); goose_wire_derive_input::literal(out, goose_wire_derive_input::string(meta, field.record, "name"));
            format(out, ") { return false; }\n    defer model_path_pop(ws, capture_path_", i, ");\n");
            goose_wire_derive_conversion::callback_guard(out);
            format(out, "    let capture_", i, if goose_wire_derive_conversion::reference_result(graph, meta, getter) { " .= " } else { " = " });
            goose_wire_derive_conversion::getter(out, graph, meta, side, id, field.record, "value"); out.append(";\n");
            out.append("    if ws.error.category != goose_wire_error::Category.None { return false; }\n"); format(out, "    model_path_pop(ws, capture_path_", i, ");\n");
        }
    } else { goose_wire_derive_conversion::callback_guard(out); }
    // Build directly into the caller's pool; retain no owning intermediate.
    // Keep this destination a direct root component. The compiler follows its
    // recorded source through stored input references, including rebinding;
    // folding pools into one holder would erase independent storage identity.
    format(out, "    state.frames[depth].index = state.projection_", id, ".len;\n    let projected .= state.projection_", id, ".push(ResumeProjection_", id, " {\n");
    if remote {
        let shape = plan.shapes[shape_index];
        for i in shape.field_count {
            let field = plan.fields[shape.field_start + i]; if !field.serialize { continue; }
            out.append("    "); out.append(goose_wire_derive_input::string(meta, field.record, "name")); out.append(": ");
            format(out, "capture_", i, ",\n");
        }
    } else {
        out.append("    value: ");
        goose_wire_derive_conversion::name(out, meta, goose_wire_derive_conversion::resolved_call(graph, meta, side, id, true));
        out.append("("); out.append(if goose_wire_derive_input::string(side, goose_wire_derive_conversion::rule(side, node.policy, true), "ownership") == "copy" { "copy(value)" } else { "value" }); out.append("),\n");
    }
    out.append("    });\n    let retained = storage_size(projected) as u64;\n    if !goose_wire_workspace::reserve(ws, retained, 0) { return false; }\n    state.frames[depth].capture_bytes = retained;\n    state.projection_bytes += retained;\n");
    out.append("    return true;\n}\n\n");
}
fn conversion_step(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32) {
    let node = graph.nodes[id]; let remote = goose_wire_derive_conversion::has(side, node.policy, "remote");
    let wire = goose_wire_derive_conversion::wire_type(graph, meta, side, id, true);
    let shape_index = goose_wire_derive_emit::shape_for(plan, wire);
    format(out, "    if pc == 0 {\n    if !resume_capture_", id, "(value, state, depth, ws) { return false; }\n");
    advance(out, 1); out.append("    }\n    if pc == 1 {\n"); push(out, if remote { graph.nodes.len as u32 + shape_index } else { wire }, 2, false, remote);
    out.append("    }\n    if pc == 2 {\n    if state.frames.len > depth + 1 {\n");
    format(out, "    for &projected, index in state.projection_", id, " {\n    if index == state.frames[depth].index { return ");
    if remote { format(out, "resume_shape_", shape_index, "(projected, state, depth + 1, doc, ws)"); }
    else { call(out, wire, "projected.value"); }
    out.append("; }\n    }\n    return goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, \"missing retained conversion projection\");\n    }\n    let retained = state.frames[depth].capture_bytes;\n    if !goose_wire_workspace::release_scratch(ws, retained, 0) { return false; }\n    state.projection_bytes -= retained;\n");
    // Dispatch has unwound and every descendant frame has retired before its
    // parent's projection is popped. Do not retain until root completion or
    // replay the projection/getters to reconstruct an already captured value.
    format(out, "    state.projection_", id, ".pop_n(1);\n"); pop(out); out.append("    }\n");
}
fn item_root(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, root: u32) -> bool {
    let node = graph.nodes[root];
    return node.deserialize && goose_wire_derive_input::string(meta, node.record, "kind") == "array" &&
        !goose_wire_derive_conversion::replaces(side, node.policy, false);
}
fn array_items(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, name: const u8[:]) {
    let module = if name == "json" { "goose_wire_json_items" } else { "goose_wire_binary_items" };
    for root in graph.roots {
        let node = graph.nodes[root];
        if !item_root(graph, meta, side, root) { continue; }
        var bounds = goose_wire_descriptor::TypeDescriptor { root, goose_wire_model::SEQUENCE };
        goose_wire_derive_descriptors::bounds(bounds, meta, node.record);
        let child, ok = goose_wire_derive_input::integer(meta, node.record, "element"); if !ok { continue; }
        var symbol: u8[>..] = []; goose_wire_derive_emit::public_name(symbol, graph, meta, root);
        goose_wire_derive_source_map::marker(out, node.record);
        format(out, "// Explicit prefix-commit API: retains only the largest unfinished item.\nfn feed_decode_", name, "_items_", symbol, "<S,F>(visitor: ", module, "::Visitor");
        if name != "json" { format(out, "<goose_wire_", name, "_stream::Parser>"); }
        out.append("&, input: const u8[:], final: bool, ");
        if name == "postcard" { out.append("graph: goose_wire_descriptor::DescriptorGraph&, "); }
        out.append("parserdoc: goose_wire_tape::DocumentOwner&, parsews: goose_wire_workspace::DecodeWorkspace&, itemdoc: goose_wire_tape::DocumentOwner&, itemws: goose_wire_workspace::DecodeWorkspace&, ");
        if node.decode_borrows { out.append("retained: goose_wire_borrowed::RetainedTextOwner&, "); }
        format(out, "state: S&) -> ", module, "::FeedResult {\n");
        if name == "postcard" {
            format(out, "    if visitor.parser.root_type != descriptor_", symbol, "() {\n    goose_wire_workspace::fail(parsews, goose_wire_error::Category.APIState, visitor.parser.offset, \"wrong Postcard array descriptor\");\n    return goose_wire_binary_items::FeedResult { 0, goose_wire_binary_items::Status.Error, visitor.count };\n    }\n");
        }
        out.append("    fn "); out.append(if node.decode_borrows { "visit_item" } else { "item" }); out.append("<ItemState>(state: ItemState&, value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&");
        if node.decode_borrows { out.append(", retention: goose_wire_borrowed::RetentionMark, published: bool&"); }
        out.append(") -> bool {\n    fn failure() { goose_wire_decode::decorate_error(value, ws); return false from "); out.append(if node.decode_borrows { "visit_item" } else { "item" }); out.append("; }\n    let result_before = ws.accounting.result_bytes;\n    let item_path_mark = ws.path.len;\n    if !model_path(ws, goose_wire_error::SegmentKind.Index, visitor.count, \"\") { return false; }\n    defer model_path_pop(ws, item_path_mark);\n");
        if bounds.max_length != 0xFFFFFFFFFFFFFFFF {
            format(out, "    if visitor.count >= ", bounds.max_length, " { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"array extent exceeded\"); failure(); }\n");
        }
        if node.decode_borrows { out.append("    let borrowing = goose_wire_borrowed::Context.Retained { retained, retained.identity, retained.epoch };\n"); }
        else { out.append("    let borrowing = goose_wire_borrowed::Context.None;\n"); }
        out.append("    let cursor, made = goose_wire_decode::make(value, ws, borrowing);\n    if !made { return false; }\n    let decoded = ");
        format(out, "read_", child, "(cursor, ws, borrowing, failure);\n");
        out.append("    if !goose_wire_decode::complete(cursor, ws) { return false; }\n    if ws.accounting.result_bytes < result_before { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"typed item result accounting changed\"); }\n    let result_bytes = ws.accounting.result_bytes - result_before;\n");
        if node.decode_borrows {
            out.append("    let external_bytes, measured = goose_wire_borrowed::retained_delta(borrowing, retention, ws);\n    if !measured { return false; }\n    if external_bytes > result_bytes { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"typed item retained allocation was not charged\"); }\n    if !goose_wire_borrowed::publish(borrowing, retention, ws) { return false; }\n    published = true;\n");
        }
        out.append("    let accepted = F(state, decoded, ws);\n");
        if node.decode_borrows { out.append("    let valid = goose_wire_borrowed::context_valid(borrowing, ws);\n"); }
        out.append("    if !goose_wire_workspace::release_result(ws, result_bytes"); if node.decode_borrows { out.append(" - external_bytes"); } out.append(", 0) { return false; }\n    return accepted"); if node.decode_borrows { out.append(" && valid"); } out.append(";\n    }\n");
        if node.decode_borrows {
            out.append("    fn item<ItemState>(state: ItemState&, value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {\n    let result_before = ws.accounting.result_bytes;\n    let borrowing = goose_wire_borrowed::Context.Retained { retained, retained.identity, retained.epoch };\n    let retention, marked = goose_wire_borrowed::publication_checkpoint(borrowing, ws);\n    if !marked { return false; }\n    var published = false;\n    let accepted = visit_item(state, value, ws, retention, published);\n    if !published {\n    // Child locals and their borrowed slices have left scope before rewind.\n    if !goose_wire_borrowed::rollback(borrowing, retention, ws) { return false; }\n    if ws.accounting.result_bytes < result_before { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"failed typed item result accounting changed\"); }\n    if !goose_wire_workspace::release_result(ws, ws.accounting.result_bytes - result_before, 0) { return false; }\n    }\n    return accepted;\n    }\n");
        }
        format(out, "    let result = ", module, "::feed(visitor, input, final, ", if name == "postcard" { "graph, " } else { "" }, "parserdoc, parsews, itemdoc, itemws, state, item);\n");
        if bounds.min_length != 0 {
            format(out, "    if result.status == ", module, "::Status.ValueComplete && result.count < ", bounds.min_length, " {\n    goose_wire_workspace::fail(parsews, goose_wire_error::Category.InvalidLength, visitor.parser.offset, \"array shorter than fixed extent\");\n    visitor.state = parsews.state;\n    return ", module, "::FeedResult { result.consumed, ", module, "::Status.Error, result.count };\n    }\n");
        }
        out.append("    return result;\n}\n");
    }
}
fn composition_call(out: u8[>..]&, field: u32, at: u32, expression: const u8[:]) {
    format(out, "resume_composition_", field, "_", at, "("); out.append(expression); out.append(", state, depth + 1, doc, ws)");
}
fn composition_push(out: u8[>..]&, field: u32, at: u32, pc: u32) {
    format(out, "    state.frames[depth].pc = ", pc, ";\n    return resume_push(state, ws, ", at, ", false, -1, -1, ResumeKind.Composition, ", field, ");\n");
}
fn child_call(out: u8[>..]&, type_id: u32, expression: const u8[:], field: u32, at: u32) {
    if field == goose_wire_derive_input::ABSENT { call(out, type_id, expression); }
    else { composition_call(out, field, at, expression); }
}
fn child_push(out: u8[>..]&, type_id: u32, pc: u32, field: u32, at: u32) {
    if field == goose_wire_derive_input::ABSENT { push(out, type_id, pc); }
    else { composition_push(out, field, at, pc); }
}
struct CompositionVisit { field: u32, at: u32, type_id: u32 }
fn compositions(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) {
    var pending: CompositionVisit[>..] = [];
    for shape in plan.shapes {
        if !graph.nodes[shape.type_id].encode_needed || goose_wire_derive_conversion::replaces(side, graph.nodes[shape.type_id].policy, true) || (shape.variant >= 0 && !goose_wire_derive_enums::enabled(side, shape.policy, true)) { continue; }
        for i in shape.field_count {
            let field = plan.fields[shape.field_start + i];
            if field.serialize && goose_wire_derive_composition::selected(side, field.policy) {
                pending.push(CompositionVisit { field.record, goose_wire_derive_composition::child(side, field.policy, "as"), field.type_id });
            }
        }
    }
    var position: i64 = 0;
    while position < pending.len {
        let visit = pending[position]; position++;
        let kind = goose_wire_derive_composition::kind(side, visit.at);
        let record = graph.nodes[visit.type_id].record;
        if kind == "sequence" || kind == "optional" || kind == "tagged_option" {
            pending.push(CompositionVisit { visit.field, goose_wire_derive_composition::child(side, visit.at), if kind == "sequence" { goose_wire_derive_composition::element(graph, meta, visit.type_id) } else { goose_wire_derive_builtin::argument(meta, record, 0, 1) } });
        } else if kind == "map" {
            let types = goose_wire_derive_builtin::map_types(graph, meta, visit.type_id);
            pending.push(CompositionVisit { visit.field, goose_wire_derive_composition::child(side, visit.at, "key"), types.key });
            pending.push(CompositionVisit { visit.field, goose_wire_derive_composition::child(side, visit.at, "value"), types.value });
        } else if kind == "tuple" {
            let fields = goose_wire_derive_input::member(meta, record, "fields");
            var field = fields + 1; var item = goose_wire_derive_composition::child(side, visit.at, "items") + 1;
            while field < meta.tokens[fields].next {
                let target, ok = goose_wire_derive_input::integer(meta, field, "type");
                if ok { pending.push(CompositionVisit { visit.field, item, target as u32 }); }
                field = meta.tokens[field].next; item = side.tokens[item].next;
            }
        } else if kind == "text_or_binary" {
            pending.push(CompositionVisit { visit.field, goose_wire_derive_composition::child(side, visit.at, "text"), visit.type_id });
            pending.push(CompositionVisit { visit.field, goose_wire_derive_composition::child(side, visit.at, "binary"), visit.type_id });
        }
        composition_step(out, graph, meta, side, visit);
    }
}
fn composition_tuple(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, visit: CompositionVisit) {
    let fields = goose_wire_derive_input::member(meta, graph.nodes[visit.type_id].record, "fields");
    format(out, "    if pc == 0 {\n    if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::TUPLE, true, ", meta.tokens[fields].c, ", 0) { return false; }\n");
    advance(out, 1); out.append("    }\n");
    var field = fields + 1; var item = goose_wire_derive_composition::child(side, visit.at, "items") + 1;
    var pc: u32 = 1;
    while field < meta.tokens[fields].next {
        format(out, "    if pc == ", pc, " {\n");
        goose_wire_derive_emit::path_begin(out, "tuple_path", "Index", ((pc - 1) / 2) as u64, goose_wire_derive_input::string(meta, field, "name"));
        composition_push(out, visit.field, item, pc + 1); goose_wire_derive_emit::path_end(out);
        format(out, "    }\n    if pc == ", pc + 1, " {\n    if state.frames.len > depth + 1 {\n");
        goose_wire_derive_emit::path_begin(out, "tuple_path", "Index", ((pc - 1) / 2) as u64, goose_wire_derive_input::string(meta, field, "name")); out.append("    return ");
        var expression: u8[>..] = []; expression.append("value."); expression.append(goose_wire_derive_input::string(meta, field, "name"));
        composition_call(out, visit.field, item, expression); out.append(";\n"); goose_wire_derive_emit::path_end(out); out.append("    }\n"); advance(out, pc + 2); out.append("    }\n");
        pc += 2; field = meta.tokens[field].next; item = side.tokens[item].next;
    }
    format(out, "    if pc == ", pc, " {\n    if !goose_wire_encode::end_compound(doc, ws) { return false; }\n"); pop(out); out.append("    }\n");
}
fn composition_tagged_option(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, visit: CompositionVisit) {
    out.append("    match value {\n    None => {\n");
    goose_wire_derive_emit::path_begin(out, "option_path", "Variant", 0, "None");
    out.append("    if pc == 0 {\n    if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::MAP, true, 1, 0) { return false; }\n");
    advance(out, 1); out.append("    }\n    if pc == 1 {\n    if !goose_wire_encode::text(doc, ws, "); goose_wire_derive_input::literal(out, goose_wire_derive_input::string(side, visit.at, "none")); out.append(") { return false; }\n");
    advance(out, 2); out.append("    }\n    if pc == 2 {\n    if !goose_wire_encode::none(doc, ws) { return false; }\n"); advance(out, 3);
    out.append("    }\n    if pc == 3 {\n    if !goose_wire_encode::end_compound(doc, ws) { return false; }\n"); pop(out); out.append("    }\n"); goose_wire_derive_emit::path_end(out); out.append("    },\n    Some");
    out.append(if goose_wire_derive_input::string(meta, graph.nodes[visit.type_id].record, "storage") == "variable" { " &payload => {\n" } else { " payload => {\n" });
    goose_wire_derive_emit::path_begin(out, "option_path", "Variant", 1, "Some");
    out.append("    if pc == 0 {\n    if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::MAP, true, 1, 0) { return false; }\n"); advance(out, 1);
    out.append("    }\n    if pc == 1 {\n    if !goose_wire_encode::text(doc, ws, "); goose_wire_derive_input::literal(out, goose_wire_derive_input::string(side, visit.at, "some")); out.append(") { return false; }\n"); advance(out, 2);
    out.append("    }\n    if pc == 2 {\n    if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::SOME, true, 1, 0) { return false; }\n"); advance(out, 3);
    out.append("    }\n    if pc == 3 {\n"); composition_push(out, visit.field, goose_wire_derive_composition::child(side, visit.at), 4);
    out.append("    }\n    if pc == 4 {\n    if state.frames.len > depth + 1 { return "); composition_call(out, visit.field, goose_wire_derive_composition::child(side, visit.at), "payload.value"); out.append("; }\n");
    out.append("    if !goose_wire_encode::end_compound(doc, ws) { return false; }\n"); advance(out, 5);
    out.append("    }\n    if pc == 5 {\n    if !goose_wire_encode::end_compound(doc, ws) { return false; }\n"); pop(out); out.append("    }\n"); goose_wire_derive_emit::path_end(out); out.append("    },\n    }\n");
}
fn composition_step(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, visit: CompositionVisit) {
    let kind = goose_wire_derive_composition::kind(side, visit.at);
    goose_wire_derive_source_map::marker(out, visit.field);
    format(out, "recursive fn resume_composition_", visit.field, "_", visit.at, "<E,S>(value: "); parameter(out, graph, meta, visit.type_id);
    format(out, ", state: S&, depth: i64, doc: E&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {\n    if state.frames[depth].kind != ResumeKind.Composition || state.frames[depth].adapter != ", visit.field, " || state.frames[depth].location != ", visit.at, " { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"generated adapter access path changed\"); }\n    if !goose_wire_workspace::work(ws, 1, 0) { return false; }\n    let pc = state.frames[depth].pc;\n");
    if kind == "identity" {
        out.append("    if pc == 0 {\n"); push(out, visit.type_id, 1);
        out.append("    }\n    if pc == 1 {\n    if state.frames.len > depth + 1 { return "); call(out, visit.type_id, "value"); out.append("; }\n"); pop(out); out.append("    }\n");
    } else if kind == "sequence" {
        collection(out, graph, meta, visit.type_id, false, visit.field, goose_wire_derive_composition::child(side, visit.at));
    } else if kind == "map" {
        collection(out, graph, meta, visit.type_id, true, visit.field, goose_wire_derive_input::ABSENT, goose_wire_derive_composition::child(side, visit.at, "key"), goose_wire_derive_composition::child(side, visit.at, "value"));
    } else if kind == "optional" {
        option(out, graph, meta, visit.type_id, goose_wire_model::SOME, visit.field, goose_wire_derive_composition::child(side, visit.at));
    } else if kind == "tagged_option" {
        composition_tagged_option(out, graph, meta, side, visit);
    } else if kind == "tuple" {
        composition_tuple(out, graph, meta, side, visit);
    } else if kind == "text_or_binary" {
        out.append("    if pc == 0 {\n    if goose_wire_encode::is_human_readable(doc) {\n    state.frames[depth].index = 1;\n"); composition_push(out, visit.field, goose_wire_derive_composition::child(side, visit.at, "text"), 1);
        out.append("    }\n    state.frames[depth].index = 2;\n"); composition_push(out, visit.field, goose_wire_derive_composition::child(side, visit.at, "binary"), 1);
        out.append("    }\n    if pc == 1 {\n    if state.frames.len > depth + 1 {\n    if state.frames[depth].index == 1 { return "); composition_call(out, visit.field, goose_wire_derive_composition::child(side, visit.at, "text"), "value");
        out.append("; }\n    return "); composition_call(out, visit.field, goose_wire_derive_composition::child(side, visit.at, "binary"), "value"); out.append(";\n    }\n"); pop(out); out.append("    }\n");
    } else {
        out.append("    if pc == 0 {\n    if !"); goose_wire_derive_composition::name(out, "write", visit.field, visit.at); out.append("(doc, ws, value) { return false; }\n"); pop(out); out.append("    }\n");
    }
    out.append("    return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"invalid generated adapter continuation\");\n}\n\n");
}
