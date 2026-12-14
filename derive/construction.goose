namespace goose_wire_derive_construction;
import std;
import .input;
import .graph;
import .policy;
import .emit;
import .conversion;
import .enums;
import .source_map;
import .builtin;
import .capture;
import goose_wire.model;
import goose_wire.tape;

// Only compiler facts are reported. The export has no byte sizes or offsets.
fn string_fact(out: u8[>..]&, meta: goose_wire_tape::DocumentOwner&, record: u32, key: const u8[:]) {
    out.push(','); goose_wire_derive_source_map::quote(out, key); out.push(':');
    let value = goose_wire_derive_input::member(meta, record, key);
    if goose_wire_derive_input::kind(meta, value) == goose_wire_model::TEXT { goose_wire_derive_source_map::quote(out, goose_wire_derive_input::text(meta, value)); }
    else { out.append("null"); }
}
fn conversion(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32, encode: bool) {
    let node = graph.nodes[id];
    if !(if encode { node.encode_needed } else { node.decode_needed }) || !goose_wire_derive_conversion::replaces(side, node.policy, encode) { out.append("null"); return; }
    let direction = goose_wire_derive_conversion::descriptor(graph, meta, side, id, encode);
    format(out, "{\"wire_type\":", direction.wire_type, ",\"caller_owned\":", if direction.caller_owned { "true" } else { "false" }, ",\"callable\":");
    let callable = if encode && goose_wire_derive_conversion::has(side, node.policy, "remote") { goose_wire_derive_input::ABSENT } else { goose_wire_derive_conversion::resolved_call(graph, meta, side, id, encode) };
    if callable == goose_wire_derive_input::ABSENT { out.append("null"); }
    else {
        out.append("{\"name\":"); goose_wire_derive_source_map::quote(out, goose_wire_derive_input::string(meta, callable, "name"));
        let identity, ok = goose_wire_derive_input::integer(meta, callable, "id");
        out.append(",\"id\":"); if ok { format(out, identity); } else { out.append("null"); } out.push('}');
    }
    out.push('}');
}
fn field(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, item: goose_wire_derive_policy::Shape, value: goose_wire_derive_policy::Field) {
    let has_default = goose_wire_derive_emit::has_default(meta, side, value);
    let capture = goose_wire_derive_input::truth(side, value.policy, "capture");
    format(out, "{\"index\":", value.index, ",\"type\":", value.type_id, ",\"name\":");
    goose_wire_derive_source_map::quote(out, goose_wire_derive_input::string(meta, value.record, "name"));
    format(out, ",\"deserialize\":", if value.deserialize { "true" } else { "false" }, ",\"capture\":", if capture { "true" } else { "false" });
    out.append(",\"slot\":"); if !item.transparent && value.deserialize && !capture && !value.flatten { format(out, value.index); } else { out.append("null"); }
    format(out, ",\"missing_required_check\":", if !item.transparent && value.deserialize && !has_default && !capture && !value.flatten { "true" } else { "false" });
    out.append(",\"operation\":");
    goose_wire_derive_source_map::quote(out, if !value.deserialize { "default" } else if capture { "decode-unclaimed-residual-members" } else if value.flatten { "flatten" } else if item.transparent { "decode-current-value" } else if has_default { "decode-slot-or-default" } else { "decode-slot" });
    out.append(",\"default\":");
    if has_default || !value.deserialize {
        let declared = goose_wire_derive_input::member(meta, value.record, "default");
        let factory = goose_wire_derive_input::member(side, value.policy, "default");
        let registered = goose_wire_derive_input::member(side, graph.nodes[value.type_id].policy, "default");
        out.append("{\"kind\":");
        goose_wire_derive_source_map::quote(out, if value.container_default { "container-copy" } else if goose_wire_derive_input::kind(side, factory) == goose_wire_model::TEXT { "factory" } else if value.auto_missing { "presence-missing" } else if goose_wire_derive_input::kind(meta, declared) == goose_wire_model::MAP { "compiler-helper" } else if goose_wire_derive_input::kind(side, registered) == goose_wire_model::TEXT { "registered-factory" } else { "native" });
        var expression: u8[>..] = []; goose_wire_derive_emit::default_value(expression, graph, meta, side, value);
        out.append(",\"expression\":"); goose_wire_derive_source_map::quote(out, expression);
        if goose_wire_derive_input::kind(meta, declared) == goose_wire_model::MAP {
            string_fact(out, meta, declared, "helper_name"); string_fact(out, meta, declared, "helper_source"); string_fact(out, meta, declared, "namespace");
            out.append(",\"type_arguments\":[");
            let args = goose_wire_derive_input::member(meta, declared, "type_arguments");
            if goose_wire_derive_input::kind(meta, args) == goose_wire_model::SEQUENCE {
                var at = args + 1; var first = true;
                while at < meta.tokens[args].next {
                    let argument, ok = goose_wire_derive_input::number(meta, at); assert(ok);
                    if !first { out.push(','); } first = false; format(out, argument); at = meta.tokens[at].next;
                }
            }
            out.push(']');
        }
        out.push('}');
    } else { out.append("null"); }
    out.push('}');
}
fn presence(out: u8[>..]&, count: u32, active: bool) {
    if !active { out.append("null"); return; }
    let words = if count <= 64 { 0 } else { (count as u64 + 31) / 32 };
    out.append("{\"representation\":"); goose_wire_derive_source_map::quote(out, if count <= 64 { "inline-u64" } else { "scratch-u32" });
    out.append(",\"storage\":"); goose_wire_derive_source_map::quote(out, if count <= 64 { "inline" } else { "workspace.indices-lifo" });
    format(out, ",\"field_count\":", count, ",\"scratch_words\":", words, ",\"scratch_bytes\":", words * 4, ",\"resource\":\"DuplicateIndexes\"}");
}
fn manifest(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32) {
    let node = graph.nodes[id]; let kind = goose_wire_derive_input::string(meta, node.record, "kind");
    let builtin = goose_wire_derive_builtin::semantic_kind(meta, node.record);
    let bag = goose_wire_derive_capture::kind(meta, node.record);
    format(out, "{\"type\":", id, ",\"ownership\":", node.ownership, ",\"decode_borrows\":", if node.decode_borrows { "true" } else { "false" });
    out.append(",\"native\":{\"byte_layout\":null");
    string_fact(out, meta, node.record, "placement"); string_fact(out, meta, node.record, "array_kind"); string_fact(out, meta, node.record, "length_storage");
    let extent, extent_ok = goose_wire_derive_input::integer(meta, node.record, "extent");
    out.append(",\"extent\":"); if extent_ok { format(out, extent); } else { out.append("null"); }
    out.append("},\"context\":{\"decode_workspace\":"); out.append(if node.decode_needed { "true" } else { "false" });
    out.append(",\"retained_input\":"); out.append(if node.decode_needed && node.decode_borrows { "true" } else { "false" });
    out.append(",\"caller_target\":"); out.append(if node.decode_needed && goose_wire_derive_conversion::caller_owned(graph, meta, side, id) { "true" } else { "false" });
    out.append("},\"strategy\":");
    var strategy: const u8[:] = "scalar";
    if !node.decode_needed { strategy = "none"; }
    else if goose_wire_derive_conversion::caller_owned(graph, meta, side, id) { strategy = "caller-owned"; }
    else if goose_wire_derive_conversion::replaces(side, node.policy, false) { strategy = "conversion"; }
    else if bag != 0 { strategy = if bag == 2 { "borrowed-dynamic-map" } else { "owned-dynamic-map" }; }
    else if builtin == goose_wire_model::SOME { strategy = "builtin-option"; }
    else if builtin == goose_wire_model::NEWTYPE { strategy = "builtin-presence"; }
    else if builtin == goose_wire_model::MAP { strategy = "builtin-ordered-map"; }
    else if builtin == goose_wire_model::TEXT { strategy = "builtin-owned-text"; }
    else if builtin == goose_wire_model::BYTES { strategy = "builtin-owned-bytes"; }
    else if builtin != 0 { strategy = "builtin-scalar"; }
    else if kind == "array" || kind == "slice" { strategy = "sequence"; }
    else if kind == "struct" || kind == "enum" || kind == "variant" { strategy = "prepared-token-slots"; }
    for shape in plan.shapes { if shape.type_id == id && shape.variant < 0 && shape.transparent && strategy == "prepared-token-slots" { strategy = "transparent"; } }
    goose_wire_derive_source_map::quote(out, strategy);
    out.append(",\"semantic_steps\":[");
    if node.decode_needed && !goose_wire_derive_conversion::replaces(side, node.policy, false) {
        if bag != 0 { out.append(if bag == 2 { "\"read-borrowed-unclaimed-members\",\"consume\",\"return-value\"" } else { "\"read-owned-unclaimed-members\",\"consume\",\"return-value\"" }); }
        else if builtin == goose_wire_model::SOME { out.append("\"decode-none-or-some\",\"decode-inner-value-if-some\",\"construct-option-variant\",\"return-value\""); }
        else if builtin == goose_wire_model::NEWTYPE { out.append("\"decode-inner-value\",\"construct-present-variant\",\"return-value\""); }
        else if builtin == goose_wire_model::MAP { out.append("\"decode-ordered-key-value-entries\",\"reject-duplicate-native-keys\",\"construct-ordered-map\",\"return-value\""); }
        else if builtin == goose_wire_model::TEXT { out.append("\"decode-text\",\"validate-scalar-utf8\",\"copy-owned-bytes\",\"construct-text\",\"return-value\""); }
        else if builtin == goose_wire_model::BYTES { out.append("\"decode-bytes-or-byte-sequence\",\"construct-owned-bytes\",\"return-value\""); }
        else if builtin != 0 { out.append("\"decode-semantic-scalar\",\"return-value\""); }
    }
    out.push(']');
    out.append(",\"encode_conversion\":"); conversion(out, graph, meta, side, id, true);
    out.append(",\"decode_conversion\":"); conversion(out, graph, meta, side, id, false);
    out.append(",\"shapes\":["); var first = true;
    for shape in plan.shapes {
        if shape.type_id != id || !node.decode_needed || builtin != 0 || bag != 0 || goose_wire_derive_conversion::replaces(side, node.policy, false) || !goose_wire_derive_enums::enabled(side, shape.policy, false) { continue; }
        var flattened = false;
        for i in shape.field_count { if plan.fields[shape.field_start + i].flatten { flattened = true; } }
        let unit = goose_wire_derive_input::string(meta, shape.record, "payload") == "unit";
        if !first { out.push(','); } first = false;
        out.append("{\"variant\":"); if shape.variant < 0 { out.append("null"); } else { format(out, shape.variant); }
        var target: u8[>..] = []; goose_wire_derive_emit::constructor_name(target, graph, meta, id);
        if shape.variant >= 0 { target.push('.'); target.append(goose_wire_derive_input::string(meta, shape.record, "name")); }
        out.append(",\"constructor_target\":"); goose_wire_derive_source_map::quote(out, target);
        format(out, ",\"payload_kind\":", shape.payload_kind, ",\"retained_slots\":", if shape.transparent || unit { 0 } else { shape.field_count });
        out.append(",\"slot_storage\":"); goose_wire_derive_source_map::quote(out, if shape.transparent || unit { "none" } else if shape.payload_kind == goose_wire_model::NEWTYPE { "single-token-array" } else { "growable-u32-token-indices" });
        out.append(",\"presence\":");
        presence(out, shape.field_count, !shape.transparent && !unit && !flattened && shape.payload_kind == goose_wire_model::STRUCT);
        out.append(",\"lookup\":"); goose_wire_derive_source_map::quote(out, if unit { "consume-unit" } else if flattened { "retained-flatten-entry-bag" } else if shape.transparent { "current-value" } else if shape.payload_kind == goose_wire_model::TUPLE { "position" } else if shape.payload_kind == goose_wire_model::NEWTYPE { "current-value" } else { "generated-field-matcher" });
        format(out, ",\"deny_unknown\":", if shape.deny_unknown { "true" } else { "false" });
        out.append(",\"fields\":[");
        for i in shape.field_count { if i != 0 { out.push(','); } field(out, graph, meta, side, shape, plan.fields[shape.field_start + i]); }
        if goose_wire_derive_input::string(meta, shape.record, "payload") == "unit" { out.append("],\"final_steps\":[\"native-unit-variant\",\"return-value\"]}"); }
        else { out.append("],\"final_steps\":[\"declaration-order-field-evaluation\",\"native-struct-literal\",\"return-value\"]}"); }
    }
    out.append("]}");
}
