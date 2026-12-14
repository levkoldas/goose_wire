// Run from repository root:
// goose-v2026.4-linux-x64/goose goose_wire/schema_test.goose --stdlib goose-v2026.4-linux-x64/stdlib
// Each output line is an independent-validator fixture; no application hooks
// are called by schema export. See tests/schema_validate.py for validation.
import std;
import json;
import schema;
import model;
import descriptor;
import workspace;
import error;

var default_calls: i64 = 0;
fn counted_default() -> i64 { default_calls++; return 17; }
struct DefaultWitness { value: i64 = counted_default() }

fn text(graph: goose_wire_descriptor::DescriptorGraph&, value: const u8[:]) -> goose_wire_descriptor::Name {
    let offset = graph.strings.len as u64;
    graph.strings.append(value);
    return goose_wire_descriptor::Name { offset, value.len as u64 };
}
fn add_type(graph: goose_wire_descriptor::DescriptorGraph&, kind: u8, name: const u8[:]) -> u32 {
    let named = text(graph, name);
    let id = graph.types.len as u32;
    graph.types.push(goose_wire_descriptor::TypeDescriptor {
        id: id, kind: kind, name_offset: named.offset, name_length: named.length
    });
    return id;
}
fn add_field(graph: goose_wire_descriptor::DescriptorGraph&, type_id: u32, output: const u8[:],
             input: const u8[:], policies: u64) -> u32 {
    let emitted = text(graph, output);
    let accepted = text(graph, input);
    let id = graph.fields.len as u32;
    graph.fields.push(goose_wire_descriptor::FieldDescriptor {
        id: id, declared_type_id: type_id, type_id: type_id, name_offset: emitted.offset, name_length: emitted.length,
        input_offset: accepted.offset, input_length: accepted.length, policies: policies
    });
    return id;
}
fn add_variant(graph: goose_wire_descriptor::DescriptorGraph&, payload: u32, kind: u8,
               name: const u8[:]) {
    let named = text(graph, name);
    graph.variants.push(goose_wire_descriptor::VariantDescriptor {
        declaration_index: graph.variants.len as u32, payload_type: payload, kind: kind,
        name_offset: named.offset, name_length: named.length,
        input_offset: named.offset, input_length: named.length
    });
}
fn emit_fixture(name: const u8[:], result: goose_wire_schema::Export&, valid: const u8[:], invalid: const u8[:]) {
    assert(result.complete);
    var out: u8[>..] = [];
    out.append("{\"name\":"); json::format_string(out, name);
    out.append(",\"schema\":"); out.append(result.bytes);
    out.append(",\"valid\":"); out.append(valid);
    out.append(",\"invalid\":"); out.append(invalid); out.push('}');
    print(out);
}
fn export_fixture(name: const u8[:], graph: goose_wire_descriptor::DescriptorGraph&, root: u32,
                  direction: goose_wire_schema::Direction, options: goose_wire_schema::Options&,
                  fidelity: goose_wire_schema::Fidelity, valid: const u8[:], invalid: const u8[:]) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var result = goose_wire_schema::Export {};
    assert(goose_wire_schema::export_schema(result, graph, root, direction, options, ws, goose_wire_model::Limits {}));
    assert(result.fidelity == fidelity);
    assert(result.nodes.len == graph.types.len);
    emit_fixture(name, result, valid, invalid);
}
fn main() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    // JSON Schema integers include 1.0/1e0; strict typed integer lexemes do
    // not. The earlier Exact classification was incorrect, even for i8.
    let integer = add_type(graph, goose_wire_model::I8, "fixture.i8");
    let string = add_type(graph, goose_wire_model::TEXT, "fixture.Text");
    let ordinary = add_type(graph, goose_wire_model::STRUCT, "fixture.User");
    let optional = add_type(graph, goose_wire_model::SOME, "fixture.OptionalI8");
    graph.types[optional].edge_start = graph.edges.len as u32;
    graph.types[optional].edge_count = 1;
    graph.edges.push(integer);
    let ordinary_start = graph.fields.len as u32;
    let required = 3 | goose_wire_descriptor::REQUIRED;
    let renamed = add_field(graph, integer, "emitted", "accepted", required);
    let alias = text(graph, "legacy");
    graph.fields[renamed].alias_start = graph.aliases.len as u32;
    graph.fields[renamed].alias_count = 1;
    graph.aliases.push(alias);
    add_field(graph, string, "secret", "secret", required | goose_wire_descriptor::SKIP_SERIALIZING);
    add_field(graph, optional, "maybe", "maybe", 3);
    graph.types[ordinary].field_start = ordinary_start;
    graph.types[ordinary].field_count = 3;
    graph.types[ordinary].capabilities |= goose_wire_descriptor::DENY_UNKNOWN;
    var options = goose_wire_schema::Options {};
    export_fixture("ordinary_input", graph, ordinary, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Approximate,
        "[{\"accepted\":1,\"secret\":\"x\"},{\"legacy\":2,\"secret\":\"x\",\"maybe\":null}]",
        "[{\"secret\":\"x\"},{\"accepted\":1,\"legacy\":1,\"secret\":\"x\"},{\"accepted\":128,\"secret\":\"x\"},{\"accepted\":1},{\"accepted\":1,\"secret\":\"x\",\"extra\":0}]");
    export_fixture("ordinary_output", graph, ordinary, goose_wire_schema::Direction.Serialization, options,
        goose_wire_schema::Fidelity.Approximate,
        "[{\"emitted\":1,\"maybe\":null},{\"emitted\":-128,\"maybe\":127}]",
        "[{\"emitted\":1},{\"accepted\":1,\"maybe\":null},{\"emitted\":1,\"maybe\":null,\"secret\":\"x\"}]");

    let node = add_type(graph, goose_wire_model::STRUCT, "fixture.Node<fixture.i8>");
    let optional_node = add_type(graph, goose_wire_model::SOME, "fixture.OptionalNode<fixture.i8>");
    graph.types[optional_node].edge_start = graph.edges.len as u32;
    graph.types[optional_node].edge_count = 1;
    graph.edges.push(node);
    graph.types[node].field_start = graph.fields.len as u32;
    graph.types[node].field_count = 2;
    add_field(graph, integer, "value", "value", required);
    add_field(graph, optional_node, "next", "next", 3);
    export_fixture("recursive_input", graph, node, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Approximate,
        "[{\"value\":1},{\"value\":1,\"next\":{\"value\":2,\"next\":null}}]",
        "[{\"value\":1,\"next\":{\"value\":128}},{\"next\":null}]");

    let overlapping = add_type(graph, goose_wire_model::ENUM, "fixture.Overlapping");
    graph.types[overlapping].variant_start = graph.variants.len as u32;
    graph.types[overlapping].variant_count = 2;
    add_variant(graph, integer, goose_wire_model::VARIANT_NEWTYPE, "First");
    add_variant(graph, integer, goose_wire_model::VARIANT_NEWTYPE, "Second");
    options.enums.push(goose_wire_schema::EnumMapping { overlapping, goose_wire_schema::EnumShape.Untagged });
    export_fixture("untagged_overlap", graph, overlapping, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Approximate, "[0,-128,127]", "[128,null,\"First\"]");

    let defaults = add_type(graph, goose_wire_model::STRUCT, "fixture.DefaultWitness");
    graph.types[defaults].field_start = graph.fields.len as u32;
    graph.types[defaults].field_count = 1;
    let default_field = add_field(graph, integer, "value", "value", required | goose_wire_descriptor::HAS_DEFAULT);
    graph.fields[default_field].default_callable = 17;
    export_fixture("default_no_execution", graph, defaults, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Approximate, "[{}, {\"value\":17}]", "[{\"value\":128}]");
    assert(default_calls == 0);
    let witness = DefaultWitness {};
    assert(default_calls == 1 && witness.value == 17);

    let hooked = add_type(graph, goose_wire_model::STRUCT, "fixture.Custom");
    graph.types[hooked].field_start = graph.fields.len as u32;
    graph.types[hooked].field_count = 1;
    let hook_field = add_field(graph, integer, "custom", "custom", required);
    graph.fields[hook_field].decode_callable = 91;
    export_fixture("custom_opaque", graph, hooked, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Opaque, "[{}, {\"custom\":\"unknown wire mapping\"},null]", "[]");
    options.adapters.push(goose_wire_schema::Adapter { field_index: hook_field, wire_type: string });
    export_fixture("custom_supplied_schema", graph, hooked, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Exact, "[{\"custom\":\"declared wire type\"}]", "[{\"custom\":1},{}]");

    let inner = add_type(graph, goose_wire_model::STRUCT, "fixture.FlatInner");
    graph.types[inner].field_start = graph.fields.len as u32;
    graph.types[inner].field_count = 1;
    graph.types[inner].capabilities |= goose_wire_descriptor::DENY_UNKNOWN;
    add_field(graph, integer, "inner", "inner", required);
    let flat = add_type(graph, goose_wire_model::STRUCT, "fixture.FlatOuter");
    graph.types[flat].field_start = graph.fields.len as u32;
    graph.types[flat].field_count = 2;
    graph.types[flat].capabilities |= goose_wire_descriptor::DENY_UNKNOWN;
    add_field(graph, integer, "outer", "outer", required);
    add_field(graph, inner, "flattened", "flattened", required | goose_wire_descriptor::FLATTEN);
    export_fixture("flatten_known", graph, flat, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Approximate, "[{\"inner\":1,\"outer\":2}]", "[{\"inner\":1},{\"outer\":2},{\"inner\":1,\"outer\":2,\"x\":0}]");

    let map = add_type(graph, goose_wire_model::MAP, "fixture.TextMapI8");
    graph.types[map].edge_start = graph.edges.len as u32;
    graph.types[map].edge_count = 2;
    graph.edges.push(string); graph.edges.push(integer);
    let dynamic = add_type(graph, goose_wire_model::STRUCT, "fixture.DynamicFlatten");
    graph.types[dynamic].field_start = graph.fields.len as u32;
    graph.types[dynamic].field_count = 2;
    add_field(graph, string, "name", "name", required);
    add_field(graph, map, "extra", "extra", required | goose_wire_descriptor::FLATTEN);
    export_fixture("flatten_dynamic", graph, dynamic, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Approximate, "[{\"name\":\"n\"},{\"name\":\"n\",\"a\":1}]", "[{\"name\":\"n\",\"a\":128},{\"name\":2}]");

    let tagged = add_type(graph, goose_wire_model::ENUM, "fixture.Tagged");
    graph.types[tagged].variant_start = graph.variants.len as u32;
    graph.types[tagged].variant_count = 2;
    add_variant(graph, integer, goose_wire_model::VARIANT_UNIT, "Empty");
    add_variant(graph, inner, goose_wire_model::VARIANT_STRUCT, "Data");
    var mapping = goose_wire_schema::EnumMapping { tagged, goose_wire_schema::EnumShape.Internal };
    mapping.tag.append("kind"); options.enums.push(mapping);
    export_fixture("enum_internal", graph, tagged, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Approximate, "[{\"kind\":\"Empty\"},{\"kind\":\"Data\",\"inner\":7}]",
        "[{\"kind\":\"Unknown\"},{\"inner\":1},{\"kind\":\"Data\"},{\"kind\":\"Data\",\"inner\":128}]");
    options.enums[1].shape = goose_wire_schema::EnumShape.Adjacent;
    options.enums[1].content.append("payload");
    export_fixture("enum_adjacent", graph, tagged, goose_wire_schema::Direction.Serialization, options,
        goose_wire_schema::Fidelity.Approximate, "[{\"kind\":\"Empty\"},{\"kind\":\"Data\",\"payload\":{\"inner\":1}}]",
        "[{\"kind\":\"Data\"},{\"kind\":\"Empty\",\"payload\":null},{\"kind\":\"Data\",\"payload\":{\"inner\":128}}]");
    options.enums[1].shape = goose_wire_schema::EnumShape.External;
    export_fixture("enum_external", graph, tagged, goose_wire_schema::Direction.Serialization, options,
        goose_wire_schema::Fidelity.Approximate, "[\"Empty\",{\"Data\":{\"inner\":1}}]",
        "[\"Data\",{\"Data\":{\"inner\":1},\"extra\":0},{\"Empty\":null}]");

    // Stable references do not expose the build-local TypeId.
    var key = goose_wire_schema::Export {};
    var key_ws = goose_wire_workspace::DecodeWorkspace {};
    var key_writer = goose_wire_schema::Writer { key, key_ws };
    goose_wire_schema::definition_key(key_writer, graph, integer, goose_wire_schema::Direction.Deserialization);
    assert(key.bytes == "deserialize_strict_json_666978747572652e6938");
    var other = goose_wire_descriptor::DescriptorGraph {};
    add_type(other, goose_wire_model::BOOL, "fixture.Other");
    let moved = add_type(other, goose_wire_model::I8, "fixture.i8");
    var moved_key = goose_wire_schema::Export {};
    var moved_ws = goose_wire_workspace::DecodeWorkspace {};
    var moved_writer = goose_wire_schema::Writer { moved_key, moved_ws };
    goose_wire_schema::definition_key(moved_writer, other, moved, goose_wire_schema::Direction.Deserialization);
    assert(key.bytes == moved_key.bytes);

    let escaped = add_type(graph, goose_wire_model::STRUCT, "fixture.Escaped");
    graph.types[escaped].field_start = graph.fields.len as u32;
    graph.types[escaped].field_count = 1;
    add_field(graph, integer, "q\"\\\n\xc3\xa9", "q\"\\\n\xc3\xa9", required);
    export_fixture("escaped_names", graph, escaped, goose_wire_schema::Direction.Serialization, options,
        goose_wire_schema::Fidelity.Approximate, "[{\"q\\\"\\\\\\n\xc3\xa9\":1}]", "[{}]");
    let wide = add_type(graph, goose_wire_model::U128, "fixture.u128");
    export_fixture("wide_range", graph, wide, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Approximate,
        "[0,340282366920938463463374607431768211455]",
        "[-1,340282366920938463463374607431768211456]");

    let bounded = add_type(graph, goose_wire_model::SEQUENCE, "fixture.BoundedI8");
    graph.types[bounded].edge_start = graph.edges.len as u32;
    graph.types[bounded].edge_count = 1;
    graph.edges.push(integer);
    graph.types[bounded].min_length = 1;
    graph.types[bounded].max_length = 2;
    export_fixture("sequence_bounds", graph, bounded, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Approximate, "[[1],[1,2]]", "[[],[1,2,3],[128]]");
    let empty = add_type(graph, goose_wire_model::SEQUENCE, "fixture.EmptyI8");
    graph.types[empty].edge_start = graph.edges.len as u32;
    graph.types[empty].edge_count = 1;
    graph.edges.push(integer);
    graph.types[empty].max_length = 0;
    export_fixture("sequence_empty_bound", graph, empty, goose_wire_schema::Direction.Serialization, options,
        goose_wire_schema::Fidelity.Approximate, "[[]]", "[[1]]");
    let fixed = add_type(graph, goose_wire_model::SEQUENCE, "fixture.FixedI8");
    graph.types[fixed].edge_start = graph.edges.len as u32;
    graph.types[fixed].edge_count = 1;
    graph.edges.push(integer);
    graph.types[fixed].min_length = 2;
    graph.types[fixed].max_length = 2;
    export_fixture("sequence_fixed_bound", graph, fixed, goose_wire_schema::Direction.Serialization, options,
        goose_wire_schema::Fidelity.Approximate, "[[1,2]]", "[[],[1],[1,2,3]]");
    let bounded_bytes = add_type(graph, goose_wire_model::BYTES, "fixture.BoundedBytes");
    graph.types[bounded_bytes].min_length = 1;
    graph.types[bounded_bytes].max_length = 2;
    export_fixture("bytes_bounds", graph, bounded_bytes, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Approximate, "[[0],[0,255]]", "[[],[0,1,2],[256],[-1]]");
    let bounded_map = add_type(graph, goose_wire_model::MAP, "fixture.BoundedTextMapI8");
    graph.types[bounded_map].edge_start = graph.types[map].edge_start;
    graph.types[bounded_map].edge_count = 2;
    graph.types[bounded_map].min_length = 1;
    graph.types[bounded_map].max_length = 2;
    export_fixture("map_bounds", graph, bounded_map, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Approximate, "[{\"a\":1},{\"a\":1,\"b\":2}]", "[{},{\"a\":1,\"b\":2,\"c\":3}]");
    let bounded_text = add_type(graph, goose_wire_model::TEXT, "fixture.BoundedText");
    graph.types[bounded_text].min_length = 5;
    graph.types[bounded_text].max_length = 5;
    // First two strings have five UTF-8 bytes. Last two are deliberate
    // over-approximation witnesses: two and six bytes, but two scalars each.
    export_fixture("text_byte_bounds", graph, bounded_text, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Approximate,
        "[\"abcde\",\"\xc3\xa9\xe2\x98\x83\",\"aa\",\"\xe2\x98\x83\xe2\x98\x83\"]",
        "[\"\",\"a\",\"abcdef\",null]");
    let converted = add_type(graph, goose_wire_model::NEWTYPE, "fixture.ConvertedText");
    graph.types[converted].edge_start = graph.edges.len as u32;
    graph.types[converted].edge_count = 1;
    graph.edges.push(string);
    options.type_fidelity.push(goose_wire_schema::TypeFidelity {
        type_id: converted, directions: goose_wire_descriptor::DESERIALIZE,
        fidelity: goose_wire_schema::Fidelity.Approximate
    });
    options.type_fidelity.push(goose_wire_schema::TypeFidelity {
        type_id: converted, directions: goose_wire_descriptor::SERIALIZE,
        fidelity: goose_wire_schema::Fidelity.Exact
    });
    export_fixture("type_conversion_input", graph, converted, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Approximate, "[\"declared wire text\"]", "[0,null]");
    export_fixture("type_conversion_output", graph, converted, goose_wire_schema::Direction.Serialization, options,
        goose_wire_schema::Fidelity.Exact, "[\"declared wire text\"]", "[0,null]");
    let conversion_container = add_type(graph, goose_wire_model::STRUCT, "fixture.ConversionContainer");
    graph.types[conversion_container].field_start = graph.fields.len as u32;
    graph.types[conversion_container].field_count = 1;
    add_field(graph, converted, "converted", "converted", required);
    export_fixture("type_conversion_propagation", graph, conversion_container, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Approximate, "[{\"converted\":\"declared wire text\"}]", "[{},{\"converted\":0}]");
    let opaque_conversion = add_type(graph, goose_wire_model::NEWTYPE, "fixture.OpaqueConversion");
    graph.types[opaque_conversion].edge_start = graph.edges.len as u32;
    graph.types[opaque_conversion].edge_count = 1;
    graph.edges.push(integer);
    options.type_fidelity.push(goose_wire_schema::TypeFidelity { type_id: opaque_conversion });
    export_fixture("type_conversion_opaque", graph, opaque_conversion, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Opaque, "[{},null,\"unknown wire validation\",128]", "[]");
    var duplicate_options = goose_wire_schema::Options {};
    duplicate_options.type_fidelity.push(goose_wire_schema::TypeFidelity { type_id: moved });
    duplicate_options.type_fidelity.push(goose_wire_schema::TypeFidelity {
        type_id: moved, directions: goose_wire_descriptor::DESERIALIZE,
        fidelity: goose_wire_schema::Fidelity.Approximate
    });
    var duplicate_ws = goose_wire_workspace::DecodeWorkspace {};
    var duplicate_result = goose_wire_schema::Export {};
    assert(!goose_wire_schema::export_schema(duplicate_result, other, moved, goose_wire_schema::Direction.Deserialization,
        duplicate_options, duplicate_ws, goose_wire_model::Limits {}));
    assert(!duplicate_result.complete && duplicate_ws.error.category == goose_wire_error::Category.Conversion);
    var length_ws = goose_wire_workspace::DecodeWorkspace {};
    var length_result = goose_wire_schema::Export {};
    var length_options = goose_wire_schema::Options {};
    other.types[moved].min_length = 2;
    other.types[moved].max_length = 1;
    assert(!goose_wire_schema::export_schema(length_result, other, moved, goose_wire_schema::Direction.Serialization,
        length_options, length_ws, goose_wire_model::Limits {}));
    assert(!length_result.complete && length_ws.error.category == goose_wire_error::Category.Conversion);
    other.types[moved].min_length = 0;
    other.types[moved].max_length = 0xFFFFFFFFFFFFFFFF;
    var tiny_ws = goose_wire_workspace::DecodeWorkspace {};
    var tiny_result = goose_wire_schema::Export {};
    var tiny_limits = goose_wire_model::Limits {};
    tiny_limits.output_bytes = 1;
    assert(!goose_wire_schema::export_schema(tiny_result, graph, integer, goose_wire_schema::Direction.Serialization,
        options, tiny_ws, tiny_limits));
    assert(!tiny_result.complete && tiny_ws.error.category == goose_wire_error::Category.LimitExceeded);

    var bad_ws = goose_wire_workspace::DecodeWorkspace {};
    var bad_result = goose_wire_schema::Export {};
    options.alias_limit = 0;
    assert(!goose_wire_schema::export_schema(bad_result, graph, ordinary, goose_wire_schema::Direction.Deserialization,
        options, bad_ws, goose_wire_model::Limits {}));
    assert(!bad_result.complete && bad_ws.error.category == goose_wire_error::Category.LimitExceeded);

    var invalid_options = goose_wire_schema::Options {};
    var invalid_ws = goose_wire_workspace::DecodeWorkspace {};
    var invalid_result = goose_wire_schema::Export {};
    other.strings.push(0xFF);
    assert(!goose_wire_schema::export_schema(invalid_result, other, moved, goose_wire_schema::Direction.Serialization,
        invalid_options, invalid_ws, goose_wire_model::Limits {}));
    assert(!invalid_result.complete && invalid_ws.error.category == goose_wire_error::Category.InvalidText);
    omission();
    capture_schema();
    fallback_schema();
    tagged_struct_schema();
    flattened_internal_schema();
}

