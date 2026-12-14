import std;
import goose_wire from "../goose_wire";
import goose_wire.json_format;
import goose_wire.tape;
import goose_wire.workspace;
import .input;
import .graph;
import .policy;
import .emit;
import .diagnostics;
import .source_map;
import .validation;
import .resume;

fn setup(meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&) {
    let metadata = """{"root":{"kind":"struct","spelling":"app::Root","placement":"root","source":{"file":"models.goose","line":2,"column":1},"fields":[{"name":"hooked","type":1,"source":{"file":"models.goose","line":3,"column":5}}]},"scalar":{"kind":"integer","spelling":"u16"}}""";
    let policy = "{\n\"formats\":[\"model\",\"json\",\"cbor\",\"msgpack\",\"postcard\"],\n\"policy\":{\"fields\":{\"hooked\":{\"serialize_with\":\"app::bad_hook\"}}}\n}";
    var meta_ws = goose_wire_workspace::DecodeWorkspace {}; var side_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(metadata, meta, meta_ws));
    assert(goose_wire_json::parse_document(policy, side, side_ws));
    goose_wire_derive_diagnostics::context(graph, policy, "goose_wire.json");
    let record = goose_wire_derive_input::member(meta, 0, "root");
    let root_policy = goose_wire_derive_input::member(side, 0, "policy");
    graph.nodes.push(goose_wire_derive_graph::Node { record: record, policy: root_policy });
    graph.nodes.push(goose_wire_derive_graph::Node { record: goose_wire_derive_input::member(meta, 0, "scalar") });
    graph.roots.push(0);
    let field = goose_wire_derive_input::member(meta, record, "fields") + 1;
    let field_policy = goose_wire_derive_input::member(side, goose_wire_derive_input::member(side, root_policy, "fields"), "hooked");
    plan.fields.push(goose_wire_derive_policy::Field { record: field, policy: field_policy, type_id: 1, index: 0, output_start: 0, output_size: 0, input_start: 0, input_size: 0, site: goose_wire_derive_diagnostics::Site { type_record: record, record: field, policy_token: field_policy } });
    plan.shapes.push(goose_wire_derive_policy::Shape { record: record, policy: root_policy, type_id: 0, field_count: 1 });
}
fn test_witness() {
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    setup(meta, side, graph, plan);
    var witness: u8[>..] = [];
    goose_wire_derive_validation::witness(witness, graph, meta, side, "_goose_wire_validate_fixture", "/runtime");
    assert(::find(witness, "import ._goose_wire_validate_fixture.codecs;") >= 0);
    assert(::find(witness, "import models from ") < 0);
    assert(::find(witness, "import goose_wire from \"/runtime\";") >= 0);
    assert(::find(witness, "let values: app::Root&[0] = [];") >= 0);
    assert(::find(witness, "default<app::Root>") < 0 && ::find(witness, "app::Root {") < 0);
    for encoder in ["goose_wire_tape::DocumentOwner", "goose_wire_direct_json::Encoder", "goose_wire_direct_binary::Encoder<goose_wire_direct_binary::CBOR>", "goose_wire_direct_binary::Encoder<goose_wire_direct_binary::MessagePack>", "goose_wire_direct_binary::Encoder<goose_wire_direct_binary::Postcard>"] {
        var expected: u8[>..] = []; format(expected, "var encoder = ", encoder, " {};");
        assert(::find(witness, expected) >= 0);
    }
    assert(::find(witness, "let encoders: ") < 0 && ::find(witness, "let states: ") < 0);
    assert(::find(witness, " { value: value };") >= 0);
    assert(::find(witness, ", encoder: encoder") < 0);
    assert(::find(witness, " { parser: parser };") >= 0);
    assert(::find(witness, ", document: decode_document") < 0);
    assert(::find(witness, ", codec_workspace: codec_ws") < 0);
    assert(::find(witness, ", retained: retained") < 0);
    assert(::find(witness, "for value in values {\n    var ws = goose_wire_workspace::DecodeWorkspace {};") >= 0);
    var name: u8[>..] = []; goose_wire_derive_emit::public_name(name, graph, meta, 0);
    for operation in ["encode_", "encode_resume_", "cancel_encode_", "decode_", "decode_borrowed_", "decode_retained_", "schema_", "descriptor_"] {
        var expected: u8[>..] = []; format(expected, "goose_wire_generated::", operation, name, "(");
        assert(::find(witness, expected) >= 0);
    }
    var resume_call: u8[>..] = []; format(resume_call, "goose_wire_generated::encode_resume_", name, "(state, encoder, ws, sink, limits, goose_wire_derive_validation_witness::validation_poll);");
    assert(::find(witness, resume_call) >= 0);
    var cancel_call: u8[>..] = []; format(cancel_call, "goose_wire_generated::cancel_encode_", name, "(state, encoder, ws);");
    assert(::find(witness, cancel_call) >= 0);
    for format_name in ["json", "cbor", "msgpack", "postcard"] {
        for operation in ["begin", "feed", "cancel"] {
            var expected: u8[>..] = []; format(expected, "goose_wire_generated::", operation, "_decode_", format_name, "_", name, "(state, ");
            if operation == "feed" { expected.append("\"\", true, "); }
            expected.append("decode_document, codec_ws, ws");
            if format_name == "postcard" { expected.append(", descriptors"); }
            expected.append(");");
            assert(::find(witness, expected) >= 0);
        }
    }
    assert(::find(witness, "goose_wire_generated::describe(") >= 0);
    for context in ["Model, profile: 0", "JSON, profile: 1", "JSON, profile: 2", "CBOR, profile: 1", "CBOR, profile: 2", "MessagePack, profile: 1", "MessagePack, profile: 2", "Postcard, profile: 0"] {
        var expected: u8[>..] = []; format(expected, "goose_wire_descriptor::MappingContext { format: goose_wire_model::Format.", context);
        assert(::find(witness, expected) >= 0);
    }
    assert(::find(witness, "Format.Postcard, profile: goose_wire_generated::descriptor_") < 0);
    assert(::find(witness, "Direction.Serialization, ws);") < 0);
    assert(::find(witness, "Direction.Deserialization, ws, false);") < 0);
}
fn test_borrowed_decoder_witness() {
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    setup(meta, side, graph, plan);
    graph.nodes[0].decode_borrows = true;
    var witness: u8[>..] = [];
    goose_wire_derive_validation::decoder(witness, graph, meta, side, 0);
    assert(::find(witness, " { parser: parser };") >= 0);
    assert(::find(witness, ", retained: retained") < 0);
    var name: u8[>..] = []; goose_wire_derive_emit::public_name(name, graph, meta, 0);
    for format_name in ["json", "cbor", "msgpack", "postcard"] {
        for operation in ["begin", "feed", "cancel"] {
            var expected: u8[>..] = []; format(expected, "goose_wire_generated::", operation, "_decode_", format_name, "_", name, "(state, ");
            if operation == "feed" { expected.append("\"\", true, "); }
            expected.append("decode_document, codec_ws, retained, ws");
            if format_name == "postcard" { expected.append(", descriptors"); }
            expected.append(");");
            assert(::find(witness, expected) >= 0);
        }
    }
}
fn test_diagnostics() {
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    setup(meta, side, graph, plan);
    var source: u8[>..] = [];
    goose_wire_derive_source_map::marker(source, plan.fields[0].record);
    source.append("bad_hook(encoder, ws, value.hooked);\n");
    let diagnostics = """[{"severity":"error","message":"no matching function overload","file":"/fixture/stage/codecs.goose","line":2,"col":5,"text":"/fixture/stage/codecs.goose:2: no matching function overload","related":[{"message":"instantiated here","file":"/fixture/stage/codecs.goose","line":2,"col":1}]}]""";
    var output: u8[>..] = [];
    goose_wire_derive_validation::translate(output, graph, plan, meta, side, source, "/fixture/stage/codecs.goose", diagnostics);
    assert(::find(output, "/fixture/stage/codecs.goose:2: no matching function overload") >= 0);
    assert(::find(output, "generated /fixture/stage/codecs.goose:2:5 maps to app::Root::hooked; native models.goose:3:5; policy goose_wire.json:3:") >= 0);
    assert(::find(output, "generated /fixture/stage/codecs.goose:2:1 maps to app::Root::hooked") >= 0);
    var malformed: u8[>..] = [];
    goose_wire_derive_validation::translate(malformed, graph, plan, meta, side, source, "/fixture/stage/codecs.goose", "not compiler JSON");
    assert(::find(malformed, "compiler did not return a diagnostics JSON array:\nnot compiler JSON") >= 0);
    var external: u8[>..] = [];
    goose_wire_derive_validation::translate(external, graph, plan, meta, side, source, "/fixture/stage/codecs.goose", "[{\"text\":\"models.goose:3: model error\",\"file\":\"models.goose\",\"line\":3}]");
    assert(external == "\nmodels.goose:3: model error");
}
fn test_serializer_source() {
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    setup(meta, side, graph, plan);
    for resumable in [false, true] {
        var source: u8[>..] = [];
        if resumable { goose_wire_derive_resume::field_value(source, graph, meta, side, plan.fields[0]); }
        else { goose_wire_derive_emit::field_write(source, graph, meta, side, plan.fields[0], "value"); }
        let hook = ::find(source, "app::bad_hook(doc, ws, value.hooked)");
        assert(hook >= 0);
        var line: i64 = 1;
        for byte in source[..hook] { if byte == '\n' { line++; } }
        var diagnostics: u8[>..] = [];
        format(diagnostics, "[{\"severity\":\"error\",\"file\":\"/fixture/stage/codecs.goose\",\"line\":", line, ",\"col\":1,\"text\":\"bad serializer\"}]");
        var output: u8[>..] = [];
        goose_wire_derive_validation::translate(output, graph, plan, meta, side, source, "/fixture/stage/codecs.goose", diagnostics);
        assert(::find(output, "maps to app::Root::hooked; native models.goose:3:5; policy goose_wire.json:3:") >= 0);
    }
}
fn main() {
    test_witness();
    test_borrowed_decoder_witness();
    test_diagnostics();
    test_serializer_source();
    print("native compiler witness and mapped diagnostic cases complete");
}
