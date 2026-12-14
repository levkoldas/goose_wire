import std;
import goose_wire from "../goose_wire";
import goose_wire.json_format;
import goose_wire.model;
import goose_wire.tape;
import goose_wire.workspace;
import goose_wire.schema;
import .input;
import .graph;
import .policy;
import .enums;
import .emit;

fn has(text: const u8[:], needle: const u8[:]) -> bool {
    if needle.len > text.len { return false; }
    for at in 0..text.len - needle.len + 1 { if text[at..at + needle.len] == needle { return true; } }
    return false;
}
fn setup(meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&,
         graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
         policy: const u8[:], declared: bool = false, units: bool = false) {
    var source: u8[>..] = [];
    source.append("{\"enum\":{\"kind\":\"enum\",\"spelling\":\"app::Event..\",\"origin\":\"Event\",\"storage\":\"variable\",\"variants\":[{\"index\":0,\"name\":\"Idle\",\"payload\":\"unit\",\"fields\":[]},{\"index\":1,\"name\":\"Data\",\"payload\":");
    if units { source.append("\"unit\",\"fields\":[]"); }
    else {
        source.append("\"struct\",\"fields\":[{\"index\":0,\"name\":\"x\",\"type\":1,\"default\":");
        source.append(if declared { "{\"helper_name\":\"app::default_x\",\"helper_source\":\"fn app::default_x() -> u8 { 7 }\"}" } else { "null" });
        source.append("}]");
    }
    source.append("}]},\"scalar\":{\"kind\":\"integer\",\"spelling\":\"u8\",\"storage\":\"u8\",\"bits\":8,\"signed\":false},\"callables\":[]}");
    var meta_ws = goose_wire_workspace::DecodeWorkspace {};
    var side_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(source, meta, meta_ws));
    assert(goose_wire_json::parse_document(policy, side, side_ws));
    let record = goose_wire_derive_input::member(meta, 0, "enum");
    let selected = goose_wire_derive_input::member(side, 0, "policy");
    graph.nodes.push(goose_wire_derive_graph::Node { record: record, policy: selected, reachable: true, encode_needed: true, decode_needed: true });
    graph.nodes.push(goose_wire_derive_graph::Node { record: goose_wire_derive_input::member(meta, 0, "scalar"), reachable: true });
    let variants = goose_wire_derive_input::member(meta, record, "variants");
    let policies = goose_wire_derive_input::member(side, selected, "variants");
    var at = variants + 1;
    var index: i64 = 0;
    while at < meta.tokens[variants].next {
        let item = goose_wire_derive_input::member(side, policies, goose_wire_derive_input::string(meta, at, "name"));
        assert(goose_wire_derive_policy::shape(graph, plan, meta, side, 0, at, item, index));
        at = meta.tokens[at].next;
        index++;
    }
}
fn test_internal() {
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    setup(meta, side, graph, plan, "{\"policy\":{\"tag\":\"kind\",\"deny_unknown_fields\":true,\"variants\":{\"Data\":{\"rename\":\"record\",\"alias\":[\"old\"]}}}}");
    assert(goose_wire_derive_enums::validate(graph, plan, meta, side));
    let mapping = goose_wire_derive_enums::mapping(side, graph.nodes[0].policy, 42);
    assert(mapping.type_id == 42 && mapping.shape == goose_wire_schema::EnumShape.Internal);
    assert(mapping.tag == "kind" && mapping.content.len == 0);
    var writer: u8[>..] = []; var reader: u8[>..] = []; var helpers: u8[>..] = [];
    assert(goose_wire_derive_enums::writer(writer, graph, plan, meta, side, 0));
    assert(goose_wire_derive_enums::reader(reader, graph, plan, meta, side, 0));
    assert(goose_wire_derive_enums::helpers(helpers, graph, plan, meta, side));
}
fn test_adjacent() {
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    setup(meta, side, graph, plan, "{\"policy\":{\"tag\":\"t\",\"content\":\"c\"}}");
    assert(goose_wire_derive_enums::validate(graph, plan, meta, side));
    let mapping = goose_wire_derive_enums::mapping(side, graph.nodes[0].policy, 9);
    assert(mapping.shape == goose_wire_schema::EnumShape.Adjacent);
    assert(mapping.tag == "t" && mapping.content == "c");
    var writer: u8[>..] = []; var reader: u8[>..] = []; var helpers: u8[>..] = [];
    assert(goose_wire_derive_enums::writer(writer, graph, plan, meta, side, 0));
    assert(goose_wire_derive_enums::reader(reader, graph, plan, meta, side, 0));
    assert(goose_wire_derive_enums::helpers(helpers, graph, plan, meta, side));
}
fn test_untagged() {
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    setup(meta, side, graph, plan, "{\"policy\":{\"untagged\":true}}");
    assert(goose_wire_derive_enums::validate(graph, plan, meta, side));
    let mapping = goose_wire_derive_enums::mapping(side, graph.nodes[0].policy, 7);
    assert(mapping.shape == goose_wire_schema::EnumShape.Untagged);
    assert(mapping.tag.len == 0 && mapping.content.len == 0);
    var writer: u8[>..] = []; var reader: u8[>..] = []; var helpers: u8[>..] = [];
    assert(goose_wire_derive_enums::writer(writer, graph, plan, meta, side, 0));
    assert(goose_wire_derive_enums::reader(reader, graph, plan, meta, side, 0));
    assert(goose_wire_derive_enums::helpers(helpers, graph, plan, meta, side));
}
fn test_composed_replay_contexts() {
    for adapter in [
        "{\"kind\":\"text_integer\",\"radix\":10,\"plus\":false,\"leading_zeros\":\"canonical\",\"uppercase\":false}",
        "{\"kind\":\"text_or_binary\",\"text\":{\"kind\":\"text_integer\",\"radix\":10,\"plus\":false,\"leading_zeros\":\"canonical\",\"uppercase\":false},\"binary\":{\"kind\":\"identity\"}}"
    ] {
        for trailing in [false, true] {
            var policy: u8[>..] = [];
            policy.append(if trailing { "{\"policy\":{\"variants\":{\"Data\":{\"untagged\":true,\"fields\":{\"x\":{\"as\":" }
                else { "{\"policy\":{\"untagged\":true,\"variants\":{\"Data\":{\"fields\":{\"x\":{\"as\":" });
            policy.append(adapter);
            policy.append("}}}}}}");
            var meta = goose_wire_tape::DocumentOwner {};
            var side = goose_wire_tape::DocumentOwner {};
            var graph = goose_wire_derive_graph::Graph {};
            var plan = goose_wire_derive_policy::Plan {};
            setup(meta, side, graph, plan, policy);
            assert(goose_wire_derive_enums::validate(graph, plan, meta, side));
        }
    }
}
fn invalid(policy: const u8[:], message: const u8[:], declared: bool = false) {
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    setup(meta, side, graph, plan, policy, declared);
    assert(!goose_wire_derive_enums::validate(graph, plan, meta, side));
    assert(has(graph.error, message));
}
fn test_validation() {
    invalid("{\"policy\":{\"tag\":\"x\"}}", "serialized field");
    invalid("{\"policy\":{\"tag\":\"kind\",\"variants\":{\"Data\":{\"fields\":{\"x\":{\"alias\":[\"kind\"]}}}}}}", "accepted field");
    invalid("{\"policy\":{\"tag\":\"same\",\"content\":\"same\"}}", "distinct");
    invalid("{\"policy\":{\"content\":\"c\"}}", "requires a tag");
    invalid("{\"policy\":{\"tag\":\"t\",\"untagged\":true}}", "conflicts");
    invalid("{\"policy\":{\"tag\":false}}", "must be strings");
    invalid("{\"policy\":{\"untagged\":true}}", "explicit replayable", true);
    invalid("{\"policy\":{\"untagged\":true},\"effects\":{\"app::default_x\":\"contextual\"}}", "contextual", true);
    invalid("{\"policy\":{\"untagged\":true},\"effects\":{\"app::default_x\":\"transactional\"}}", "transaction callbacks", true);
    invalid("{\"policy\":{\"untagged\":true},\"effects\":{\"app::missing\":\"replayable\"}}", "absent from compiler");
    invalid("{\"policy\":{\"untagged\":true},\"effects\":{\"app::default_x\":\"pure\"}}", "effect must be", true);
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    setup(meta, side, graph, plan, "{\"policy\":{\"untagged\":true},\"effects\":{\"app::default_x\":\"replayable\"}}", true);
    assert(goose_wire_derive_enums::validate(graph, plan, meta, side));
    var empty_meta = goose_wire_tape::DocumentOwner {}; var empty_side = goose_wire_tape::DocumentOwner {};
    var empty_graph = goose_wire_derive_graph::Graph {}; var empty_plan = goose_wire_derive_policy::Plan {};
    setup(empty_meta, empty_side, empty_graph, empty_plan, "{\"policy\":{\"tag\":\"\",\"content\":\"payload\"}}");
    assert(goose_wire_derive_enums::validate(empty_graph, empty_plan, empty_meta, empty_side));
}
// Exercise the emitted ownership boundary with both a raw borrowed native enum
// and a variable native enum whose provisional candidate owns its array.
enum BorrowedFixture { Data { bytes: const u8[:] } }
enum BorrowedCandidate { Value { value: BorrowedFixture }, Mismatch }
enum OwnedFixture { Data { bytes: u8[] } }
enum OwnedCandidate { Value { value: OwnedFixture.. }, Mismatch }
fn borrowed_candidate(bytes: const u8[:], reject: bool) -> BorrowedCandidate.. {
    fn mismatch() { return BorrowedCandidate.Mismatch {} from borrowed_candidate; }
    if reject { mismatch(); }
    return BorrowedCandidate.Value { value: BorrowedFixture.Data { bytes: bytes } };
}
fn owned_bytes(bytes: const u8[:]) -> u8[>..] {
    var owned: u8[>..] = [];
    owned.append(bytes);
    return owned;
}
fn owned_candidate(bytes: const u8[:], reject: bool) -> OwnedCandidate.. {
    fn mismatch() { return OwnedCandidate.Mismatch {} from owned_candidate; }
    if reject { mismatch(); }
    return OwnedCandidate.Value { value: OwnedFixture.Data { bytes: owned_bytes(bytes) } };
}
fn borrowed_result(bytes: const u8[:]) -> BorrowedFixture {
    let candidate = borrowed_candidate(bytes, false);
    match candidate {
        Value &payload => { return copy(payload.value); },
        Mismatch => abort("borrowed candidate unexpectedly failed"),
    }
}
fn owned_result(bytes: const u8[:]) -> OwnedFixture.. {
    let candidate = owned_candidate(bytes, false);
    match candidate {
        Value &payload => { return copy(payload.value); },
        Mismatch => abort("owned candidate unexpectedly failed"),
    }
}
fn test_typed_replay_ownership() {
    var bytes: u8[3] = [1, 2, 3];
    let borrowed = borrowed_result(bytes);
    let owned = owned_result(bytes);
    bytes[0] = 9;
    match borrowed { Data payload => assert(payload.bytes[0] == 9) }
    match owned { Data &payload => assert(payload.bytes == "\x01\x02\x03") }
    let rejected = owned_candidate(bytes, true);
    match rejected { Mismatch => {}, Value &payload => abort("mismatch published a value") }
}
fn test_identifier_policies() {
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    setup(meta, side, graph, plan, "{\"policy\":{\"field_identifier\":true,\"variants\":{\"Idle\":{\"rename\":\"idle\",\"alias\":[\"old\"]},\"Data\":{\"other\":true}}}}", false, true);
    assert(goose_wire_derive_enums::validate(graph, plan, meta, side));
    var writer: u8[>..] = []; var reader: u8[>..] = [];
    assert(goose_wire_derive_enums::writer(writer, graph, plan, meta, side, 0));
    assert(goose_wire_derive_enums::reader(reader, graph, plan, meta, side, 0));
    invalid("{\"policy\":{\"field_identifier\":true}}", "unit variants");
    invalid("{\"policy\":{\"variant_identifier\":true,\"field_identifier\":true}}", "unit variants");
}
fn test_variant_selection() {
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    setup(meta, side, graph, plan, "{\"policy\":{\"variants\":{\"Idle\":{\"skip_serializing\":true},\"Data\":{\"untagged\":true}}}}");
    assert(goose_wire_derive_enums::validate(graph, plan, meta, side));
    var writer: u8[>..] = []; var reader: u8[>..] = []; var helpers: u8[>..] = [];
    assert(goose_wire_derive_enums::writer(writer, graph, plan, meta, side, 0));
    assert(goose_wire_derive_enums::reader(reader, graph, plan, meta, side, 0));
    assert(goose_wire_derive_enums::helpers(helpers, graph, plan, meta, side));
    invalid("{\"policy\":{\"variants\":{\"Idle\":{\"untagged\":true}}}}", "trailing");
    invalid("{\"policy\":{\"tag\":\"kind\",\"variants\":{\"Data\":{\"other\":true}}}}", "unit variant");
    invalid("{\"policy\":{\"tag\":\"kind\",\"variants\":{\"Idle\":{\"other\":true,\"skip_deserializing\":true}}}}", "deserializable");
    invalid("{\"policy\":{\"variants\":{\"Data\":{\"untagged\":true}}}}", "explicit replayable", true);
}
fn test_skipped_helpers() {
    for policy in [
        "{\"policy\":{\"tag\":\"kind\",\"variants\":{\"Data\":{\"skip\":true}}}}",
        "{\"policy\":{\"tag\":\"kind\",\"content\":\"payload\",\"variants\":{\"Data\":{\"skip\":true}}}}",
        "{\"policy\":{\"untagged\":true,\"variants\":{\"Data\":{\"skip\":true}}}}"
    ] {
        var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
        var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
        setup(meta, side, graph, plan, policy);
        assert(goose_wire_derive_enums::validate(graph, plan, meta, side));
        var helpers: u8[>..] = [];
        assert(goose_wire_derive_enums::helpers(helpers, graph, plan, meta, side));
    }
}
fn test_payload_shapes() {
    for policy in [
        "{\"policy\":{\"variants\":{\"Data\":{\"shape\":\"newtype\"}}}}",
        "{\"policy\":{\"variants\":{\"Data\":{\"shape\":\"tuple\"}}}}"
    ] {
        var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
        var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
        setup(meta, side, graph, plan, policy);
        assert(goose_wire_derive_enums::validate(graph, plan, meta, side));
        let shape = plan.shapes[1];
        assert(shape.payload_kind == goose_wire_model::NEWTYPE || shape.payload_kind == goose_wire_model::TUPLE);
        var writer: u8[>..] = []; var reader: u8[>..] = [];
        assert(goose_wire_derive_enums::writer(writer, graph, plan, meta, side, 0));
        assert(goose_wire_derive_enums::reader(reader, graph, plan, meta, side, 0));
        if shape.payload_kind == goose_wire_model::NEWTYPE {
            assert(goose_wire_derive_policy::variant_kind(shape) == goose_wire_model::VARIANT_NEWTYPE);
        } else {
            assert(goose_wire_derive_policy::variant_kind(shape) == goose_wire_model::VARIANT_TUPLE);
        }
    }
    for policy in [
        "{\"policy\":{\"shape\":false}}",
        "{\"policy\":{\"shape\":\"unknown\"}}",
        "{\"policy\":{\"shape\":\"newtype\",\"fields\":{\"x\":{\"flatten\":true}}}}"
    ] {
        var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
        var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
        setup(meta, side, graph, plan, "{\"policy\":{}}");
        var rejected_side = goose_wire_tape::DocumentOwner {}; var ws = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_json::parse_document(policy, rejected_side, ws));
        var rejected = goose_wire_derive_policy::Plan {};
        assert(!goose_wire_derive_policy::shape(graph, rejected, meta, rejected_side, 0, plan.shapes[1].record,
            goose_wire_derive_input::member(rejected_side, 0, "policy"), 1));
        assert(graph.error.len != 0);
    }
}
fn main() {
    test_internal();
    test_adjacent();
    test_untagged();
    test_composed_replay_contexts();
    test_validation();
    test_typed_replay_ownership();
    test_identifier_policies();
    test_variant_selection();
    test_skipped_helpers();
    test_payload_shapes();
    print("native enum emission cases complete");
}