fn omission() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    let integer = add_type(graph, goose_wire_model::I8, "omission.i8");
    let optional = add_type(graph, goose_wire_model::SOME, "omission.Presence");
    graph.types[optional].edge_start = graph.edges.len as u32;
    graph.types[optional].edge_count = 1;
    graph.edges.push(integer);
    let object = add_type(graph, goose_wire_model::STRUCT, "omission.Record");
    graph.types[object].field_start = graph.fields.len as u32;
    graph.types[object].field_count = 2;
    graph.types[object].capabilities |= goose_wire_descriptor::DENY_UNKNOWN;
    add_field(graph, integer, "conditional", "conditional", 3 | goose_wire_descriptor::REQUIRED | goose_wire_descriptor::CONDITIONAL);
    add_field(graph, optional, "present", "present", 3 | goose_wire_descriptor::REQUIRED | goose_wire_descriptor::PRESENCE);
    var options = goose_wire_schema::Options {};
    export_fixture("conditional_presence_output", graph, object, goose_wire_schema::Direction.Serialization, options,
        goose_wire_schema::Fidelity.Approximate,
        "[{},{\"conditional\":1},{\"present\":null},{\"present\":1},{\"conditional\":1,\"present\":2}]",
        "[[],{\"conditional\":null},{\"present\":128},{\"other\":1}]");
    export_fixture("conditional_presence_input", graph, object, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Approximate,
        "[{\"conditional\":1},{\"conditional\":1,\"present\":null},{\"conditional\":1,\"present\":2}]",
        "[{},{\"present\":1},{\"conditional\":null},{\"conditional\":1,\"present\":128}]");
}

