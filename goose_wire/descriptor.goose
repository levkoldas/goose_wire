namespace goose_wire_descriptor;
import std;
import model;
import error;
import workspace;
import cbor_keys;

let SERIALIZE: u64 = 1;
let DESERIALIZE: u64 = 2;
let REQUIRED: u64 = 4;
let SKIP_SERIALIZING: u64 = 8;
let SKIP_DESERIALIZING: u64 = 16;
let FLATTEN: u64 = 32;
let BORROW: u64 = 64;
let HAS_DEFAULT: u64 = 128;
let TRANSPARENT: u64 = 256;
let DENY_UNKNOWN: u64 = 512;
let REPLAYABLE: u64 = 1024;
let CONTEXTUAL: u64 = 2048;
let TRANSACTIONAL: u64 = 4096;
let CAPTURE: u64 = 8192;
let CONDITIONAL: u64 = 16384;
let PRESENCE: u64 = 32768;
// type_id names the registered concrete wire schema even when callable IDs
// retain the application codec identity for reflection.
let EXPLICIT_WIRE: u64 = 65536;
let NONZERO: u64 = 131072;
let ROOT_OWNED: u8 = 8;
let OWNED: u8 = 1;
let INPUT_BORROW: u8 = 2;
let TEXT_BORROW: u8 = 4;

let MODEL_PROFILE: u64 = 0;
let JSON_NORMAL: u64 = 1;
let JSON_JCS: u64 = 2;
let CBOR_NORMAL: u64 = 1;
let CBOR_DETERMINISTIC: u64 = 2;
let MESSAGEPACK_NAMED: u64 = 1;
let MESSAGEPACK_TUPLE: u64 = 2;
let POSTCARD_STANDARD: u64 = 0;
let MAPPING_CONTEXT_COUNT: u32 = 9;

// The selected wire mapping is exact, not a human-readable/binary category.
// Model recorders alone allow a caller-selected human-readable fork.
struct MappingContext {
    format: goose_wire_model::Format,
    profile: u64,
    model_human_readable: bool = false
}
fn is_human_readable(context: MappingContext) -> bool {
    return if context.format == goose_wire_model::Format.Model { context.model_human_readable }
        else { goose_wire_model::capabilities(context.format).human_readable };
}
// Closed enumeration for generators and their independently compiled consumers.
// Indexes are build-time selections, not untrusted wire input.
fn mapping_context(index: u32) -> MappingContext {
    assert(index < MAPPING_CONTEXT_COUNT);
    if index == 0 { return MappingContext { goose_wire_model::Format.JSON, JSON_NORMAL }; }
    if index == 1 { return MappingContext { goose_wire_model::Format.CBOR, CBOR_NORMAL }; }
    if index == 2 { return MappingContext { goose_wire_model::Format.MessagePack, MESSAGEPACK_NAMED }; }
    if index == 3 { return MappingContext { goose_wire_model::Format.MessagePack, MESSAGEPACK_TUPLE }; }
    if index == 4 { return MappingContext { goose_wire_model::Format.Postcard, POSTCARD_STANDARD }; }
    if index == 5 || index == 6 { return MappingContext { goose_wire_model::Format.Model, MODEL_PROFILE, index == 6 }; }
    if index == 7 { return MappingContext { goose_wire_model::Format.JSON, JSON_JCS }; }
    return MappingContext { goose_wire_model::Format.CBOR, CBOR_DETERMINISTIC };
}
fn validate_mapping_context(context: MappingContext, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var supported = false;
    if context.format == goose_wire_model::Format.Model { supported = context.profile == MODEL_PROFILE; }
    else if context.format == goose_wire_model::Format.JSON { supported = context.profile == JSON_NORMAL || context.profile == JSON_JCS; }
    else if context.format == goose_wire_model::Format.CBOR { supported = context.profile == CBOR_NORMAL || context.profile == CBOR_DETERMINISTIC; }
    else if context.format == goose_wire_model::Format.MessagePack { supported = context.profile == MESSAGEPACK_NAMED || context.profile == MESSAGEPACK_TUPLE; }
    else if context.format == goose_wire_model::Format.Postcard { supported = context.profile == POSTCARD_STANDARD; }
    if !supported {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, "descriptor mapping profile is unsupported for this format");
    }
    if context.format != goose_wire_model::Format.Model && context.model_human_readable {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "human-readable override belongs only to the model recorder");
    }
    return true;
}
fn scalar_injectivity(context: MappingContext, kind: u8,
                      declared: goose_wire_model::Injectivity) -> goose_wire_model::Injectivity {
    if declared != goose_wire_model::Injectivity.Proven { return declared; }
    if (kind == goose_wire_model::F16 || kind == goose_wire_model::F32 || kind == goose_wire_model::F64) &&
       ((context.format == goose_wire_model::Format.JSON && context.profile == JSON_JCS) ||
        (context.format == goose_wire_model::Format.CBOR && context.profile == CBOR_DETERMINISTIC)) {
        return goose_wire_model::Injectivity.Noninjective;
    }
    return declared;
}
fn optional_injectivity(context: MappingContext, child_kind: u8,
                        child: goose_wire_model::Injectivity) -> goose_wire_model::Injectivity {
    if context.format == goose_wire_model::Format.Postcard || context.format == goose_wire_model::Format.Model {
        return child;
    }
    if child_kind == goose_wire_model::NONE || child_kind == goose_wire_model::SOME ||
       child_kind == goose_wire_model::NULL || child_kind == goose_wire_model::UNIT ||
       (child_kind == goose_wire_model::UNIT_STRUCT && context.format != goose_wire_model::Format.MessagePack) {
        return goose_wire_model::Injectivity.Noninjective;
    }
    if child == goose_wire_model::Injectivity.Noninjective { return child; }
    // Nullability hidden by a custom/enum/newtype mapping is not guessed.
    if child_kind == goose_wire_model::NEWTYPE || child_kind == goose_wire_model::ENUM {
        return goose_wire_model::Injectivity.Unknown;
    }
    return child;
}

