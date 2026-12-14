// Directional JSON Schema 2020-12 exporter. Sources: JSON Schema core and
// validation (2020-12), sections 8-11 and 6; design revision 2 section 20.
// Definitions are emitted once, never recursively expanded. Qualified concrete
// descriptor names, encoded collision-free as hex, are the public identity.
namespace goose_wire_schema;
import std;
import json;
import model;
import descriptor;
import workspace;
import error;
import unicode;
import cbor_keys;

enum Direction { Serialization, Deserialization }
enum Fidelity { Exact, Approximate, Opaque }
enum EnumShape { Unspecified, External, Internal, Adjacent, Untagged }
let FLOAT_ROUNDING: u64 = 1;
let MISSING_METADATA: u64 = 2;
let CUSTOM_HOOK: u64 = 4;
let FLATTEN_UNRESOLVED: u64 = 8;
let DEFAULT_EFFECTS: u64 = 16;
let UNTAGGED_SELECTION: u64 = 32;
let MAP_KEYS: u64 = 64;
let UTF8_BYTE_LENGTH: u64 = 128;
let CONDITIONAL_OMISSION: u64 = 256;
let INTEGER_LEXEME: u64 = 512;
let BORROW_LIFETIME: u64 = 1024;
let DYNAMIC_CAPTURE: u64 = 2048;
// Enum representation is not present in DescriptorGraph. Callers must supply
// the selected mapping; absent metadata is opaque, never guessed from names.
struct EnumMapping {
    type_id: u32,
    shape: EnumShape,
    tag: u8[..256] = [],
    content: u8[..256] = [],
    fallback_variant: u32 = 0xFFFFFFFF
}
// A schema adapter declares a wire descriptor, not an executable callback.
// Its fidelity is an explicit contract supplied by the adapter author.
struct Adapter {
    field_index: u32,
    wire_type: u32,
    directions: u64 = 3,
    fidelity: Fidelity = Fidelity.Exact
}
// Generated directional conversions already supply the selected wire edge.
// This declaration records effects/validation that edge alone cannot express;
// it can lower fidelity, never erase a child's runtime-only restrictions.
struct TypeFidelity {
    type_id: u32,
    directions: u64 = 3,
    fidelity: Fidelity = Fidelity.Opaque
}
// A virtual required TEXT field participates in the real wire descriptor, not
// the native construction slots. Its selected directional value is constant.
struct StructTagMapping {
    type_id: u32,
    field_index: u32,
    value_offset: u64,
    value_length: u64
}
root struct Options {
    enums: EnumMapping[>..<] = [],
    adapters: Adapter[>..<] = [],
    type_fidelity: TypeFidelity[>..<] = [],
    struct_tags: StructTagMapping[>..<] = [],
    schema_id: u8[>..<] = [],
    alias_limit: u32 = 32
}
struct NodeReport {
    type_id: u32,
    fidelity: Fidelity = Fidelity.Exact,
    reasons: u64 = 0
}
root struct Export {
    bytes: u8[>..<] = [],
    nodes: NodeReport[>..<] = [],
    fidelity: Fidelity = Fidelity.Exact,
    reasons: u64 = 0,
    complete: bool = false,
    byte_limit: u64 = 0xFFFFFFFFFFFFFFFF,
    output_failed: bool = false
}
// A scoped writer keeps the public result independent of its workspace while
// admitting every bounded output mutation before native growth/copy.
struct Writer { result: Export&, workspace: goose_wire_workspace::DecodeWorkspace& }
fn room(out: Writer&, count: u64) -> bool {
    if out.result.output_failed || out.workspace.error.category != goose_wire_error::Category.None {
        out.result.output_failed = true; return false;
    }
    if !goose_wire_model::within(out.result.bytes.len as u64, count, out.result.byte_limit) {
        out.result.output_failed = true;
        return goose_wire_workspace::fail(out.workspace, goose_wire_error::Category.LimitExceeded, 0, "schema output budget exceeded");
    }
    if !goose_wire_workspace::reserve_result(out.workspace, count, 0) { out.result.output_failed = true; return false; }
    if !goose_wire_workspace::retain_component(out.workspace, goose_wire_model::MemoryComponent.ByteSpool, count, true, 0) {
        goose_wire_workspace::release_result(out.workspace, count, 0);
        out.result.output_failed = true; return false;
    }
    if !goose_wire_workspace::admit_output(out.workspace, count, 0) {
        goose_wire_workspace::release_component(out.workspace, goose_wire_model::MemoryComponent.ByteSpool, count, true, 0);
        goose_wire_workspace::release_result(out.workspace, count, 0);
        out.result.output_failed = true; return false;
    }
    return true;
}
fn append(out: Writer&, value: const u8[:]) {
    var at: i64 = 0;
    while at < value.len {
        let end = at + min(128, value.len - at);
        let count = (end - at) as u64;
        if !room(out, count) { return; }
        out.result.bytes.append(value[at..end]);
        at = end;
        if !goose_wire_workspace::cancellation_probe(out.workspace, count, 0) { out.result.output_failed = true; return; }
    }
}
fn push(out: Writer&, value: u8) {
    if !room(out, 1) { return; }
    out.result.bytes.push(value);
    if !goose_wire_workspace::cancellation_probe(out.workspace, 1, 0) { out.result.output_failed = true; }
}
fn format(out: Writer&, value: u64) {
    var length: u64 = 1;
    var remaining = value;
    while remaining >= 10 { remaining /= 10; length++; }
    if !room(out, length) { return; }
    ::format(out.result.bytes, value);
    if !goose_wire_workspace::cancellation_probe(out.workspace, length, 0) { out.result.output_failed = true; }
}
fn discard_output(out: Writer&, count: u64) {
    goose_wire_workspace::release_component(out.workspace, goose_wire_model::MemoryComponent.ByteSpool, count, true, 0);
    goose_wire_workspace::release_result(out.workspace, count, 0);
    out.workspace.accounting.output_bytes -= count;
}
fn direction_bit(direction: Direction) -> u64 {
    if direction == Direction.Serialization { goose_wire_descriptor::SERIALIZE }
    else { goose_wire_descriptor::DESERIALIZE }
}
fn active(policies: u64, direction: Direction) -> bool {
    let skip = if direction == Direction.Serialization { goose_wire_descriptor::SKIP_SERIALIZING }
               else { goose_wire_descriptor::SKIP_DESERIALIZING };
    (policies & direction_bit(direction)) != 0 && (policies & skip) == 0
}
fn worse(left: Fidelity, right: Fidelity) -> Fidelity {
    if left == Fidelity.Opaque || right == Fidelity.Opaque { Fidelity.Opaque }
    else if left == Fidelity.Approximate || right == Fidelity.Approximate { Fidelity.Approximate }
    else { Fidelity.Exact }
}
fn fidelity_text(value: Fidelity) -> const u8[:] {
    if value == Fidelity.Exact { "exact" }
    else if value == Fidelity.Approximate { "over-approximation" } else { "opaque" }
}
fn enum_mapping(options: Options&, id: u32) -> EnumMapping {
    for mapping in options.enums { if mapping.type_id == id { return mapping; } }
    return EnumMapping { id, EnumShape.Unspecified };
}
fn adapter(options: Options&, index: u32, direction: Direction) -> Adapter, bool {
    for item in options.adapters {
        if item.field_index == index && (item.directions & direction_bit(direction)) != 0 {
            return item, true;
        }
    }
    return Adapter { index, 0 }, false;
}
fn hooked(field: goose_wire_descriptor::FieldDescriptor, direction: Direction) -> bool {
    if direction == Direction.Serialization { field.encode_callable != 0 }
    else { field.decode_callable != 0 }
}
fn field_type(graph: goose_wire_descriptor::DescriptorGraph&, options: Options&, index: u32,
              direction: Direction) -> u32 {
    let item, found = adapter(options, index, direction);
    return if found { item.wire_type } else { graph.fields[index].type_id };
}
fn field_name(graph: goose_wire_descriptor::DescriptorGraph&, field: goose_wire_descriptor::FieldDescriptor,
              direction: Direction, index: u32) -> const u8[:] {
    if index > 0 {
        let alias = graph.aliases[field.alias_start + index - 1];
        return goose_wire_descriptor::name(graph, alias.offset, alias.length);
    }
    return if direction == Direction.Serialization {
        goose_wire_descriptor::name(graph, field.name_offset, field.name_length)
    } else { goose_wire_descriptor::name(graph, field.input_offset, field.input_length) };
}
fn name_count(field: goose_wire_descriptor::FieldDescriptor, direction: Direction) -> u32 {
    if direction == Direction.Serialization { 1 } else { field.alias_count + 1 }
}
fn definition_key(out: Writer&, graph: goose_wire_descriptor::DescriptorGraph&, id: u32,
                  direction: Direction) {
    out.append(if direction == Direction.Serialization { "serialize_strict_json_" } else { "deserialize_strict_json_" });
    let item = graph.types[id];
    for byte in goose_wire_descriptor::name(graph, item.name_offset, item.name_length) {
        out.push("0123456789abcdef"[byte >> 4]);
        out.push("0123456789abcdef"[byte & 15]);
    }
}
fn reference(out: Writer&, graph: goose_wire_descriptor::DescriptorGraph&, id: u32,
             direction: Direction) {
    // Keys contain only ASCII hex/underscores, so no URI/pointer escaping is needed.
    out.append("{\"$ref\":\"#/$defs/");
    definition_key(out, graph, id, direction);
    out.append("\"}");
}
fn quote(out: Writer&, text: const u8[:]) {
    push(out, '"');
    var at: i64 = 0;
    while at < text.len && !out.result.output_failed {
        // Even 32 control bytes expand to only 192 output bytes. The shared
        // pure body emitter cannot fail between admission and this probe.
        let end = at + min(32, text.len - at);
        let length, fits = goose_wire_unicode::json_string_size_checked(text[at..end], out.workspace);
        if !fits { out.result.output_failed = true; return; }
        let count = length - 2;
        if !room(out, count) { return; }
        goose_wire_unicode::append_json_string_content_validated(out.result.bytes, text[at..end]);
        at = end;
        if !goose_wire_workspace::cancellation_probe(out.workspace, count, 0) { out.result.output_failed = true; return; }
    }
    push(out, '"');
}
fn annotation(out: Writer&, report: NodeReport) {
    out.append("\"x-goose_wire-fidelity\":");
    quote(out, fidelity_text(report.fidelity));
    out.append(",\"x-goose_wire-reasons\":");
    format(out, report.reasons);
    out.append(",\"x-goose_wire-runtime-only\":[\"scalar UTF-8 and lexical validation\",\"identical duplicate property occurrences\",\"resource budgets\"");
    if (report.reasons & INTEGER_LEXEME) != 0 {
        out.append(",\"integer lexemes exclude fraction and exponent spellings; JSON Schema integers are mathematical values\"");
    }
    if (report.reasons & FLOAT_ROUNDING) != 0 {
        out.append(",\"IEEE target rounding and finite range; lexical numeric-token budget\"");
    }
    if (report.reasons & UTF8_BYTE_LENGTH) != 0 {
        out.append(",\"UTF-8 byte length; JSON Schema length counts scalars\"");
    }
    if (report.reasons & (CUSTOM_HOOK | DEFAULT_EFFECTS | CONDITIONAL_OMISSION)) != 0 {
        out.append(",\"runtime default, conversion and predicate effects\"");
    }
    if (report.reasons & BORROW_LIFETIME) != 0 {
        out.append(",\"immutable source leases and caller-owner lifetimes/epochs\"");
    }
    if (report.reasons & DYNAMIC_CAPTURE) != 0 {
        out.append(",\"captured member order, duplicate policy and retained dynamic-value limits\"");
    }
    out.push(']');
}
struct NameGroup { head: i64, depth: u64 }
// Partition equal prefixes by the next byte. End-of-name is distinct from
// every byte, including NUL. Only non-singleton buckets need another pass:
// O(total name bytes) work, O(types) links, no recursion or copied strings.
fn unique_names(graph: goose_wire_descriptor::DescriptorGraph&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if graph.types.len < 2 { return true; }
    // Dense validated u32 IDs bound both products. Pending groups are disjoint
    // and contain at least two IDs, even when names have very long prefixes.
    let count = graph.types.len as u64;
    let bytes = count * 8 + (count / 2) * storage_size(NameGroup { 0, 0 });
    if !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, bytes, 0) { return false; }
    var links: i64[>..<] = [];
    var pending: NameGroup[>..<] = [];
    for i in graph.types.len {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        ::push(links, i - 1);
        if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { return false; }
    }
    ::push(pending, NameGroup { links.len - 1, 0 });
    var buckets: i64[256] = [-1; 256];
    while pending.len != 0 {
        let group = pending.pop();
        var id = group.head;
        var ended = false;
        var touched: u8[..256] = [];
        while id >= 0 {
            if !goose_wire_workspace::key_work(ws, 1, 0) { return false; }
            let item = graph.types[id];
            let next = links[id];
            if group.depth == item.name_length {
                if ended {
                    return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "duplicate concrete schema identity");
                }
                ended = true;
            } else {
                let byte = graph.strings[(item.name_offset + group.depth) as i64];
                if buckets[byte] == -1 { ::push(touched, byte); }
                links[id] = buckets[byte];
                buckets[byte] = id;
            }
            id = next;
            if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { return false; }
        }
        for byte in touched {
            if !goose_wire_workspace::work(ws, 1, 0) { return false; }
            let head = buckets[byte];
            if links[head] != -1 { ::push(pending, NameGroup { head, group.depth + 1 }); }
            buckets[byte] = -1;
            if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { return false; }
        }
    }
    return true;
}
fn validate_metadata(graph: goose_wire_descriptor::DescriptorGraph&, options: Options&,
                     ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_descriptor::validate(graph, ws) { return false; }
    if !goose_wire_unicode::validate_text(graph.strings, ws) || !goose_wire_unicode::validate_text(options.schema_id, ws) { return false; }
    for item in graph.types {
        if item.min_length > item.max_length {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "schema minimum length exceeds maximum");
        }
        if item.name_length == 0 {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidText, 0, "schema definitions require qualified concrete names");
        }
        if !goose_wire_unicode::validate_text(goose_wire_descriptor::name(graph, item.name_offset, item.name_length), ws) { return false; }
        var capture_count: u32 = 0;
        for n in item.field_count {
            let field = graph.fields[item.field_start + n];
            if (field.policies & goose_wire_descriptor::CAPTURE) == 0 { continue; }
            let bag = graph.types[field.type_id];
            capture_count++;
            if bag.kind != goose_wire_model::MAP || (bag.capabilities & goose_wire_descriptor::CAPTURE) == 0 ||
               bag.edge_count != 0 || capture_count > 1 ||
               (item.capabilities & goose_wire_descriptor::DENY_UNKNOWN) != 0 ||
               (field.policies & (goose_wire_descriptor::REQUIRED | goose_wire_descriptor::HAS_DEFAULT | goose_wire_descriptor::FLATTEN)) != 0 {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "incompatible dynamic capture descriptor");
            }
        }
    }
    let saved = goose_wire_workspace::mark(ws);
    let distinct = unique_names(graph, ws);
    if !goose_wire_workspace::restore(ws, saved) || !distinct { return false; }
    for field in graph.fields {
        if field.alias_count > options.alias_limit || field.alias_count == 0xFFFFFFFF {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, "schema alias expansion limit exceeded");
        }
        if !goose_wire_unicode::validate_text(goose_wire_descriptor::name(graph, field.name_offset, field.name_length), ws) ||
           !goose_wire_unicode::validate_text(goose_wire_descriptor::name(graph, field.input_offset, field.input_length), ws) { return false; }
    }
    for item in graph.aliases {
        if !goose_wire_unicode::validate_text(goose_wire_descriptor::name(graph, item.offset, item.length), ws) { return false; }
    }
    for item in graph.variants {
        if item.alias_count > options.alias_limit || item.alias_count == 0xFFFFFFFF ||
           item.kind < goose_wire_model::VARIANT_UNIT || item.kind > goose_wire_model::VARIANT_STRUCT {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "invalid variant schema metadata");
        }
        if !goose_wire_unicode::validate_text(goose_wire_descriptor::name(graph, item.name_offset, item.name_length), ws) ||
           !goose_wire_unicode::validate_text(goose_wire_descriptor::name(graph, item.input_offset, item.input_length), ws) { return false; }
    }
    for item, i in options.enums {
        if item.type_id as i64 >= graph.types.len || graph.types[item.type_id].kind != goose_wire_model::ENUM ||
           ((item.shape == EnumShape.Internal || item.shape == EnumShape.Adjacent) && item.tag.len == 0) ||
           (item.shape == EnumShape.Adjacent && (item.content.len == 0 || item.tag == item.content)) {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "invalid enum schema mapping");
        }
        if !goose_wire_unicode::validate_text(item.tag, ws) || !goose_wire_unicode::validate_text(item.content, ws) { return false; }
        if item.fallback_variant != 0xFFFFFFFF {
            var found = false;
            let descriptor = graph.types[item.type_id];
            for n in descriptor.variant_count {
                let variant = graph.variants[descriptor.variant_start + n];
                if variant.declaration_index != item.fallback_variant { continue; }
                if found || variant.kind != goose_wire_model::VARIANT_UNIT ||
                   !active(variant.policies, Direction.Deserialization) || item.shape == EnumShape.Untagged {
                    return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "fallback requires one enabled unit variant in a tagged mapping");
                }
                found = true;
            }
            if !found { return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "fallback declaration index is not in this enum"); }
        }
        for j in i {
            if options.enums[j].type_id == item.type_id {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "duplicate enum schema mapping");
            }
        }
    }
    for item, i in options.struct_tags {
        if item.type_id as i64 >= graph.types.len || item.field_index as i64 >= graph.fields.len ||
           item.value_offset > graph.strings.len as u64 || item.value_length > graph.strings.len as u64 - item.value_offset {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "invalid named-struct tag mapping bounds");
        }
        let owner = graph.types[item.type_id];
        let field = graph.fields[item.field_index];
        if owner.kind != goose_wire_model::STRUCT || item.field_index < owner.field_start ||
           item.field_index - owner.field_start >= owner.field_count || field.id != 0xFFFFFFFF ||
           graph.types[field.type_id].kind != goose_wire_model::TEXT ||
           (field.policies & (goose_wire_descriptor::SERIALIZE | goose_wire_descriptor::DESERIALIZE | goose_wire_descriptor::REQUIRED)) !=
               (goose_wire_descriptor::SERIALIZE | goose_wire_descriptor::DESERIALIZE | goose_wire_descriptor::REQUIRED) ||
           (field.policies & (goose_wire_descriptor::FLATTEN | goose_wire_descriptor::CAPTURE | goose_wire_descriptor::HAS_DEFAULT |
               goose_wire_descriptor::CONDITIONAL | goose_wire_descriptor::SKIP_SERIALIZING | goose_wire_descriptor::SKIP_DESERIALIZING)) != 0 ||
           field.encode_callable != 0 || field.decode_callable != 0 {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "named-struct tag must identify its required virtual TEXT field");
        }
        if !goose_wire_unicode::validate_text(goose_wire_descriptor::name(graph, item.value_offset, item.value_length), ws) { return false; }
        for j in i {
            if options.struct_tags[j].type_id == item.type_id || options.struct_tags[j].field_index == item.field_index {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "duplicate named-struct tag mapping");
            }
        }
    }
    for item, i in options.adapters {
        if item.field_index as i64 >= graph.fields.len || item.wire_type as i64 >= graph.types.len ||
           item.directions == 0 || (item.directions & 3) != item.directions {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "invalid schema adapter descriptor");
        }
        for j in i {
            let other = options.adapters[j];
            if other.field_index == item.field_index && (other.directions & item.directions) != 0 {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "duplicate directional schema adapter");
            }
        }
    }
    if options.type_fidelity.len == 0 { return true; }
    if !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.DuplicateIndexes, graph.types.len as u64, 0) { return false; }
    var seen: u8[>..<] = [];
    for i in graph.types.len {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        ::push(seen, 0);
        if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { return false; }
    }
    for item in options.type_fidelity {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        if item.type_id as i64 >= graph.types.len || item.directions == 0 ||
           (item.directions & 3) != item.directions {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "invalid directional type fidelity");
        }
        if (seen[item.type_id] & item.directions as u8) != 0 {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "duplicate directional type fidelity");
        }
        seen[item.type_id] |= item.directions as u8;
        if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { return false; }
    }
    return goose_wire_workspace::restore(ws, saved);
}
struct FlattenChoice { field_index: u32, ordinal: u32 }
// Iterative flatten expansion merges fields before closing the parent object.
// Cycles, unsupported maps, adapters and repeated flatten ownership are opaque;
// one text-keyed dynamic map is a documented over-approximation.
fn collect_fields(graph: goose_wire_descriptor::DescriptorGraph&, options: Options&, id: u32,
                  direction: Direction, fields: u32[>..<]&, pending: u32[>..<]&,
                  ws: goose_wire_workspace::DecodeWorkspace&, choices: const FlattenChoice[:] = []) -> bool {
    ::push(pending, id);
    var cursor: i64 = 0;
    while cursor < pending.len {
        let item = graph.types[pending[cursor]];
        cursor++;
        for i in item.field_count {
            if !goose_wire_workspace::work(ws, 1, 0) { return false; }
            let index = item.field_start + i;
            let field = graph.fields[index];
            if !active(field.policies, direction) { continue; }
            if (field.policies & goose_wire_descriptor::CAPTURE) != 0 {
                for previous in fields {
                    if (graph.fields[previous].policies & goose_wire_descriptor::CAPTURE) != 0 ||
                       ((graph.fields[previous].policies & goose_wire_descriptor::FLATTEN) != 0 &&
                        graph.types[graph.fields[previous].type_id].kind == goose_wire_model::MAP) { return false; }
                }
                ::push(fields, index); continue;
            }
            if (field.policies & goose_wire_descriptor::FLATTEN) == 0 { ::push(fields, index); continue; }
            let supplied, has_adapter = adapter(options, index, direction);
            if hooked(field, direction) || has_adapter ||
               (field.policies & goose_wire_descriptor::HAS_DEFAULT) != 0 ||
               (direction == Direction.Deserialization && (field.policies & goose_wire_descriptor::REQUIRED) == 0) { return false; }
            let child = graph.types[field.type_id];
            if child.kind == goose_wire_model::MAP {
                if child.edge_count != 2 || graph.types[graph.edges[child.edge_start]].kind != goose_wire_model::TEXT ||
                   (graph.types[id].capabilities & goose_wire_descriptor::DENY_UNKNOWN) != 0 { return false; }
                for previous in fields {
                    if (graph.fields[previous].policies & goose_wire_descriptor::CAPTURE) != 0 ||
                       ((graph.fields[previous].policies & goose_wire_descriptor::FLATTEN) != 0 &&
                        graph.types[graph.fields[previous].type_id].kind == goose_wire_model::MAP) { return false; }
                }
                ::push(fields, index);
                continue;
            }
            if child.kind == goose_wire_model::ENUM {
                let mapping = enum_mapping(options, child.id);
                if mapping.shape != EnumShape.Internal { return false; }
                var selected = false;
                for choice in choices {
                    if choice.field_index != index { continue; }
                    selected = true;
                    if choice.ordinal == child.variant_count { break; }
                    let variant = graph.variants[child.variant_start + choice.ordinal];
                    if variant.kind == goose_wire_model::VARIANT_UNIT { break; }
                    let payload = graph.types[variant.payload_type];
                    if payload.kind != goose_wire_model::STRUCT { return false; }
                    for seen in pending { if seen == payload.id { return false; } }
                    ::push(pending, payload.id);
                    break;
                }
                if !selected { ::push(fields, index); }
                continue;
            }
            if child.kind != goose_wire_model::STRUCT { return false; }
            for seen in pending { if seen == field.type_id { return false; } }
            ::push(pending, field.type_id);
        }
    }
    return true;
}
fn base_report(graph: goose_wire_descriptor::DescriptorGraph&, options: Options&, id: u32,
               direction: Direction, ws: goose_wire_workspace::DecodeWorkspace&, selected: const i64[:],
               shape: EnumShape) -> NodeReport {
    let item = graph.types[id];
    var report = NodeReport { id };
    let kind = item.kind;
    if !active(item.capabilities, direction) {
        report.fidelity = Fidelity.Opaque; report.reasons |= MISSING_METADATA;
    }
    if (kind >= goose_wire_model::I8 && kind <= goose_wire_model::U128) || kind == goose_wire_model::BYTES {
        report.fidelity = worse(report.fidelity, Fidelity.Approximate);
        report.reasons |= INTEGER_LEXEME;
    }
    if (item.ownership & (goose_wire_descriptor::INPUT_BORROW | goose_wire_descriptor::TEXT_BORROW)) != 0 {
        report.fidelity = worse(report.fidelity, Fidelity.Approximate);
        report.reasons |= BORROW_LIFETIME;
    }
    if kind == goose_wire_model::TEXT && (item.min_length != 0 || item.max_length != 0xFFFFFFFFFFFFFFFF) {
        report.fidelity = worse(report.fidelity, Fidelity.Approximate); report.reasons |= UTF8_BYTE_LENGTH;
    }
    if kind == goose_wire_model::F32 || kind == goose_wire_model::F64 {
        report.fidelity = worse(report.fidelity, Fidelity.Approximate); report.reasons |= FLOAT_ROUNDING;
    } else if kind == goose_wire_model::MAP {
        if (item.capabilities & goose_wire_descriptor::CAPTURE) != 0 {
            report.fidelity = worse(report.fidelity, Fidelity.Approximate); report.reasons |= DYNAMIC_CAPTURE;
        } else if item.edge_count != 2 || graph.types[graph.edges[item.edge_start]].kind != goose_wire_model::TEXT {
            report.fidelity = Fidelity.Opaque; report.reasons |= MAP_KEYS;
        }
    } else if kind == goose_wire_model::ENUM {
        if shape == EnumShape.Unspecified {
            report.fidelity = Fidelity.Opaque; report.reasons |= MISSING_METADATA;
        } else if shape == EnumShape.Untagged {
            report.fidelity = worse(report.fidelity, Fidelity.Approximate); report.reasons |= UNTAGGED_SELECTION;
        }
        for i in item.variant_count {
            if !goose_wire_workspace::work(ws, 1, 0) { return report; }
            let variant = graph.variants[item.variant_start + i];
            if active(variant.policies, direction) {
                let callable = if direction == Direction.Serialization { variant.encode_callable } else { variant.decode_callable };
                if callable != 0 && (variant.policies & goose_wire_descriptor::EXPLICIT_WIRE) == 0 {
                    report.fidelity = Fidelity.Opaque; report.reasons |= CUSTOM_HOOK;
                } else if shape == EnumShape.Internal && variant.kind != goose_wire_model::VARIANT_UNIT &&
                   graph.types[variant.payload_type].kind != goose_wire_model::STRUCT {
                    report.fidelity = Fidelity.Opaque; report.reasons |= MISSING_METADATA;
                }
            }
            if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { return report; }
        }
    } else if kind == goose_wire_model::STRUCT || kind == goose_wire_model::VARIANT_STRUCT {
        var fields: u32[>..<] = [];
        var pending: u32[>..<] = [];
        if !collect_fields(graph, options, id, direction, fields, pending, ws) {
            report.fidelity = Fidelity.Opaque; report.reasons |= FLATTEN_UNRESOLVED;
        }
        for index in fields {
            if !goose_wire_workspace::work(ws, 1, 0) { return report; }
            let field = graph.fields[index];
            if (field.policies & goose_wire_descriptor::FLATTEN) != 0 && graph.types[field.type_id].kind == goose_wire_model::MAP {
                report.fidelity = worse(report.fidelity, Fidelity.Approximate); report.reasons |= FLATTEN_UNRESOLVED;
            }
            if selected.len != 0 && selected[index] >= 0 {
                let supplied = options.adapters[selected[index]];
                report.fidelity = worse(report.fidelity, supplied.fidelity);
                if supplied.fidelity != Fidelity.Exact { report.reasons |= CUSTOM_HOOK; }
            }
            else if hooked(field, direction) { report.fidelity = Fidelity.Opaque; report.reasons |= CUSTOM_HOOK; }
            if direction == Direction.Deserialization && (field.policies & goose_wire_descriptor::HAS_DEFAULT) != 0 {
                report.fidelity = worse(report.fidelity, Fidelity.Approximate); report.reasons |= DEFAULT_EFFECTS;
            }
            if direction == Direction.Serialization && (field.policies & goose_wire_descriptor::CONDITIONAL) != 0 {
                report.fidelity = worse(report.fidelity, Fidelity.Approximate); report.reasons |= CONDITIONAL_OMISSION;
            }
            if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { return report; }
        }
    } else if (kind == goose_wire_model::SEQUENCE || kind == goose_wire_model::SOME || kind == goose_wire_model::NEWTYPE) {
        if item.edge_count != 1 { report.fidelity = Fidelity.Opaque; report.reasons |= MISSING_METADATA; }
    } else if kind == goose_wire_model::TUPLE || kind == goose_wire_model::TUPLE_STRUCT || kind == goose_wire_model::VARIANT_TUPLE {
        if item.edge_count as u64 != item.arity { report.fidelity = Fidelity.Opaque; report.reasons |= MISSING_METADATA; }
    } else if !((kind >= goose_wire_model::BOOL && kind <= goose_wire_model::NONE) ||
                kind == goose_wire_model::UNIT || kind == goose_wire_model::UNIT_STRUCT || kind == goose_wire_model::NULL) {
        report.fidelity = Fidelity.Opaque; report.reasons |= MISSING_METADATA;
    }
    return report;
}
fn include_report(report: NodeReport&, child: NodeReport) {
    report.fidelity = worse(report.fidelity, child.fidelity);
    report.reasons |= child.reasons;
}
struct Dependents { first: i64 = -1, queued: bool = false, shape: EnumShape = EnumShape.Unspecified }
struct ParentLink { id: u32, next: i64 }
fn add_parent(nodes: Dependents[>..<]&, parents: ParentLink[>..<]&, child: u32, parent: u32,
              ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    // Descriptor slices can overlap. Charge each actual dependency, not the
    // lengths of the backing arrays, and never narrow the link index to u32.
    let link = ParentLink { parent, nodes[child].first };
    if !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata, storage_size(link), 0) { return false; }
    nodes[child].first = parents.len;
    ::push(parents, link);
    return true;
}
fn analyze(result: Export&, graph: goose_wire_descriptor::DescriptorGraph&, options: Options&,
           direction: Direction, ws: goose_wire_workspace::DecodeWorkspace&, local_opaque: bool[>..<]&) -> bool {
    if !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata,
        graph.types.len as u64 * storage_size(false), 0) { return false; }
    let saved = goose_wire_workspace::mark(ws);
    var nodes: Dependents[>..<] = [];
    var parents: ParentLink[>..<] = [];
    var pending: u32[>..<] = [];
    var selected: i64[>..<] = [];
    // One stack entry per validated u32 type ID at most.
    if !goose_wire_workspace::reserve_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata,
        graph.types.len as u64 * (storage_size(Dependents {}) + 4), 0) { return false; }
    if options.adapters.len != 0 {
        if !goose_wire_workspace::reserve_array(ws, graph.fields.len as u64, 8, 0) { return false; }
        for i in graph.fields.len {
            if !goose_wire_workspace::work(ws, 1, 0) { return false; }
            ::push(selected, -1);
            if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { return false; }
        }
        for item, i in options.adapters {
            if !goose_wire_workspace::work(ws, 1, 0) { return false; }
            if (item.directions & direction_bit(direction)) != 0 { selected[item.field_index] = i; }
            if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { return false; }
        }
    }
    for i in graph.types.len {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        ::push(nodes, Dependents {});
        if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { return false; }
    }
    for mapping in options.enums {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        nodes[mapping.type_id].shape = mapping.shape;
        if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { return false; }
    }
    for item in graph.types {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        let retained = storage_size(NodeReport { 0 });
        if !goose_wire_workspace::reserve_result(ws, retained, 0) { return false; }
        if !goose_wire_workspace::retain_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata, retained, true, 0) {
            goose_wire_workspace::release_result(ws, retained, 0); return false;
        }
        ::push(result.nodes, base_report(graph, options, item.id, direction, ws, selected, nodes[item.id].shape));
        if ws.error.category != goose_wire_error::Category.None || !goose_wire_workspace::cancellation_probe(ws, 1, 0) { return false; }
    }
    for declaration in options.type_fidelity {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        if (declaration.directions & direction_bit(direction)) != 0 && declaration.fidelity != Fidelity.Exact {
            include_report(result.nodes[declaration.type_id], NodeReport { declaration.type_id, declaration.fidelity, CUSTOM_HOOK });
        }
        if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { return false; }
    }
    for item in graph.types {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        let report = result.nodes[item.id];
        // Inherited opacity lowers the annotation but does not erase a
        // parent's known wire constraints. Keep this bit through emission.
        ::push(local_opaque, report.fidelity == Fidelity.Opaque);
        if report.fidelity != Fidelity.Exact || report.reasons != 0 {
            nodes[item.id].queued = true;
            ::push(pending, item.id);
        }
        if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { return false; }
        for i in item.edge_count {
            if !goose_wire_workspace::work(ws, 1, 0) { return false; }
            if !add_parent(nodes, parents, graph.edges[item.edge_start + i], item.id, ws) { return false; }
            if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { return false; }
        }
        for i in item.field_count {
            if !goose_wire_workspace::work(ws, 1, 0) { return false; }
            let index = item.field_start + i;
            let field = graph.fields[index];
            if active(field.policies, direction) {
                if selected.len != 0 && selected[index] >= 0 {
                    if !add_parent(nodes, parents, options.adapters[selected[index]].wire_type, item.id, ws) { return false; }
                } else if !hooked(field, direction) && !add_parent(nodes, parents, field.type_id, item.id, ws) { return false; }
            }
            if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { return false; }
        }
        for i in item.variant_count {
            if !goose_wire_workspace::work(ws, 1, 0) { return false; }
            let variant = graph.variants[item.variant_start + i];
            if active(variant.policies, direction) && variant.kind != goose_wire_model::VARIANT_UNIT &&
               !add_parent(nodes, parents, variant.payload_type, item.id, ws) { return false; }
            if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { return false; }
        }
    }
    // Each requeue strictly adds a reason bit or worsens fidelity. With a
    // fixed-width report, even cycles take O(types + dependencies) work.
    while pending.len != 0 {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        let child = pending.pop();
        nodes[child].queued = false;
        var edge = nodes[child].first;
        if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { return false; }
        while edge >= 0 {
            if !goose_wire_workspace::work(ws, 1, 0) { return false; }
            let parent = parents[edge].id;
            let old = result.nodes[parent];
            var report = old;
            include_report(report, result.nodes[child]);
            if report.fidelity != old.fidelity || report.reasons != old.reasons {
                result.nodes[parent] = report;
                if !nodes[parent].queued {
                    nodes[parent].queued = true;
                    ::push(pending, parent);
                }
            }
            edge = parents[edge].next;
            if !goose_wire_workspace::cancellation_probe(ws, 1, 0) { return false; }
        }
    }
    return goose_wire_workspace::restore(ws, saved);
}
fn field_value(out: Writer&, graph: goose_wire_descriptor::DescriptorGraph&, options: Options&,
               index: u32, direction: Direction) {
    for tag in options.struct_tags {
        if tag.field_index != index { continue; }
        out.append("{\"type\":\"string\",\"const\":");
        quote(out, goose_wire_descriptor::name(graph, tag.value_offset, tag.value_length));
        out.push('}');
        return;
    }
    let field = graph.fields[index];
    let supplied, found = adapter(options, index, direction);
    if !found && hooked(field, direction) {
        out.append("{\"x-goose_wire-fidelity\":\"opaque\",\"x-goose_wire-runtime-only\":\"custom hook has no schema adapter\"}");
    } else { reference(out, graph, field_type(graph, options, index, direction), direction); }
}
fn required(field: goose_wire_descriptor::FieldDescriptor, direction: Direction) -> bool {
    if direction == Direction.Serialization {
        return (field.policies & (goose_wire_descriptor::CONDITIONAL | goose_wire_descriptor::PRESENCE)) == 0;
    }
    return (field.policies & goose_wire_descriptor::REQUIRED) != 0 &&
       (field.policies & (goose_wire_descriptor::HAS_DEFAULT | goose_wire_descriptor::PRESENCE)) == 0;
}
fn field_clauses(out: Writer&, graph: goose_wire_descriptor::DescriptorGraph&, index: u32,
                 direction: Direction, first: bool&) {
    let field = graph.fields[index];
    let count = name_count(field, direction);
    if required(field, direction) {
        if !first { out.push(','); } first = false;
        out.append("{\"anyOf\":[");
        for i in count {
            if i != 0 { out.push(','); }
            out.append("{\"required\":["); quote(out, field_name(graph, field, direction, i)); out.append("]}");
        }
        out.append("]}");
    }
    for i in count {
        for j in i {
            if !first { out.push(','); } first = false;
            out.append("{\"not\":{\"required\":[");
            quote(out, field_name(graph, field, direction, i)); out.push(',');
            quote(out, field_name(graph, field, direction, j)); out.append("]}}");
        }
    }
}
// emit_object writes members into an already open schema object. Internal tags
// are merged here, not composed with a separately closed payload object.
fn emit_object_fields(out: Writer&, graph: goose_wire_descriptor::DescriptorGraph&, options: Options&,
                      id: u32, direction: Direction, fields: const u32[:], choices: const FlattenChoice[:],
                      tag: const u8[:], tag_value: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    out.append("\"type\":\"object\",\"properties\":{");
    var first = true;
    if tag.len != 0 {
        quote(out, tag); out.append(":{\"const\":"); quote(out, tag_value); out.push('}'); first = false;
    }
    for choice, position in choices {
        let item = graph.types[graph.fields[choice.field_index].type_id];
        let mapping = enum_mapping(options, item.id);
        if mapping.tag == tag {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "flattened enum discriminator collides with enclosing tag");
        }
        for previous in choices[..position] {
            let other = enum_mapping(options, graph.fields[previous.field_index].type_id);
            if other.tag == mapping.tag {
                return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "flattened enum discriminators collide");
            }
        }
        if !first { out.push(','); } first = false;
        quote(out, mapping.tag); out.push(':');
        if choice.ordinal == item.variant_count {
            if !unknown_discriminator(out, graph, item, mapping, ws) { return false; }
        } else {
            let variant = graph.variants[item.variant_start + choice.ordinal];
            out.append("{\"type\":\"string\",\"enum\":[");
            let count: u32 = if direction == Direction.Serialization { 1 } else { variant.alias_count + 1 };
            for n in count {
                if !goose_wire_workspace::work(ws, 1, 0) { return false; }
                if n != 0 { out.push(','); }
                quote(out, variant_name(graph, variant, direction, n));
            }
            out.append("]}");
        }
    }
    // Validate all accepted names before emitting duplicate JSON properties.
    for index, position in fields {
        let field = graph.fields[index];
        if (field.policies & (goose_wire_descriptor::FLATTEN | goose_wire_descriptor::CAPTURE)) != 0 { continue; }
        let count = name_count(field, direction);
        for n in count {
            let key = field_name(graph, field, direction, n);
            if tag.len != 0 {
                let tag_order, tag_compared = goose_wire_cbor_keys::bytes_compare(key, tag, ws);
                if !tag_compared { return false; }
                if tag_order == 0 {
                    return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "enum discriminator collides with payload field");
                }
            }
            for choice in choices {
                let mapping = enum_mapping(options, graph.fields[choice.field_index].type_id);
                let order, compared = goose_wire_cbor_keys::bytes_compare(key, mapping.tag, ws);
                if !compared { return false; }
                if order == 0 {
                    return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "flattened discriminator collides with a named property");
                }
            }
            for previous in fields[..position] {
                let other = graph.fields[previous];
                if (other.policies & (goose_wire_descriptor::FLATTEN | goose_wire_descriptor::CAPTURE)) != 0 { continue; }
                for m in name_count(other, direction) {
                    if !goose_wire_workspace::work(ws, 1, 0) { return false; }
                    let order, compared = goose_wire_cbor_keys::bytes_compare(key, field_name(graph, other, direction, m), ws);
                    if !compared { return false; }
                    if order == 0 {
                        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "schema property ownership collision");
                    }
                }
            }
            for m in n {
                let order, compared = goose_wire_cbor_keys::bytes_compare(key, field_name(graph, field, direction, m), ws);
                if !compared { return false; }
                if order == 0 {
                    return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "duplicate field alias");
                }
            }
            if !first { out.push(','); } first = false;
            quote(out, key); out.push(':'); field_value(out, graph, options, index, direction);
        }
    }
    out.append("},\"allOf\":["); first = true;
    if tag.len != 0 {
        out.append("{\"required\":["); quote(out, tag); out.append("]}"); first = false;
    }
    for choice in choices {
        if !first { out.push(','); } first = false;
        out.append("{\"required\":[");
        let mapping = enum_mapping(options, graph.fields[choice.field_index].type_id);
        quote(out, mapping.tag); out.append("]}");
    }
    for index in fields {
        if (graph.fields[index].policies & (goose_wire_descriptor::FLATTEN | goose_wire_descriptor::CAPTURE)) == 0 {
            field_clauses(out, graph, index, direction, first);
        }
    }
    if first { out.append("{}"); }
    out.push(']');
    let item = graph.types[id];
    var dynamic = false;
    for index in fields {
        let field = graph.fields[index];
        if (field.policies & goose_wire_descriptor::CAPTURE) != 0 {
            out.append(",\"additionalProperties\":{}");
            dynamic = true;
        }
        if (field.policies & goose_wire_descriptor::FLATTEN) != 0 {
            let map_type = graph.types[field.type_id];
            out.append(",\"additionalProperties\":");
            reference(out, graph, graph.edges[map_type.edge_start + 1], direction);
            dynamic = true;
        }
    }
    if !dynamic && (direction == Direction.Serialization || (item.capabilities & goose_wire_descriptor::DENY_UNKNOWN) != 0) {
        out.append(",\"additionalProperties\":false");
    }
    return true;
}
fn next_flatten_choice(choice: FlattenChoice&, initial: bool, graph: goose_wire_descriptor::DescriptorGraph&,
                       options: Options&, direction: Direction, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let item = graph.types[graph.fields[choice.field_index].type_id];
    let mapping = enum_mapping(options, item.id);
    var ordinal = choice.ordinal;
    if !initial {
        if ordinal == item.variant_count { return false; }
        ordinal++;
    }
    while ordinal <= item.variant_count {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        var enabled = direction == Direction.Deserialization && mapping.fallback_variant != 0xFFFFFFFF;
        if ordinal < item.variant_count {
            let variant = graph.variants[item.variant_start + ordinal];
            enabled = active(variant.policies, direction) &&
                !(direction == Direction.Deserialization && variant.declaration_index == mapping.fallback_variant);
        }
        if enabled { choice.ordinal = ordinal; return true; }
        if ordinal == item.variant_count { return false; }
        ordinal++;
    }
    return false;
}
fn emit_object(out: Writer&, graph: goose_wire_descriptor::DescriptorGraph&, options: Options&,
               id: u32, direction: Direction, tag: const u8[:], tag_value: const u8[:],
               ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var fields: u32[>..<] = []; var pending: u32[>..<] = []; var choices: FlattenChoice[>..<] = [];
    if !collect_fields(graph, options, id, direction, fields, pending, ws) {
        if ws.error.category != goose_wire_error::Category.None { return false; }
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "flattened object has ambiguous field ownership");
    }
    var branching = false;
    for index in fields {
        if (graph.fields[index].policies & goose_wire_descriptor::FLATTEN) != 0 &&
           graph.types[graph.fields[index].type_id].kind == goose_wire_model::ENUM { branching = true; }
    }
    if !branching { return emit_object_fields(out, graph, options, id, direction, fields, choices, tag, tag_value, ws); }
    // Iterative branch expansion merges parent and selected payload properties
    // before closure. It also handles nested/multiple flattened discriminators
    // without recursive host calls or separately closed allOf payload objects.
    out.append("\"anyOf\":[");
    var first = true;
    while true {
        fields.resize(0, 0); pending.resize(0, 0);
        if !collect_fields(graph, options, id, direction, fields, pending, ws, choices) {
            if ws.error.category != goose_wire_error::Category.None { return false; }
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "flattened enum branch has ambiguous field ownership");
        }
        var unresolved: u32 = 0xFFFFFFFF;
        for index in fields {
            if (graph.fields[index].policies & goose_wire_descriptor::FLATTEN) != 0 &&
               graph.types[graph.fields[index].type_id].kind == goose_wire_model::ENUM { unresolved = index; break; }
        }
        if unresolved != 0xFFFFFFFF {
            var next = FlattenChoice { unresolved, 0 };
            if next_flatten_choice(next, true, graph, options, direction, ws) { ::push(choices, next); continue; }
            if ws.error.category != goose_wire_error::Category.None { return false; }
        } else {
            if !first { out.push(','); } first = false;
            out.push('{');
            if !emit_object_fields(out, graph, options, id, direction, fields, choices, tag, tag_value, ws) { return false; }
            out.push('}');
        }
        var advanced = false;
        while choices.len != 0 {
            var next = choices[choices.len - 1];
            if next_flatten_choice(next, false, graph, options, direction, ws) {
                choices[choices.len - 1] = next; advanced = true; break;
            }
            if ws.error.category != goose_wire_error::Category.None { return false; }
            choices.pop();
        }
        if !advanced { break; }
    }
    if first { out.append("false"); }
    out.push(']');
    return true;
}
fn integer_range(out: Writer&, kind: u8) {
    out.append("\"type\":\"integer\",\"minimum\":");
    if kind == goose_wire_model::I8 { out.append("-128,\"maximum\":127"); }
    else if kind == goose_wire_model::I16 { out.append("-32768,\"maximum\":32767"); }
    else if kind == goose_wire_model::I32 { out.append("-2147483648,\"maximum\":2147483647"); }
    else if kind == goose_wire_model::I64 { out.append("-9223372036854775808,\"maximum\":9223372036854775807"); }
    else if kind == goose_wire_model::I128 { out.append("-170141183460469231731687303715884105728,\"maximum\":170141183460469231731687303715884105727"); }
    else {
        out.append("0,\"maximum\":");
        if kind == goose_wire_model::U8 { out.append("255"); }
        else if kind == goose_wire_model::U16 { out.append("65535"); }
        else if kind == goose_wire_model::U32 { out.append("4294967295"); }
        else if kind == goose_wire_model::U64 { out.append("18446744073709551615"); }
        else { out.append("340282366920938463463374607431768211455"); }
    }
}
fn variant_name(graph: goose_wire_descriptor::DescriptorGraph&, variant: goose_wire_descriptor::VariantDescriptor,
                direction: Direction, index: u32) -> const u8[:] {
    if index != 0 {
        let alias = graph.aliases[variant.alias_start + index - 1];
        return goose_wire_descriptor::name(graph, alias.offset, alias.length);
    }
    return if direction == Direction.Serialization {
        goose_wire_descriptor::name(graph, variant.name_offset, variant.name_length)
    } else { goose_wire_descriptor::name(graph, variant.input_offset, variant.input_length) };
}
fn unknown_discriminator(out: Writer&, graph: goose_wire_descriptor::DescriptorGraph&,
                         item: goose_wire_descriptor::TypeDescriptor, mapping: EnumMapping,
                         ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    out.append("{\"type\":\"string\"");
    var first = true;
    for i in item.variant_count {
        let variant = graph.variants[item.variant_start + i];
        if !active(variant.policies, Direction.Deserialization) ||
           variant.declaration_index == mapping.fallback_variant { continue; }
        for n in (variant.alias_count + 1) {
            if !goose_wire_workspace::work(ws, 1, 0) { return false; }
            if first { out.append(",\"not\":{\"enum\":["); first = false; } else { out.push(','); }
            quote(out, variant_name(graph, variant, Direction.Deserialization, n));
        }
    }
    if !first { out.append("]}"); }
    out.push('}');
    return true;
}
fn emit_fallback(out: Writer&, graph: goose_wire_descriptor::DescriptorGraph&,
                 item: goose_wire_descriptor::TypeDescriptor, mapping: EnumMapping,
                 deny_unknown: bool, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if mapping.shape == EnumShape.External {
        out.append("{\"anyOf\":[");
        if !unknown_discriminator(out, graph, item, mapping, ws) { return false; }
        out.append(",{\"type\":\"object\",\"minProperties\":1,\"maxProperties\":1,\"propertyNames\":");
        if !unknown_discriminator(out, graph, item, mapping, ws) { return false; }
        out.append(",\"additionalProperties\":{}}]}");
        return true;
    }
    out.append("{\"type\":\"object\",\"properties\":{"); quote(out, mapping.tag); out.push(':');
    if !unknown_discriminator(out, graph, item, mapping, ws) { return false; }
    if deny_unknown && mapping.shape == EnumShape.Adjacent {
        out.push(','); quote(out, mapping.content); out.append(":{}");
    }
    out.append("},\"required\":["); quote(out, mapping.tag); out.push(']');
    if deny_unknown { out.append(",\"additionalProperties\":false"); }
    out.push('}');
    return true;
}
fn emit_enum(out: Writer&, graph: goose_wire_descriptor::DescriptorGraph&, options: Options&,
             id: u32, direction: Direction, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    let item = graph.types[id];
    let mapping = enum_mapping(options, id);
    // anyOf is also valid for tagged branches and never asserts exclusivity
    // unless it was actually established. Discriminators use const + required.
    out.append("\"anyOf\":[");
    var first = true;
    var strict_fallback = false;
    for i in item.variant_count {
        let variant = graph.variants[item.variant_start + i];
        if !active(variant.policies, direction) { continue; }
        let strict = ((item.capabilities | variant.policies) & goose_wire_descriptor::DENY_UNKNOWN) != 0;
        if direction == Direction.Deserialization && variant.declaration_index == mapping.fallback_variant {
            strict_fallback = strict;
            continue;
        }
        let names: u32 = if mapping.shape == EnumShape.Untagged || direction == Direction.Serialization { 1 }
                         else { variant.alias_count + 1 };
        for n in names {
            if !goose_wire_workspace::work(ws, 1, 0) { return false; }
            if !first { out.push(','); } first = false;
            let name = variant_name(graph, variant, direction, n);
            if mapping.shape != EnumShape.Untagged {
                for m in n {
                    let order, compared = goose_wire_cbor_keys::bytes_compare(name, variant_name(graph, variant, direction, m), ws);
                    if !compared { return false; }
                    if order == 0 {
                        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "duplicate variant alias");
                    }
                }
                for j in i {
                    let previous = graph.variants[item.variant_start + j];
                    if !active(previous.policies, direction) { continue; }
                    if direction == Direction.Deserialization && previous.declaration_index == mapping.fallback_variant { continue; }
                    let previous_names: u32 = if direction == Direction.Serialization { 1 } else { previous.alias_count + 1 };
                    for m in previous_names {
                        let order, compared = goose_wire_cbor_keys::bytes_compare(name, variant_name(graph, previous, direction, m), ws);
                        if !compared { return false; }
                        if order == 0 {
                            return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "enum discriminator ownership collision");
                        }
                    }
                }
            }
            if mapping.shape == EnumShape.Untagged {
                if variant.kind == goose_wire_model::VARIANT_UNIT { out.append("{\"type\":\"null\"}"); }
                else { reference(out, graph, variant.payload_type, direction); }
            } else if mapping.shape == EnumShape.External && variant.kind == goose_wire_model::VARIANT_UNIT {
                out.append("{\"const\":"); quote(out, name); out.push('}');
            } else if mapping.shape == EnumShape.Internal {
                out.push('{');
                if variant.kind == goose_wire_model::VARIANT_UNIT {
                    out.append("\"type\":\"object\",\"properties\":{"); quote(out, mapping.tag);
                    out.append(":{\"const\":"); quote(out, name); out.append("}},\"required\":[");
                    quote(out, mapping.tag); out.push(']');
                    if direction == Direction.Serialization || strict {
                        out.append(",\"additionalProperties\":false");
                    }
                } else if !emit_object(out, graph, options, variant.payload_type, direction, mapping.tag, name, ws) { return false; }
                out.push('}');
            } else {
                let key = if mapping.shape == EnumShape.External { name } else { mapping.tag[..] };
                out.append("{\"type\":\"object\",\"properties\":{"); quote(out, key); out.push(':');
                if mapping.shape == EnumShape.External { reference(out, graph, variant.payload_type, direction); }
                else {
                    out.append("{\"const\":"); quote(out, name); out.push('}');
                    if variant.kind != goose_wire_model::VARIANT_UNIT {
                        out.push(','); quote(out, mapping.content); out.push(':'); reference(out, graph, variant.payload_type, direction);
                    }
                    else if mapping.shape == EnumShape.Adjacent && direction == Direction.Deserialization {
                        out.push(','); quote(out, mapping.content); out.append(":{\"type\":\"null\"}");
                    }
                }
                out.append("},\"required\":["); quote(out, key);
                if mapping.shape == EnumShape.Adjacent && variant.kind != goose_wire_model::VARIANT_UNIT {
                    out.push(','); quote(out, mapping.content);
                }
                out.push(']');
                if mapping.shape == EnumShape.External || direction == Direction.Serialization || strict {
                    out.append(",\"additionalProperties\":false");
                }
                out.push('}');
            }
        }
    }
    if direction == Direction.Deserialization && mapping.fallback_variant != 0xFFFFFFFF {
        if !first { out.push(','); }
        first = false;
        if !emit_fallback(out, graph, item, mapping, strict_fallback, ws) { return false; }
    }
    // An empty variant set is the false schema without invalid empty anyOf.
    if first { out.append("false"); }
    out.push(']');
    return true;
}
fn emit_node(out: Writer&, graph: goose_wire_descriptor::DescriptorGraph&, options: Options&,
             id: u32, direction: Direction, report: NodeReport, local_opaque: bool,
             ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    out.push('{'); annotation(out, report);
    // Opaque nodes accept all instances: no invented constraint from a hook,
    // incomplete flatten mapping, unknown enum representation or key adapter.
    if out.result.output_failed { return false; }
    if local_opaque { out.push('}'); return true; }
    out.push(',');
    let item = graph.types[id];
    let kind = item.kind;
    if kind >= goose_wire_model::I8 && kind <= goose_wire_model::U128 {
        integer_range(out, kind);
        if (item.capabilities & goose_wire_descriptor::NONZERO) != 0 { out.append(",\"not\":{\"const\":0}"); }
    } else if kind == goose_wire_model::BOOL { out.append("\"type\":\"boolean\""); }
    else if kind == goose_wire_model::TEXT {
        out.append("\"type\":\"string\"");
        if item.min_length != 0 || item.max_length != 0xFFFFFFFFFFFFFFFF {
            // A scalar occupies one to four UTF-8 bytes: these are necessary,
            // not sufficient, scalar-count bounds for the declared byte range.
            if item.min_length != 0 {
                out.append(",\"minLength\":");
                let minimum_scalars = item.min_length / 4 + (if item.min_length % 4 != 0 { 1 } else { 0 });
                format(out, minimum_scalars);
            }
            if item.max_length != 0xFFFFFFFFFFFFFFFF {
                out.append(",\"maxLength\":"); format(out, item.max_length);
            }
            out.append(",\"x-goose_wire-minBytes\":"); format(out, item.min_length);
            if item.max_length != 0xFFFFFFFFFFFFFFFF {
                out.append(",\"x-goose_wire-maxBytes\":"); format(out, item.max_length);
            }
        }
    }
    else if kind == goose_wire_model::CHAR { out.append("\"type\":\"string\",\"minLength\":1,\"maxLength\":1"); }
    else if kind == goose_wire_model::F32 || kind == goose_wire_model::F64 { out.append("\"type\":\"number\""); }
    else if kind == goose_wire_model::BYTES {
        out.append("\"type\":\"array\",\"items\":{\"type\":\"integer\",\"minimum\":0,\"maximum\":255}");
        if item.min_length != 0 { out.append(",\"minItems\":"); format(out, item.min_length); }
        if item.max_length != 0xFFFFFFFFFFFFFFFF { out.append(",\"maxItems\":"); format(out, item.max_length); }
    }
    else if kind == goose_wire_model::NONE || kind == goose_wire_model::UNIT || kind == goose_wire_model::UNIT_STRUCT || kind == goose_wire_model::NULL {
        out.append("\"type\":\"null\"");
    } else if kind == goose_wire_model::NEWTYPE {
        out.append("\"allOf\":["); reference(out, graph, graph.edges[item.edge_start], direction); out.push(']');
    } else if kind == goose_wire_model::SOME {
        out.append("\"anyOf\":[{\"type\":\"null\"},"); reference(out, graph, graph.edges[item.edge_start], direction); out.push(']');
    } else if kind == goose_wire_model::SEQUENCE {
        out.append("\"type\":\"array\",\"items\":"); reference(out, graph, graph.edges[item.edge_start], direction);
        if item.min_length != 0 { out.append(",\"minItems\":"); format(out, item.min_length); }
        if item.max_length != 0xFFFFFFFFFFFFFFFF { out.append(",\"maxItems\":"); format(out, item.max_length); }
    } else if kind == goose_wire_model::TUPLE || kind == goose_wire_model::TUPLE_STRUCT || kind == goose_wire_model::VARIANT_TUPLE {
        out.append("\"type\":\"array\",\"minItems\":"); format(out, item.arity);
        out.append(",\"maxItems\":"); format(out, item.arity);
        if item.edge_count != 0 {
            out.append(",\"prefixItems\":[");
            for i in item.edge_count { if i != 0 { out.push(','); } reference(out, graph, graph.edges[item.edge_start + i], direction); }
            out.push(']');
        }
    } else if kind == goose_wire_model::MAP {
        out.append("\"type\":\"object\",\"additionalProperties\":");
        if (item.capabilities & goose_wire_descriptor::CAPTURE) != 0 { out.append("{}"); }
        else { reference(out, graph, graph.edges[item.edge_start + 1], direction); }
        if item.min_length != 0 { out.append(",\"minProperties\":"); format(out, item.min_length); }
        if item.max_length != 0xFFFFFFFFFFFFFFFF { out.append(",\"maxProperties\":"); format(out, item.max_length); }
    } else if kind == goose_wire_model::STRUCT || kind == goose_wire_model::VARIANT_STRUCT {
        if !emit_object(out, graph, options, id, direction, "", "", ws) { return false; }
    } else if kind == goose_wire_model::ENUM {
        if !emit_enum(out, graph, options, id, direction, ws) { return false; }
    }
    out.push('}');
    return true;
}
fn export_schema(result: Export&, graph: goose_wire_descriptor::DescriptorGraph&, root_type: u32,
                 direction: Direction, options: Options&, ws: goose_wire_workspace::DecodeWorkspace&,
                 limits: goose_wire_model::Limits) -> bool {
    if result.complete || result.output_failed || result.bytes.len != 0 || result.nodes.len != 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "schema result must be empty");
    }
    if !goose_wire_workspace::begin(ws, goose_wire_model::Format.JSON, limits, 0) { return false; }
    if root_type as i64 >= graph.types.len {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "unknown schema root type");
    }
    let saved = goose_wire_workspace::mark(ws);
    var writer = Writer { result, ws };
    defer {
        if !result.complete {
            let retained = result.nodes.len as u64 * storage_size(NodeReport { 0 });
            discard_output(writer, result.bytes.len as u64);
            goose_wire_workspace::release_component(ws, goose_wire_model::MemoryComponent.NormalizationMetadata, retained, true, 0);
            goose_wire_workspace::release_result(ws, retained, 0);
            result.bytes.resize(0, 0);
            result.nodes.resize(0, NodeReport { 0 });
            goose_wire_workspace::restore(ws, saved);
        }
    }
    // One pair of flatten work arrays and one bounded branch-choice stack.
    if !goose_wire_workspace::reserve_array(ws, graph.fields.len as u64, 12, 0) ||
       !goose_wire_workspace::reserve_array(ws, graph.types.len as u64, 4, 0) { return false; }
    var local_opaque: bool[>..<] = [];
    if !validate_metadata(graph, options, ws) || !analyze(result, graph, options, direction, ws, local_opaque) { return false; }
    result.fidelity = result.nodes[root_type].fidelity;
    result.reasons = result.nodes[root_type].reasons;
    result.byte_limit = limits.output_bytes;
    writer.append("{\"$schema\":\"https://json-schema.org/draft/2020-12/schema\",\"$id\":");
    if options.schema_id.len != 0 {
        quote(writer, options.schema_id);
        if !result.output_failed {
            result.bytes.pop();
            discard_output(writer, 1);
            writer.append(if direction == Direction.Serialization { "/serialize/strict-json\"" } else { "/deserialize/strict-json\"" });
        }
    }
    else {
        writer.append("\"urn:goose:goose_wire:"); definition_key(writer, graph, root_type, direction); writer.push('"');
    }
    writer.append(",\"x-goose_wire-direction\":");
    quote(writer, if direction == Direction.Serialization { "serialization" } else { "deserialization" });
    writer.append(",\"x-goose_wire-profile\":\"strict-json\","); annotation(writer, result.nodes[root_type]);
    writer.append(",\"$ref\":\"#/$defs/");
    definition_key(writer, graph, root_type, direction);
    writer.append("\",\"$defs\":{");
    for item, index in graph.types {
        if !goose_wire_workspace::work(ws, 1, 0) { return false; }
        if index != 0 { writer.push(','); }
        writer.push('"'); definition_key(writer, graph, item.id, direction); writer.append("\":");
        if !emit_node(writer, graph, options, item.id, direction, result.nodes[item.id], local_opaque[item.id], ws) { return false; }
        if result.output_failed { return false; }
    }
    writer.append("}}");
    if result.output_failed || !goose_wire_workspace::restore(ws, saved) { return false; }
    result.complete = true;
    ws.state = goose_wire_model::State.Complete;
    return true;
}