fn capture_schema() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    let boolean = add_type(graph, goose_wire_model::BOOL, "capture.Bool");
    let bag = add_type(graph, goose_wire_model::MAP, "capture.DynamicMembers");
    graph.types[bag].capabilities |= goose_wire_descriptor::CAPTURE;
    let object = add_type(graph, goose_wire_model::STRUCT, "capture.Record");
    graph.types[object].field_start = graph.fields.len as u32;
    graph.types[object].field_count = 2;
    add_field(graph, boolean, "known", "known", 3 | goose_wire_descriptor::REQUIRED);
    add_field(graph, bag, "bag", "bag", 3 | goose_wire_descriptor::CAPTURE);
    var options = goose_wire_schema::Options {};
    export_fixture("capture_bag", graph, bag, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Approximate, "[{}, {\"x\":[1,{\"nested\":null}]}]", "[null,[],1]");
    export_fixture("capture_object", graph, object, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Approximate,
        "[{\"known\":true},{\"known\":false,\"extra\":{\"nested\":[1,null]}},{\"known\":true,\"bag\":17}]",
        "[{}, {\"known\":1}]");
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var result = goose_wire_schema::Export {};
    assert(goose_wire_schema::export_schema(result, graph, object, goose_wire_schema::Direction.Serialization, options, ws, goose_wire_model::Limits {}));
    assert((result.reasons & goose_wire_schema::DYNAMIC_CAPTURE) != 0 && result.fidelity == goose_wire_schema::Fidelity.Approximate);
    assert(goose_wire_workspace::reset(ws));
    graph.types[object].capabilities |= goose_wire_descriptor::DENY_UNKNOWN;
    var rejected = goose_wire_schema::Export {};
    assert(!goose_wire_schema::export_schema(rejected, graph, object, goose_wire_schema::Direction.Deserialization, options, ws, goose_wire_model::Limits {}));
    assert(ws.error.category == goose_wire_error::Category.Conversion && !rejected.complete);
    assert(goose_wire_workspace::reset(ws));
    graph.types[bag].kind = goose_wire_model::SEQUENCE;
    assert(!goose_wire_descriptor::validate(graph, ws));
    assert(ws.error.category == goose_wire_error::Category.InvalidLength);
}

