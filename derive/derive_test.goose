import std;
import goose_wire from "../goose_wire";
import goose_wire.json_format;
import goose_wire.tape;
import goose_wire.workspace;
import .input;
import .policy;
import .graph;
import .lookup;

fn renamed(value: const u8[:], rule: const u8[:], variant: bool, expected: const u8[:]) {
    var out: u8[>..] = [];
    assert(goose_wire_derive_policy::rename(out, value, rule, variant));
    assert(out == expected);
}
fn test_names() {
    renamed("HTTPServer", "camelCase", true, "hTTPServer");
    renamed("HTTPServer", "snake_case", true, "h_t_t_p_server");
    renamed("http_server", "camelCase", false, "httpServer");
    renamed("_HTTP_server", "camelCase", false, "hTTPServer");
    renamed("Http_server", "camelCase", false, "httpServer");
    renamed("http_server", "snake_case", false, "http_server");
    renamed("http_server", "PascalCase", false, "HttpServer");
    renamed("http_server", "SCREAMING-KEBAB-CASE", false, "HTTP-SERVER");
    var invalid: u8[>..] = [];
    assert(!goose_wire_derive_policy::rename(invalid, "éclair", "camelCase", false));
    assert(!goose_wire_derive_policy::rename(invalid, "name", "camel_case", false));
}
fn test_literals() {
    var out: u8[>..] = [];
    goose_wire_derive_input::literal(out, "quote\" slash\\ line\n\x01");
    assert(out == "\"quote\\\" slash\\\\ line\\n\\x01\"");
    assert(goose_wire_derive_input::identifier("app::adapter", true));
    assert(!goose_wire_derive_input::identifier("app::adapter(); abort(\"injected\")", true));
    assert(!goose_wire_derive_input::identifier("app::::adapter", true));
    var first: u8[>..] = [];
    var second: u8[>..] = [];
    goose_wire_derive_input::symbol(first, "Box<u8>");
    goose_wire_derive_input::symbol(second, "Box<u16>");
    assert(first != second);
    assert(goose_wire_derive_input::digest("hello") == 0xa430d84680aabd0b);
}
fn test_lookup_thresholds() {
    var graph = goose_wire_derive_graph::Graph {};
    var plan = goose_wire_derive_policy::Plan {};
    let counts: u32[5] = [8, 9, 64, 65, 129];
    for count in counts {
        let start = plan.accepted.len as u32;
        for i in count {
            let offset = plan.strings.len as u32;
            format(plan.strings, "field_", i);
            plan.accepted.push(goose_wire_derive_policy::Accepted { offset, plan.strings.len as u32 - offset, i });
        }
        plan.shapes.push(goose_wire_derive_policy::Shape { record: 0, policy: 0xFFFFFFFF, type_id: 0, name_start: start, name_count: count });
    }
    var tables = goose_wire_derive_lookup::Tables {};
    assert(goose_wire_derive_lookup::build(graph, plan, tables));
    assert(tables.items[0].algorithm == 0);
    assert(tables.items[1].algorithm == 1 && tables.items[2].algorithm == 1);
    for shape_id in 3..5 {
        let shape = plan.shapes[shape_id];
        let table = tables.items[shape_id];
        assert(table.algorithm == 2 || table.fallback);
        if table.algorithm != 2 { continue; }
        for i in shape.name_count {
            let name = plan.accepted[shape.name_start + i];
            let bytes = goose_wire_derive_policy::span(plan, name.start, name.size);
            let bucket = goose_wire_derive_lookup::hash(bytes, goose_wire_derive_lookup::SEED1) % shape.name_count;
            let displacement = tables.displacements[table.displacement_start + bucket];
            let slot = goose_wire_derive_lookup::hash(bytes, goose_wire_derive_lookup::SEED2 ^ displacement) & (table.slot_count - 1);
            assert(tables.slots[table.slot_start + slot] == i);
        }
    }
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document("{\"lookup\":{\"linear_max\":9,\"tree_max\":65}}", doc, ws));
    var tuned = goose_wire_derive_lookup::Tables {};
    assert(goose_wire_derive_lookup::configure(graph, doc, tuned));
    assert(goose_wire_derive_lookup::build(graph, plan, tuned));
    assert(tuned.items[1].algorithm == 0 && tuned.items[3].algorithm == 1);
    for invalid in ["{\"linear_max\":65}", "{\"tree_max\":-1}", "{\"tree_max\":1.5}", "{\"other\":42}"] {
        var bad = goose_wire_derive_graph::Graph {};
        var settings = goose_wire_derive_lookup::Tables {};
        var input: u8[>..] = [];
        input.append("{\"lookup\":"); input.append(invalid); input.push('}');
        assert(goose_wire_workspace::reset(ws) && goose_wire_json::parse_document(input, doc, ws));
        assert(!goose_wire_derive_lookup::configure(bad, doc, settings) && bad.error.len > 0);
    }
    // a/e have identical low two bits under every xor displacement.
    // Doubling the four-slot table must separate them without falling back.
    var tiny = goose_wire_derive_policy::Plan {};
    tiny.strings.append("ae");
    tiny.accepted.push(goose_wire_derive_policy::Accepted { 0, 1, 0 });
    tiny.accepted.push(goose_wire_derive_policy::Accepted { 1, 1, 1 });
    tiny.shapes.push(goose_wire_derive_policy::Shape { record: 0, policy: 0xFFFFFFFF, type_id: 0, name_count: 2 });
    var expanded = goose_wire_derive_lookup::Tables { linear_max: 0, tree_max: 0 };
    assert(goose_wire_derive_lookup::build(graph, tiny, expanded));
    assert(expanded.items[0].algorithm == 2 && expanded.items[0].slot_count == 8);
    assert(expanded.items[0].work == 4100 && !expanded.items[0].fallback);
}
fn test_strict_policy_input() {
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(!goose_wire_json::parse_document("{\"types\":{},\"types\":{}}", doc, ws));
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_json::parse_document("{\"types\":{}}", doc, ws));
    var graph = goose_wire_derive_graph::Graph {};
    assert(!goose_wire_derive_graph::load(graph, doc));
    assert(graph.error.len != 0);
}
fn main() {
    test_names();
    test_literals();
    test_lookup_thresholds();
    test_strict_policy_input();
    print("native derive unit cases complete");
}
