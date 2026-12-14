import std;
import goose_wire from "../goose_wire";
import goose_wire.json_format;
import goose_wire.tape;
import goose_wire.workspace;
import .input;
import .graph;
import .policy;
import .diagnostics;
import .enums;
import .flatten;

fn has(text: const u8[:], needle: const u8[:]) -> bool {
    if needle.len > text.len { return false; }
    for at in 0..text.len - needle.len + 1 { if text[at..at + needle.len] == needle { return true; } }
    return false;
}
fn fixture(meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, graph: goose_wire_derive_graph::Graph&,
           raw: const u8[:], context: bool = true) {
    let metadata = """{"root":{"kind":"struct","spelling":"app::Record","declaration":{"file":"models.goose","line":2,"column":1},"fields":[{"index":0,"name":"first","type":1,"default":null,"source":{"file":"models.goose","line":3,"column":5}},{"index":1,"name":"second","type":1,"default":null,"source":{"file":"models.goose","line":4,"column":5}},{"index":2,"name":"nested","type":2,"default":null,"source":{"file":"models.goose","line":5,"column":5}}]},"scalar":{"kind":"integer","spelling":"u8","storage":"u8"},"inner":{"kind":"struct","spelling":"app::Inner","fields":[{"index":0,"name":"leaf","type":1,"default":null,"source":{"file":"inner.goose","line":7,"column":2}}]},"enum":{"kind":"enum","spelling":"app::Event..","declaration":{"file":"models.goose","line":10,"column":1},"variants":[{"index":0,"name":"Data","payload":"struct","source":{"file":"models.goose","line":11,"column":5},"fields":[{"index":0,"name":"value","type":1,"default":null,"source":{"file":"models.goose","line":12,"column":9}}]}]}}""";
    var meta_ws = goose_wire_workspace::DecodeWorkspace {}; var side_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(metadata, meta, meta_ws));
    assert(goose_wire_json::parse_document(raw, side, side_ws));
    graph.nodes.push(goose_wire_derive_graph::Node { record: goose_wire_derive_input::member(meta, 0, "root"), policy: goose_wire_derive_input::member(side, 0, "policy"), reachable: true });
    graph.nodes.push(goose_wire_derive_graph::Node { record: goose_wire_derive_input::member(meta, 0, "scalar"), reachable: true });
    graph.nodes.push(goose_wire_derive_graph::Node { record: goose_wire_derive_input::member(meta, 0, "inner"), policy: goose_wire_derive_input::member(side, 0, "inner"), reachable: true });
    graph.nodes.push(goose_wire_derive_graph::Node { record: goose_wire_derive_input::member(meta, 0, "enum"), policy: goose_wire_derive_input::member(side, 0, "enum"), reachable: true });
    if context { goose_wire_derive_diagnostics::context(graph, raw, "goose_wire.json"); }
}
fn root_shape(graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) -> bool {
    return goose_wire_derive_policy::shape(graph, plan, meta, side, 0, graph.nodes[0].record, graph.nodes[0].policy);
}
fn test_serialized_names() {
    let raw = "{\n\"policy\":{\n\"fields\":{\n\"first\":{\"rename\":\"same\"},\n\"second\":{\"rename\":\"same\"}\n}\n}\n}";
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    fixture(meta, side, graph, raw);
    assert(!root_shape(graph, plan, meta, side));
    assert(has(graph.error, "conflicting serialized field names"));
    assert(has(graph.error, "app::Record::first; native models.goose:3:5; policy goose_wire.json:4:19"));
    assert(has(graph.error, "app::Record::second; native models.goose:4:5; policy goose_wire.json:5:20"));
}
fn test_alias_sites() {
    let raw = "{\n\"policy\":{\n\"fields\":{\n\"first\":{\"alias\":[\"s\\u0061me\"]},\n\"second\":{\"alias\":[\"same\"]}\n}\n}\n}";
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    fixture(meta, side, graph, raw);
    assert(!root_shape(graph, plan, meta, side));
    assert(has(graph.error, "ambiguous accepted name"));
    assert(has(graph.error, "app::Record::first; native models.goose:3:5; policy goose_wire.json:4:19"));
    assert(has(graph.error, "app::Record::second; native models.goose:4:5; policy goose_wire.json:5:20"));
    let old = plan.accepted[1];
    let span = side.spans[old.site.policy_token];
    assert(raw[(span.start as i64)..(span.end as i64)] == "\"s\\u0061me\"");
}
fn test_repeated_alias_without_context() {
    let raw = "{\"policy\":{\"fields\":{\"first\":{\"alias\":[\"x\",\"x\"]}}}}";
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    fixture(meta, side, graph, raw, false);
    assert(!root_shape(graph, plan, meta, side));
    assert(has(graph.error, "first: app::Record::first; native models.goose:3:5; policy bytes 39..42"));
    assert(has(graph.error, "second: app::Record::first; native models.goose:3:5; policy bytes 43..46"));
    assert(!has(graph.error, "goose_wire.json") && !has(graph.error, "unknown") && !has(graph.error, "missing"));
}
fn test_directional_tokens() {
    let raw = "{\"policy\":{\"fields\":{\"first\":{\"rename\":{\"serialize\":\"a\",\"deserialize\":\"same\"}},\"second\":{\"rename\":{\"serialize\":\"b\",\"deserialize\":\"same\"}}}}}";
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    fixture(meta, side, graph, raw);
    assert(!root_shape(graph, plan, meta, side));
    assert(has(graph.error, "ambiguous accepted name"));
    assert(has(graph.error, "app::Record::first") && has(graph.error, "app::Record::second"));
    let fields = goose_wire_derive_input::member(side, graph.nodes[0].policy, "fields");
    for name in ["first", "second"] {
        let rename = goose_wire_derive_input::member(side, goose_wire_derive_input::member(side, fields, name), "rename");
        let token = goose_wire_derive_input::member(side, rename, "deserialize");
        let span = side.spans[token]; var expected: u8[>..] = [];
        format(expected, "policy goose_wire.json:1:", span.start + 1, " bytes ", span.start, "..", span.end);
        assert(has(graph.error, expected));
    }
}
fn enum_shape(graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) {
    let record = goose_wire_derive_input::member(meta, graph.nodes[3].record, "variants") + 1;
    let variants = goose_wire_derive_input::member(side, graph.nodes[3].policy, "variants");
    let policy = goose_wire_derive_input::member(side, variants, "Data");
    assert(goose_wire_derive_policy::shape(graph, plan, meta, side, 3, record, policy, 0));
}
fn test_tag_content_sites() {
    let raw = "{\n\"enum\":{\n\"tag\":\"same\",\n\"content\":\"same\"\n}\n}";
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    fixture(meta, side, graph, raw); enum_shape(graph, plan, meta, side);
    assert(!goose_wire_derive_enums::validate(graph, plan, meta, side));
    assert(has(graph.error, "first: app::Event..; native models.goose:10:1; policy goose_wire.json:3:7"));
    assert(has(graph.error, "second: app::Event..; native models.goose:10:1; policy goose_wire.json:4:11"));
}
fn test_tag_alias_sites() {
    let raw = "{\"enum\":{\"tag\":\"kind\",\"variants\":{\"Data\":{\"fields\":{\"value\":{\"alias\":[\"kind\"]}}}}}}";
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    fixture(meta, side, graph, raw); enum_shape(graph, plan, meta, side);
    assert(!goose_wire_derive_enums::validate(graph, plan, meta, side));
    assert(has(graph.error, "app::Event..; native models.goose:10:1; policy goose_wire.json:1:16"));
    assert(has(graph.error, "app::Event..::Data::value; native models.goose:12:9; policy goose_wire.json:1:71"));
}
fn test_tag_serialized_sites() {
    let raw = "{\"enum\":{\"tag\":\"kind\",\"variants\":{\"Data\":{\"fields\":{\"value\":{\"rename\":\"kind\"}}}}}}";
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    fixture(meta, side, graph, raw); enum_shape(graph, plan, meta, side);
    assert(!goose_wire_derive_enums::validate(graph, plan, meta, side));
    assert(has(graph.error, "internal enum tag collides with a serialized field name"));
    assert(has(graph.error, "app::Event..; native models.goose:10:1; policy goose_wire.json:1:16"));
    assert(has(graph.error, "app::Event..::Data::value; native models.goose:12:9; policy goose_wire.json:1:71"));
}
fn test_untagged_conflict_sites() {
    let raw = "{\"enum\":{\"tag\":\"kind\",\"untagged\":true}}";
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    fixture(meta, side, graph, raw); enum_shape(graph, plan, meta, side);
    assert(!goose_wire_derive_enums::validate(graph, plan, meta, side));
    assert(has(graph.error, "first: app::Event..; native models.goose:10:1; policy goose_wire.json:1:34"));
    assert(has(graph.error, "second: app::Event..; native models.goose:10:1; policy goose_wire.json:1:16"));
}
fn test_flatten_sites(aliases: bool) {
    var raw: u8[>..] = [];
    raw.append("{\"policy\":{\"fields\":{\"first\":{");
    raw.append(if aliases { "\"alias\":[\"collision\"]" } else { "\"rename\":\"collision\"" });
    raw.append("},\"nested\":{\"flatten\":true}}},\"inner\":{\"fields\":{\"leaf\":{");
    raw.append(if aliases { "\"alias\":[\"collision\"]" } else { "\"rename\":\"collision\"" });
    raw.append("}}}}");
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    fixture(meta, side, graph, raw);
    assert(root_shape(graph, plan, meta, side));
    assert(goose_wire_derive_policy::shape(graph, plan, meta, side, 2, graph.nodes[2].record, graph.nodes[2].policy));
    assert(!goose_wire_derive_flatten::validate(graph, plan, meta, side));
    assert(has(graph.error, "app::Record::first; native models.goose:3:5; policy goose_wire.json:1:"));
    assert(has(graph.error, "app::Inner::leaf; native inner.goose:7:2; policy goose_wire.json:1:"));
}
fn test_absent_locations() {
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var mw = goose_wire_workspace::DecodeWorkspace {}; var sw = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document("{\"spelling\":\"app::NoSource\"}", meta, mw));
    assert(goose_wire_json::parse_document("{}", side, sw));
    var graph = goose_wire_derive_graph::Graph {};
    let site = goose_wire_derive_diagnostics::Site { type_record: 0, record: 0 };
    assert(!goose_wire_derive_diagnostics::fail_two(graph, meta, side, "conflict", site, site));
    assert(graph.error == "conflict; first: app::NoSource; second: app::NoSource");
}
fn main() {
    test_serialized_names(); test_alias_sites(); test_repeated_alias_without_context();
    test_directional_tokens(); test_tag_content_sites(); test_tag_alias_sites();
    test_tag_serialized_sites(); test_untagged_conflict_sites();
    test_flatten_sites(false); test_flatten_sites(true); test_absent_locations();
    print("native collision diagnostic cases complete");
}