fn fallback_schema() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    let boolean = add_type(graph, goose_wire_model::BOOL, "fallback.Bool");
    let payload = add_type(graph, goose_wire_model::STRUCT, "fallback.Payload");
    graph.types[payload].field_count = 1;
    add_field(graph, boolean, "inner", "inner", 3 | goose_wire_descriptor::REQUIRED);
    let tagged = add_type(graph, goose_wire_model::ENUM, "fallback.Event");
    graph.types[tagged].variant_count = 3;
    add_variant(graph, boolean, goose_wire_model::VARIANT_UNIT, "Empty");
    add_variant(graph, payload, goose_wire_model::VARIANT_STRUCT, "Data");
    add_variant(graph, boolean, goose_wire_model::VARIANT_UNIT, "Other");
    let alias = text(graph, "oldData");
    graph.variants[1].alias_start = graph.aliases.len as u32;
    graph.variants[1].alias_count = 1;
    graph.aliases.push(alias);
    var options = goose_wire_schema::Options {};
    var mapping = goose_wire_schema::EnumMapping { type_id: tagged, shape: goose_wire_schema::EnumShape.Internal, fallback_variant: 2 };
    mapping.tag.append("kind");
    options.enums.push(mapping);
    export_fixture("enum_internal_fallback", graph, tagged, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Exact,
        "[{\"kind\":\"Empty\"},{\"kind\":\"Data\",\"inner\":true},{\"kind\":\"oldData\",\"inner\":false},{\"kind\":\"future\",\"extra\":[1,null]},{\"kind\":\"Other\",\"extra\":null}]",
        "[null,{}, {\"kind\":0},{\"kind\":\"Data\"},{\"kind\":\"oldData\",\"inner\":1}]");
    options.enums[0].shape = goose_wire_schema::EnumShape.Adjacent;
    options.enums[0].content.append("payload");
    export_fixture("enum_adjacent_fallback", graph, tagged, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Exact,
        "[{\"kind\":\"Empty\",\"payload\":null},{\"kind\":\"Data\",\"payload\":{\"inner\":true}},{\"kind\":\"oldData\",\"payload\":{\"inner\":false}},{\"kind\":\"future\"},{\"kind\":\"future\",\"payload\":[1,null]}]",
        "[{}, {\"kind\":0},{\"kind\":\"Empty\",\"payload\":1},{\"kind\":\"Data\"},{\"kind\":\"oldData\",\"payload\":{\"inner\":1}}]");
    export_fixture("enum_fallback_output", graph, tagged, goose_wire_schema::Direction.Serialization, options,
        goose_wire_schema::Fidelity.Exact,
        "[{\"kind\":\"Other\"},{\"kind\":\"Empty\"},{\"kind\":\"Data\",\"payload\":{\"inner\":true}}]",
        "[{\"kind\":\"future\"},{\"kind\":\"Other\",\"payload\":null},{\"kind\":\"oldData\",\"payload\":{\"inner\":true}}]");
    options.enums[0].shape = goose_wire_schema::EnumShape.External;
    export_fixture("enum_external_fallback", graph, tagged, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Exact,
        "[\"future\",\"Other\",\"Empty\",{\"future\":[1,null]},{\"Data\":{\"inner\":true}},{\"oldData\":{\"inner\":false}}]",
        "[0,{}, {\"x\":1,\"y\":2},\"Data\",{\"Data\":17},{\"oldData\":{\"inner\":1}}]");
    options.enums[0].fallback_variant = 1;
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var result = goose_wire_schema::Export {};
    assert(!goose_wire_schema::export_schema(result, graph, tagged, goose_wire_schema::Direction.Deserialization, options, ws, goose_wire_model::Limits {}));
    assert(ws.error.category == goose_wire_error::Category.Conversion && !result.complete);
    assert(goose_wire_workspace::reset(ws));
    options.enums[0].fallback_variant = 99;
    assert(!goose_wire_schema::export_schema(result, graph, tagged, goose_wire_schema::Direction.Deserialization, options, ws, goose_wire_model::Limits {}));
    assert(ws.error.category == goose_wire_error::Category.Conversion && !result.complete);
}

