import std;
import goose_wire from "../goose_wire";
import goose_wire.json_format;
import goose_wire.tape;
import goose_wire.workspace;
import .borrowed;
import .graph;
import .policy;
import .input;

fn parse(source: const u8[:], document: goose_wire_tape::DocumentOwner&) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(source, document, ws));
}
fn field(record: u32, policy: u32, type_id: u32, index: u32, enabled: bool = true) -> goose_wire_derive_policy::Field {
    return goose_wire_derive_policy::Field { record: record, policy: policy, type_id: type_id, index: index,
        output_start: 0, output_size: 0, input_start: 0, input_size: 0, deserialize: enabled };
}
fn conversion_wire(enabled: bool) {
    var meta = goose_wire_tape::DocumentOwner {};
    parse("{\"types\":[{\"kind\":\"struct\",\"spelling\":\"test::Owned\"},{\"kind\":\"struct\",\"spelling\":\"test::Wire\"},{\"kind\":\"slice\",\"spelling\":\"const u8[:]\"}]}", meta);
    var side = goose_wire_tape::DocumentOwner {};
    parse("{\"from\":{\"type\":\"test::Wire\",\"callable\":\"test::convert\"},\"field\":{\"wire\":\"text\",\"borrow\":true}}", side);
    var graph = goose_wire_derive_graph::Graph {};
    let all = goose_wire_derive_input::member(meta, 0, "types");
    var at = all + 1;
    while at < meta.tokens[all].next {
        graph.nodes.push(goose_wire_derive_graph::Node { record: at, reachable: true, decode_needed: true });
        at = meta.tokens[at].next;
    }
    graph.nodes[0].policy = 0;
    graph.nodes[1].ownership = 5;
    graph.nodes[2].ownership = 4;
    graph.nodes[2].decode_needed = false;
    graph.nodes[2].span_needed = true;
    var plan = goose_wire_derive_policy::Plan {};
    let policy = goose_wire_derive_input::member(side, 0, "field");
    plan.fields.push(field(graph.nodes[2].record, policy, 2, 0, enabled));
    plan.shapes.push(goose_wire_derive_policy::Shape { record: graph.nodes[1].record, policy: goose_wire_derive_input::ABSENT, type_id: 1, field_count: 1 });
    assert(goose_wire_derive_borrowed::analyze(graph, plan, meta, side));
    assert(graph.nodes[0].ownership == 1);
    assert(graph.nodes[0].decode_borrows == enabled && graph.nodes[1].decode_borrows == enabled);
}
fn recursive_tree() {
    var meta = goose_wire_tape::DocumentOwner {};
    parse("{\"types\":[{\"kind\":\"enum\",\"spelling\":\"test::Tree..\"},{\"kind\":\"array\",\"spelling\":\"test::Tree..[]\"},{\"kind\":\"slice\",\"spelling\":\"const u8[:]\"}]}", meta);
    var side = goose_wire_tape::DocumentOwner {}; parse("{\"wire\":\"text\",\"borrow\":true}", side);
    var graph = goose_wire_derive_graph::Graph {};
    var at = goose_wire_derive_input::member(meta, 0, "types") + 1;
    for i in 3 {
        graph.nodes.push(goose_wire_derive_graph::Node { record: at, reachable: true, decode_needed: i != 2 });
        at = meta.tokens[at].next;
    }
    graph.edges.push(0); graph.nodes[1].edge_count = 1;
    var plan = goose_wire_derive_policy::Plan {};
    plan.fields.push(field(graph.nodes[1].record, goose_wire_derive_input::ABSENT, 1, 0));
    plan.fields.push(field(graph.nodes[2].record, 0, 2, 0));
    plan.shapes.push(goose_wire_derive_policy::Shape { record: graph.nodes[0].record, policy: goose_wire_derive_input::ABSENT, type_id: 0, variant: 0, field_count: 1 });
    plan.shapes.push(goose_wire_derive_policy::Shape { record: graph.nodes[0].record, policy: goose_wire_derive_input::ABSENT, type_id: 0, variant: 1, field_start: 1, field_count: 1 });
    assert(goose_wire_derive_borrowed::analyze(graph, plan, meta, side));
    assert(graph.nodes[0].decode_borrows && graph.nodes[1].decode_borrows);
    assert(graph.work < 32);
}
fn main() {
    conversion_wire(false);
    conversion_wire(true);
    recursive_tree();
    print("semantic borrowed wire dependencies, skipped fields and recursive fixed points passed");
}
