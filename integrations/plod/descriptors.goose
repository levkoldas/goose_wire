// Static Plod registration around actual generated public callbacks. run.py
// resolves bindings from the checked generation manifest; no handwritten codec
// or independently maintained descriptor graph shadows the generated mapping.
namespace goose_wire_plod_registration;
import std;
import goose_wire.model;
import goose_wire.error;
import goose_wire.workspace;
import goose_wire.tape;
import goose_wire.descriptor;
import goose_wire.schema;
import .models;
import .bindings;
import .goose_wire_plod;

fn describe(graph: goose_wire_descriptor::DescriptorGraph&, options: goose_wire_schema::Options&,
            direction: goose_wire_schema::Direction, ws: goose_wire_workspace::DecodeWorkspace&,
            context: goose_wire_descriptor::MappingContext) -> bool {
    return goose_wire_plod_bindings::describe(graph, options, direction, ws, context);
}
fn contract() -> goose_wire_plod::BodyContract {
    let root = goose_wire_plod_bindings::payload_descriptor();
    return goose_wire_plod::BodyContract { request_type: root, response_type: root,
        limits: goose_wire_model::Limits { input_bytes: 128 } };
}
fn read_payload(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&,
                graph: goose_wire_descriptor::DescriptorGraph&, type_id: u32) -> goose_wire_plod_fixture::Outcome {
    if type_id != goose_wire_plod_bindings::payload_descriptor() {
        goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "reader descriptor mismatch");
        return goose_wire_plod_fixture::Outcome.Error { ws.error };
    }
    return goose_wire_plod_bindings::read_payload(value, ws);
}
fn write_payload(value: const goose_wire_plod_fixture::Payload&, model: goose_wire_tape::DocumentOwner&,
                 ws: goose_wire_workspace::DecodeWorkspace&, limits: goose_wire_model::Limits,
                 graph: goose_wire_descriptor::DescriptorGraph&, type_id: u32) -> bool {
    if type_id != goose_wire_plod_bindings::payload_descriptor() {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, "writer descriptor mismatch");
    }
    return goose_wire_plod_bindings::write_payload(value, model, ws, limits);
}
