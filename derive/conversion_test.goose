import std;
import goose_wire from "../goose_wire";
import goose_wire.json_format;
import goose_wire.model;
import goose_wire.tape;
import goose_wire.workspace;
import .input;
import .graph;
import .policy;
import .conversion;
import .diagnostics;

fn contains(value: const u8[:], needle: const u8[:]) -> bool {
    if needle.len > value.len { return false; }
    for i in 0..value.len - needle.len + 1 { if value[i..i + needle.len] == needle { return true; } }
    return false;
}
fn setup(meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, policy: const u8[:], owner: bool = false) {
    let metadata = """
    {"types":[
      {"spelling":"app::Value","origin":"app::Value","kind":"struct","placement":"fixed","declaration":{"file":"models.goose","line":7,"column":2},"source":{"file":"instantiated.goose","line":90,"column":1},"fields":[{"index":0,"name":"value","type":1}]},
      {"spelling":"u8","kind":"integer","placement":"fixed","storage":"u8"},
      {"kind":"reference","pointee":0},
      {"kind":"reference","pointee":1},
      {"kind":"enum","origin":"goose_wire_model::Option","storage":"fixed","arguments":[0]},
      {"spelling":"app::Wire","origin":"app::Wire","kind":"struct","placement":"fixed","fields":[{"index":0,"name":"value","type":1,"source":{"file":"wire.goose","line":13,"column":4}}]},
      {"kind":"reference","pointee":5},
      {"spelling":"app::Owner","origin":"app::Owner","kind":"struct","placement":"root","declaration":{"file":"owner.goose","line":23,"column":1},"fields":[]},
      {"kind":"reference","pointee":7},
      {"kind":"boolean","placement":"fixed"}
    ],"callables":[
      {"id":0,"name":"app::from","arguments":[1],"results":[0],"source":{"file":"convert.goose","line":31,"column":1},"effects":{"declaration":"goose-static-effects","return_from":[]}},
      {"id":1,"name":"app::checked","arguments":[1],"results":[4],"source":{"file":"convert.goose","line":32,"column":1},"effects":{"declaration":"goose-static-effects","return_from":[]}},
      {"id":2,"name":"app::into","arguments":[2],"results":[1],"source":{"file":"convert.goose","line":33,"column":1},"effects":{"declaration":"goose-static-effects","return_from":[]}},
      {"id":3,"name":"app::getter","arguments":[2],"results":[1],"source":{"file":"convert.goose","line":34,"column":1},"effects":{"declaration":"goose-static-effects","return_from":[]}},
      {"id":4,"name":"app::construct","arguments":[6],"results":[0],"source":{"file":"convert.goose","line":35,"column":1},"effects":{"declaration":"goose-static-effects","return_from":[]}},
      {"id":5,"name":"app::construct_owner","arguments":[8,6],"results":[9],"source":{"file":"convert.goose","line":36,"column":1},"effects":{"declaration":"goose-static-effects","return_from":[]}}
    ]}
    """;
    var meta_ws = goose_wire_workspace::DecodeWorkspace {}; var side_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(metadata, meta, meta_ws));
    assert(goose_wire_json::parse_document(policy, side, side_ws));
    goose_wire_derive_diagnostics::context(graph, policy, "goose_wire.json");
    let types = goose_wire_derive_input::member(meta, 0, "types");
    var at = types + 1;
    while at < meta.tokens[types].next {
        graph.nodes.push(goose_wire_derive_graph::Node { record: at, reachable: true });
        at = meta.tokens[at].next;
    }
    let id: u32 = if owner { 7 } else { 0 };
    graph.nodes[id].policy = goose_wire_derive_input::member(side, 0, "policy");
    graph.nodes[id].encode_needed = !owner;
    graph.nodes[id].decode_needed = true;
    if owner { graph.nodes[id].serialize = false; graph.nodes[id].ownership = 8; }
    assert(goose_wire_derive_policy::shape(graph, plan, meta, side, 5, graph.nodes[5].record, goose_wire_derive_input::ABSENT));
}
fn test_directional() {
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    setup(meta, side, graph, plan, "{\"policy\":{\"from\":{\"type\":\"u8\",\"callable\":\"app::from\",\"fidelity\":\"exact\"},\"into\":{\"type\":\"u8\",\"callable\":\"app::into\",\"ownership\":\"borrow\",\"fidelity\":\"approximate\"}},\"effects\":{\"app::from\":\"replayable\"}}");
    assert(goose_wire_derive_conversion::validate(graph, plan, meta, side));
    var pending: u32[>..<] = [];
    assert(goose_wire_derive_conversion::requirements(graph, meta, side, 0, pending));
    assert(graph.nodes[1].encode_needed && graph.nodes[1].decode_needed);
    let input = goose_wire_derive_conversion::descriptor(graph, meta, side, 0, false);
    let output = goose_wire_derive_conversion::descriptor(graph, meta, side, 0, true);
    assert(input.wire_type == 1 && input.callable_id == 1 && input.fidelity == 0 && input.replayable);
    assert(output.wire_type == 1 && output.callable_id == 3 && output.fidelity == 1);
    var writer: u8[>..] = []; var reader: u8[>..] = [];
    assert(goose_wire_derive_conversion::writer(writer, graph, plan, meta, side, 0));
    assert(goose_wire_derive_conversion::reader(reader, graph, meta, side, 0));
    assert(goose_wire_derive_conversion::replayable(graph, meta, side, 0));
}
fn test_checked() {
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    setup(meta, side, graph, plan, "{\"policy\":{\"try_from\":{\"type\":\"u8\",\"callable\":\"app::checked\"}}}");
    assert(goose_wire_derive_conversion::validate(graph, plan, meta, side));
    var reader: u8[>..] = [];
    assert(goose_wire_derive_conversion::reader(reader, graph, meta, side, 0));
    assert(!goose_wire_derive_conversion::replayable(graph, meta, side, 0));
    assert(contains(graph.error, "models.goose:7:2"));
}
fn test_remote() {
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    setup(meta, side, graph, plan, "{\"policy\":{\"remote\":\"app::Wire\",\"constructor\":\"app::construct\",\"fields\":{\"value\":{\"getter\":\"app::getter\"}}}}");
    assert(goose_wire_derive_conversion::validate(graph, plan, meta, side));
    var writer: u8[>..] = []; var reader: u8[>..] = [];
    assert(goose_wire_derive_conversion::writer(writer, graph, plan, meta, side, 0));
    assert(goose_wire_derive_conversion::reader(reader, graph, meta, side, 0));
    assert(goose_wire_derive_conversion::descriptor(graph, meta, side, 0, false).fidelity == 2);
}
fn test_owner() {
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    setup(meta, side, graph, plan, "{\"policy\":{\"remote\":\"app::Wire\",\"constructor\":\"app::construct_owner\"}}", true);
    assert(goose_wire_derive_conversion::validate(graph, plan, meta, side));
    assert(goose_wire_derive_conversion::caller_owned(graph, meta, side, 7));
    var reader: u8[>..] = [];
    assert(goose_wire_derive_conversion::owner_reader(reader, graph, meta, side, 7));
    assert(!goose_wire_derive_conversion::reader(reader, graph, meta, side, 7));
}
fn test_reference_and_presence() {
    for remote in [false, true] {
        var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
        var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
        var meta_ws = goose_wire_workspace::DecodeWorkspace {}; var side_ws = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_json::parse_document("{\"types\":[{\"spelling\":\"app::Value\",\"origin\":\"app::Value\",\"kind\":\"struct\",\"placement\":\"fixed\",\"fields\":[]},{\"spelling\":\"goose_wire_model::Presence<u8>\",\"origin\":\"goose_wire_model::Presence\",\"kind\":\"enum\",\"placement\":\"fixed\",\"arguments\":[3]},{\"kind\":\"reference\",\"pointee\":0},{\"spelling\":\"u8\",\"kind\":\"integer\",\"placement\":\"fixed\"},{\"kind\":\"reference\",\"pointee\":1},{\"spelling\":\"app::Wire\",\"origin\":\"app::Wire\",\"kind\":\"struct\",\"placement\":\"fixed\",\"fields\":[{\"index\":0,\"name\":\"value\",\"type\":1}]}],\"callables\":[{\"id\":0,\"name\":\"app::project\",\"arguments\":[2],\"results\":[4],\"effects\":{\"declaration\":\"goose-static-effects\",\"return_from\":[]}}]}", meta, meta_ws));
        assert(goose_wire_json::parse_document(if remote {
            "{\"policy\":{\"remote\":\"app::Wire\",\"fields\":{\"value\":{\"getter\":\"app::project\"}}},\"wire\":{\"fields\":{\"value\":{\"skip_serializing_if\":\"app::omit\",\"serialize_with\":\"app::serialize\"}}}}"
        } else {
            "{\"policy\":{\"into\":{\"type\":\"goose_wire_model::Presence<u8>\",\"callable\":\"app::project\"}}}"
        }, side, side_ws));
        let types = goose_wire_derive_input::member(meta, 0, "types");
        var at = types + 1;
        while at < meta.tokens[types].next {
            graph.nodes.push(goose_wire_derive_graph::Node { record: at, reachable: true });
            at = meta.tokens[at].next;
        }
        graph.nodes[0].policy = goose_wire_derive_input::member(side, 0, "policy");
        graph.nodes[0].deserialize = false;
        graph.nodes[0].encode_needed = true;
        // A reference-bearing frozen target is not itself a root owner.
        graph.nodes[0].ownership = 3;
        if remote {
            assert(goose_wire_derive_policy::shape(graph, plan, meta, side, 5, graph.nodes[5].record, goose_wire_derive_input::ABSENT));
            let fields = goose_wire_derive_input::member(side, goose_wire_derive_input::member(side, 0, "wire"), "fields");
            plan.fields[0].policy = goose_wire_derive_input::member(side, fields, "value");
            assert(plan.fields[0].presence);
        }
        assert(goose_wire_derive_conversion::validate(graph, plan, meta, side));
        var writer: u8[>..] = [];
        assert(goose_wire_derive_conversion::writer(writer, graph, plan, meta, side, 0));
    }
}
fn test_rejections() {
    for policy in [
        "{\"policy\":{\"from\":{\"type\":\"u8\",\"callable\":\"app::missing\"}}}",
        "{\"policy\":{\"from\":{\"type\":\"u8\",\"callable\":\"app::checked\"}}}",
        "{\"policy\":{\"try_from\":{\"type\":\"u8\",\"callable\":\"app::from\"}}}",
        "{\"policy\":{\"from\":{\"type\":\"absent::Wire\",\"callable\":\"app::from\"}}}",
        "{\"policy\":{\"from\":{\"type\":\"u8\",\"callable\":\"app::from();evil()\"}}}",
        "{\"policy\":{\"from\":{\"type\":\"u8\",\"callable\":\"app::from\",\"unknown\":true}}}",
        "{\"policy\":{\"remote\":\"app::Wire\",\"constructor\":\"app::construct\",\"fields\":{\"value\":{\"getter\":\"app::missing\"}}}}",
        "{\"policy\":{\"remote\":\"app::Wire\",\"constructor\":\"app::construct\",\"fields\":{\"missing\":{\"getter\":\"app::getter\"}}}}",
        "{\"policy\":{\"from\":{\"type\":\"u8\",\"callable\":\"app::from\"},\"try_from\":{\"type\":\"u8\",\"callable\":\"app::checked\"}}}"
    ] {
        var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
        var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
        setup(meta, side, graph, plan, policy);
        assert(!goose_wire_derive_conversion::validate(graph, plan, meta, side));
        assert(contains(graph.error, "models.goose:7:2"));
    }
}
fn test_diagnostic_sites() {
    for raw, index in [
        "{\"policy\":{\"from\":{\"type\":\"u8\",\"callable\":\n\"app::m\\u0069ssing\"}}}",
        "{\"policy\":{\"from\":{\"type\":\"u8\",\"callable\":\n\"app::checked\"}}}",
        "{\"policy\":{\"try_from\":{\"type\":\"u8\",\"callable\":\n\"app::from\"}}}",
        "{\"policy\":{\"from\":{\"type\":\"u8\",\"callable\":\n\"app::from();evil()\"}}}",
        "{\"policy\":{\"remote\":\"app::Wire\",\"constructor\":\"app::construct\",\"fields\":{\"value\":{\"getter\":\n\"app::missing\"}}}}",
        "{\"policy\":{\"remote\":\"app::Wire\",\"constructor\":\"app::construct\",\"fields\":{\"value\":{\"getter\":\n\"app::construct\"}}}}",
        "{\"policy\":{\"remote\":\"app::Wire\",\"constructor\":\n\"app::from\",\"fields\":{\"value\":{\"getter\":\"app::getter\"}}}}",
        "{\"policy\":{\"remote\":\"app::Wire\",\"constructor\":\n\"app::construct\"}}",
        "{\"policy\":{\"remote\":\"app::Wire\",\"constructor\":\n\"app::missing\",\"fields\":{\"value\":{\"getter\":\"app::getter\"}}}}",
        "{\"policy\":{\"remote\":\"app::Wire\",\"constructor\":\n\"app::construct();evil()\",\"fields\":{\"value\":{\"getter\":\"app::getter\"}}}}",
        "{\"policy\":{\"remote\":\"app::Wire\",\"constructor\":\"app::construct\",\"fields\":{\"value\":{\"getter\":\n\"app::getter();evil()\"}}}}"
    ] {
        var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
        var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
        setup(meta, side, graph, plan, raw, index == 7);
        assert(!goose_wire_derive_conversion::validate(graph, plan, meta, side));
        assert(contains(graph.error, if index == 7 { "target: app::Owner; native owner.goose:23:1" } else { "target: app::Value; native models.goose:7:2" }));
        assert(!contains(graph.error, "instantiated.goose"));
        assert(contains(graph.error, "; policy goose_wire.json:2:1 bytes "));
        if index == 4 || index == 5 || index == 10 {
            assert(contains(graph.error, "; field: app::Value::value; native wire.goose:13:4"));
        }
        if index == 0 || index == 3 || index == 4 || index >= 8 {
            assert(!contains(graph.error, "; callable:"));
        } else {
            assert(contains(graph.error, "; callable: app::"));
            assert(contains(graph.error, "; native convert.goose:"));
        }
        assert(contains(graph.error, if index == 3 || index == 9 || index == 10 { "not source code" } else { "missing/inaccessible callable or incompatible compiler argument/result/effect signature" }));
        if index == 0 {
            let token = goose_wire_derive_conversion::call_token(side, graph.nodes[0].policy, false);
            let span = side.spans[token];
            assert(raw[(span.start as i64)..(span.end as i64)] == "\"app::m\\u0069ssing\"");
        }
        let preserved = copy(graph.error);
        assert(!goose_wire_derive_conversion::validate(graph, plan, meta, side));
        assert(graph.error == preserved);
    }
}
fn main() {
    test_directional(); test_checked(); test_remote(); test_owner(); test_rejections();
    test_reference_and_presence(); test_diagnostic_sites();
    print("conversion callable identity and emission cases complete");
}
