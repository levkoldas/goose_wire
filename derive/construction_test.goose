import std;
import goose_wire from "../goose_wire";
import goose_wire.json_format;
import goose_wire.model;
import goose_wire.tape;
import goose_wire.workspace;
import .input;
import .graph;
import .policy;
import .construction;

fn test_plan(transparent: bool, converted: bool, decode: bool) {
    let metadata = "{\"types\":[{\"spelling\":\"app::Value\",\"origin\":\"app::Value\",\"kind\":\"struct\",\"placement\":\"fixed\",\"fields\":[{\"name\":\"required\",\"index\":0,\"type\":1},{\"name\":\"fallback\",\"index\":1,\"type\":1,\"default\":{\"helper_name\":\"app::fallback\",\"helper_source\":\"fn app::fallback() -> u8 { 7 }\",\"namespace\":\"app\",\"type_arguments\":[1]}}]},{\"spelling\":\"u8\",\"kind\":\"integer\",\"placement\":\"fixed\",\"storage\":\"u8\"}],\"callables\":[{\"id\":9,\"name\":\"app::from\",\"arguments\":[1],\"results\":[0],\"effects\":{\"declaration\":\"goose-static-effects\",\"thread\":false,\"return_from\":[]}}]}";
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var mw = goose_wire_workspace::DecodeWorkspace {}; var sw = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(metadata, meta, mw));
    assert(goose_wire_json::parse_document(if converted { "{\"policy\":{\"from\":{\"type\":\"u8\",\"callable\":\"app::from\"}}}" } else { "{}" }, side, sw));
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    let types = goose_wire_derive_input::member(meta, 0, "types"); var at = types + 1;
    while at < meta.tokens[types].next { graph.nodes.push(goose_wire_derive_graph::Node { record: at, reachable: true }); at = meta.tokens[at].next; }
    graph.nodes[0].decode_needed = decode;
    graph.nodes[0].policy = goose_wire_derive_input::member(side, 0, "policy");
    let fields = goose_wire_derive_input::member(meta, graph.nodes[0].record, "fields");
    let absent = goose_wire_derive_input::ABSENT;
    plan.fields.push(goose_wire_derive_policy::Field { record: fields + 1, policy: absent, type_id: 1, index: 0, output_start: 0, output_size: 0, input_start: 0, input_size: 0 });
    plan.fields.push(goose_wire_derive_policy::Field { record: meta.tokens[fields + 1].next, policy: absent, type_id: 1, index: 1, output_start: 0, output_size: 0, input_start: 0, input_size: 0, deserialize: !transparent });
    plan.shapes.push(goose_wire_derive_policy::Shape { record: graph.nodes[0].record, policy: absent, type_id: 0, field_count: 2, transparent: transparent });
    var output: u8[>..] = []; goose_wire_derive_construction::manifest(output, graph, plan, meta, side, 0);
    var doc = goose_wire_tape::DocumentOwner {}; var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(output, doc, ws));
    let shapes = goose_wire_derive_input::member(doc, 0, "shapes");
    if !decode { assert(goose_wire_derive_input::string(doc, 0, "strategy") == "none"); assert(doc.tokens[shapes].c == 0); return; }
    if converted {
        assert(goose_wire_derive_input::string(doc, 0, "strategy") == "conversion"); assert(doc.tokens[shapes].c == 0);
        assert(goose_wire_derive_input::kind(doc, goose_wire_derive_input::member(doc, 0, "encode_conversion")) != goose_wire_model::MAP);
        let conversion = goose_wire_derive_input::member(doc, 0, "decode_conversion");
        let wire, wire_ok = goose_wire_derive_input::integer(doc, conversion, "wire_type"); assert(wire_ok && wire == 1);
        let callable = goose_wire_derive_input::member(doc, conversion, "callable"); assert(goose_wire_derive_input::string(doc, callable, "name") == "app::from");
        let identity, identity_ok = goose_wire_derive_input::integer(doc, callable, "id"); assert(identity_ok && identity == 9); return;
    }
    let shape = shapes + 1;
    assert(goose_wire_derive_input::string(doc, shape, "constructor_target") == "app::Value");
    let slots, slots_ok = goose_wire_derive_input::integer(doc, shape, "retained_slots"); assert(slots_ok && slots == (if transparent { 0 } else { 2 }));
    let presence = goose_wire_derive_input::member(doc, shape, "presence");
    if transparent { assert(goose_wire_derive_input::kind(doc, presence) == goose_wire_model::NULL); }
    else {
        assert(goose_wire_derive_input::string(doc, presence, "representation") == "inline-u64");
        let count, valid = goose_wire_derive_input::integer(doc, presence, "field_count"); assert(valid && count == 2);
        let bytes, accepted = goose_wire_derive_input::integer(doc, presence, "scratch_bytes"); assert(accepted && bytes == 0);
    }
    let steps = goose_wire_derive_input::member(doc, shape, "fields"); let required = steps + 1; let fallback = doc.tokens[required].next;
    assert(goose_wire_derive_input::truth(doc, required, "missing_required_check") == !transparent);
    let default_plan = goose_wire_derive_input::member(doc, fallback, "default");
    assert(goose_wire_derive_input::string(doc, default_plan, "kind") == "compiler-helper");
    assert(goose_wire_derive_input::string(doc, default_plan, "helper_name") == "app::fallback");
    let args = goose_wire_derive_input::member(doc, default_plan, "type_arguments"); assert(doc.tokens[args].c == 1);
    assert(goose_wire_derive_input::string(doc, 0, "strategy") == (if transparent { "transparent" } else { "prepared-token-slots" }));
}
fn test_semantic(origin: const u8[:], kind: const u8[:], strategy: const u8[:]) {
    var source: u8[>..] = [];
    format(source, "{\"origin\":\"", origin, "\",\"kind\":\"", kind, "\"}");
    var meta = goose_wire_tape::DocumentOwner {}; var side = goose_wire_tape::DocumentOwner {};
    var mw = goose_wire_workspace::DecodeWorkspace {}; var sw = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(source, meta, mw));
    assert(goose_wire_json::parse_document("{}", side, sw));
    var graph = goose_wire_derive_graph::Graph {}; var plan = goose_wire_derive_policy::Plan {};
    graph.nodes.push(goose_wire_derive_graph::Node { record: 0, decode_needed: true, reachable: true });
    // Even a supplied native storage shape must not leak into semantic plans.
    plan.shapes.push(goose_wire_derive_policy::Shape { record: 0, policy: goose_wire_derive_input::ABSENT, type_id: 0 });
    var output: u8[>..] = []; goose_wire_derive_construction::manifest(output, graph, plan, meta, side, 0);
    var doc = goose_wire_tape::DocumentOwner {}; var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(output, doc, ws));
    assert(goose_wire_derive_input::string(doc, 0, "strategy") == strategy);
    let shapes = goose_wire_derive_input::member(doc, 0, "shapes"); assert(doc.tokens[shapes].c == 0);
    let steps = goose_wire_derive_input::member(doc, 0, "semantic_steps"); assert(doc.tokens[steps].c != 0);
}
fn test_presence(count: u32, words: u64) {
    var output: u8[>..] = []; goose_wire_derive_construction::presence(output, count, true);
    var doc = goose_wire_tape::DocumentOwner {}; var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document(output, doc, ws));
    let actual, valid = goose_wire_derive_input::integer(doc, 0, "scratch_words"); assert(valid && actual >= 0 && actual as u64 == words);
    let bytes, accepted = goose_wire_derive_input::integer(doc, 0, "scratch_bytes"); assert(accepted && bytes >= 0 && bytes as u64 == words * 4);
    assert(goose_wire_derive_input::string(doc, 0, "representation") == (if count <= 64 { "inline-u64" } else { "scratch-u32" }));
}
fn main() {
    test_plan(false, false, true);
    test_plan(true, false, true);
    test_plan(false, true, true);
    test_plan(false, true, false);
    test_presence(64, 0); test_presence(65, 3); test_presence(129, 5); test_presence(0xFFFFFFFF, 134217728);
    test_semantic("goose_wire_model::Text", "struct", "builtin-owned-text");
    test_semantic("goose_wire_model::Bytes", "struct", "builtin-owned-bytes");
    test_semantic("goose_wire_integer::UInt128", "struct", "builtin-scalar");
    test_semantic("goose_wire_integer::Int128", "struct", "builtin-scalar");
    test_semantic("goose_wire_model::Char", "struct", "builtin-scalar");
    test_semantic("goose_wire_model::Option", "enum", "builtin-option");
    test_semantic("goose_wire_model::Presence", "enum", "builtin-presence");
    test_semantic("goose_wire_value::OrderedMap", "struct", "builtin-ordered-map");
    test_semantic("goose_wire_capture::OwnedMembers", "struct", "owned-dynamic-map");
    test_semantic("goose_wire_capture::BorrowedMembers", "struct", "borrowed-dynamic-map");
}