fn tagged_struct_schema() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    let string = add_type(graph, goose_wire_model::TEXT, "struct_tag.Text");
    let boolean = add_type(graph, goose_wire_model::BOOL, "struct_tag.Bool");
    let object = add_type(graph, goose_wire_model::STRUCT, "struct_tag.Object");
    graph.types[object].field_count = 2;
    let tag_field = add_field(graph, string, "kind", "kind", 3 | goose_wire_descriptor::REQUIRED);
    graph.fields[tag_field].id = 0xFFFFFFFF;
    add_field(graph, boolean, "value", "value", 3 | goose_wire_descriptor::REQUIRED);
    let expected = text(graph, "Example");
    var options = goose_wire_schema::Options {};
    options.struct_tags.push(goose_wire_schema::StructTagMapping { object, tag_field, expected.offset, expected.length });
    export_fixture("struct_tag_input", graph, object, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Exact, "[{\"kind\":\"Example\",\"value\":true},{\"kind\":\"Example\",\"value\":false,\"extra\":0}]",
        "[{}, {\"value\":true},{\"kind\":\"Wrong\",\"value\":true},{\"kind\":1,\"value\":true},{\"kind\":\"Example\",\"value\":1}]");
    export_fixture("struct_tag_output", graph, object, goose_wire_schema::Direction.Serialization, options,
        goose_wire_schema::Fidelity.Exact, "[{\"kind\":\"Example\",\"value\":true}]",
        "[{\"kind\":\"Example\",\"value\":true,\"extra\":0},{\"kind\":\"Wrong\",\"value\":true}]");
    let parent = add_type(graph, goose_wire_model::STRUCT, "struct_tag.Parent");
    graph.types[parent].field_start = graph.fields.len as u32; graph.types[parent].field_count = 2;
    add_field(graph, string, "outer", "outer", 3 | goose_wire_descriptor::REQUIRED);
    add_field(graph, object, "nested", "nested", 3 | goose_wire_descriptor::REQUIRED | goose_wire_descriptor::FLATTEN);
    export_fixture("flatten_struct_tag", graph, parent, goose_wire_schema::Direction.Serialization, options,
        goose_wire_schema::Fidelity.Exact, "[{\"outer\":\"x\",\"kind\":\"Example\",\"value\":true}]",
        "[{\"outer\":\"x\",\"value\":true},{\"outer\":\"x\",\"kind\":\"Wrong\",\"value\":true},{\"outer\":\"x\",\"kind\":\"Example\",\"value\":true,\"extra\":0}]");
    options.struct_tags[0].field_index = tag_field + 1;
    var invalid = goose_wire_schema::Export {}; var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(!goose_wire_schema::export_schema(invalid, graph, parent, goose_wire_schema::Direction.Serialization, options, ws, goose_wire_model::Limits {}));
    assert(ws.error.category == goose_wire_error::Category.Conversion && !invalid.complete);
}
fn flattened_internal_schema() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    let boolean = add_type(graph, goose_wire_model::BOOL, "flat_enum.Bool");
    let payload = add_type(graph, goose_wire_model::STRUCT, "flat_enum.Payload");
    graph.types[payload].field_count = 1;
    add_field(graph, boolean, "inner", "inner", 3 | goose_wire_descriptor::REQUIRED);
    let event = add_type(graph, goose_wire_model::ENUM, "flat_enum.Event");
    graph.types[event].variant_count = 3;
    add_variant(graph, boolean, goose_wire_model::VARIANT_UNIT, "Empty");
    add_variant(graph, payload, goose_wire_model::VARIANT_STRUCT, "Data");
    add_variant(graph, boolean, goose_wire_model::VARIANT_UNIT, "Other");
    graph.variants[1].alias_start = graph.aliases.len as u32; graph.variants[1].alias_count = 1;
    graph.aliases.push(text(graph, "oldData"));
    let parent = add_type(graph, goose_wire_model::STRUCT, "flat_enum.Parent");
    graph.types[parent].field_start = graph.fields.len as u32; graph.types[parent].field_count = 2;
    add_field(graph, boolean, "outer", "outer", 3 | goose_wire_descriptor::REQUIRED);
    add_field(graph, event, "event", "event", 3 | goose_wire_descriptor::REQUIRED | goose_wire_descriptor::FLATTEN);
    var options = goose_wire_schema::Options {};
    var mapping = goose_wire_schema::EnumMapping { type_id: event, shape: goose_wire_schema::EnumShape.Internal, fallback_variant: 2 };
    mapping.tag.append("kind"); options.enums.push(mapping);
    export_fixture("flatten_internal_input", graph, parent, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Exact,
        "[{\"outer\":true,\"kind\":\"Empty\"},{\"outer\":false,\"kind\":\"Data\",\"inner\":true},{\"outer\":true,\"kind\":\"oldData\",\"inner\":false},{\"outer\":true,\"kind\":\"future\",\"unclaimed\":[1,null]}]",
        "[{}, {\"outer\":true},{\"outer\":true,\"kind\":0},{\"outer\":true,\"kind\":\"Data\"},{\"outer\":true,\"kind\":\"oldData\",\"inner\":0},{\"outer\":0,\"kind\":\"Empty\"}]");
    export_fixture("flatten_internal_output", graph, parent, goose_wire_schema::Direction.Serialization, options,
        goose_wire_schema::Fidelity.Exact,
        "[{\"outer\":true,\"kind\":\"Empty\"},{\"outer\":false,\"kind\":\"Data\",\"inner\":true},{\"outer\":true,\"kind\":\"Other\"}]",
        "[{\"outer\":true,\"kind\":\"future\"},{\"outer\":true,\"kind\":\"oldData\",\"inner\":true},{\"outer\":true,\"kind\":\"Empty\",\"inner\":false},{\"outer\":true,\"kind\":\"Data\"}]");
    let bag = add_type(graph, goose_wire_model::MAP, "flat_enum.Capture");
    graph.types[bag].capabilities |= goose_wire_descriptor::CAPTURE;
    graph.types[parent].field_count = 3;
    add_field(graph, bag, "rest", "rest", 3 | goose_wire_descriptor::CAPTURE);
    export_fixture("flatten_internal_capture", graph, parent, goose_wire_schema::Direction.Deserialization, options,
        goose_wire_schema::Fidelity.Approximate,
        "[{\"outer\":true,\"kind\":\"future\",\"inner\":null},{\"outer\":true,\"kind\":\"Data\",\"inner\":false,\"extra\":null}]",
        "[{\"outer\":true,\"kind\":\"Data\",\"inner\":0},{\"outer\":true,\"inner\":false}]");
    let second = add_type(graph, goose_wire_model::ENUM, "flat_enum.Second");
    graph.types[second].variant_start = graph.variants.len as u32; graph.types[second].variant_count = 2;
    add_variant(graph, boolean, goose_wire_model::VARIANT_UNIT, "A"); add_variant(graph, boolean, goose_wire_model::VARIANT_UNIT, "B");
    var second_mapping = goose_wire_schema::EnumMapping { type_id: second, shape: goose_wire_schema::EnumShape.Internal };
    second_mapping.tag.append("second"); options.enums.push(second_mapping);
    let pair = add_type(graph, goose_wire_model::STRUCT, "flat_enum.Pair");
    graph.types[pair].field_start = graph.fields.len as u32; graph.types[pair].field_count = 3;
    add_field(graph, boolean, "outer", "outer", 3 | goose_wire_descriptor::REQUIRED);
    add_field(graph, event, "event", "event", 3 | goose_wire_descriptor::REQUIRED | goose_wire_descriptor::FLATTEN);
    add_field(graph, second, "other", "other", 3 | goose_wire_descriptor::REQUIRED | goose_wire_descriptor::FLATTEN);
    export_fixture("flatten_internal_pair", graph, pair, goose_wire_schema::Direction.Serialization, options,
        goose_wire_schema::Fidelity.Exact,
        "[{\"outer\":true,\"kind\":\"Empty\",\"second\":\"A\"},{\"outer\":false,\"kind\":\"Data\",\"inner\":true,\"second\":\"B\"}]",
        "[{\"outer\":true,\"kind\":\"Data\",\"second\":\"A\"},{\"outer\":true,\"kind\":\"Empty\",\"second\":\"C\"},{\"outer\":true,\"kind\":\"Empty\"},{\"outer\":true,\"kind\":\"Empty\",\"second\":\"A\",\"extra\":0}]");
}
