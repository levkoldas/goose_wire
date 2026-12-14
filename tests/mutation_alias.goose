// Compiler-exported declaration order is independent of alias mapping logic.
import std;
import os;
import goose_wire from "../goose_wire";
import goose_wire.json_format;
import goose_wire.tape;
import goose_wire.workspace;
import derive from "../derive";
import derive.graph;
import derive.input;
import derive.policy;

fn main() {
    let arguments = args();
    assert(arguments.len == 2);
    var exported: u8[>..] = [];
    assert(read_file(arguments[1], exported));
    var meta = goose_wire_tape::DocumentOwner {};
    var side = goose_wire_tape::DocumentOwner {};
    var metaws = goose_wire_workspace::DecodeWorkspace {};
    var sidews = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(exported, meta, metaws));
    assert(goose_wire_json::parse_document("{\"types\":{\"derive_fixture::Record\":{\"rename_all\":\"camelCase\",\"fields\":{\"display_name\":{\"wire\":\"text\",\"alias\":[\"name\"]}}}}}", side, sidews));
    var graph = goose_wire_derive_graph::Graph {};
    var plan = goose_wire_derive_policy::Plan {};
    assert(goose_wire_derive_graph::load(graph, meta) && goose_wire_derive_graph::analyze(graph, meta));
    assert(goose_wire_derive_policy::build(graph, plan, meta, side));
    var found = false;
    for shape in plan.shapes {
        if goose_wire_derive_input::string(meta, shape.record, "spelling") != "derive_fixture::Record" { continue; }
        var canonical = false;
        var alias = false;
        for i in shape.name_count {
            let accepted = plan.accepted[shape.name_start + i];
            let text = goose_wire_derive_policy::span(plan, accepted.start, accepted.size);
            if text == "displayName" { assert(accepted.field == 1); canonical = true; }
            if text == "name" { assert(accepted.field == 1); alias = true; }
        }
        assert(canonical && alias && shape.field_count == 4 && shape.name_count == 5);
        let field = plan.fields[shape.field_start + 1];
        assert(goose_wire_derive_policy::span(plan, field.output_start, field.output_size) == "displayName");
        found = true;
    }
    assert(found);
    print("alias and canonical input names map to declaration field 1; output name remains canonical");
}