enum SizeClass { Fixed, Variable, Resizable, Root }
struct TypeDescriptor {
    id: u32,
    kind: u8,
    name_offset: u64 = 0,
    name_length: u64 = 0,
    field_start: u32 = 0,
    field_count: u32 = 0,
    variant_start: u32 = 0,
    variant_count: u32 = 0,
    edge_start: u32 = 0,
    edge_count: u32 = 0,
    arity: u64 = 0,
    min_length: u64 = 0,
    max_length: u64 = 0xFFFFFFFFFFFFFFFF,
    capabilities: u64 = 3,
    ownership: u8 = 1,
    injectivity: goose_wire_model::Injectivity = goose_wire_model::Injectivity.Proven,
    size_class: SizeClass = SizeClass.Fixed
}
struct FieldDescriptor {
    id: u32,
    declared_type_id: u32, // Native declaration, independent of adapter and direction.
    type_id: u32,          // Selected wire descriptor for this view.
    name_offset: u64 = 0,
    name_length: u64 = 0,
    input_offset: u64 = 0,
    input_length: u64 = 0,
    alias_start: u32 = 0,
    alias_count: u32 = 0,
    policies: u64 = 3,
    default_callable: u32 = 0,
    encode_callable: u32 = 0,
    decode_callable: u32 = 0,
    source_offset: u64 = 0,
    source_length: u64 = 0,
    source_line: u32 = 0,
    source_column: u32 = 0
}
struct VariantDescriptor {
    declaration_index: u32,
    payload_type: u32,
    kind: u8,
    name_offset: u64 = 0,
    name_length: u64 = 0,
    input_offset: u64 = 0,
    input_length: u64 = 0,
    alias_start: u32 = 0,
    alias_count: u32 = 0,
    policies: u64 = 3,
    encode_callable: u32 = 0,
    decode_callable: u32 = 0
}
struct Name { offset: u64, length: u64 }
root struct DescriptorGraph {
    types: TypeDescriptor[>..<] = [],
    fields: FieldDescriptor[>..<] = [],
    variants: VariantDescriptor[>..<] = [],
    aliases: Name[>..<] = [],
    edges: u32[>..<] = [],
    strings: u8[>..<] = []
}
fn span_ok(graph: DescriptorGraph&, offset: u64, length: u64) -> bool {
    offset <= graph.strings.len as u64 && length <= graph.strings.len as u64 - offset
}
fn name(graph: DescriptorGraph&, offset: u64, length: u64) -> const u8[:] {
    let start = offset as i64;
    let end = (offset + length) as i64;
    graph.strings[start..end]
}
fn validate(graph: DescriptorGraph&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    for item, index in graph.types {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        if item.id as i64 != index || item.kind == 0 || item.kind > goose_wire_model::ENUM ||
           !span_ok(graph, item.name_offset, item.name_length) ||
           !goose_wire_model::within(item.field_start, item.field_count, graph.fields.len as u64) ||
           !goose_wire_model::within(item.variant_start, item.variant_count, graph.variants.len as u64) ||
           !goose_wire_model::within(item.edge_start, item.edge_count, graph.edges.len as u64) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "invalid type descriptor");
        }
        // Capture bags are explicit ordered retained dynamic members, not an
        // ordinary typed Map<K,V> with fabricated key/value storage edges.
        if (item.capabilities & CAPTURE) != 0 && (item.kind != goose_wire_model::MAP || item.edge_count != 0) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "capture bag requires edge-free dynamic Map descriptor");
        }
        if (item.capabilities & NONZERO) != 0 && (item.kind < goose_wire_model::I8 || item.kind > goose_wire_model::U128) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "NonZero requires an integer descriptor");
        }
        if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { return false; }
    }
    for field in graph.fields {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        if field.type_id as i64 >= graph.types.len || field.declared_type_id as i64 >= graph.types.len ||
           !span_ok(graph, field.name_offset, field.name_length) ||
           !span_ok(graph, field.input_offset, field.input_length) ||
           !span_ok(graph, field.source_offset, field.source_length) ||
           !goose_wire_model::within(field.alias_start, field.alias_count, graph.aliases.len as u64) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "invalid field descriptor");
        }
        if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { return false; }
    }
    for variant in graph.variants {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        if variant.payload_type as i64 >= graph.types.len ||
           !span_ok(graph, variant.name_offset, variant.name_length) ||
           !span_ok(graph, variant.input_offset, variant.input_length) ||
           !goose_wire_model::within(variant.alias_start, variant.alias_count, graph.aliases.len as u64) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "invalid variant descriptor");
        }
        if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { return false; }
    }
    for alias in graph.aliases {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        if !span_ok(graph, alias.offset, alias.length) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "invalid alias descriptor");
        }
        if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { return false; }
    }
    for edge in graph.edges {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        if edge as i64 >= graph.types.len {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, "unresolved descriptor edge");
        }
        if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { return false; }
    }
    return true;
}
// Exact accepted-name matching is also the bounded fallback for generated
// tables. Aliases return the same field ID, not a second assignment slot.
fn field_for_name(graph: DescriptorGraph&, type_id: u32, key: const u8[:],
                  ws: goose_wire_workspace::DecodeWorkspace&) -> u32, bool {
    if type_id as i64 >= graph.types.len {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "unknown descriptor type");
        return 0, false;
    }
    let item = graph.types[type_id];
    for i in item.field_count {
        let field = graph.fields[item.field_start + i];
        if (field.policies & DESERIALIZE) == 0 || (field.policies & SKIP_DESERIALIZING) != 0 { continue; }
        if !goose_wire_workspace::work(ws, 1, 0) { return 0, false; }
        let order, compared = goose_wire_cbor_keys::bytes_compare(name(graph, field.input_offset, field.input_length), key, ws);
        if !compared { return 0, false; }
        if order == 0 { return field.id, true; }
        for j in field.alias_count {
            let alias = graph.aliases[field.alias_start + j];
            if !goose_wire_workspace::work(ws, 1, 0) { return 0, false; }
            let order, compared = goose_wire_cbor_keys::bytes_compare(name(graph, alias.offset, alias.length), key, ws);
            if !compared { return 0, false; }
            if order == 0 { return field.id, true; }
        }
    }
    return 0, false;
}

