namespace goose_wire_derive_descriptors;
import std;
import .input;
import .graph;
import .policy;
import .emit;
import .builtin;
import .enums;
import .conversion;
import .composition;
import .source_map;
import .capture;
import .flatten;
import .struct_tag;
import goose_wire.model;
import goose_wire.descriptor;
import goose_wire.schema;
import goose_wire.tape;

struct ConditionalEdge { index: u32, serialization: u32, deserialization: u32 }
struct Wire { native_id: u32, id: u32, kind: u8 }
struct ConditionalType { index: u32, serialization: bool, value: goose_wire_descriptor::TypeDescriptor }
struct CompositionBinding { field_index: u32, plan_index: u32, edge_index: u32 = 0xFFFFFFFF, type_id: u32 = 0xFFFFFFFF, serialization: u32 = 0xFFFFFFFF, deserialization: u32 = 0xFFFFFFFF }
struct WireSet { index: u32, context: u32, serialization: u32, deserialization: u32 }
struct FidelityCondition { option: u32, type_id: u32, edge: u32, wire: u32 }
struct TagBinding { type_id: u32, field_index: u32, serialization: goose_wire_descriptor::Name, deserialization: goose_wire_descriptor::Name }
struct InjectivityBinding { serialization: goose_wire_model::Injectivity, deserialization: goose_wire_model::Injectivity }
fn size_class(meta: goose_wire_tape::DocumentOwner&, record: u32) -> goose_wire_descriptor::SizeClass {
    let placement = goose_wire_derive_input::string(meta, record, "placement");
    return if placement == "root" { goose_wire_descriptor::SizeClass.Root }
        else if placement == "resizable" { goose_wire_descriptor::SizeClass.Resizable }
        else if placement == "variable" { goose_wire_descriptor::SizeClass.Variable }
        else { goose_wire_descriptor::SizeClass.Fixed };
}
fn store(graph: goose_wire_descriptor::DescriptorGraph&, value: const u8[:]) -> goose_wire_descriptor::Name {
    let result = goose_wire_descriptor::Name { graph.strings.len as u64, value.len as u64 };
    graph.strings.append(value);
    return result;
}
fn native_kind(meta: goose_wire_tape::DocumentOwner&, record: u32) -> u8 {
    let kind = goose_wire_derive_input::string(meta, record, "kind");
    if kind == "boolean" { return goose_wire_model::BOOL; }
    if kind == "integer" {
        let bits, ok = goose_wire_derive_input::integer(meta, record, "bits");
        if !ok { return goose_wire_model::NEWTYPE; }
        let unsigned = !goose_wire_derive_input::truth(meta, record, "signed");
        return if unsigned { if bits == 8 { goose_wire_model::U8 } else if bits == 16 { goose_wire_model::U16 } else if bits == 32 { goose_wire_model::U32 } else { goose_wire_model::U64 } }
            else { if bits == 8 { goose_wire_model::I8 } else if bits == 16 { goose_wire_model::I16 } else if bits == 32 { goose_wire_model::I32 } else { goose_wire_model::I64 } };
    }
    if kind == "float" { return if goose_wire_derive_input::string(meta, record, "storage") == "f32" { goose_wire_model::F32 } else { goose_wire_model::F64 }; }
    if kind == "struct" { return goose_wire_model::STRUCT; }
    if kind == "enum" { return goose_wire_model::ENUM; }
    if kind == "array" { return goose_wire_model::SEQUENCE; }
    if kind == "slice" { return goose_wire_model::SEQUENCE; }
    if kind == "reference" { return if goose_wire_derive_input::truth(meta, record, "optional") { goose_wire_model::SOME } else { goose_wire_model::NEWTYPE }; }
    return goose_wire_model::NEWTYPE;
}
fn callable(meta: goose_wire_tape::DocumentOwner&, name: const u8[:]) -> u32 {
    if name.len == 0 { return 0; }
    let all = goose_wire_derive_input::member(meta, 0, "callables");
    if goose_wire_derive_input::kind(meta, all) != goose_wire_model::SEQUENCE { return 0; }
    var at = all + 1;
    while at < meta.tokens[all].next {
        if goose_wire_derive_input::string(meta, at, "name") == name {
            let id, ok = goose_wire_derive_input::integer(meta, at, "id");
            if ok { return id as u32 + 1; }
        }
        at = meta.tokens[at].next;
    }
    return 0;
}
fn fields(runtime: goose_wire_descriptor::DescriptorGraph&, options: goose_wire_schema::Options&,
          graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&,
          side: goose_wire_tape::DocumentOwner&, shape: goose_wire_derive_policy::Shape,
          ids: const u32[:], text_ids: const u32[:], bytes_ids: const u32[:], bindings: CompositionBinding[>..]&) {
    for i in shape.field_count {
        let field = plan.fields[shape.field_start + i];
        let output = store(runtime, goose_wire_derive_policy::span(plan, field.output_start, field.output_size));
        let input = store(runtime, goose_wire_derive_policy::span(plan, field.input_start, field.input_size));
        let source = goose_wire_derive_input::member(meta, field.record, "source");
        let file = store(runtime, goose_wire_derive_input::string(meta, source, "file"));
        let line, line_ok = goose_wire_derive_input::integer(meta, source, "line");
        let column, column_ok = goose_wire_derive_input::integer(meta, source, "column");
        var policies: u64 = 3;
        if !field.serialize { policies |= goose_wire_descriptor::SKIP_SERIALIZING; }
        if !field.deserialize { policies |= goose_wire_descriptor::SKIP_DESERIALIZING; }
        if !field.capture && field.deserialize && !goose_wire_derive_emit::has_default(meta, side, field) { policies |= goose_wire_descriptor::REQUIRED; }
        if !field.capture && goose_wire_derive_emit::has_default(meta, side, field) && (!field.auto_missing || field.container_default) { policies |= goose_wire_descriptor::HAS_DEFAULT; }
        if goose_wire_derive_input::truth(side, field.policy, "borrow") || (field.capture && goose_wire_derive_capture::kind(meta, graph.nodes[field.type_id].record) == 2) { policies |= goose_wire_descriptor::BORROW; }
        if field.capture { policies |= goose_wire_descriptor::CAPTURE; }
        if field.flatten { policies |= goose_wire_descriptor::FLATTEN; }
        if field.presence { policies |= goose_wire_descriptor::PRESENCE; }
        if goose_wire_derive_input::string(side, field.policy, "skip_serializing_if").len != 0 { policies |= goose_wire_descriptor::CONDITIONAL; }
        var default_id = callable(meta, goose_wire_derive_input::string(side, field.policy, "default"));
        if field.container_default { default_id = callable(meta, goose_wire_derive_input::string(side, shape.policy, "default")); }
        let declared = goose_wire_derive_input::member(meta, field.record, "default");
        if default_id == 0 && goose_wire_derive_input::kind(meta, declared) == goose_wire_model::MAP {
            let all = goose_wire_derive_input::member(meta, 0, "callables");
            let count = if goose_wire_derive_input::kind(meta, all) == goose_wire_model::SEQUENCE { meta.tokens[all].c } else { 0 as u64 };
            default_id = count as u32 + field.record + 1;
        }
        if field.capture { default_id = 0; }
        let alias_start = runtime.aliases.len as u32;
        for j in shape.name_count {
            let accepted = plan.accepted[shape.name_start + j];
            if accepted.field != field.index || goose_wire_derive_policy::span(plan, accepted.start, accepted.size) == goose_wire_derive_policy::span(plan, field.input_start, field.input_size) { continue; }
            runtime.aliases.push(store(runtime, goose_wire_derive_policy::span(plan, accepted.start, accepted.size)));
        }
        let global_index = runtime.fields.len as u32;
        let wire = goose_wire_derive_input::string(side, field.policy, "wire");
        runtime.fields.push(goose_wire_descriptor::FieldDescriptor {
            id: field.index, declared_type_id: ids[field.type_id],
            type_id: if wire == "text" { text_ids[field.type_id] } else if wire == "bytes" { bytes_ids[field.type_id] } else { ids[field.type_id] },
            name_offset: output.offset, name_length: output.length,
            input_offset: input.offset, input_length: input.length,
            alias_start: alias_start, alias_count: runtime.aliases.len as u32 - alias_start,
            policies: policies, default_callable: default_id,
            encode_callable: callable(meta, goose_wire_derive_policy::hook(side, field.policy, "serialize_with")),
            decode_callable: callable(meta, goose_wire_derive_policy::hook(side, field.policy, "deserialize_with")),
            source_offset: file.offset, source_length: file.length,
            source_line: if line_ok { line as u32 } else { 0 }, source_column: if column_ok { column as u32 } else { 0 }
        });
        if goose_wire_derive_composition::selected(side, field.policy) { bindings.push(CompositionBinding { global_index, shape.field_start + i }); }
        if wire.len != 0 {
            var directions: u64 = 0;
            if goose_wire_derive_policy::hook(side, field.policy, "serialize_with").len == 0 { directions |= 1; }
            if goose_wire_derive_policy::hook(side, field.policy, "deserialize_with").len == 0 { directions |= 2; }
            if directions != 0 { options.adapters.push(goose_wire_schema::Adapter { global_index, if wire == "text" { text_ids[field.type_id] } else { bytes_ids[field.type_id] }, directions, goose_wire_schema::Fidelity.Exact }); }
        }
        let registered_type = goose_wire_derive_policy::registered_wire_type(graph, meta, side, field.policy);
        if registered_type != goose_wire_derive_input::ABSENT {
            let fidelity = goose_wire_derive_input::string(side, goose_wire_derive_policy::registration(side, field.policy), "fidelity");
            runtime.fields[global_index].type_id = ids[registered_type];
            runtime.fields[global_index].policies |= goose_wire_descriptor::EXPLICIT_WIRE;
            options.adapters.push(goose_wire_schema::Adapter { global_index, ids[registered_type], 3,
                if fidelity == "exact" { goose_wire_schema::Fidelity.Exact } else if fidelity == "approximate" { goose_wire_schema::Fidelity.Approximate } else { goose_wire_schema::Fidelity.Opaque } });
        }
    }
}
fn payload_injectivity(graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
                       meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&,
                       shape: goose_wire_derive_policy::Shape, encode: bool,
                       cache: goose_wire_derive_composition::NativeFacts&,
                       context: goose_wire_descriptor::MappingContext) -> goose_wire_model::Injectivity {
    var result = goose_wire_model::Injectivity.Proven;
    for i in shape.field_count {
        let field = plan.fields[shape.field_start + i];
        let selected = if !(if encode { field.serialize } else { field.deserialize }) { goose_wire_model::Injectivity.Unknown }
            else { goose_wire_derive_composition::native_field_summary(graph, meta, side, field.record, field.policy, field.type_id, encode, cache, context).injectivity };
        result = goose_wire_derive_composition::merge_injectivity(result, selected);
    }
    return result;
}
fn emit(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
        meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) -> bool {
    var runtime = goose_wire_descriptor::DescriptorGraph {};
    var options = goose_wire_schema::Options {};
    var ids: u32[>..] = [];
    var payloads: u32[>..] = [];
    var conditional: ConditionalEdge[>..] = [];
    var conditional_types: ConditionalType[>..] = [];
    var bindings: CompositionBinding[>..] = [];
    var field_wires: WireSet[>..] = [];
    var edge_wires: WireSet[>..] = [];
    var fidelity_conditions: FidelityCondition[>..] = [];
    var tags: TagBinding[>..] = [];
    var count: u32 = 0;
    for node in graph.nodes { ids.push(if node.reachable { count } else { 0xFFFFFFFF }); if node.reachable { count++; } }
    for shape in plan.shapes {
        let included = shape.variant >= 0 && graph.nodes[shape.type_id].reachable;
        payloads.push(if included { count } else { 0xFFFFFFFF });
        if included { count++; }
    }
    var text_ids: u32[>..] = [];
    var bytes_ids: u32[>..] = [];
    text_ids.resize(graph.nodes.len, 0xFFFFFFFF);
    bytes_ids.resize(graph.nodes.len, 0xFFFFFFFF);
    var wires: Wire[>..] = [];
    for shape in plan.shapes {
        if !graph.nodes[shape.type_id].reachable { continue; }
        for i in shape.field_count {
            let field = plan.fields[shape.field_start + i];
            let wire = goose_wire_derive_input::string(side, field.policy, "wire");
            if wire == "text" && text_ids[field.type_id] == 0xFFFFFFFF {
                text_ids[field.type_id] = count; wires.push(Wire { field.type_id, count, goose_wire_model::TEXT }); count++;
            }
            if wire == "bytes" && bytes_ids[field.type_id] == 0xFFFFFFFF {
                bytes_ids[field.type_id] = count; wires.push(Wire { field.type_id, count, goose_wire_model::BYTES }); count++;
            }
        }
    }
    var tag_text: u32 = 0xFFFFFFFF;
    for node in graph.nodes {
        if node.reachable && goose_wire_derive_struct_tag::selected(meta, side, node) { tag_text = count; count++; break; }
    }
    for node, native_id in graph.nodes {
        if !node.reachable { continue; }
        if !goose_wire_derive_graph::charge(graph) { return false; }
        let kind = goose_wire_derive_input::string(meta, node.record, "kind");
        // The compiler graph can include unreachable declarations. The model
        // recorder and both directional descriptors must use the same dense IDs.
        if kind == "struct" || kind == "enum" || kind == "reference" {
            format(out, "let model_type_", native_id, ": u32 = ", ids[native_id], ";\n");
        }
        let name = store(runtime, goose_wire_derive_input::string(meta, node.record, "spelling"));
        var item = goose_wire_descriptor::TypeDescriptor { id: ids[native_id], kind: native_kind(meta, node.record), name_offset: name.offset, name_length: name.length,
            capabilities: (if node.serialize { 1 as u64 } else { 0 as u64 }) | (if node.deserialize { 2 as u64 } else { 0 as u64 }), ownership: node.ownership, size_class: size_class(meta, node.record) };
        item.edge_start = runtime.edges.len as u32;
        if goose_wire_derive_conversion::replaces(side, node.policy, true) && goose_wire_derive_conversion::replaces(side, node.policy, false) {
            item.kind = goose_wire_model::NEWTYPE;
            item.capabilities = 0;
        } else if goose_wire_derive_capture::kind(meta, node.record) != 0 {
            item.kind = goose_wire_model::MAP;
            item.capabilities |= goose_wire_descriptor::CAPTURE;
        } else if goose_wire_derive_builtin::is_builtin(meta, node.record) {
            if !goose_wire_derive_builtin::descriptor(runtime, item, graph, meta, native_id as u32, ids) { return false; }
        } else if kind == "struct" {
            let shape = plan.shapes[goose_wire_derive_emit::shape_for(plan, native_id as u32)];
            if shape.transparent {
                item.kind = goose_wire_model::NEWTYPE;
                item.capabilities |= goose_wire_descriptor::TRANSPARENT;
                var serialization: u32 = 0xFFFFFFFF;
                var deserialization: u32 = 0xFFFFFFFF;
                for i in shape.field_count {
                    let field = plan.fields[shape.field_start + i];
                    let wire = goose_wire_derive_input::string(side, field.policy, "wire");
                    let target = if wire == "text" { text_ids[field.type_id] } else if wire == "bytes" { bytes_ids[field.type_id] } else { ids[field.type_id] };
                    if field.serialize { serialization = target; }
                    if field.deserialize { deserialization = target; }
                    if goose_wire_derive_policy::hook(side, field.policy, "serialize_with").len != 0 || goose_wire_derive_policy::hook(side, field.policy, "deserialize_with").len != 0 { item.capabilities = 0; }
                }
                for i in shape.field_count {
                    let field = plan.fields[shape.field_start + i];
                    if goose_wire_derive_composition::selected(side, field.policy) {
                        bindings.push(CompositionBinding { 0xFFFFFFFF, shape.field_start + i, runtime.edges.len as u32, item.id, serialization, deserialization });
                    }
                }
                conditional.push(ConditionalEdge { runtime.edges.len as u32, serialization, deserialization });
                runtime.edges.push(serialization);
            } else {
                item.field_start = runtime.fields.len as u32;
                if goose_wire_derive_struct_tag::selected(meta, side, node) {
                    let key = store(runtime, goose_wire_derive_input::string(side, node.policy, "tag"));
                    let field_index = runtime.fields.len as u32;
                    runtime.fields.push(goose_wire_descriptor::FieldDescriptor {
                        id: 0xFFFFFFFF, declared_type_id: tag_text, type_id: tag_text, name_offset: key.offset, name_length: key.length,
                        input_offset: key.offset, input_length: key.length,
                        policies: goose_wire_descriptor::REQUIRED | goose_wire_descriptor::SERIALIZE | goose_wire_descriptor::DESERIALIZE
                    });
                    var serialization: u8[>..] = [];
                    var deserialization: u8[>..] = [];
                    if !goose_wire_derive_emit::wire_name(serialization, graph, plan, meta, side, native_id as u32, -1, true) ||
                       !goose_wire_derive_emit::wire_name(deserialization, graph, plan, meta, side, native_id as u32, -1, false) {
                        return goose_wire_derive_graph::fail(graph, "invalid named struct tag during descriptor emission");
                    }
                    tags.push(TagBinding { item.id, field_index, store(runtime, serialization), store(runtime, deserialization) });
                }
                fields(runtime, options, graph, plan, meta, side, shape, ids, text_ids, bytes_ids, bindings);
                item.field_count = runtime.fields.len as u32 - item.field_start;
                if shape.deny_unknown { item.capabilities |= goose_wire_descriptor::DENY_UNKNOWN; }
            }
        } else if kind == "enum" {
            if goose_wire_derive_input::truth(side, node.policy, "deny_unknown_fields") { item.capabilities |= goose_wire_descriptor::DENY_UNKNOWN; }
            item.variant_start = runtime.variants.len as u32;
            var enum_mapping = goose_wire_derive_enums::mapping(side, node.policy, ids[native_id]);
            for shape in plan.shapes {
                if shape.type_id == native_id as u32 && goose_wire_derive_input::truth(side, shape.policy, "other") && goose_wire_derive_enums::enabled(side, shape.policy, false) {
                    enum_mapping.fallback_variant = shape.variant as u32;
                }
            }
            options.enums.push(enum_mapping);
            for encode in [true, false] {
                let fidelity = goose_wire_derive_enums::schema_fidelity(side, node.policy, encode);
                if !goose_wire_derive_conversion::replaces(side, node.policy, encode) && fidelity != 0 {
                    options.type_fidelity.push(goose_wire_schema::TypeFidelity { ids[native_id], if encode { 1 } else { 2 }, if fidelity == 1 { goose_wire_schema::Fidelity.Approximate } else { goose_wire_schema::Fidelity.Opaque } });
                }
            }
            for shape, index in plan.shapes {
                if shape.type_id != native_id as u32 { continue; }
                var emitted: u8[>..] = [];
                var accepted: u8[>..] = [];
                if !goose_wire_derive_emit::wire_name(emitted, graph, plan, meta, side, native_id as u32, shape.variant, true) ||
                   !goose_wire_derive_emit::wire_name(accepted, graph, plan, meta, side, native_id as u32, shape.variant, false) { return goose_wire_derive_graph::fail(graph, "invalid enum wire name during descriptor emission"); }
                let output = store(runtime, emitted);
                let input = store(runtime, accepted);
                let start = runtime.aliases.len as u32;
                let aliases = goose_wire_derive_input::member(side, shape.policy, "alias");
                if goose_wire_derive_input::kind(side, aliases) == goose_wire_model::SEQUENCE {
                    var alias = aliases + 1;
                    while alias < side.tokens[aliases].next { runtime.aliases.push(store(runtime, goose_wire_derive_input::text(side, alias))); alias = side.tokens[alias].next; }
                }
                var policies: u64 = goose_wire_descriptor::SERIALIZE | goose_wire_descriptor::DESERIALIZE;
                if shape.deny_unknown { policies |= goose_wire_descriptor::DENY_UNKNOWN; }
                if goose_wire_derive_input::truth(side, shape.policy, "borrow") { policies |= goose_wire_descriptor::BORROW; }
                if !goose_wire_derive_enums::enabled(side, shape.policy, true) { policies |= goose_wire_descriptor::SKIP_SERIALIZING; }
                if !goose_wire_derive_enums::enabled(side, shape.policy, false) { policies |= goose_wire_descriptor::SKIP_DESERIALIZING; }
                let wire = goose_wire_derive_policy::registered_wire_type(graph, meta, side, shape.policy);
                if wire != goose_wire_derive_input::ABSENT { policies |= goose_wire_descriptor::EXPLICIT_WIRE; }
                runtime.variants.push(goose_wire_descriptor::VariantDescriptor { declaration_index: shape.variant as u32,
                    payload_type: if wire != goose_wire_derive_input::ABSENT { ids[wire] } else { payloads[index] },
                    kind: if wire != goose_wire_derive_input::ABSENT { goose_wire_model::VARIANT_NEWTYPE }
                        else if goose_wire_derive_input::string(meta, shape.record, "payload") == "unit" { goose_wire_model::VARIANT_UNIT }
                        else if goose_wire_derive_capture::has_fields(plan, side, index as u32) || goose_wire_derive_flatten::has_fields(plan, index as u32) { goose_wire_model::VARIANT_NEWTYPE }
                        else { goose_wire_derive_policy::variant_kind(shape) },
                    name_offset: output.offset, name_length: output.length, input_offset: input.offset, input_length: input.length,
                    alias_start: start, alias_count: runtime.aliases.len as u32 - start, policies: policies,
                    encode_callable: callable(meta, goose_wire_derive_policy::hook(side, shape.policy, "serialize_with")),
                    decode_callable: callable(meta, goose_wire_derive_policy::hook(side, shape.policy, "deserialize_with")) });
            }
            item.variant_count = runtime.variants.len as u32 - item.variant_start;
        } else if kind == "array" || kind == "slice" || kind == "reference" {
            let child, ok = goose_wire_derive_input::integer(meta, node.record, if kind == "reference" { "pointee" } else { "element" });
            if !ok { return goose_wire_derive_graph::fail(graph, "descriptor edge has no resolved child"); }
            runtime.edges.push(ids[child]);
            if kind == "array" { bounds(item, meta, node.record); }
        }
        item.edge_count = runtime.edges.len as u32 - item.edge_start;
        for encode in [true, false] {
            if (encode && !node.serialize) || (!encode && !node.deserialize) { continue; }
            if !goose_wire_derive_conversion::replaces(side, node.policy, encode) { continue; }
            let mapping = goose_wire_derive_conversion::descriptor(graph, meta, side, native_id as u32, encode);
            if mapping.wire_type >= ids.len { return goose_wire_derive_graph::fail(graph, "conversion descriptor has no concrete wire identity"); }
            var converted = item;
            converted.kind = goose_wire_model::NEWTYPE;
            converted.field_start = 0; converted.field_count = 0;
            converted.variant_start = 0; converted.variant_count = 0;
            converted.edge_start = runtime.edges.len as u32; converted.edge_count = 1;
            converted.arity = 0; converted.min_length = 0; converted.max_length = 0xFFFFFFFFFFFFFFFF;
            converted.capabilities = (if node.serialize { 1 as u64 } else { 0 as u64 }) | (if node.deserialize { 2 as u64 } else { 0 as u64 });
            converted.injectivity = goose_wire_model::Injectivity.Unknown;
            runtime.edges.push(ids[mapping.wire_type]);
            conditional_types.push(ConditionalType { ids[native_id], encode, converted });
            options.type_fidelity.push(goose_wire_schema::TypeFidelity {
                type_id: ids[native_id], directions: if encode { 1 } else { 2 },
                fidelity: if mapping.fidelity == 0 { goose_wire_schema::Fidelity.Exact } else if mapping.fidelity == 1 { goose_wire_schema::Fidelity.Approximate } else { goose_wire_schema::Fidelity.Opaque }
            });
        }
        runtime.types.push(item);
    }
    for shape, index in plan.shapes {
        if shape.variant < 0 || !graph.nodes[shape.type_id].reachable { continue; }
        var payload_name: u8[>..] = [];
        payload_name.append(goose_wire_derive_input::string(meta, graph.nodes[shape.type_id].record, "spelling")); payload_name.append(".#variant:"); payload_name.append(goose_wire_derive_input::string(meta, shape.record, "name"));
        let name = store(runtime, payload_name);
        let unit = goose_wire_derive_input::string(meta, shape.record, "payload") == "unit";
        var item = goose_wire_descriptor::TypeDescriptor { id: payloads[index], kind: if unit { goose_wire_model::UNIT } else { shape.payload_kind }, name_offset: name.offset, name_length: name.length, field_start: runtime.fields.len as u32,
            ownership: graph.nodes[shape.type_id].ownership, size_class: if unit { goose_wire_descriptor::SizeClass.Fixed } else { size_class(meta, graph.nodes[shape.type_id].record) } };
        if shape.deny_unknown { item.capabilities |= goose_wire_descriptor::DENY_UNKNOWN; }
        if !unit && shape.payload_kind == goose_wire_model::STRUCT {
            fields(runtime, options, graph, plan, meta, side, shape, ids, text_ids, bytes_ids, bindings);
            item.field_count = runtime.fields.len as u32 - item.field_start;
        } else if !unit {
            item.edge_start = runtime.edges.len as u32;
            item.arity = shape.field_count;
            for i in shape.field_count {
                let field = plan.fields[shape.field_start + i];
                let wire = goose_wire_derive_input::string(side, field.policy, "wire");
                let registered = goose_wire_derive_policy::registered_wire_type(graph, meta, side, field.policy);
                let target = if registered != goose_wire_derive_input::ABSENT { ids[registered] }
                    else if wire == "text" { text_ids[field.type_id] } else if wire == "bytes" { bytes_ids[field.type_id] } else { ids[field.type_id] };
                if goose_wire_derive_composition::selected(side, field.policy) {
                    bindings.push(CompositionBinding { 0xFFFFFFFF, shape.field_start + i, runtime.edges.len as u32, item.id, target, target });
                } else if goose_wire_derive_policy::hook(side, field.policy, "serialize_with").len != 0 ||
                          goose_wire_derive_policy::hook(side, field.policy, "deserialize_with").len != 0 {
                    options.type_fidelity.push(goose_wire_schema::TypeFidelity { item.id, 3, goose_wire_schema::Fidelity.Opaque });
                }
                runtime.edges.push(target);
            }
            item.edge_count = runtime.edges.len as u32 - item.edge_start;
        }
        runtime.types.push(item);
    }
    for wire in wires {
        var spelling: u8[>..] = [];
        spelling.append(if wire.kind == goose_wire_model::TEXT { "@goose_wire.wire:text(" } else { "@goose_wire.wire:bytes(" });
        spelling.append(goose_wire_derive_input::string(meta, graph.nodes[wire.native_id].record, "spelling")); spelling.push(')');
        let name = store(runtime, spelling);
        var item = goose_wire_descriptor::TypeDescriptor { id: wire.id, kind: wire.kind, name_offset: name.offset, name_length: name.length, ownership: graph.nodes[wire.native_id].ownership, size_class: size_class(meta, graph.nodes[wire.native_id].record) };
        bounds(item, meta, graph.nodes[wire.native_id].record);
        runtime.types.push(item);
    }
    if tag_text != 0xFFFFFFFF {
        let name = store(runtime, "@goose_wire.struct_tag:text");
        runtime.types.push(goose_wire_descriptor::TypeDescriptor { id: tag_text, kind: goose_wire_model::TEXT, name_offset: name.offset, name_length: name.length });
    }
    var injectivity: InjectivityBinding[>..] = [];
    injectivity.resize(runtime.types.len * goose_wire_descriptor::MAPPING_CONTEXT_COUNT as i64, InjectivityBinding { goose_wire_model::Injectivity.Proven, goose_wire_model::Injectivity.Proven });
    var native = goose_wire_derive_composition::NativeFacts {};
    for context_index in goose_wire_descriptor::MAPPING_CONTEXT_COUNT {
        let context = goose_wire_descriptor::mapping_context(context_index as u32);
        for encode in [true, false] {
            if !goose_wire_derive_composition::native_summaries(graph, meta, side, encode, native, context) { return false; }
            for node, id in graph.nodes {
                if !node.reachable { continue; }
                let value = goose_wire_derive_composition::native_summary(native, id as u32).injectivity;
                let slot = ids[id] as i64 * goose_wire_descriptor::MAPPING_CONTEXT_COUNT as i64 + context_index as i64;
                if encode { injectivity[slot].serialization = value; }
                else { injectivity[slot].deserialization = value; }
            }
            for shape, index in plan.shapes {
                if shape.variant < 0 || !graph.nodes[shape.type_id].reachable { continue; }
                let value = payload_injectivity(graph, plan, meta, side, shape, encode, native, context);
                let slot = payloads[index] as i64 * goose_wire_descriptor::MAPPING_CONTEXT_COUNT as i64 + context_index as i64;
                if encode { injectivity[slot].serialization = value; }
                else { injectivity[slot].deserialization = value; }
            }
            for binding in bindings {
                let field = plan.fields[binding.plan_index];
                if !(if encode { field.serialize } else { field.deserialize }) { continue; }
                let is_edge = binding.edge_index != 0xFFFFFFFF;
                let baseline_out = if is_edge { binding.serialization } else { runtime.fields[binding.field_index].type_id };
                let baseline_in = if is_edge { binding.deserialization } else { baseline_out };
                var mapping = WireSet { if is_edge { binding.edge_index } else { binding.field_index }, context_index as u32, baseline_out, baseline_in };
                let wire = goose_wire_derive_composition::descriptor(runtime, graph, meta, side, field, encode, ids, native, context);
                let summary = goose_wire_derive_composition::summary(graph, meta, side, field, encode, native, context);
                if encode { mapping.serialization = wire; } else { mapping.deserialization = wire; }
                let fidelity = if summary.fidelity == 0 { goose_wire_schema::Fidelity.Exact } else if summary.fidelity == 1 { goose_wire_schema::Fidelity.Approximate } else { goose_wire_schema::Fidelity.Opaque };
                if is_edge {
                    var found = false;
                    for condition in fidelity_conditions {
                        let previous = options.type_fidelity[condition.option];
                        if condition.type_id == binding.type_id && condition.edge == binding.edge_index && condition.wire == wire &&
                           previous.directions == (if encode { 1 as u64 } else { 2 as u64 }) && previous.fidelity == fidelity { found = true; break; }
                    }
                    if !found {
                        fidelity_conditions.push(FidelityCondition { options.type_fidelity.len as u32, binding.type_id, binding.edge_index, wire });
                        options.type_fidelity.push(goose_wire_schema::TypeFidelity { binding.type_id, if encode { 1 } else { 2 }, fidelity });
                    }
                    bind_wire(edge_wires, mapping, encode);
                } else {
                    var found = false;
                    for adapter in options.adapters {
                        if adapter.field_index == binding.field_index && adapter.wire_type == wire && adapter.directions == (if encode { 1 as u64 } else { 2 as u64 }) && adapter.fidelity == fidelity { found = true; break; }
                    }
                    if !found { options.adapters.push(goose_wire_schema::Adapter { binding.field_index, wire, if encode { 1 } else { 2 }, fidelity }); }
                    bind_wire(field_wires, mapping, encode);
                }
            }
        }
    }
    // A newtype variant's wire child bypasses the synthetic native payload
    // descriptor. Preserve that descriptor's field-policy fidelity on its enum.
    let fidelity_count = options.type_fidelity.len;
    for index in fidelity_count {
        let item = options.type_fidelity[index];
        if runtime.types[item.type_id].kind != goose_wire_model::NEWTYPE { continue; }
        for parent in runtime.types {
            if parent.kind != goose_wire_model::ENUM { continue; }
            for ordinal in parent.variant_count {
                let variant = runtime.variants[parent.variant_start + ordinal];
                if variant.kind != goose_wire_model::VARIANT_NEWTYPE || (variant.policies & goose_wire_descriptor::EXPLICIT_WIRE) != 0 || variant.payload_type != item.type_id { continue; }
                let directions = item.directions &
                    ((if (variant.policies & goose_wire_descriptor::SERIALIZE) != 0 && (variant.policies & goose_wire_descriptor::SKIP_SERIALIZING) == 0 { 1 as u64 } else { 0 as u64 }) |
                     (if (variant.policies & goose_wire_descriptor::DESERIALIZE) != 0 && (variant.policies & goose_wire_descriptor::SKIP_DESERIALIZING) == 0 { 2 as u64 } else { 0 as u64 }));
                if directions == 0 { continue; }
                let option = options.type_fidelity.len as u32;
                options.type_fidelity.push(goose_wire_schema::TypeFidelity { parent.id, directions, item.fidelity });
                var guarded = false;
                var condition = FidelityCondition { option, 0, 0, 0 };
                for previous in fidelity_conditions {
                    if previous.option != index as u32 { continue; }
                    condition.type_id = previous.type_id; condition.edge = previous.edge; condition.wire = previous.wire;
                    guarded = true; break;
                }
                if guarded { fidelity_conditions.push(condition); }
            }
        }
    }
    goose_wire_derive_source_map::clear(out);
    output(out, runtime, options, conditional, conditional_types, field_wires, edge_wires, fidelity_conditions, tags, injectivity);
    for root in graph.roots {
        goose_wire_derive_source_map::marker(out, graph.nodes[root].record);
        out.append("fn descriptor_"); goose_wire_derive_emit::public_name(out, graph, meta, root); format(out, "() -> u32 { return ", ids[root], "; }\n");
        out.append("fn schema_"); goose_wire_derive_emit::public_name(out, graph, meta, root);
        out.append("(result: goose_wire_schema::Export&, graph: goose_wire_descriptor::DescriptorGraph&, options: goose_wire_schema::Options&, direction: goose_wire_schema::Direction, ws: goose_wire_workspace::DecodeWorkspace&, limits: goose_wire_model::Limits) -> bool {\n");
        format(out, "    return goose_wire_schema::export_schema(result, graph, ", ids[root], ", direction, options, ws, limits);\n}\n");
    }
    return true;
}
fn bind_wire(wires: WireSet[>..]&, mapping: WireSet, encode: bool) {
    for &previous in wires {
        if previous.index != mapping.index || previous.context != mapping.context { continue; }
        if encode { previous.serialization = mapping.serialization; }
        else { previous.deserialization = mapping.deserialization; }
        return;
    }
    wires.push(mapping);
}
fn output(out: u8[>..]&, graph: goose_wire_descriptor::DescriptorGraph&, options: goose_wire_schema::Options&, conditional: const ConditionalEdge[:], conditional_types: const ConditionalType[:], field_wires: const WireSet[:], edge_wires: const WireSet[:], fidelity_conditions: const FidelityCondition[:], tags: const TagBinding[:], injectivity: const InjectivityBinding[:]) {
    out.append("fn describe(graph: goose_wire_descriptor::DescriptorGraph&, options: goose_wire_schema::Options&, direction: goose_wire_schema::Direction, ws: goose_wire_workspace::DecodeWorkspace&, context: goose_wire_descriptor::MappingContext) -> bool {\n    if graph.types.len != 0 || graph.fields.len != 0 || graph.variants.len != 0 || graph.aliases.len != 0 || graph.edges.len != 0 || graph.strings.len != 0 || options.enums.len != 0 || options.adapters.len != 0 || options.type_fidelity.len != 0 || options.struct_tags.len != 0 { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"descriptor and schema options owners must be empty\"); }\n");
    out.append("    if !goose_wire_descriptor::validate_mapping_context(context, ws) { return false; }\n");
    out.append("    let mapping: u32 = ");
    for index in goose_wire_descriptor::MAPPING_CONTEXT_COUNT {
        out.append("if "); context_literal(out, index as u32);
        format(out, " { ", index, " } else { ");
    }
    out.append("0xFFFFFFFF");
    for index in goose_wire_descriptor::MAPPING_CONTEXT_COUNT { out.append(" }"); }
    out.append(";\n    if mapping == 0xFFFFFFFF { return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, \"unsupported descriptor mapping context\"); }\n");
    out.append("    if !goose_wire_workspace::begin(ws, context.format, ws.limits, 0) { return false; }\n");
    let bytes = graph.strings.len as u64 + bytes_of(graph.types).len as u64 + bytes_of(graph.fields).len as u64 +
        bytes_of(graph.variants).len as u64 + bytes_of(graph.aliases).len as u64 + bytes_of(graph.edges).len as u64 +
        bytes_of(options.enums).len as u64 + bytes_of(options.adapters).len as u64 + bytes_of(options.type_fidelity).len as u64 + tags.len as u64 * storage_size(goose_wire_schema::StructTagMapping { 0, 0, 0, 0 }) as u64;
    format(out, "    if !goose_wire_workspace::work(ws, ", bytes + graph.types.len as u64 + graph.fields.len as u64 + graph.variants.len as u64 + graph.edges.len as u64, ", 0) { return false; }\n");
    format(out, "    if !goose_wire_workspace::reserve_result(ws, ", bytes, ", 0) { return false; }\n    graph.strings.append(");
    goose_wire_derive_input::literal(out, graph.strings); out.append(");\n");
    var alternative: i64 = 0;
    for item in graph.types {
        out.append("    graph.types.push(");
        var branches: i64 = 0;
        while alternative < conditional_types.len && conditional_types[alternative].index == item.id {
            let selected = conditional_types[alternative];
            out.append("if direction == goose_wire_schema::Direction."); out.append(if selected.serialization { "Serialization" } else { "Deserialization" }); out.append(" { ");
            type_literal(out, selected.value, injectivity); out.append(" } else { ");
            alternative++; branches++;
        }
        type_literal(out, item, injectivity);
        for i in branches { out.append(" }"); }
        out.append(");\n");
    }
    for &item, index in graph.fields {
        format(out, "    graph.fields.push(goose_wire_descriptor::FieldDescriptor { id: ", item.id, ", declared_type_id: ", item.declared_type_id, ", type_id: ");
        if !wire_literal(out, field_wires, index as u32) { format(out, item.type_id); }
        format(out, ", name_offset: ", item.name_offset, ", name_length: ", item.name_length, ", input_offset: ", item.input_offset, ", input_length: ", item.input_length, ", alias_start: ", item.alias_start, ", alias_count: ", item.alias_count, ", policies: ", item.policies, ", default_callable: ", item.default_callable, ", encode_callable: ", item.encode_callable, ", decode_callable: ", item.decode_callable, ", source_offset: ", item.source_offset, ", source_length: ", item.source_length, ", source_line: ", item.source_line, ", source_column: ", item.source_column, " });\n");
    }
    for item in graph.variants {
        format(out, "    graph.variants.push(goose_wire_descriptor::VariantDescriptor { declaration_index: ", item.declaration_index, ", payload_type: ");
        let payload = graph.types[item.payload_type];
        // A newtype variant owns its one child directly. The synthetic native
        // payload descriptor records field policy, not another model wrapper.
        if item.kind == goose_wire_model::VARIANT_NEWTYPE && (item.policies & goose_wire_descriptor::EXPLICIT_WIRE) == 0 && payload.kind == goose_wire_model::NEWTYPE {
            if !wire_literal(out, edge_wires, payload.edge_start) { format(out, graph.edges[payload.edge_start]); }
        } else { format(out, item.payload_type); }
        out.append(", kind: ");
        if item.encode_callable != 0 || item.decode_callable != 0 {
            format(out, "if direction == goose_wire_schema::Direction.Serialization { ", if item.encode_callable != 0 { goose_wire_model::VARIANT_NEWTYPE } else { item.kind },
                " } else { ", if item.decode_callable != 0 { goose_wire_model::VARIANT_NEWTYPE } else { item.kind }, " }");
        } else { format(out, item.kind); }
        format(out, ", name_offset: ", item.name_offset, ", name_length: ", item.name_length, ", input_offset: ", item.input_offset, ", input_length: ", item.input_length, ", alias_start: ", item.alias_start, ", alias_count: ", item.alias_count, ", policies: ", item.policies,
            ", encode_callable: ", item.encode_callable, ", decode_callable: ", item.decode_callable, " });\n");
    }
    for item in graph.aliases { format(out, "    graph.aliases.push(goose_wire_descriptor::Name { ", item.offset, ", ", item.length, " });\n"); }
    for item, index in graph.edges {
        out.append("    graph.edges.push(");
        var directional = false;
        if wire_literal(out, edge_wires, index as u32) {
            out.append(");\n");
            continue;
        }
        for edge in conditional { if edge.index == index as u32 { format(out, "if direction == goose_wire_schema::Direction.Serialization { ", edge.serialization, " } else { ", edge.deserialization, " }"); directional = true; break; } }
        if !directional { format(out, item); }
        out.append(");\n");
    }
    for item in options.enums {
        format(out, "    if graph.types[", item.type_id, "].kind == goose_wire_model::ENUM { options.enums.push(goose_wire_schema::EnumMapping { type_id: ", item.type_id, ", shape: goose_wire_schema::EnumShape.",
            if item.shape == goose_wire_schema::EnumShape.Internal { "Internal" } else if item.shape == goose_wire_schema::EnumShape.Adjacent { "Adjacent" }
            else if item.shape == goose_wire_schema::EnumShape.Untagged { "Untagged" } else { "External" }, ", tag: ");
        goose_wire_derive_input::literal(out, item.tag); out.append(", content: "); goose_wire_derive_input::literal(out, item.content);
        format(out, ", fallback_variant: ", item.fallback_variant, " }); }\n");
    }
    for item in options.adapters { format(out, "    if graph.fields[", item.field_index, "].type_id == ", item.wire_type, " { options.adapters.push(goose_wire_schema::Adapter { ", item.field_index, ", ", item.wire_type, ", ", item.directions, ", goose_wire_schema::Fidelity.", if item.fidelity == goose_wire_schema::Fidelity.Opaque { "Opaque" } else if item.fidelity == goose_wire_schema::Fidelity.Approximate { "Approximate" } else { "Exact" }, " }); }\n"); }
    var next_fidelity: i64 = 0;
    for item, index in options.type_fidelity {
        let guarded = next_fidelity < fidelity_conditions.len && fidelity_conditions[next_fidelity].option == index as u32;
        if guarded {
            let condition = fidelity_conditions[next_fidelity];
            format(out, "    if graph.types[", condition.type_id, "].edge_start == ", condition.edge, " && graph.edges[", condition.edge, "] == ", condition.wire, " { ");
            next_fidelity++;
        }
        format(out, "    options.type_fidelity.push(goose_wire_schema::TypeFidelity { ", item.type_id, ", ", item.directions, ", goose_wire_schema::Fidelity.", if item.fidelity == goose_wire_schema::Fidelity.Opaque { "Opaque" } else if item.fidelity == goose_wire_schema::Fidelity.Approximate { "Approximate" } else { "Exact" }, " });");
        if guarded { out.append(" }"); }
        out.push('\n');
    }
    for tag in tags {
        format(out, "    options.struct_tags.push(goose_wire_schema::StructTagMapping { type_id: ", tag.type_id, ", field_index: ", tag.field_index, ", value_offset: if direction == goose_wire_schema::Direction.Serialization { ", tag.serialization.offset, " } else { ", tag.deserialization.offset, " }, value_length: if direction == goose_wire_schema::Direction.Serialization { ", tag.serialization.length, " } else { ", tag.deserialization.length, " } });\n");
    }
    out.append("    if !goose_wire_descriptor::validate(graph, ws) { return false; }\n    ws.state = goose_wire_model::State.Complete;\n    return true;\n}\n\n");
}
fn context_literal(out: u8[>..]&, index: u32) {
    let context = goose_wire_descriptor::mapping_context(index);
    out.append("context.format == goose_wire_model::Format.");
    out.append(if context.format == goose_wire_model::Format.JSON { "JSON" }
        else if context.format == goose_wire_model::Format.CBOR { "CBOR" }
        else if context.format == goose_wire_model::Format.MessagePack { "MessagePack" }
        else if context.format == goose_wire_model::Format.Postcard { "Postcard" } else { "Model" });
    format(out, " && context.profile == ", context.profile);
    if context.format == goose_wire_model::Format.Model {
        out.append(if context.model_human_readable { " && context.model_human_readable" } else { " && !context.model_human_readable" });
    }
}
fn wire_literal(out: u8[>..]&, wires: const WireSet[:], index: u32) -> bool {
    var branches: u32 = 0;
    for wire in wires {
        if wire.index != index { continue; }
        format(out, "if mapping == ", wire.context, " { ");
        format(out, "if direction == goose_wire_schema::Direction.Serialization { ", wire.serialization, " } else { ", wire.deserialization, " }");
        out.append(" } else { ");
        branches++;
    }
    if branches == 0 { return false; }
    out.append("0xFFFFFFFF");
    for i in branches { out.append(" }"); }
    return true;
}
fn injectivity_literal(out: u8[>..]&, value: goose_wire_model::Injectivity) {
    out.append("goose_wire_model::Injectivity.");
    out.append(if value == goose_wire_model::Injectivity.Unknown { "Unknown" }
        else if value == goose_wire_model::Injectivity.Noninjective { "Noninjective" } else { "Proven" });
}
fn injectivity_literal(out: u8[>..]&, item: goose_wire_descriptor::TypeDescriptor, bindings: const InjectivityBinding[:]) {
    let start = item.id as i64 * goose_wire_descriptor::MAPPING_CONTEXT_COUNT as i64;
    if start >= bindings.len { injectivity_literal(out, item.injectivity); return; }
    let first = bindings[start];
    var uniform = true;
    for i in goose_wire_descriptor::MAPPING_CONTEXT_COUNT {
        let selected = bindings[start + i as i64];
        if selected.serialization != first.serialization || selected.deserialization != first.deserialization { uniform = false; break; }
    }
    if uniform {
        if first.serialization == first.deserialization { injectivity_literal(out, first.serialization); return; }
        out.append("if direction == goose_wire_schema::Direction.Serialization { ");
        injectivity_literal(out, first.serialization); out.append(" } else { ");
        injectivity_literal(out, first.deserialization); out.append(" }"); return;
    }
    for i in goose_wire_descriptor::MAPPING_CONTEXT_COUNT {
        let selected = bindings[start + i as i64];
        if i + 1 != goose_wire_descriptor::MAPPING_CONTEXT_COUNT { format(out, "if mapping == ", i, " { "); }
        if selected.serialization == selected.deserialization { injectivity_literal(out, selected.serialization); }
        else {
            out.append("if direction == goose_wire_schema::Direction.Serialization { ");
            injectivity_literal(out, selected.serialization); out.append(" } else { ");
            injectivity_literal(out, selected.deserialization); out.append(" }");
        }
        if i + 1 != goose_wire_descriptor::MAPPING_CONTEXT_COUNT { out.append(" } else { "); }
    }
    for i in goose_wire_descriptor::MAPPING_CONTEXT_COUNT - 1 { out.append(" }"); }
}
fn type_literal(out: u8[>..]&, item: goose_wire_descriptor::TypeDescriptor, injectivity: const InjectivityBinding[:]) {
    format(out, "goose_wire_descriptor::TypeDescriptor { id: ", item.id, ", kind: ", item.kind, ", name_offset: ", item.name_offset, ", name_length: ", item.name_length, ", field_start: ", item.field_start, ", field_count: ", item.field_count, ", variant_start: ", item.variant_start, ", variant_count: ", item.variant_count, ", edge_start: ", item.edge_start, ", edge_count: ", item.edge_count, ", arity: ", item.arity, ", min_length: ", item.min_length, ", max_length: ", item.max_length,
        ", capabilities: (if direction == goose_wire_schema::Direction.Serialization { ", item.capabilities & ~(2 as u64), " } else { ", item.capabilities & ~(1 as u64), " }), ownership: ", item.ownership, ", size_class: goose_wire_descriptor::SizeClass.",
        if item.size_class == goose_wire_descriptor::SizeClass.Root { "Root" } else if item.size_class == goose_wire_descriptor::SizeClass.Resizable { "Resizable" } else if item.size_class == goose_wire_descriptor::SizeClass.Variable { "Variable" } else { "Fixed" },
        ", injectivity: ");
    injectivity_literal(out, item, injectivity);
    out.append(" }");
}
fn bounds(item: goose_wire_descriptor::TypeDescriptor&, meta: goose_wire_tape::DocumentOwner&, record: u32) {
    let kind = goose_wire_derive_input::string(meta, record, "array_kind");
    let extent, ok = goose_wire_derive_input::integer(meta, record, "extent");
    if ok && kind == "fixed" { item.min_length = extent as u64; item.max_length = extent as u64; }
    else if ok && kind == "limited" { item.max_length = extent as u64; }
    else if kind == "sized" {
        let storage = goose_wire_derive_input::string(meta, record, "length_storage");
        item.max_length = if storage == "u8" { 255 } else if storage == "u16" { 65535 } else if storage == "u32" { 4294967295 } else { 0x7FFFFFFFFFFFFFFF };
    }
}
