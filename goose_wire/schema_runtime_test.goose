import std;
import json;
import api;
import model;
import error;
import workspace;
import tape;
import decode;
import descriptor;
import schema;

// These are actual typed decoding entrypoints, not an expected-results table.
enum BoolOutcome { Value { value: bool }, Error { error: goose_wire_error::Error } }
enum TextOutcome { Value { value: goose_wire_model::Text }, Error { error: goose_wire_error::Error } }
enum FloatOutcome { Value { value: f32 }, Error { error: goose_wire_error::Error } }
enum IntegerOutcome { Value { value: i8 }, Error { error: goose_wire_error::Error } }
fn integer(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> IntegerOutcome {
    if !goose_wire_workspace::begin(ws, value.owner.format, ws.limits, value.owner.profile) { return IntegerOutcome.Error { ws.error }; }
    let cursor, made = goose_wire_decode::make(value, ws);
    if !made { return IntegerOutcome.Error { ws.error }; }
    let result, accepted = goose_wire_decode::signed(cursor, ws, 8);
    if !accepted || !goose_wire_decode::complete(cursor, ws) { return IntegerOutcome.Error { ws.error }; }
    return IntegerOutcome.Value { result as i8 };
}
fn boolean(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> BoolOutcome {
    if !goose_wire_workspace::begin(ws, value.owner.format, ws.limits, value.owner.profile) { return BoolOutcome.Error { ws.error }; }
    let cursor, made = goose_wire_decode::make(value, ws);
    if !made { return BoolOutcome.Error { ws.error }; }
    let result, accepted = goose_wire_decode::boolean(cursor, ws);
    if !accepted || !goose_wire_decode::complete(cursor, ws) { return BoolOutcome.Error { ws.error }; }
    return BoolOutcome.Value { result };
}
fn bounded_text(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> TextOutcome.. {
    if !goose_wire_workspace::begin(ws, value.owner.format, ws.limits, value.owner.profile) { return TextOutcome.Error { ws.error }; }
    let cursor, made = goose_wire_decode::make(value, ws);
    if !made { return TextOutcome.Error { ws.error }; }
    let text, accepted = goose_wire_decode::text(cursor, ws);
    if !accepted { return TextOutcome.Error { ws.error }; }
    if text.len != 5 {
        goose_wire_decode::fail_value(cursor, ws, goose_wire_error::Category.InvalidLength, "text requires five UTF-8 bytes");
        return TextOutcome.Error { ws.error };
    }
    if !goose_wire_decode::complete(cursor, ws) { return TextOutcome.Error { ws.error }; }
    return TextOutcome.Value { goose_wire_model::Text { text } };
}
fn floating(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&) -> FloatOutcome {
    if !goose_wire_workspace::begin(ws, value.owner.format, ws.limits, value.owner.profile) { return FloatOutcome.Error { ws.error }; }
    let cursor, made = goose_wire_decode::make(value, ws);
    if !made { return FloatOutcome.Error { ws.error }; }
    let result, accepted = goose_wire_decode::float32(cursor, ws);
    if !accepted || !goose_wire_decode::complete(cursor, ws) { return FloatOutcome.Error { ws.error }; }
    return FloatOutcome.Value { result };
}
fn compare<Outcome, Decode>(name: const u8[:], kind: u8, min_length: u64, max_length: u64,
        inputs: const u8[:][:], limits: goose_wire_model::Limits) {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    graph.strings.append(name);
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: kind,
        name_length: name.len as u64, min_length: min_length, max_length: max_length });
    var options = goose_wire_schema::Options {};
    var output = goose_wire_schema::Export {};
    var schema_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_schema::export_schema(output, graph, 0, goose_wire_schema::Direction.Deserialization,
        options, schema_ws, goose_wire_model::Limits {}));
    var record: u8[>..] = [];
    record.append("{\"name\":"); json::format_string(record, name);
    record.append(",\"schema\":"); record.append(output.bytes);
    record.append(",\"instances\":[");
    for input, index in inputs {
        var parse_ws = goose_wire_workspace::DecodeWorkspace { limits: limits };
        var decode_ws = goose_wire_workspace::DecodeWorkspace { limits: limits };
        let outcome = goose_wire_api::decode_exact<Outcome>(input, goose_wire_model::Format.JSON, graph, 0,
            parse_ws, decode_ws, goose_wire_api::Options {}, Decode);
        var accepted = false;
        var category = goose_wire_error::Category.None;
        match outcome { Value => { accepted = true; }, Error failure => { category = failure.error.category; } }
        // Outcome and diagnostics outlive every parser and construction scope.
        assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(decode_ws));
        if index != 0 { record.push(','); }
        record.append("{\"wire\":"); json::format_string(record, input);
        record.append(",\"runtime\":"); record.append(if accepted { "true" } else { "false" });
        record.append(",\"category\":"); json::format_string(record, goose_wire_error::name(category)); record.push('}');
    }
    record.append("]}"); print(record);
}
struct DescriptorVisits { types: u32 = 0, fields: u32 = 0, variants: u32 = 0, edges: u32 = 0, reject: bool = false }
fn descriptor_item(state: DescriptorVisits&, graph: goose_wire_descriptor::DescriptorGraph&, item: goose_wire_descriptor::TypeDescriptor, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    assert(item.id == state.types); state.types++; return !state.reject;
}
fn descriptor_item(state: DescriptorVisits&, graph: goose_wire_descriptor::DescriptorGraph&, item: goose_wire_descriptor::FieldDescriptor, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    assert(graph.types[item.declared_type_id].kind == goose_wire_model::U8);
    assert(graph.types[item.type_id].kind == goose_wire_model::TEXT);
    state.fields++; return !state.reject;
}
fn descriptor_item(state: DescriptorVisits&, graph: goose_wire_descriptor::DescriptorGraph&, item: goose_wire_descriptor::VariantDescriptor, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    assert(item.payload_type == 0); state.variants++; return !state.reject;
}
fn descriptor_item(state: DescriptorVisits&, graph: goose_wire_descriptor::DescriptorGraph&, item: goose_wire_descriptor::Edge, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    assert(item.index == 0 && item.target == 0); state.edges++; return !state.reject;
}
fn descriptor_visitor() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::STRUCT, field_count: 1, variant_count: 1, edge_count: 1 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 1, kind: goose_wire_model::U8 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 2, kind: goose_wire_model::TEXT });
    graph.fields.push(goose_wire_descriptor::FieldDescriptor { id: 0, declared_type_id: 1, type_id: 2 });
    graph.variants.push(goose_wire_descriptor::VariantDescriptor { declaration_index: 0, payload_type: 0, kind: goose_wire_model::VARIANT_UNIT });
    graph.edges.push(0);
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var state = DescriptorVisits {};
    assert(goose_wire_descriptor::visit(graph, state, ws, descriptor_item));
    assert(state.types == 3 && state.fields == 1 && state.variants == 1 && state.edges == 1);
    assert(ws.accounting.scratch_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    var reject = DescriptorVisits { reject: true };
    assert(!goose_wire_descriptor::visit(graph, reject, ws, descriptor_item));
    assert(ws.error.category == goose_wire_error::Category.Conversion && reject.types == 1 && reject.fields == 0);
    assert(goose_wire_workspace::reset(ws));
    graph.edges[0] = 3;
    var invalid = DescriptorVisits {};
    assert(!goose_wire_descriptor::visit(graph, invalid, ws, descriptor_item));
    assert(ws.error.category == goose_wire_error::Category.InvalidLength && invalid.types == 0);
    assert(goose_wire_workspace::reset(ws));
    graph.edges[0] = 0;
    graph.fields[0].declared_type_id = 3;
    assert(!goose_wire_descriptor::visit(graph, invalid, ws, descriptor_item));
    assert(ws.error.category == goose_wire_error::Category.InvalidLength && invalid.types == 0);
}
fn policy_annotations() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    graph.strings.append("BorrowedBoolDefaulted");
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::BOOL,
        name_length: 12, ownership: goose_wire_descriptor::INPUT_BORROW });
    var options = goose_wire_schema::Options {};
    var output = goose_wire_schema::Export {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_schema::export_schema(output, graph, 0, goose_wire_schema::Direction.Deserialization, options, ws, goose_wire_model::Limits {}));
    assert(output.fidelity == goose_wire_schema::Fidelity.Approximate && (output.reasons & goose_wire_schema::BORROW_LIFETIME) != 0);
    assert(find(output.bytes, "immutable source leases and caller-owner lifetimes/epochs") >= 0);
    assert(goose_wire_workspace::reset(ws));
    graph.types[0].ownership = goose_wire_descriptor::OWNED;
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 1, kind: goose_wire_model::STRUCT,
        name_offset: 12, name_length: 9, field_count: 1 });
    graph.fields.push(goose_wire_descriptor::FieldDescriptor { id: 0, declared_type_id: 0, type_id: 0,
        policies: 3 | goose_wire_descriptor::HAS_DEFAULT });
    var default_output = goose_wire_schema::Export {};
    assert(goose_wire_schema::export_schema(default_output, graph, 1, goose_wire_schema::Direction.Deserialization, options, ws, goose_wire_model::Limits {}));
    assert(default_output.fidelity == goose_wire_schema::Fidelity.Approximate && (default_output.reasons & goose_wire_schema::DEFAULT_EFFECTS) != 0);
    assert(find(default_output.bytes, "runtime default, conversion and predicate effects") >= 0);
    assert(goose_wire_workspace::reset(ws));
    options.type_fidelity.push(goose_wire_schema::TypeFidelity { type_id: 0, fidelity: goose_wire_schema::Fidelity.Approximate });
    var hook_output = goose_wire_schema::Export {};
    assert(goose_wire_schema::export_schema(hook_output, graph, 0, goose_wire_schema::Direction.Deserialization, options, ws, goose_wire_model::Limits {}));
    assert((hook_output.reasons & goose_wire_schema::CUSTOM_HOOK) != 0 && hook_output.fidelity == goose_wire_schema::Fidelity.Approximate);
}
fn variant_hook_fidelity() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    graph.strings.append("InputCodeTag");
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::BOOL, name_length: 5 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 1, kind: goose_wire_model::ENUM, name_offset: 5, name_length: 4, variant_count: 1 });
    graph.variants.push(goose_wire_descriptor::VariantDescriptor { declaration_index: 0, payload_type: 0,
        kind: goose_wire_model::VARIANT_NEWTYPE, name_offset: 9, name_length: 3, input_offset: 9, input_length: 3, encode_callable: 1 });
    var options = goose_wire_schema::Options {};
    options.enums.push(goose_wire_schema::EnumMapping { 1, goose_wire_schema::EnumShape.External });
    for direction in [goose_wire_schema::Direction.Serialization, goose_wire_schema::Direction.Deserialization] {
        var result = goose_wire_schema::Export {}; var ws = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_schema::export_schema(result, graph, 1, direction, options, ws, goose_wire_model::Limits {}));
        if direction == goose_wire_schema::Direction.Serialization {
            assert(result.fidelity == goose_wire_schema::Fidelity.Opaque && (result.reasons & goose_wire_schema::CUSTOM_HOOK) != 0);
        } else { assert(result.fidelity == goose_wire_schema::Fidelity.Exact); }
    }
}
fn main() {
    descriptor_visitor();
    policy_annotations();
    variant_hook_fidelity();
    compare<BoolOutcome>("runtime_bool", goose_wire_model::BOOL, 0, 0xFFFFFFFFFFFFFFFF,
        ["true", "false", "0", "\"true\"", "null", "[]", "{}"], goose_wire_model::Limits {}, boolean);
    compare<TextOutcome..>("runtime_text_bytes", goose_wire_model::TEXT, 5, 5,
        ["\"abcde\"", "\"é☃\"", "\"aa\"", "\"☃☃\"", "\"a\"", "null"], goose_wire_model::Limits {}, bounded_text);
    compare<FloatOutcome>("runtime_float", goose_wire_model::F32, 0, 0xFFFFFFFFFFFFFFFF,
        ["0", "1.5", "0.1", "1e100", "\"1\"", "null"], goose_wire_model::Limits {}, floating);
    compare<FloatOutcome>("runtime_numeric_budget", goose_wire_model::F32, 0, 0xFFFFFFFFFFFFFFFF,
        ["1", "123", "1e0"], goose_wire_model::Limits { numeric_bytes: 2 }, floating);
    compare<IntegerOutcome>("runtime_integer_lexeme", goose_wire_model::I8, 0, 0xFFFFFFFFFFFFFFFF,
        ["0", "-128", "127", "128", "1.0", "1e0", "\"1\"", "null"], goose_wire_model::Limits {}, integer);
}
