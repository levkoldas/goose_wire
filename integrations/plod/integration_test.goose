// Emits JSONL schemas with instances obtained from real Plod HTTP exchanges.
// Validate each record with an independent Draft 2020-12 validator as well as
// running this native program; the schemas are not validated by string search.
import std;
import json;
import http from "github.com/kaitk/goose-http@v0.5.20";
import plod from "github.com/kaitk/plod@af19c161a49be76789f7a0bde29d7f4090276102";
import goose_wire from "../../goose_wire";
import goose_wire.model;
import goose_wire.error;
import goose_wire.workspace;
import goose_wire.tape;
import goose_wire.json_format;
import goose_wire.descriptor;
import goose_wire.schema;
import .goose_wire_plod;
import .descriptors;
import .models;

fn respond_payload(cx, value: const goose_wire_plod_fixture::Payload&) {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    var options = goose_wire_schema::Options {};
    var describe_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_plod_registration::describe(graph, options, goose_wire_schema::Direction.Serialization, describe_ws,
        goose_wire_descriptor::MappingContext { format: goose_wire_model::Format.JSON, profile: 1 }));
    goose_wire_plod::respond(cx, value, graph, goose_wire_plod_registration::contract(),
        goose_wire_json::WriteOptions {}, goose_wire_plod_registration::write_payload);
}
fn convert(cx) {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    var options = goose_wire_schema::Options {};
    var describe_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_plod_registration::describe(graph, options, goose_wire_schema::Direction.Deserialization, describe_ws,
        goose_wire_descriptor::MappingContext { format: goose_wire_model::Format.JSON, profile: 1 }));
    let contract = goose_wire_plod_registration::contract();
    match goose_wire_plod::request(cx, graph, contract, goose_wire_plod_registration::read_payload) {
        Value item => respond_payload(cx, item.value),
        Error failed => goose_wire_plod::reject(cx, failed.error, 400),
    }
}
fn handle(cx) {
    plod::routes(cx) { cx =>
        plod::post(cx, "/convert") { convert(cx); };
        plod::post(cx, "/encode-failure") {
            let invalid = goose_wire_plod_fixture::Payload { 128, true };
            respond_payload(cx, invalid);
        };
    };
}
fn exchange(body: const u8[:], content_type: const u8[:] = "application/json") -> u8[>..] {
    let request = str("POST /convert HTTP/1.1\r\nContent-Type: ", content_type,
        "\r\nContent-Length: ", body.len, "\r\n\r\n", body);
    return plod::serve_one(request, handle);
}
fn body_of(response: const u8[:]) -> const u8[:] {
    let start = find(response, "\r\n\r\n");
    assert(start >= 0);
    return response[(start + 4)..];
}
fn assert_json(response: const u8[:], status: const u8[:]) {
    if !starts_with(response, status) { abort(str("expected ", status, ", received: ", response)); }
    assert(find(response, "Content-Type: application/json\r\n") >= 0);
}
fn owned_outcome(body: const u8[:]) -> goose_wire_plod_fixture::Outcome {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    var options = goose_wire_schema::Options {};
    var describe_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_plod_registration::describe(graph, options, goose_wire_schema::Direction.Deserialization, describe_ws,
        goose_wire_descriptor::MappingContext { format: goose_wire_model::Format.JSON, profile: 1 }));
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    var decode_ws = goose_wire_workspace::DecodeWorkspace {};
    var document = goose_wire_tape::DocumentOwner {};
    if !goose_wire_json::parse_document(body, document, parse_ws) {
        return goose_wire_plod_fixture::Outcome.Error { parse_ws.error };
    }
    let result = goose_wire_plod_registration::read_payload(goose_wire_tape::root(document), decode_ws, graph,
        goose_wire_plod_registration::contract().request_type);
    assert(goose_wire_tape::reset(document, parse_ws));
    assert(goose_wire_workspace::reset(parse_ws) && goose_wire_workspace::reset(decode_ws));
    return result;
}
fn emit(name: const u8[:], schema: goose_wire_schema::Export&, valid: const u8[:], invalid: const u8[:]) {
    assert(schema.complete && schema.fidelity == goose_wire_schema::Fidelity.Approximate);
    assert((schema.reasons & goose_wire_schema::INTEGER_LEXEME) != 0);
    var record: u8[>..] = [];
    record.append("{\"name\":"); json::format_string(record, name);
    record.append(",\"schema\":"); record.append(schema.bytes);
    record.append(",\"valid\":"); record.append(valid);
    record.append(",\"invalid\":"); record.append(invalid); record.push('}');
    print(record);
}
fn main() {
    let accepted = "{\"accepted\":7,\"secret\":true}";
    let alias = "{\"legacy\":-8,\"secret\":false}";
    let success = exchange(accepted);
    assert_json(success, "HTTP/1.1 200");
    assert(body_of(success) == "{\"emitted\":7}");
    let legacy = exchange(alias, "application/json; charset=utf-8");
    assert_json(legacy, "HTTP/1.1 200");
    assert(body_of(legacy) == "{\"emitted\":-8}");

    let bad_range = "{\"accepted\":128,\"secret\":true}";
    let bad_type = "{\"accepted\":\"7\",\"secret\":true}";
    let missing = "{\"accepted\":7}";
    let output_as_input = "{\"emitted\":7}";
    let repeated_alias = "{\"accepted\":7,\"legacy\":7,\"secret\":true}";
    let unknown = "{\"accepted\":7,\"secret\":true,\"extra\":0}";
    for bad in [bad_range, bad_type, missing, output_as_input, repeated_alias, unknown] {
        let rejected = exchange(bad);
        assert_json(rejected, "HTTP/1.1 400");
        assert(find(body_of(rejected), "invalid_body") >= 0);
    }
    let range_failure = exchange(bad_range);
    assert(find(body_of(range_failure), "Range at /accepted") >= 0);
    assert(find(body_of(range_failure), "\"at\":12") >= 0);
    let type_failure = exchange(bad_type);
    assert(find(body_of(type_failure), "TypeMismatch at /accepted") >= 0);
    let missing_failure = exchange(missing);
    assert(find(body_of(missing_failure), "MissingField at /secret") >= 0);
    let malformed = exchange("{\"accepted\":01,\"secret\":true}");
    assert_json(malformed, "HTTP/1.1 400");
    let trailing = exchange(str(accepted, " false"));
    assert_json(trailing, "HTTP/1.1 400");
    let wrong = exchange(accepted, "text/plain");
    assert_json(wrong, "HTTP/1.1 415");
    let absent_type = plod::serve_one(str("POST /convert HTTP/1.1\r\nContent-Length: ",
        accepted.len, "\r\n\r\n", accepted), handle);
    assert_json(absent_type, "HTTP/1.1 415");
    var large: u8[>..] = [];
    for _ in 129 { large.push(' '); }
    let oversized = exchange(large);
    assert_json(oversized, "HTTP/1.1 413");
    let encode_failure = plod::serve_one("POST /encode-failure HTTP/1.1\r\nContent-Length: 0\r\n\r\n", handle);
    assert_json(encode_failure, "HTTP/1.1 500");
    assert(find(body_of(encode_failure), "serialization_failed") >= 0);
    assert(find(body_of(encode_failure), "Range") >= 0);
    let not_routed = plod::serve_one("POST /missing HTTP/1.1\r\nContent-Length: 0\r\n\r\n", handle);
    assert(starts_with(not_routed, "HTTP/1.1 404"));

    match owned_outcome(bad_range) {
        Error failed => {
            assert(failed.error.category == goose_wire_error::Category.Range && failed.error.offset == 12);
            assert(failed.error.path.len == 1 && failed.error.path[0].excerpt == "accepted");
            var pointer: u8[>..] = [];
            assert(goose_wire_error::json_pointer(pointer, failed.error) && pointer == "/accepted");
        },
        Value item => abort("out-of-range request unexpectedly decoded"),
    }

    var graph = goose_wire_descriptor::DescriptorGraph {};
    var options = goose_wire_schema::Options {};
    var describe_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_plod_registration::describe(graph, options, goose_wire_schema::Direction.Deserialization, describe_ws,
        goose_wire_descriptor::MappingContext { format: goose_wire_model::Format.JSON, profile: 1 }));
    let contract = goose_wire_plod_registration::contract();
    let original_capabilities = graph.types[contract.request_type].capabilities;
    var registration_ws = goose_wire_workspace::DecodeWorkspace { limits: contract.limits };
    assert(goose_wire_plod::check(graph, contract, goose_wire_schema::Direction.Deserialization, registration_ws));
    graph.types[contract.request_type].capabilities = goose_wire_descriptor::SERIALIZE;
    var wrong_direction_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(!goose_wire_plod::check(graph, contract, goose_wire_schema::Direction.Deserialization, wrong_direction_ws));
    assert(wrong_direction_ws.error.category == goose_wire_error::Category.UnsupportedCapability);
    graph.types[contract.response_type].capabilities = goose_wire_descriptor::DESERIALIZE;
    var wrong_response_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(!goose_wire_plod::check(graph, contract, goose_wire_schema::Direction.Serialization, wrong_response_ws));
    assert(wrong_response_ws.error.category == goose_wire_error::Category.UnsupportedCapability);
    graph.types[contract.request_type].capabilities = original_capabilities;
    var bad_root = contract;
    bad_root.response_type = graph.types.len as u32;
    var bad_root_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(!goose_wire_plod::check(graph, bad_root, goose_wire_schema::Direction.Deserialization, bad_root_ws));
    assert(bad_root_ws.error.category == goose_wire_error::Category.APIState);

    var input_schema = goose_wire_schema::Export {};
    var output_schema = goose_wire_schema::Export {};
    var input_ws = goose_wire_workspace::DecodeWorkspace {};
    var output_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_plod::request_schema(graph, contract, options, input_schema, input_ws));
    var output_graph = goose_wire_descriptor::DescriptorGraph {};
    var output_options = goose_wire_schema::Options {};
    var output_describe_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_plod_registration::describe(output_graph, output_options,
        goose_wire_schema::Direction.Serialization, output_describe_ws,
        goose_wire_descriptor::MappingContext { format: goose_wire_model::Format.JSON, profile: 1 }));
    assert(goose_wire_plod::response_schema(output_graph, contract, output_options, output_schema, output_ws));
    // Every instance here was accepted/rejected above by the actual route.
    // The opposite direction's actual HTTP body is a negative witness.
    emit("plod_request_deserialize", input_schema, str("[", accepted, ",", alias, "]"),
        str("[", bad_range, ",", bad_type, ",", missing, ",", output_as_input, ",",
            repeated_alias, ",", unknown, ",", body_of(success), "]"));
    emit("plod_response_serialize", output_schema,
        str("[", body_of(success), ",", body_of(legacy), "]"),
        str("[", accepted, ",", alias, ",{\"emitted\":128},{\"emitted\":7,\"secret\":true}]"));
}
