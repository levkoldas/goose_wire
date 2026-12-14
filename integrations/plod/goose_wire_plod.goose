namespace goose_wire_plod;
import std;
import http;
import plod;
import goose_wire.model;
import goose_wire.error;
import goose_wire.workspace;
import goose_wire.tape;
import goose_wire.json_format;
import goose_wire.descriptor;
import goose_wire.schema;

// Pinned Plod has generated dispatch/readers, but no runtime descriptor hook:
// https://github.com/kaitk/plod/blob/af19c161a49be76789f7a0bde29d7f4090276102/gen/router.goose
// This static registration is shared by the actual routed codecs and schema
// export. It does not replace Plod's routing or advertise backend negotiation.
struct BodyContract {
    request_type: u32,
    response_type: u32,
    response_status: i32 = 200,
    limits: goose_wire_model::Limits = goose_wire_model::Limits {}
}
// Generated descriptor graphs describe one mapping direction. Registration must
// require that operation's capability, not the opposite direction's graph too.
fn check(graph: goose_wire_descriptor::DescriptorGraph&, contract: BodyContract,
         direction: goose_wire_schema::Direction, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if !goose_wire_descriptor::validate(graph, ws) { return false; }
    if contract.request_type as i64 >= graph.types.len ||
       contract.response_type as i64 >= graph.types.len {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "invalid JSON body registration");
    }
    let type_id = if direction == goose_wire_schema::Direction.Deserialization { contract.request_type } else { contract.response_type };
    let capability = if direction == goose_wire_schema::Direction.Deserialization { goose_wire_descriptor::DESERIALIZE } else { goose_wire_descriptor::SERIALIZE };
    if (graph.types[type_id].capabilities & capability) == 0 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0,
            "registered body does not support the requested direction");
    }
    return true;
}
fn request_schema(graph: goose_wire_descriptor::DescriptorGraph&, contract: BodyContract,
                  options: goose_wire_schema::Options&, result: goose_wire_schema::Export&,
                  ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var registration_ws = goose_wire_workspace::DecodeWorkspace { limits: contract.limits };
    if !check(graph, contract, goose_wire_schema::Direction.Deserialization, registration_ws) {
        ws.error = registration_ws.error;
        return false;
    }
    return goose_wire_schema::export_schema(result, graph, contract.request_type,
        goose_wire_schema::Direction.Deserialization, options, ws, contract.limits);
}
fn response_schema(graph: goose_wire_descriptor::DescriptorGraph&, contract: BodyContract,
                   options: goose_wire_schema::Options&, result: goose_wire_schema::Export&,
                   ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    var registration_ws = goose_wire_workspace::DecodeWorkspace { limits: contract.limits };
    if !check(graph, contract, goose_wire_schema::Direction.Serialization, registration_ws) {
        ws.error = registration_ws.error;
        return false;
    }
    return goose_wire_schema::export_schema(result, graph, contract.response_type,
        goose_wire_schema::Direction.Serialization, options, ws, contract.limits);
}

// Keeps HTTP framing, scheduling and route failure in Plod. The owned error
// remains available to the caller for its own redaction/presentation policy.
fn reject<C>(cx: C&, error: goose_wire_error::Error&, status: i32) {
    let at = if error.offset <= 0x7FFFFFFFFFFFFFFF { error.offset as i64 } else { -1 };
    // https://www.rfc-editor.org/rfc/rfc6901#section-3
    // Escaping uses at most 129 bytes per bounded text segment. Keep the
    // presentation bounded too; only Plod's owned Failure needs an allocation.
    var detail: u8[..20864] = [];
    detail.append(goose_wire_error::name(error.category));
    detail.append(" at ");
    if !goose_wire_error::json_pointer(detail, error) { detail.append("structural path"); }
    detail.append(": ");
    detail.append(error.detail);
    return [plod::Failure { status: status, at: at,
        code: if status == 400 { "invalid_body" } else { "serialization_failed" },
        detail: str(detail), challenge: "" }] from plod::attempt;
}
// Decode is the statically registered owned reader
// (ValueRef, workspace, graph, request_type) -> owned outcome. An adapter around
// a generated reader can select its generated descriptor here without erasure.
// Borrowing the local document into that outcome is rejected by the compiler.
fn request<C, Decode>(cx: C&, graph: goose_wire_descriptor::DescriptorGraph&, contract: BodyContract) {
    var registration_ws = goose_wire_workspace::DecodeWorkspace { limits: contract.limits };
    if !check(graph, contract, goose_wire_schema::Direction.Deserialization, registration_ws) { reject(cx, registration_ws.error, 500); }
    if !http::has_type(cx.req, "application/json") { plod::fail(cx, 415, "unsupported_media_type"); }
    let limits = contract.limits;
    let maximum = min(limits.input_bytes, 0x7FFFFFFFFFFFFFFF) as i64;
    let bytes = plod::body(cx, maximum);
    var parse_ws = goose_wire_workspace::DecodeWorkspace { limits: limits };
    var document = goose_wire_tape::DocumentOwner {};
    if !goose_wire_json::parse_document(bytes, document, parse_ws) { reject(cx, parse_ws.error, 400); }
    var decode_ws = goose_wire_workspace::DecodeWorkspace { limits: limits };
    return Decode(goose_wire_tape::root(document), decode_ws, graph, contract.request_type);
}
// Encode runs once before Plod commits response headers. The typed codec's
// model recording and selected JSON profile use the same public contracts as
// standalone applications; no alternate web-specific conversion semantics.
fn respond<C, V, Encode>(cx: C&, value: const V&, graph: goose_wire_descriptor::DescriptorGraph&,
                         contract: BodyContract,
                         options: goose_wire_json::WriteOptions = goose_wire_json::WriteOptions {}) {
    var registration_ws = goose_wire_workspace::DecodeWorkspace { limits: contract.limits };
    if !check(graph, contract, goose_wire_schema::Direction.Serialization, registration_ws) { reject(cx, registration_ws.error, 500); }
    let limits = contract.limits;
    var model = goose_wire_tape::DocumentOwner {};
    var encode_ws = goose_wire_workspace::DecodeWorkspace {};
    if !Encode(value, model, encode_ws, limits, graph, contract.response_type) { reject(cx, encode_ws.error, 500); }
    var bytes: u8[>..] = [];
    var write_ws = goose_wire_workspace::DecodeWorkspace { limits: limits };
    if !goose_wire_json::write_document(model, bytes, write_ws, options) { reject(cx, write_ws.error, 500); }
    plod::json_bytes(cx, contract.response_status, bytes);
}
