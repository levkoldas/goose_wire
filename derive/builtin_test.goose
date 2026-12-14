import std;
import goose_wire from "../goose_wire";
import goose_wire.json_format;
import goose_wire.model;
import goose_wire.tape;
import goose_wire.workspace;
import goose_wire.descriptor;
import .builtin;
import .input;
import .graph;
import .descriptors;
import .composition;
import .policy;

fn metadata(out: u8[>..]&, key: u32 = 4, entry_origin: const u8[:] = "goose_wire_value::Entry", reversed: bool = false) {
    out.append("{\"types\":[");
    out.append("{\"kind\":\"integer\",\"storage\":\"u8\",\"spelling\":\"u8\"},");
    out.append("{\"kind\":\"integer\",\"storage\":\"u32\",\"spelling\":\"u32\"},");
    out.append("{\"kind\":\"integer\",\"storage\":\"u64\",\"spelling\":\"u64\"},");
    out.append("{\"kind\":\"array\",\"array_kind\":\"sized\",\"element\":0,\"spelling\":\"u8[]\"},");
    out.append("{\"kind\":\"struct\",\"origin\":\"goose_wire_model::Text\",\"spelling\":\"goose_wire_model::Text\",\"fields\":[{\"index\":0,\"name\":\"bytes\",\"type\":3}]},");
    out.append("{\"kind\":\"struct\",\"origin\":\"goose_wire_model::Bytes\",\"spelling\":\"goose_wire_model::Bytes\",\"fields\":[{\"index\":0,\"name\":\"bytes\",\"type\":3}]},");
    out.append("{\"kind\":\"struct\",\"origin\":\"goose_wire_model::Char\",\"spelling\":\"goose_wire_model::Char\",\"fields\":[{\"index\":0,\"name\":\"scalar\",\"type\":1}]},");
    out.append("{\"kind\":\"struct\",\"origin\":\"goose_wire_integer::UInt128\",\"spelling\":\"goose_wire_integer::UInt128\",\"fields\":[{\"index\":0,\"name\":\"lo\",\"type\":2},{\"index\":1,\"name\":\"hi\",\"type\":2}]},");
    out.append("{\"kind\":\"struct\",\"origin\":\"goose_wire_integer::Int128\",\"spelling\":\"goose_wire_integer::Int128\",\"fields\":[{\"index\":0,\"name\":\"lo\",\"type\":2},{\"index\":1,\"name\":\"hi\",\"type\":2}]},");
    out.append("{\"kind\":\"struct\",\"origin\":"); goose_wire_derive_input::literal(out, entry_origin);
    out.append(",\"spelling\":\"goose_wire_value::Entry<goose_wire_model::Text, goose_wire_integer::UInt128>\",\"arguments\":["); format(out, key);
    out.append(",7],\"fields\":[{\"index\":0,\"name\":"); goose_wire_derive_input::literal(out, if reversed { "value" } else { "key" });
    format(out, ",\"type\":", key, "},{\"index\":1,\"name\":"); goose_wire_derive_input::literal(out, if reversed { "key" } else { "value" }); out.append(",\"type\":7}]},");
    out.append("{\"kind\":\"array\",\"array_kind\":\"sized\",\"element\":9,\"spelling\":\"goose_wire_value::Entry<goose_wire_model::Text, goose_wire_integer::UInt128>[]\"},");
    out.append("{\"kind\":\"struct\",\"origin\":\"goose_wire_value::OrderedMap\",\"spelling\":\"goose_wire_value::OrderedMap<goose_wire_model::Text, goose_wire_integer::UInt128>\",\"arguments\":["); format(out, key);
    out.append(",7],\"fields\":[{\"index\":0,\"name\":\"entries\",\"type\":10}]}]}");
}
fn load(meta: goose_wire_tape::DocumentOwner&, graph: goose_wire_derive_graph::Graph&, source: const u8[:]) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(source, meta, ws));
    let types = goose_wire_derive_input::member(meta, 0, "types");
    var at = types + 1;
    while at < meta.tokens[types].next { graph.nodes.push(goose_wire_derive_graph::Node { record: at }); at = meta.tokens[at].next; }
}
fn sidecar(side: goose_wire_tape::DocumentOwner&, source: const u8[:]) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(source, side, ws));
}
fn test_exact_origins() {
    var meta = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {};
    load(meta, graph, "{\"types\":[{\"kind\":\"struct\",\"origin\":\"app::Text\"},{\"kind\":\"struct\",\"origin\":\"Text\"},{\"kind\":\"struct\",\"origin\":\"goose_wire_model::TextExtra\"},{\"kind\":\"enum\",\"origin\":\"goose_wire_model::Text\"},{\"kind\":\"struct\",\"origin\":\"app::OrderedMap\"},{\"kind\":\"struct\",\"origin\":\"goose_wire_value::Entry\"}]}");
    for node in graph.nodes { assert(!goose_wire_derive_builtin::is_builtin(meta, node.record)); assert(goose_wire_derive_builtin::semantic_kind(meta, node.record) == 0); }
}
fn test_scalars() {
    var source: u8[>..] = []; metadata(source);
    var meta = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; load(meta, graph, source);
    var side = goose_wire_tape::DocumentOwner {}; sidecar(side, "{}");
    let kinds = [goose_wire_model::TEXT, goose_wire_model::BYTES, goose_wire_model::CHAR, goose_wire_model::U128, goose_wire_model::I128];
    for offset in 5 {
        let id = (4 + offset) as u32;
        assert(goose_wire_derive_builtin::is_builtin(meta, graph.nodes[id].record));
        assert(goose_wire_derive_builtin::semantic_kind(meta, graph.nodes[id].record) == kinds[offset]);
        assert(goose_wire_derive_builtin::validate(graph, meta, side, id));
        var runtime = goose_wire_descriptor::DescriptorGraph {};
        var item = goose_wire_descriptor::TypeDescriptor { id, goose_wire_model::STRUCT };
        let ids: u32[12] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11];
        assert(goose_wire_derive_builtin::descriptor(runtime, item, graph, meta, id, ids));
        assert(item.kind == kinds[offset] && item.edge_count == 0 && item.field_count == 0);
    }
    var pending: u32[>..<] = [];
    graph.nodes[4].encode_needed = true; graph.nodes[4].decode_needed = true;
    assert(goose_wire_derive_builtin::requirements(graph, meta, 4, pending));
    assert(pending.len == 0 && !graph.nodes[3].decode_needed && !graph.nodes[0].encode_needed);
}
fn test_nonzero_layout() {
    var meta = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {};
    load(meta, graph, """
    {"types":[
      {"kind":"integer","storage":"u16","bits":16,"signed":false},
      {"kind":"float","storage":"f32"},
      {"kind":"struct","origin":"goose_wire_model::NonZero","arguments":[0],"fields":[{"index":0,"name":"value","type":0}]},
      {"kind":"struct","origin":"goose_wire_model::NonZero","arguments":[1],"fields":[{"index":0,"name":"value","type":1}]},
      {"kind":"struct","origin":"goose_wire_model::NonZero","arguments":[0],"fields":[{"index":0,"name":"value","type":1}]},
      {"kind":"struct","origin":"app::NonZero","arguments":[0],"fields":[{"index":0,"name":"value","type":0}]}
    ]}
    """);
    var side = goose_wire_tape::DocumentOwner {}; sidecar(side, "{}");
    assert(goose_wire_derive_builtin::validate(graph, meta, side, 2));
    assert(goose_wire_derive_composition::native_kind(graph, meta, 2) == goose_wire_model::U16);
    assert(!goose_wire_derive_builtin::is_builtin(meta, graph.nodes[5].record));
    assert(!goose_wire_derive_builtin::validate(graph, meta, side, 3));
    assert(!goose_wire_derive_builtin::validate(graph, meta, side, 4));
}
fn test_map() {
    var source: u8[>..] = []; metadata(source);
    var meta = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; load(meta, graph, source);
    var side = goose_wire_tape::DocumentOwner {}; sidecar(side, "{\"formats\":[\"json\",\"cbor\",\"postcard\"]}");
    assert(goose_wire_derive_builtin::validate(graph, meta, side, 11));
    let types = goose_wire_derive_builtin::map_types(graph, meta, 11);
    assert(types.key == 4 && types.value == 7 && types.entry == 9 && types.entries == 10);
    graph.nodes[11].encode_needed = true; graph.nodes[11].decode_needed = true;
    var pending: u32[>..<] = [];
    assert(goose_wire_derive_builtin::requirements(graph, meta, 11, pending));
    assert(pending.len == 4);
    assert(graph.nodes[4].encode_needed && graph.nodes[4].decode_needed && graph.nodes[7].encode_needed && graph.nodes[7].decode_needed);
    assert(!graph.nodes[9].encode_needed && !graph.nodes[9].decode_needed && !graph.nodes[10].encode_needed && !graph.nodes[10].decode_needed);
    assert(goose_wire_derive_builtin::requirements(graph, meta, 11, pending) && pending.len == 4);
    var runtime = goose_wire_descriptor::DescriptorGraph {};
    var item = goose_wire_descriptor::TypeDescriptor { 11, goose_wire_model::STRUCT };
    let ids: u32[12] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11];
    assert(goose_wire_derive_builtin::descriptor(runtime, item, graph, meta, 11, ids));
    assert(item.kind == goose_wire_model::MAP && item.edge_count == 2 && item.field_count == 0);
    assert(runtime.edges[0] == 4 && runtime.edges[1] == 7 && runtime.fields.len == 0);
}
fn test_rejections() {
    for invalid in 3 {
        var source: u8[>..] = [];
        metadata(source, if invalid == 0 { 7 } else { 4 }, if invalid == 1 { "app::Entry" } else { "goose_wire_value::Entry" }, invalid == 2);
        var meta = goose_wire_tape::DocumentOwner {};
        var graph = goose_wire_derive_graph::Graph {}; load(meta, graph, source);
        var side = goose_wire_tape::DocumentOwner {}; sidecar(side, "{\"formats\":[\"json\"]}");
        assert(!goose_wire_derive_builtin::validate(graph, meta, side, 11)); assert(graph.error.len != 0);
    }
    let wide_ids: u32[2] = [7, 8];
    for id in wide_ids {
        var source: u8[>..] = []; metadata(source);
        var meta = goose_wire_tape::DocumentOwner {};
        var graph = goose_wire_derive_graph::Graph {}; load(meta, graph, source);
        var side = goose_wire_tape::DocumentOwner {}; sidecar(side, "{\"formats\":[\"msgpack\"]}");
        assert(!goose_wire_derive_builtin::validate(graph, meta, side, id));
    }
    var source: u8[>..] = []; metadata(source);
    var meta = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; load(meta, graph, source);
    var side = goose_wire_tape::DocumentOwner {}; sidecar(side, "{\"policy\":{\"rename\":\"not-a-struct\"}}");
    graph.nodes[4].policy = goose_wire_derive_input::member(side, 0, "policy");
    assert(!goose_wire_derive_builtin::validate(graph, meta, side, 4));
    graph.nodes[11].decode_needed = true; graph.nodes[4].deserialize = false;
    var pending: u32[>..<] = [];
    assert(!goose_wire_derive_builtin::requirements(graph, meta, 11, pending));
}
fn test_wide_map_metadata() {
    for key in [7, 8] {
        var source: u8[>..] = []; metadata(source, key as u32);
        var meta = goose_wire_tape::DocumentOwner {};
        var graph = goose_wire_derive_graph::Graph {}; load(meta, graph, source);
        var side = goose_wire_tape::DocumentOwner {}; sidecar(side, "{\"formats\":[\"cbor\"]}");
        assert(goose_wire_derive_builtin::validate(graph, meta, side, 11));
        let types = goose_wire_derive_builtin::map_types(graph, meta, 11);
        assert(types.key == key as u32 && types.value == 7);
        assert(goose_wire_derive_builtin::validate(graph, meta, side, types.key));
        var runtime = goose_wire_descriptor::DescriptorGraph {};
        var item = goose_wire_descriptor::TypeDescriptor { 11, goose_wire_model::STRUCT };
        let ids: u32[12] = [0, 1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11];
        assert(goose_wire_derive_builtin::descriptor(runtime, item, graph, meta, 11, ids));
        assert(item.kind == goose_wire_model::MAP && runtime.edges[0] == key as u32 && runtime.edges[1] == 7);
    }
}
fn test_optional_descriptors() {
    var meta = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {};
    load(meta, graph, """
    {"types":[
      {"kind":"integer","storage":"u8","bits":8,"signed":false,"spelling":"u8"},
      {"kind":"enum","origin":"goose_wire_model::Option","spelling":"goose_wire_model::Option<u8>","arguments":[0],"variants":[
        {"name":"None","payload":"unit","fields":[]},
        {"name":"Some","payload":"struct","fields":[{"index":0,"name":"value","type":0}]}]},
      {"kind":"enum","origin":"goose_wire_model::Option","spelling":"goose_wire_model::Option<goose_wire_model::Option<u8>>","arguments":[1],"variants":[
        {"name":"None","payload":"unit","fields":[]},
        {"name":"Some","payload":"struct","fields":[{"index":0,"name":"value","type":1}]}]},
      {"kind":"float","storage":"f64","spelling":"f64"}
    ]}
    """);
    for &node, id in graph.nodes {
        node.reachable = true;
        node.edge_start = graph.edges.len as u32;
        if id == 1 || id == 2 { graph.edges.push(id as u32 - 1); node.edge_count = 1; }
    }
    var side = goose_wire_tape::DocumentOwner {};
    sidecar(side, "{}");
    let ids: u32[3] = [0, 1, 2];
    var runtime = goose_wire_descriptor::DescriptorGraph {};
    for id in [1 as u32, 2 as u32] {
        var item = goose_wire_descriptor::TypeDescriptor { id, goose_wire_model::ENUM };
        assert(goose_wire_derive_builtin::descriptor(runtime, item, graph, meta, id, ids));
        assert(item.kind == goose_wire_model::SOME && item.edge_count == 1);
        assert(runtime.edges[item.edge_start] == id - 1);
        // Builtin emission records the structural identity, not a global
        // Unknown seed that would erase the selected format's proof.
        assert(item.injectivity == goose_wire_model::Injectivity.Proven);
    }
    let formats = [goose_wire_model::Format.JSON, goose_wire_model::Format.CBOR, goose_wire_model::Format.MessagePack,
        goose_wire_model::Format.MessagePack, goose_wire_model::Format.Postcard, goose_wire_model::Format.Model, goose_wire_model::Format.Model,
        goose_wire_model::Format.JSON, goose_wire_model::Format.CBOR];
    let profiles: u64[9] = [1, 1, 1, 2, 0, 0, 0, goose_wire_descriptor::JSON_JCS, goose_wire_descriptor::CBOR_DETERMINISTIC];
    var cache = goose_wire_derive_composition::NativeFacts {};
    var plan = goose_wire_derive_policy::Plan {};
    plan.fields.push(goose_wire_derive_policy::Field {
        record: 0, policy: goose_wire_derive_input::ABSENT, type_id: 2, index: 0,
        output_start: 0, output_size: 0, input_start: 0, input_size: 0
    });
    let payload = goose_wire_derive_policy::Shape {
        record: 0, policy: goose_wire_derive_input::ABSENT, type_id: 2, field_count: 1
    };
    for index in goose_wire_descriptor::MAPPING_CONTEXT_COUNT {
        let context = goose_wire_descriptor::mapping_context(index as u32);
        assert(context.format == formats[index]);
        assert(context.profile == profiles[index]);
        assert(goose_wire_descriptor::is_human_readable(context) == (index == 0 || index == 6 || index == 7));
        let scalar = goose_wire_descriptor::optional_injectivity(context, goose_wire_model::U8, goose_wire_model::Injectivity.Proven);
        assert(scalar == goose_wire_model::Injectivity.Proven);
        let nested = goose_wire_descriptor::optional_injectivity(context, goose_wire_model::SOME, scalar);
        assert(nested == (if context.format == goose_wire_model::Format.Postcard || context.format == goose_wire_model::Format.Model { goose_wire_model::Injectivity.Proven } else { goose_wire_model::Injectivity.Noninjective }));
        for encode in [true, false] {
            assert(goose_wire_derive_composition::native_summaries(graph, meta, side, encode, cache, context));
            assert(goose_wire_derive_composition::native_summary(cache, 1).injectivity == scalar);
            assert(goose_wire_derive_composition::native_summary(cache, 2).injectivity == nested);
            assert(goose_wire_derive_composition::native_summary(cache, 3).injectivity ==
                (if index >= 7 { goose_wire_model::Injectivity.Noninjective } else { goose_wire_model::Injectivity.Proven }));
            assert(goose_wire_derive_descriptors::payload_injectivity(graph, plan, meta, side, payload, encode, cache, context) == nested);
            plan.fields[0].deserialize = false;
            assert(goose_wire_derive_descriptors::payload_injectivity(graph, plan, meta, side, payload, false, cache, context) == goose_wire_model::Injectivity.Unknown);
            plan.fields[0].deserialize = true;
        }
        assert(goose_wire_descriptor::optional_injectivity(context, goose_wire_model::TEXT, goose_wire_model::Injectivity.Unknown) == goose_wire_model::Injectivity.Unknown);
        assert(goose_wire_descriptor::optional_injectivity(context, goose_wire_model::U8, goose_wire_model::Injectivity.Noninjective) == goose_wire_model::Injectivity.Noninjective);
    }
    assert(!goose_wire_descriptor::is_human_readable(goose_wire_descriptor::MappingContext { goose_wire_model::Format.CBOR, 1, true }));
}
fn main() {
    test_exact_origins();
    test_scalars();
    test_nonzero_layout();
    test_map();
    test_wide_map_metadata();
    test_optional_descriptors();
    test_rejections();
    print("native builtin mapping cases complete");
}
