import std;
import goose_wire from "../goose_wire";
import goose_wire.json_format;
import goose_wire.model;
import goose_wire.tape;
import goose_wire.workspace;
import goose_wire.descriptor;
import .input;
import .graph;
import .policy;
import .composition;

fn contains(text: const u8[:], needle: const u8[:]) -> bool {
    if needle.len > text.len { return false; }
    for i in 0..text.len - needle.len + 1 { if text[i..i + needle.len] == needle { return true; } }
    return false;
}
fn load(meta: goose_wire_tape::DocumentOwner&, graph: goose_wire_derive_graph::Graph&) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document("{\"types\":[{\"spelling\":\"u64[]\",\"kind\":\"array\",\"array_kind\":\"sized\",\"length_storage\":\"u32\",\"element\":1,\"source\":{\"file\":\"model.goose\",\"line\":12,\"column\":3}},{\"spelling\":\"u64\",\"kind\":\"integer\",\"storage\":\"u64\",\"bits\":64,\"signed\":false,\"placement\":\"fixed\"},{\"spelling\":\"goose_wire_model::Bytes\",\"origin\":\"goose_wire_model::Bytes\",\"kind\":\"struct\",\"fields\":[{\"index\":0,\"name\":\"bytes\",\"type\":3}]},{\"spelling\":\"u8[]\",\"kind\":\"array\",\"array_kind\":\"sized\",\"element\":4},{\"spelling\":\"u8\",\"kind\":\"integer\",\"bits\":8,\"signed\":false,\"storage\":\"u8\",\"placement\":\"fixed\"},{\"spelling\":\"goose_wire_model::Option<goose_wire_model::Bytes>..\",\"origin\":\"goose_wire_model::Option\",\"kind\":\"enum\",\"storage\":\"variable\",\"arguments\":[2]},{\"spelling\":\"app::State\",\"kind\":\"enum\",\"storage\":\"fixed\",\"variants\":[{\"name\":\"Ready\",\"payload\":\"unit\",\"fields\":[]},{\"name\":\"Other\",\"payload\":\"unit\",\"fields\":[]}]}]}", meta, ws));
    let types = goose_wire_derive_input::member(meta, 0, "types"); var at = types + 1;
    while at < meta.tokens[types].next { graph.nodes.push(goose_wire_derive_graph::Node { record: at, reachable: true }); at = meta.tokens[at].next; }
}
fn tree(doc: goose_wire_tape::DocumentOwner&, text: const u8[:]) {
    var ws = goose_wire_workspace::DecodeWorkspace {}; assert(goose_wire_json::parse_document(text, doc, ws));
}
fn ownership_proofs() {
    var meta = goose_wire_tape::DocumentOwner {}; var graph = goose_wire_derive_graph::Graph {};
    tree(meta, """
    {
      "types":[
        {"spelling":"u8","kind":"integer","storage":"u8","bits":8,"signed":false,"placement":"fixed"},
        {"spelling":"u8&","kind":"reference","pointee":0,"placement":"fixed"},
        {"spelling":"const u8[:]","kind":"slice","element":0,"placement":"fixed"},
        {"spelling":"app::Views","kind":"struct","placement":"fixed","fields":[{"index":0,"name":"input","type":1},{"index":1,"name":"text","type":2}]},
        {"spelling":"u8&[]","kind":"array","array_kind":"sized","element":1},
        {"spelling":"goose_wire_value::Entry<goose_wire_model::Text,app::Views>","origin":"goose_wire_value::Entry","kind":"struct","arguments":[9,3],"fields":[{"index":0,"name":"key","type":9},{"index":1,"name":"value","type":3}]},
        {"spelling":"goose_wire_value::Entry<goose_wire_model::Text,app::Views>[]","kind":"array","array_kind":"sized","element":5},
        {"spelling":"goose_wire_value::OrderedMap<goose_wire_model::Text,app::Views>","origin":"goose_wire_value::OrderedMap","kind":"struct","arguments":[9,3],"fields":[{"index":0,"name":"entries","type":6}]},
        {"spelling":"app::Mode","kind":"enum","variants":[{"name":"Ready","payload":"unit","fields":[]},{"name":"Other","payload":"unit","fields":[]}]},
        {"spelling":"goose_wire_model::Text","origin":"goose_wire_model::Text","kind":"struct","placement":"variable","fields":[{"index":0,"name":"bytes","type":10}]},
        {"spelling":"u8[]","kind":"array","array_kind":"sized","element":0},
        {"spelling":"app::Views&","kind":"reference","pointee":3},
        {"spelling":"goose_wire_model::Text&","kind":"reference","pointee":9},
        {"spelling":"goose_wire_model::Option<app::Views>","origin":"goose_wire_model::Option","kind":"enum","arguments":[3],"variants":[{"name":"None","payload":"unit","fields":[]},{"name":"Some","payload":"struct","fields":[{"index":0,"name":"value","type":3}]}]},
        {"spelling":"goose_wire_model::Option<u8>","origin":"goose_wire_model::Option","kind":"enum","arguments":[0],"variants":[{"name":"None","payload":"unit","fields":[]},{"name":"Some","payload":"struct","fields":[{"index":0,"name":"value","type":0}]}]},
        {"spelling":"goose_wire_model::Option<goose_wire_model::Option<u8>>","origin":"goose_wire_model::Option","kind":"enum","arguments":[14],"variants":[{"name":"None","payload":"unit","fields":[]},{"name":"Some","payload":"struct","fields":[{"index":0,"name":"value","type":14}]}]},
        {"spelling":"f64","kind":"float","storage":"f64","placement":"fixed"},
        {"spelling":"goose_wire_value::Entry<f64,u8>","origin":"goose_wire_value::Entry","kind":"struct","arguments":[16,0],"fields":[{"index":0,"name":"key","type":16},{"index":1,"name":"value","type":0}]},
        {"spelling":"goose_wire_value::Entry<f64,u8>[]","kind":"array","array_kind":"sized","element":17},
        {"spelling":"goose_wire_value::OrderedMap<f64,u8>","origin":"goose_wire_value::OrderedMap","kind":"struct","arguments":[16,0],"fields":[{"index":0,"name":"entries","type":18}],"source":{"file":"borrowed.goose","line":5,"column":2}},
        {"spelling":"app::Link","kind":"struct","fields":[{"index":0,"name":"next","type":21}]},
        {"spelling":"app::Link?","kind":"reference","optional":true,"pointee":20}
      ],
      "callables":[
        {"name":"app::display","arguments":[11],"results":[9],"effects":{"declaration":"goose-static-effects","return_from":[],"thread":false}},
        {"name":"app::parse","arguments":[12],"results":[13],"effects":{"declaration":"goose-static-effects","return_from":[],"thread":false}}
      ]
    }
    """);
    let types = goose_wire_derive_input::member(meta, 0, "types"); var at = types + 1;
    while at < meta.tokens[types].next {
        graph.nodes.push(goose_wire_derive_graph::Node { record: at, reachable: true });
        at = meta.tokens[at].next;
    }
    for node, id in graph.nodes {
        let start = graph.edges.len as u32;
        let kind = goose_wire_derive_input::string(meta, node.record, "kind");
        if kind == "struct" { assert(goose_wire_derive_graph::field_edges(graph, meta, node.record)); }
        else if kind == "enum" {
            let variants = goose_wire_derive_input::member(meta, node.record, "variants"); var variant = variants + 1;
            while variant < meta.tokens[variants].next {
                assert(goose_wire_derive_graph::field_edges(graph, meta, variant));
                variant = meta.tokens[variant].next;
            }
        } else if kind == "array" || kind == "slice" || kind == "reference" {
            assert(goose_wire_derive_graph::edge(graph, meta, goose_wire_derive_input::member(meta, node.record, if kind == "reference" { "pointee" } else { "element" })));
        }
        graph.nodes[id].edge_start = start;
        graph.nodes[id].edge_count = graph.edges.len as u32 - start;
    }
    assert(goose_wire_derive_graph::analyze(graph, meta));
    assert((graph.nodes[1].ownership & goose_wire_descriptor::INPUT_BORROW) != 0);
    assert((graph.nodes[2].ownership & goose_wire_descriptor::TEXT_BORROW) != 0);
    var runtime = goose_wire_descriptor::DescriptorGraph {}; var ids: u32[>..] = [];
    for node, id in graph.nodes {
        ids.push(id as u32);
        let kind = goose_wire_derive_input::string(meta, node.record, "kind");
        runtime.types.push(goose_wire_descriptor::TypeDescriptor {
            id: id as u32,
            kind: if kind == "reference" { goose_wire_model::NEWTYPE } else if kind == "slice" { goose_wire_model::SEQUENCE } else { goose_wire_derive_composition::native_kind(graph, meta, id as u32) },
            ownership: node.ownership
        });
    }
    var side = goose_wire_tape::DocumentOwner {};
    var cache = goose_wire_derive_composition::NativeFacts {};
    for expression, index in [
        "{\"kind\":\"sequence\",\"item\":{\"kind\":\"identity\"}}",
        "{\"kind\":\"map\",\"key\":{\"kind\":\"identity\"},\"value\":{\"kind\":\"identity\"}}",
        "{\"kind\":\"tuple\",\"items\":[{\"kind\":\"identity\"},{\"kind\":\"identity\"}]}"
    ] {
        tree(side, expression);
        let id: u32 = if index == 0 { 4 } else if index == 1 { 7 } else { 3 };
        let left: u32 = if index == 1 { 9 } else { 1 };
        let right: u32 = if index == 1 { 3 } else { 2 };
        let expected = goose_wire_descriptor::OWNED | graph.nodes[left].ownership | (if index == 0 { 0 as u8 } else { graph.nodes[right].ownership });
        assert(goose_wire_derive_composition::validate_node(graph, meta, side, graph.nodes[id].record, 0, id));
        for encode in [true, false] {
            for context_index in goose_wire_descriptor::MAPPING_CONTEXT_COUNT {
                let context = goose_wire_descriptor::mapping_context(context_index);
                assert(goose_wire_derive_composition::native_summaries(graph, meta, side, encode, cache, context));
                let facts = goose_wire_derive_composition::node_summary(graph, meta, side, 0, id, encode, cache, context);
                assert(facts.ownership == expected);
                let wire = goose_wire_derive_composition::descriptor_node(runtime, graph, meta, side, 100 + index as u32, 0, id, encode, ids, cache, context);
                assert(runtime.types[wire].ownership == expected);
                let item = runtime.types[wire];
                assert(runtime.types[runtime.edges[item.edge_start]].ownership == graph.nodes[left].ownership);
                if index != 0 { assert(runtime.types[runtime.edges[item.edge_start + 1]].ownership == graph.nodes[right].ownership); }
            }
        }
    }
    tree(side, """{"node":{"kind":"text_or_binary","text":{"kind":"display_text","display":"app::display","parse":"app::parse"},"binary":{"kind":"identity"}},"effects":{"app::display":"replayable","app::parse":"replayable"}}""");
    let fork = goose_wire_derive_input::member(side, 0, "node");
    assert(goose_wire_derive_composition::validate_node(graph, meta, side, graph.nodes[3].record, fork, 3));
    for encode in [true, false] {
        for context_index in goose_wire_descriptor::MAPPING_CONTEXT_COUNT {
            let context = goose_wire_descriptor::mapping_context(context_index);
            assert(goose_wire_derive_composition::native_summaries(graph, meta, side, encode, cache, context));
            let human = goose_wire_descriptor::is_human_readable(context);
            let expected = if encode && human { goose_wire_descriptor::OWNED } else { graph.nodes[3].ownership };
            let facts = goose_wire_derive_composition::node_summary(graph, meta, side, fork, 3, encode, cache, context);
            let wire = goose_wire_derive_composition::descriptor_node(runtime, graph, meta, side, 103, fork, 3, encode, ids, cache, context);
            assert(facts.ownership == expected && runtime.types[wire].ownership == expected);
            assert(runtime.types[wire].kind == (if human { goose_wire_model::TEXT } else { goose_wire_model::STRUCT }));
            assert(facts.replayable);
        }
    }
    tree(side, "{\"kind\":\"optional\",\"item\":{\"kind\":\"identity\"}}");
    assert(goose_wire_derive_composition::validate_node(graph, meta, side, graph.nodes[15].record, 0, 15));
    for encode in [true, false] {
        for context_index in goose_wire_descriptor::MAPPING_CONTEXT_COUNT {
            let context = goose_wire_descriptor::mapping_context(context_index);
            assert(goose_wire_derive_composition::native_summaries(graph, meta, side, encode, cache, context));
            let expected = if context.format == goose_wire_model::Format.Postcard || context.format == goose_wire_model::Format.Model {
                goose_wire_model::Injectivity.Proven
            } else { goose_wire_model::Injectivity.Noninjective };
            let facts = goose_wire_derive_composition::node_summary(graph, meta, side, 0, 15, encode, cache, context);
            let wire = goose_wire_derive_composition::descriptor_node(runtime, graph, meta, side, 106, 0, 15, encode, ids, cache, context);
            assert(facts.injectivity == expected && runtime.types[wire].injectivity == expected);
            assert(goose_wire_derive_composition::native_summary(cache, 15).injectivity == expected);
            assert(graph.nodes[20].cyclic && goose_wire_derive_composition::native_summary(cache, 20).injectivity == goose_wire_model::Injectivity.Proven);
            let scalar = goose_wire_derive_composition::native_summary(cache, 16);
            let canonical_float = context.format == goose_wire_model::Format.JSON && context.profile == goose_wire_descriptor::JSON_JCS ||
                context.format == goose_wire_model::Format.CBOR && context.profile == goose_wire_descriptor::CBOR_DETERMINISTIC;
            assert(scalar.injectivity == (if canonical_float { goose_wire_model::Injectivity.Noninjective } else { goose_wire_model::Injectivity.Proven }));
        }
    }
    tree(side, """{"node":{"kind":"optional","item":{"kind":"display_text","display":"app::display","parse":"app::parse"}},"effects":{"app::display":"replayable","app::parse":"replayable"}}""");
    let custom_optional = goose_wire_derive_input::member(side, 0, "node");
    assert(goose_wire_derive_composition::validate_node(graph, meta, side, graph.nodes[13].record, custom_optional, 13));
    for encode in [true, false] {
        for context_index in goose_wire_descriptor::MAPPING_CONTEXT_COUNT {
            let context = goose_wire_descriptor::mapping_context(context_index);
            assert(goose_wire_derive_composition::native_summaries(graph, meta, side, encode, cache, context));
            let facts = goose_wire_derive_composition::node_summary(graph, meta, side, custom_optional, 13, encode, cache, context);
            let wire = goose_wire_derive_composition::descriptor_node(runtime, graph, meta, side, 107, custom_optional, 13, encode, ids, cache, context);
            assert(facts.injectivity == goose_wire_model::Injectivity.Unknown && runtime.types[wire].injectivity == facts.injectivity);
        }
    }
    tree(side, "{\"kind\":\"map\",\"key\":{\"kind\":\"identity\"},\"value\":{\"kind\":\"identity\"}}");
    assert(!goose_wire_derive_composition::validate_node(graph, meta, side, graph.nodes[19].record, 0, 19));
    assert(contains(graph.error, "borrowed.goose:5:2") && contains(graph.error, "lawful"));
}
fn main() {
    ownership_proofs();
    let context = goose_wire_descriptor::MappingContext { format: goose_wire_model::Format.JSON, profile: goose_wire_descriptor::JSON_NORMAL };
    var meta = goose_wire_tape::DocumentOwner {}; var graph = goose_wire_derive_graph::Graph {}; load(meta, graph);
    var side = goose_wire_tape::DocumentOwner {};
    tree(side, "{\"kind\":\"sequence\",\"item\":{\"kind\":\"text_integer\",\"radix\":10,\"plus\":false,\"leading_zeros\":\"canonical\",\"uppercase\":false}}");
    assert(goose_wire_derive_composition::validate_node(graph, meta, side, graph.nodes[0].record, 0, 0));
    var decode_cache = goose_wire_derive_composition::NativeFacts {}; var encode_cache = goose_wire_derive_composition::NativeFacts {};
    assert(goose_wire_derive_composition::native_summaries(graph, meta, side, false, decode_cache, context));
    assert(goose_wire_derive_composition::native_summaries(graph, meta, side, true, encode_cache, context));
    let summary = goose_wire_derive_composition::node_summary(graph, meta, side, 0, 0, false, decode_cache, context);
    assert(summary.kind == goose_wire_model::SEQUENCE && summary.fidelity == 1 && summary.runtime_checks != 0 && summary.replayable);
    var runtime = goose_wire_descriptor::DescriptorGraph {};
    for i in graph.nodes.len { runtime.types.push(goose_wire_descriptor::TypeDescriptor { i as u32, goose_wire_model::U64 }); }
    let ids: u32[7] = [0, 1, 2, 3, 4, 5, 6];
    let wire = goose_wire_derive_composition::descriptor_node(runtime, graph, meta, side, 99, 0, 0, false, ids, decode_cache, context);
    assert(runtime.types[wire].kind == goose_wire_model::SEQUENCE && runtime.types[wire].edge_count == 1);
    assert(runtime.types[runtime.edges[runtime.types[wire].edge_start]].kind == goose_wire_model::TEXT);
    var emitted: u8[>..] = [];
    goose_wire_derive_composition::emit_node(emitted, graph, meta, side, 99, 0, 0, true, true);
    assert(contains(emitted, "goose_wire_adapters::unsigned_text") && contains(emitted, "goose_wire_integer::to_u64"));
    assert(!contains(emitted, "DocumentOwner {}") && !contains(emitted, "default<"));
    assert(contains(emitted, "model_path(ws, goose_wire_error::SegmentKind.Index, index as u64"));
    assert(contains(emitted, "defer model_path_pop(ws, path_mark)"));
    assert(contains(emitted, "borrowing: goose_wire_borrowed::Context"));
    assert(contains(emitted, "(cursor, ws, position, borrowing, Failure)"));
    assert(contains(emitted, "(cursor, ws, borrowing, failed)"));
    tree(side, "{\"kind\":\"optional\",\"item\":{\"kind\":\"base64\",\"alphabet\":\"url_safe\",\"padding\":\"unpadded\",\"item\":{\"kind\":\"bytes\"}}}");
    assert(goose_wire_derive_composition::validate_node(graph, meta, side, graph.nodes[0].record, 0, 5));
    tree(side, "{\"kind\":\"integer_enum\",\"discriminants\":{\"Ready\":7,\"Other\":-1},\"fallback\":\"Other\"}");
    assert(goose_wire_derive_composition::validate_node(graph, meta, side, graph.nodes[0].record, 0, 6));
    let enum_encode = goose_wire_derive_composition::node_summary(graph, meta, side, 0, 6, true, encode_cache, context);
    let enum_decode = goose_wire_derive_composition::node_summary(graph, meta, side, 0, 6, false, decode_cache, context);
    assert(enum_encode.injectivity == goose_wire_model::Injectivity.Proven);
    assert(enum_decode.injectivity == goose_wire_model::Injectivity.Noninjective);
    let enum_output = goose_wire_derive_composition::descriptor_node(runtime, graph, meta, side, 104, 0, 6, true, ids, encode_cache, context);
    let enum_input = goose_wire_derive_composition::descriptor_node(runtime, graph, meta, side, 104, 0, 6, false, ids, decode_cache, context);
    assert(runtime.types[enum_output].injectivity == enum_encode.injectivity);
    assert(runtime.types[enum_input].injectivity == enum_decode.injectivity);
    tree(side, "{\"kind\":\"integer_enum\",\"discriminants\":{\"Ready\":7,\"Other\":-1}}");
    let strict_enum = goose_wire_derive_composition::node_summary(graph, meta, side, 0, 6, false, decode_cache, context);
    assert(strict_enum.injectivity == goose_wire_model::Injectivity.Proven);
    let strict_input = goose_wire_derive_composition::descriptor_node(runtime, graph, meta, side, 105, 0, 6, false, ids, decode_cache, context);
    assert(runtime.types[strict_input].injectivity == goose_wire_model::Injectivity.Proven);
    tree(side, "{\"minimum\":-9223372036854775808,\"maximum\":9223372036854775807,\"too_low\":-9223372036854775809,\"too_high\":9223372036854775808}");
    let minimum, minimum_ok = goose_wire_derive_composition::discriminant(side, 0, "minimum");
    let maximum, maximum_ok = goose_wire_derive_composition::discriminant(side, 0, "maximum");
    assert(minimum_ok && minimum == -0x7FFFFFFFFFFFFFFF - 1 && maximum_ok && maximum == 0x7FFFFFFFFFFFFFFF);
    let low, low_ok = goose_wire_derive_composition::discriminant(side, 0, "too_low");
    let high, high_ok = goose_wire_derive_composition::discriminant(side, 0, "too_high");
    assert(!low_ok && !high_ok);
    var literal: u8[>..] = []; goose_wire_derive_composition::signed_literal(literal, minimum);
    assert(literal == "(-9223372036854775807 - 1)");
    var pending: u32[>..] = [];
    var seen: bool[>..] = []; seen.resize(graph.nodes.len, false);
    var field = goose_wire_derive_policy::Field {
        record: graph.nodes[0].record, policy: 0, type_id: 0, index: 0,
        output_start: 0, output_size: 0, input_start: 0, input_size: 0
    };
    tree(side, "{\"as\":{\"kind\":\"sequence\",\"item\":{\"kind\":\"identity\"}}}");
    assert(goose_wire_derive_composition::replay_dependencies(graph, meta, side, field, pending, seen));
    assert(pending == [1 as u32] && seen[1] && !seen[0]);
    assert(!graph.nodes[1].encode_needed && !graph.nodes[1].decode_needed);
    assert(goose_wire_derive_composition::replay_dependencies(graph, meta, side, field, pending, seen));
    assert(pending == [1 as u32]);
    pending.clear(); seen[1] = false;
    tree(side, "{\"as\":{\"kind\":\"sequence\",\"item\":{\"kind\":\"text_integer\",\"radix\":10,\"plus\":false,\"leading_zeros\":\"canonical\",\"uppercase\":false}}}");
    assert(goose_wire_derive_composition::replay_dependencies(graph, meta, side, field, pending, seen));
    assert(pending.len == 0 && !seen[0] && !seen[1]);
    field.type_id = 1;
    tree(side, "{\"as\":{\"kind\":\"text_or_binary\",\"text\":{\"kind\":\"text_integer\",\"radix\":10,\"plus\":false,\"leading_zeros\":\"canonical\",\"uppercase\":false},\"binary\":{\"kind\":\"identity\"}}}");
    assert(goose_wire_derive_composition::replay_dependencies(graph, meta, side, field, pending, seen));
    assert(pending == [1 as u32] && seen[1]);
    for invalid in [
        "{\"kind\":\"optional\",\"item\":{\"kind\":\"identity\"}}",
        "{\"kind\":\"base64\",\"alphabet\":\"standard\",\"padding\":\"padded\",\"item\":{\"kind\":\"identity\"}}",
        "{\"kind\":\"sequence\",\"item\":{\"kind\":\"bytes\"}}",
        "{\"kind\":\"text_integer\",\"radix\":1,\"plus\":false,\"leading_zeros\":\"canonical\",\"uppercase\":false}",
        "{\"kind\":\"identity\",\"callable\":\"injected();code()\"}",
        "{\"kind\":\"unknown\"}"
    ] {
        var rejected = goose_wire_tape::DocumentOwner {}; tree(rejected, invalid); graph.error.clear();
        assert(!goose_wire_derive_composition::validate_node(graph, meta, rejected, graph.nodes[0].record, 0, 0));
        assert(contains(graph.error, "model.goose:12:3") && contains(graph.error, "adapter composition"));
    }
    for invalid in [
        "{\"kind\":\"integer_enum\",\"discriminants\":{\"Ready\":7,\"Other\":7}}",
        "{\"kind\":\"integer_enum\",\"discriminants\":{\"Ready\":7,\"Other\":8},\"fallback\":\"Missing\"}"
    ] {
        var rejected = goose_wire_tape::DocumentOwner {}; tree(rejected, invalid); graph.error.clear();
        assert(!goose_wire_derive_composition::validate_node(graph, meta, rejected, graph.nodes[0].record, 0, 6));
    }
    print("typed composition generator tests passed");
}