// Flat traversal visits each concrete descriptor once, including cyclic graphs.
// Exporters choose their own notation and directional interpretation. F is an
// ordinary compile-time overload set, not stored behavior or runtime erasure.
struct Edge { index: u32, target: u32 }
fn visit<S, F>(graph: DescriptorGraph&, state: S&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !validate(graph, ws) { return false; }
    for item in graph.types {
        if !goose_wire_workspace::work(ws, 1, 0) || !F(state, graph, item, ws) {
            if ws.error.category == goose_wire_error::Category.None { goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "descriptor visitor rejected type"); }
            return false;
        }
    }
    for item in graph.fields {
        if !goose_wire_workspace::work(ws, 1, 0) || !F(state, graph, item, ws) {
            if ws.error.category == goose_wire_error::Category.None { goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "descriptor visitor rejected field"); }
            return false;
        }
    }
    for item in graph.variants {
        if !goose_wire_workspace::work(ws, 1, 0) || !F(state, graph, item, ws) {
            if ws.error.category == goose_wire_error::Category.None { goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "descriptor visitor rejected variant"); }
            return false;
        }
    }
    for target, index in graph.edges {
        if !goose_wire_workspace::work(ws, 1, 0) || !F(state, graph, Edge { index as u32, target }, ws) {
            if ws.error.category == goose_wire_error::Category.None { goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "descriptor visitor rejected edge"); }
            return false;
        }
    }
    return ws.error.category == goose_wire_error::Category.None;
}
