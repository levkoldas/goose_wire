// Static backend registration follows design revision 2 section 7 and Serde's
// serializer result contract: https://serde.rs/impl-serializer.html . Resolution
// uses compiler identities; export FNV checksums are not cryptographic attestations.
namespace goose_wire_derive_backend;
import std;
import .input;
import .graph;
import .policy;
import .emit;
import .builtin;
import .conversion;
import .capture;
import .flatten;
import .enums;
import .source_map;
import .hash;
import .source_identity;
import goose_wire.model;
import goose_wire.tape;

let FORWARDING_PREFIX = "goose_wire_encode::";
let OPERATIONS = ["begin", "position", "boolean", "unsigned", "signed", "signed128", "float32", "float64", "character", "text", "bytes", "unit", "none", "begin_compound", "end_compound", "identity", "finish", "abort", "complete", "scalar"];
let SIGNATURES = ["EWL", "E", "EWB", "EWUQ", "EWUI", "EWS", "EWF", "EWD", "EWN", "EWT", "EWT", "EW", "EW", "EWUBVV", "EW", "EWNTT", "EW", "EW", "EWB", "EWUVV"];

fn field(doc: goose_wire_tape::DocumentOwner&, at: u32, key: const u8[:]) -> u32 { return goose_wire_derive_input::member(doc, at, key); }
fn text(doc: goose_wire_tape::DocumentOwner&, at: u32, key: const u8[:]) -> const u8[:] { return goose_wire_derive_input::string(doc, at, key); }
fn fail(graph: goose_wire_derive_graph::Graph&, message: const u8[:]) -> bool { return goose_wire_derive_graph::fail(graph, message); }
fn find_type(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, spelling: const u8[:]) -> u32 {
    for node, id in graph.nodes { if text(meta, node.record, "spelling") == spelling { return id as u32; } }
    return goose_wire_derive_input::ABSENT;
}
fn contains(doc: goose_wire_tape::DocumentOwner&, array: u32, value: const u8[:]) -> bool {
    if goose_wire_derive_input::kind(doc, array) != goose_wire_model::SEQUENCE { return false; }
    var at = array + 1;
    while at < doc.tokens[array].next { if goose_wire_derive_input::text(doc, at) == value { return true; } at = doc.tokens[at].next; }
    return false;
}
fn nominal(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32, name: const u8[:]) -> bool {
    return id < graph.nodes.len && text(meta, graph.nodes[id].record, "origin") == name;
}
fn reference(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32, pointee: u32) -> bool {
    return goose_wire_derive_conversion::input_matches(graph, meta, id, pointee, true) && !goose_wire_derive_input::truth(meta, graph.nodes[id].record, "const");
}
fn argument(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32, code: u8, encoder: u32) -> bool {
    if id >= graph.nodes.len { return false; }
    let record = graph.nodes[id].record;
    if code == 'E' { return reference(graph, meta, id, encoder); }
    if code == 'W' {
        let target, ok = goose_wire_derive_input::integer(meta, record, "pointee");
        return ok && target < graph.nodes.len && nominal(graph, meta, target as u32, "goose_wire_workspace::DecodeWorkspace") && reference(graph, meta, id, target as u32);
    }
    if code == 'L' { return nominal(graph, meta, id, "goose_wire_model::Limits") && text(meta, record, "kind") == "struct"; }
    if code == 'Q' { return nominal(graph, meta, id, "goose_wire_integer::UInt128"); }
    if code == 'S' { return nominal(graph, meta, id, "goose_wire_integer::Int128"); }
    if code == 'B' { return text(meta, record, "kind") == "boolean"; }
    if code == 'T' {
        let element, ok = goose_wire_derive_input::integer(meta, record, "element");
        return text(meta, record, "kind") == "slice" && goose_wire_derive_input::truth(meta, record, "const") && ok && element < graph.nodes.len && text(meta, graph.nodes[element].record, "storage") == "u8";
    }
    return text(meta, record, "storage") == (if code == 'U' { "u8" } else if code == 'I' { "i64" } else if code == 'F' { "f32" } else if code == 'D' { "f64" } else if code == 'N' { "u32" } else { "u64" });
}
fn resolve(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, backend: u32, operation: i64, validation: bool = true) -> u32 {
    let name = text(side, field(side, backend, "functions"), OPERATIONS[operation]);
    if !goose_wire_derive_input::identifier(name, true) { fail(graph, "backend function must name a compiler-exported callable identity"); return goose_wire_derive_input::ABSENT; }
    if name.len >= FORWARDING_PREFIX.len && name[..FORWARDING_PREFIX.len] == FORWARDING_PREFIX { fail(graph, "backend functions cannot recursively target the forwarding protocol namespace"); return goose_wire_derive_input::ABSENT; }
    let encoder = find_type(graph, meta, text(side, backend, "encoder"));
    let completion = find_type(graph, meta, text(side, backend, "completion"));
    let callables = field(meta, 0, "callables");
    var found = goose_wire_derive_input::ABSENT;
    if goose_wire_derive_input::kind(meta, callables) == goose_wire_model::SEQUENCE {
        var at = callables + 1;
        while at < meta.tokens[callables].next {
            if validation && !goose_wire_derive_graph::charge(graph) { return goose_wire_derive_input::ABSENT; }
            if text(meta, at, "name") == name {
                let signature = SIGNATURES[operation];
                var matches = goose_wire_derive_conversion::count(meta, at, "arguments") == signature.len as u64 && goose_wire_derive_conversion::count(meta, at, "results") == 1;
                for code, index in signature {
                    matches = matches && argument(graph, meta, goose_wire_derive_conversion::item_type(graph, meta, at, "arguments", index as u32), code, encoder);
                }
                let result = goose_wire_derive_conversion::item_type(graph, meta, at, "results", 0);
                matches = matches && (if operation == 18 { result == completion } else if operation == 1 { argument(graph, meta, result, 'N', encoder) } else { goose_wire_derive_conversion::bool_result(graph, meta, result) });
                let effects = field(meta, at, "effects");
                matches = matches && text(meta, effects, "declaration") == "goose-static-effects" && !goose_wire_derive_input::truth(meta, effects, "thread") && goose_wire_derive_conversion::count(meta, effects, "return_from") == 0;
                if matches {
                    if found != goose_wire_derive_input::ABSENT { fail(graph, "backend callable overload has ambiguous compiler identities"); return goose_wire_derive_input::ABSENT; }
                    found = at;
                }
            }
            at = meta.tokens[at].next;
        }
    }
    if found == goose_wire_derive_input::ABSENT { fail(graph, "backend callable is unresolved or has an incompatible argument/result/effect signature; export with --callable"); }
    return found;
}
// Owned completion results cannot contain references, slices, or caller-owned
// roots. Walk concrete edges iteratively so recursive declarations terminate.
fn owned(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, root: u32) -> bool {
    var seen: bool[>..] = []; seen.resize(graph.nodes.len, false);
    var pending: u32[>..] = [root]; seen[root] = true;
    var cursor: i64 = 0;
    while cursor < pending.len {
        let node = graph.nodes[pending[cursor]]; cursor++;
        let kind = text(meta, node.record, "kind");
        let placement = text(meta, node.record, "placement");
        if kind == "reference" || kind == "slice" || placement == "root" || placement == "resizable" { return false; }
        for i in node.edge_count { let child = graph.edges[node.edge_start + i]; if !seen[child] { seen[child] = true; pending.push(child); } }
    }
    return true;
}
fn supports_kind(side: goose_wire_tape::DocumentOwner&, backend: u32, kind: u8) -> bool {
    let kinds = field(side, field(side, backend, "capabilities"), "model");
    if goose_wire_derive_input::kind(side, kinds) != goose_wire_model::SEQUENCE { return false; }
    var at = kinds + 1;
    while at < side.tokens[kinds].next { let number, ok = goose_wire_derive_input::number(side, at); if ok && number == kind { return true; } at = side.tokens[at].next; }
    return false;
}
fn required_kind(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) -> u8 {
    let record = graph.nodes[id].record;
    let builtin = goose_wire_derive_builtin::semantic_kind(meta, record);
    if builtin == goose_wire_derive_builtin::NONZERO { return goose_wire_derive_builtin::nonzero_kind(graph, meta, record); }
    if builtin != 0 { return builtin; }
    let kind = text(meta, record, "kind");
    if kind == "boolean" { return goose_wire_model::BOOL; }
    if kind == "struct" || kind == "enum" { return goose_wire_model::STRUCT; }
    if kind == "array" { return goose_wire_model::SEQUENCE; }
    if kind == "unit" { return goose_wire_model::UNIT; }
    let storage = text(meta, record, "storage");
    if kind == "float" { return if storage == "f32" { goose_wire_model::F32 } else { goose_wire_model::F64 }; }
    if kind == "integer" { return if storage == "varint" { goose_wire_model::I64 } else { goose_wire_derive_builtin::integer_kind(storage) }; }
    return 0;
}
fn selected(side: goose_wire_tape::DocumentOwner&, backend: u32, meta: goose_wire_tape::DocumentOwner&, graph: goose_wire_derive_graph::Graph&, root: u32) -> bool {
    return contains(side, field(side, field(side, backend, "selection"), "types"), text(meta, graph.nodes[root].record, "spelling"));
}
// A flattened child emits members, not its own container. A separate normal
// use of the same type still requires that container operation.
fn enqueue(pending: u32[>..]&, seen: u8[>..]&, id: u32, flattened: bool = false) {
    let mode: u8 = if flattened { 1 } else { 2 };
    if seen[id] < mode { seen[id] = mode; pending.push(id); }
}
fn require_kind(graph: goose_wire_derive_graph::Graph&, side: goose_wire_tape::DocumentOwner&, backend: u32, kind: u8) -> bool {
    return kind == 0 || supports_kind(side, backend, kind) || fail(graph, "selected type requires a model operation outside the backend capability set");
}
fn capabilities(graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, backend: u32) -> bool {
    let caps = field(side, backend, "capabilities"); let selection = field(side, backend, "selection");
    if !goose_wire_derive_policy::allowed(graph, side, caps, ["model", "formats", "directions", "profiles"]) || !goose_wire_derive_policy::allowed(graph, side, selection, ["types", "format", "direction", "profile"]) { return false; }
    for key in ["model", "formats", "directions", "profiles"] {
        let values = field(side, caps, key);
        if goose_wire_derive_input::kind(side, values) != goose_wire_model::SEQUENCE || side.tokens[values].c == 0 { return fail(graph, "backend capability declarations must be nonempty arrays"); }
        var item = values + 1;
        while item < side.tokens[values].next {
            if key == "model" {
                let value, ok = goose_wire_derive_input::number(side, item);
                if !ok || value < 1 || value > goose_wire_model::VARIANT_STRUCT { return fail(graph, "backend model capabilities must be typed model kind identities"); }
            } else if goose_wire_derive_input::kind(side, item) != goose_wire_model::TEXT || goose_wire_derive_input::text(side, item).len == 0 { return fail(graph, "backend format/direction/profile identities must be nonempty strings"); }
            if key == "directions" && goose_wire_derive_input::text(side, item) != "serialize" { return fail(graph, "external encoder manifests cannot advertise an unregistered decode direction"); }
            item = side.tokens[item].next;
        }
    }
    for key in ["format", "direction", "profile"] {
        let plural = if key == "format" { "formats" } else if key == "direction" { "directions" } else { "profiles" };
        if text(side, selection, key).len == 0 || !contains(side, field(side, caps, plural), text(side, selection, key)) { return fail(graph, "selected backend format/direction/profile is not declared by its capabilities"); }
    }
    if text(side, selection, "direction") != "serialize" { return fail(graph, "external registration requires the serialize direction"); }
    let roots = field(side, selection, "types");
    if goose_wire_derive_input::kind(side, roots) != goose_wire_model::SEQUENCE || side.tokens[roots].c == 0 { return fail(graph, "backend selection requires nonempty concrete root types"); }
    var at = roots + 1;
    var pending: u32[>..] = []; var seen: u8[>..] = []; seen.resize(graph.nodes.len, 0);
    while at < side.tokens[roots].next {
        let id = find_type(graph, meta, goose_wire_derive_input::text(side, at)); var root = false;
        for candidate in graph.roots { if candidate == id && graph.nodes[candidate].serialize { root = true; } }
        if !root || seen[id] != 0 { return fail(graph, "backend selects an unresolved, duplicate, or nonserializable concrete root"); }
        enqueue(pending, seen, id); at = side.tokens[at].next;
    }
    var cursor: i64 = 0;
    while cursor < pending.len {
        let id = pending[cursor]; cursor++;
        let node = graph.nodes[id]; let record = node.record;
        let flattened = seen[id] == 1;
        if goose_wire_derive_conversion::replaces(side, node.policy, true) {
            let wire = goose_wire_derive_conversion::wire_type(graph, meta, side, id, true);
            if wire != goose_wire_derive_input::ABSENT { enqueue(pending, seen, wire); continue; }
        }
        let semantic = goose_wire_derive_builtin::semantic_kind(meta, record);
        if semantic != 0 {
            if semantic == goose_wire_model::SOME || semantic == goose_wire_model::NEWTYPE || semantic == goose_wire_derive_builtin::NONZERO {
                if semantic == goose_wire_model::SOME && (!require_kind(graph, side, backend, goose_wire_model::NONE) || !require_kind(graph, side, backend, goose_wire_model::SOME)) { return false; }
                enqueue(pending, seen, goose_wire_derive_builtin::argument(meta, record, 0, 1));
            } else if semantic == goose_wire_model::MAP {
                if !flattened && !require_kind(graph, side, backend, semantic) { return false; }
                let types = goose_wire_derive_builtin::map_types(graph, meta, id); enqueue(pending, seen, types.key); enqueue(pending, seen, types.value);
            } else if !require_kind(graph, side, backend, semantic) { return false; }
            continue;
        }
        let nominal_kind = text(meta, record, "kind");
        if nominal_kind == "struct" || nominal_kind == "enum" {
            let tagged = goose_wire_derive_input::member(side, node.policy, "tag") != goose_wire_derive_input::ABSENT;
            let variant = nominal_kind == "enum";
            let adjacent = goose_wire_derive_input::member(side, node.policy, "content") != goose_wire_derive_input::ABSENT;
            for shape, index in plan.shapes {
                if shape.type_id != id || (variant && !goose_wire_derive_enums::enabled(side, shape.policy, true)) { continue; }
                if variant && goose_wire_derive_enums::identifier(side, node.policy) {
                    if !require_kind(graph, side, backend, goose_wire_model::TEXT) { return false; }
                    continue;
                }
                let untagged = variant && goose_wire_derive_enums::speculative(side, node, shape);
                let external = variant && !tagged && !untagged;
                let internal = variant && tagged && !untagged && !adjacent;
                if tagged && !untagged {
                    if !require_kind(graph, side, backend, goose_wire_model::TEXT) { return false; }
                    if variant && !flattened && !require_kind(graph, side, backend, goose_wire_model::MAP) { return false; }
                }
                if variant && goose_wire_derive_policy::hook(side, shape.policy, "serialize_with").len != 0 {
                    if external && !require_kind(graph, side, backend, goose_wire_model::VARIANT_NEWTYPE) { return false; }
                    let wire = goose_wire_derive_policy::registered_wire_type(graph, meta, side, shape.policy);
                    if wire != goose_wire_derive_input::ABSENT { enqueue(pending, seen, wire, internal); }
                    continue;
                }
                if variant && text(meta, shape.record, "payload") == "unit" {
                    if external && !require_kind(graph, side, backend, goose_wire_model::VARIANT_UNIT) { return false; }
                    if untagged && !require_kind(graph, side, backend, goose_wire_model::UNIT) { return false; }
                    continue;
                }
                let dynamic = goose_wire_derive_flatten::has_fields(plan, index as u32) || goose_wire_derive_capture::has_fields(plan, side, index as u32);
                if external && !require_kind(graph, side, backend, if dynamic { goose_wire_model::VARIANT_NEWTYPE } else { goose_wire_derive_policy::variant_kind(shape) }) { return false; }
                if !flattened && !shape.transparent && !internal {
                    if dynamic {
                        if !require_kind(graph, side, backend, goose_wire_model::MAP) { return false; }
                    } else if !external && shape.payload_kind != goose_wire_model::NEWTYPE && !require_kind(graph, side, backend, shape.payload_kind) { return false; }
                }
                for i in shape.field_count {
                    let member = plan.fields[shape.field_start + i]; if !member.serialize { continue; }
                    if !shape.transparent && shape.payload_kind == goose_wire_model::STRUCT && !member.flatten &&
                       !require_kind(graph, side, backend, goose_wire_model::TEXT) { return false; }
                    if member.capture { continue; }
                    let wire = text(side, member.policy, "wire");
                    if wire.len != 0 {
                        if !require_kind(graph, side, backend, if wire == "text" { goose_wire_model::TEXT } else { goose_wire_model::BYTES }) { return false; }
                    } else if goose_wire_derive_policy::hook(side, member.policy, "serialize_with").len == 0 { enqueue(pending, seen, member.type_id, member.flatten); }
                    else {
                        let wire_type = goose_wire_derive_policy::registered_wire_type(graph, meta, side, member.policy);
                        if wire_type != goose_wire_derive_input::ABSENT { enqueue(pending, seen, wire_type); }
                    }
                }
            }
            continue;
        }
        if !require_kind(graph, side, backend, if nominal_kind == "slice" { goose_wire_model::SEQUENCE } else { required_kind(graph, meta, id) }) { return false; }
        for i in node.edge_count { let child = graph.edges[node.edge_start + i]; if graph.nodes[child].encode_needed { enqueue(pending, seen, child); } }
    }
    return true;
}
// Canonical evidence is a compiler-exported bool fixture pinned to the source
// dependency digest, not a free-form promise. Build acceptance runs fixtures.
fn canonical(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, backend: u32) -> bool {
    let claim = field(side, backend, "canonical");
    if goose_wire_derive_input::kind(side, claim) == goose_wire_model::NULL { return true; }
    if !goose_wire_derive_policy::allowed(graph, side, claim, ["profile", "fixtures"]) { return false; }
    if !contains(side, field(side, field(side, backend, "capabilities"), "profiles"), text(side, claim, "profile")) || text(side, claim, "profile") != text(side, field(side, backend, "selection"), "profile") { return fail(graph, "canonical claim must name the selected supported profile"); }
    let fixtures = field(side, claim, "fixtures");
    if goose_wire_derive_input::kind(side, fixtures) != goose_wire_model::SEQUENCE || side.tokens[fixtures].c == 0 { return fail(graph, "canonical claim requires named compiler-exported fixture identities"); }
    var fixture = fixtures + 1;
    while fixture < side.tokens[fixtures].next {
        if !goose_wire_derive_policy::allowed(graph, side, fixture, ["callable", "module", "digest"]) { return false; }
        let name = text(side, fixture, "callable");
        if !goose_wire_derive_input::identifier(name, true) { return fail(graph, "canonical fixture must be a compiler callable identity"); }
        var callable_ok = false; let all = field(meta, 0, "callables");
        if goose_wire_derive_input::kind(meta, all) == goose_wire_model::SEQUENCE {
            var item = all + 1;
            while item < meta.tokens[all].next {
                let effects = field(meta, item, "effects");
                if text(meta, item, "name") == name && goose_wire_derive_conversion::count(meta, item, "arguments") == 0 && goose_wire_derive_conversion::count(meta, item, "results") == 1 && goose_wire_derive_conversion::bool_result(graph, meta, goose_wire_derive_conversion::item_type(graph, meta, item, "results", 0)) && text(meta, field(meta, item, "source"), "file") == text(side, fixture, "module") && text(meta, effects, "declaration") == "goose-static-effects" && !goose_wire_derive_input::truth(meta, effects, "thread") && goose_wire_derive_conversion::count(meta, effects, "return_from") == 0 { callable_ok = true; }
                item = meta.tokens[item].next;
            }
        }
        var digest_ok = false; let dependencies = field(meta, 0, "dependencies");
        if goose_wire_derive_input::kind(meta, dependencies) == goose_wire_model::SEQUENCE {
            var dep = dependencies + 1;
            while dep < meta.tokens[dependencies].next {
                if text(meta, dep, "module") == text(side, fixture, "module") && text(meta, dep, "digest") == text(side, fixture, "digest") && text(side, fixture, "digest").len == 16 { digest_ok = true; }
                dep = meta.tokens[dep].next;
            }
        }
        if !callable_ok || !digest_ok { return fail(graph, "canonical fixture identity/source digest is unresolved"); }
        fixture = side.tokens[fixture].next;
    }
    return true;
}
fn validate(graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) -> bool {
    let backends = field(side, 0, "backends"); if backends == goose_wire_derive_input::ABSENT { return true; }
    if goose_wire_derive_input::kind(side, backends) != goose_wire_model::SEQUENCE { return fail(graph, "backends must be an inline manifest array"); }
    var previous: u32[>..] = [];
    var at = backends + 1;
    while at < side.tokens[backends].next {
        if !goose_wire_derive_policy::allowed(graph, side, at, ["schema", "name", "compiler_commit", "encoder", "completion", "functions", "capabilities", "selection", "ownership", "chunks", "readable", "canonical"]) { return false; }
        if text(side, at, "schema") != "goose.goose_wire-backend/1" || text(side, at, "compiler_commit") != text(meta, 0, "compiler_commit") { return fail(graph, "backend schema/compiler identity differs from the resolved compiler export"); }
        let name = text(side, at, "name");
        if !goose_wire_derive_input::identifier(name, false) || name == "json" || name == "cbor" || name == "msgpack" || name == "postcard" || name == "goose_wire_encode" || name == "goose_wire_generated" { return fail(graph, "backend registration name is invalid or collides with a builtin namespace"); }
        let encoder = find_type(graph, meta, text(side, at, "encoder")); let completion = find_type(graph, meta, text(side, at, "completion"));
        if encoder == goose_wire_derive_input::ABSENT || completion == goose_wire_derive_input::ABSENT { return fail(graph, "backend encoder/completion type must resolve in the compiler graph"); }
        if text(meta, graph.nodes[encoder].record, "kind") != "struct" || text(meta, graph.nodes[encoder].record, "origin") == "goose_wire_tape::DocumentOwner" || text(meta, graph.nodes[encoder].record, "origin") == "goose_wire_direct_json::Encoder" || text(meta, graph.nodes[encoder].record, "origin") == "goose_wire_direct_binary::Encoder" { return fail(graph, "backend encoder type collides with an existing protocol registration"); }
        let existing = field(meta, 0, "callables");
        if goose_wire_derive_input::kind(meta, existing) == goose_wire_model::SEQUENCE {
            var item = existing + 1;
            while item < meta.tokens[existing].next {
                let callable_name = text(meta, item, "name");
                if callable_name.len >= FORWARDING_PREFIX.len && callable_name[..FORWARDING_PREFIX.len] == FORWARDING_PREFIX && reference(graph, meta, goose_wire_derive_conversion::item_type(graph, meta, item, "arguments", 0), encoder) { return fail(graph, "backend encoder identity already has compiler-exported protocol overloads"); }
                item = meta.tokens[item].next;
            }
        }
        for old in previous { if text(side, old, "name") == name || find_type(graph, meta, text(side, old, "encoder")) == encoder { return fail(graph, "backend name or encoder identity collides with another registration"); } }
        previous.push(at);
        let ownership = field(side, at, "ownership");
        if !goose_wire_derive_policy::allowed(graph, side, ownership, ["completion", "input", "transient", "owner"]) { return false; }
        // This encode-only registration never manufactures an owner lease or a
        // chunk retention lifetime. Borrowed completion claims are rejected.
        if text(side, ownership, "completion") != "owned" || text(side, ownership, "input") != "transient" || text(side, ownership, "transient") != "call" || text(side, ownership, "owner") != "caller" || !owned(graph, meta, completion) { return fail(graph, "backend requires an owned completion and caller-owned call-scoped transient input contract"); }
        if text(side, at, "chunks") != "none" && text(side, at, "chunks") != "owned-bytes" { return fail(graph, "backend chunk contract must be none or owned-bytes; borrowed chunks have no owner lease"); }
        if text(side, at, "chunks") == "owned-bytes" && !nominal(graph, meta, completion, "goose_wire_api::BytesOutcome") { return fail(graph, "owned byte chunks require the concrete owned BytesOutcome completion identity"); }
        if goose_wire_derive_input::kind(side, field(side, at, "readable")) != goose_wire_model::BOOL { return fail(graph, "backend readability must be explicitly declared"); }
        if !canonical(graph, meta, side, at) { return false; }
        if !goose_wire_derive_policy::allowed(graph, side, field(side, at, "functions"), OPERATIONS) { return false; }
        for operation in OPERATIONS.len { if resolve(graph, meta, side, at, operation) == goose_wire_derive_input::ABSENT { return false; } }
        if !capabilities(graph, plan, meta, side, at) { return false; }
        at = side.tokens[at].next;
    }
    return true;
}
fn result_type(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, id: u32) {
    goose_wire_derive_emit::type_name(out, graph, meta, id);
}
fn emit(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) {
    let backends = field(side, 0, "backends"); if backends == goose_wire_derive_input::ABSENT { return; }
    var at = backends + 1;
    while at < side.tokens[backends].next {
        let name = text(side, at, "name"); let completion = find_type(graph, meta, text(side, at, "completion")); let encoder = find_type(graph, meta, text(side, at, "encoder"));
        goose_wire_derive_source_map::clear(out);
        out.append("fn goose_wire_encode::is_human_readable(backend: "); goose_wire_derive_emit::type_name(out, graph, meta, encoder);
        out.append("&) -> bool { return "); format(out, goose_wire_derive_input::truth(side, at, "readable")); out.append("; }\n\n");
        for operation in OPERATIONS.len {
            // Validation charged this bounded scan already; emission must not
            // turn a successfully resolved identity into a late budget failure.
            let callable = resolve(graph, meta, side, at, operation, false);
            out.append("fn ");
            if operation == 18 { out.append("complete_"); out.append(name); } else { out.append("goose_wire_encode::"); out.append(OPERATIONS[operation]); }
            out.push('(');
            for code, index in SIGNATURES[operation] {
                if index != 0 { out.append(", "); } format(out, "a", index, ": ");
                goose_wire_derive_emit::type_name(out, graph, meta, goose_wire_derive_conversion::item_type(graph, meta, callable, "arguments", index as u32));
            }
            out.append(") -> "); result_type(out, graph, meta, goose_wire_derive_conversion::item_type(graph, meta, callable, "results", 0)); out.append(" {\n");
            if operation == 18 { out.append("    let success = a2 && goose_wire_workspace::test_failure(a1, goose_wire_model::TestFailurePoint.Conversion, 0);\n"); }
            else if operation != 1 && operation != 17 { out.append("    if !goose_wire_workspace::test_failure(a1, goose_wire_model::TestFailurePoint.Conversion, 0) { return false; }\n"); }
            out.append("    return "); out.append(text(meta, callable, "name")); out.push('(');
            for code, index in SIGNATURES[operation] { if index != 0 { out.append(", "); } if operation == 18 && index == 2 { out.append("success"); } else { format(out, "a", index); } }
            out.append(");\n}\n\n");
        }
        for root in graph.roots {
            if !selected(side, at, meta, graph, root) { continue; }
            goose_wire_derive_source_map::marker(out, graph.nodes[root].record);
            out.append("fn encode_"); out.append(name); out.push('_'); goose_wire_derive_emit::public_name(out, graph, meta, root);
            out.append("(value: "); goose_wire_derive_emit::type_name(out, graph, meta, root); out.append("&, backend: "); goose_wire_derive_emit::type_name(out, graph, meta, encoder);
            out.append("&, ws: goose_wire_workspace::DecodeWorkspace&, limits: goose_wire_model::Limits) -> "); result_type(out, graph, meta, completion);
            out.append(" {\n    return goose_wire_api::encode<"); result_type(out, graph, meta, completion);
            out.append(">(value, backend, ws, limits, encode_"); goose_wire_derive_emit::public_name(out, graph, meta, root); out.append(", complete_"); out.append(name); out.append(");\n}\n\n");
        }
        at = side.tokens[at].next;
    }
    goose_wire_derive_source_map::clear(out);
}
fn quote(out: u8[>..]&, value: const u8[:]) {
    let digits = "0123456789abcdef"; out.push('"');
    for c in value {
        if c == '"' { out.append("\\\""); } else if c == '\\' { out.append("\\\\"); }
        else if c < 32 { out.append("\\u00"); out.push(digits[c >> 4]); out.push(digits[c & 15]); }
        else { out.push(c); }
    }
    out.push('"');
}
recursive fn json(out: u8[>..]&, doc: goose_wire_tape::DocumentOwner&, at: u32) {
    let kind = goose_wire_derive_input::kind(doc, at);
    if kind == goose_wire_model::TEXT { quote(out, goose_wire_derive_input::text(doc, at)); }
    else if kind == goose_wire_model::BOOL { format(out, doc.tokens[at].a != 0); }
    else if kind == goose_wire_model::DECIMAL { let value, ok = goose_wire_derive_input::number(doc, at); assert(ok); format(out, value); }
    else if kind == goose_wire_model::SEQUENCE || kind == goose_wire_model::MAP {
        out.push(if kind == goose_wire_model::MAP { '{' } else { '[' }); var child = at + 1; var first = true;
        while child < doc.tokens[at].next {
            if !first { out.push(','); } first = false;
            if kind == goose_wire_model::MAP { quote(out, goose_wire_derive_input::text(doc, child)); out.push(':'); child++; }
            json(out, doc, child); child = doc.tokens[child].next;
        }
        out.push(if kind == goose_wire_model::MAP { '}' } else { ']' });
    } else { out.append("null"); }
}
fn manifest(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, identity: goose_wire_derive_source_identity::Snapshot&) {
    out.push('['); let backends = field(side, 0, "backends");
    if backends != goose_wire_derive_input::ABSENT {
        var at = backends + 1; var first = true;
        while at < side.tokens[backends].next {
            if !first { out.push(','); } first = false;
            out.append("{\"schema\":\"goose.goose_wire-backend/1\",\"name\":"); quote(out, text(side, at, "name"));
            out.append(",\"compiler_commit\":"); quote(out, text(meta, 0, "compiler_commit"));
            out.append(",\"encoder\":"); quote(out, text(side, at, "encoder")); out.append(",\"completion\":"); quote(out, text(side, at, "completion"));
            out.append(",\"digest_algorithm\":\"sha256\",\"declared_dependency_checksum_algorithm\":\"fnv1a64\",\"input_linkage\":[\"input_digest\",\"generator_source_revision\",\"export_digest\",\"policy_digest\"],\"chunks\":"); quote(out, text(side, at, "chunks"));
            out.append(",\"completion_owned\":true,\"incremental_bytes\":false,\"readable\":"); format(out, goose_wire_derive_input::truth(side, at, "readable"));
            for key in ["canonical", "capabilities", "selection", "ownership"] { out.push(','); quote(out, key); out.push(':'); json(out, side, field(side, at, key)); }
            out.append(",\"functions\":{");
            for operation in OPERATIONS.len { if operation != 0 { out.push(','); } quote(out, OPERATIONS[operation]); out.push(':'); let callable = resolve(graph, meta, side, at, operation, false); quote(out, text(meta, callable, "name")); }
            out.append("},\"roots\":["); var first_root = true;
            for root in graph.roots { if selected(side, at, meta, graph, root) { if !first_root { out.push(','); } first_root = false; out.append("{\"type\":"); quote(out, text(meta, graph.nodes[root].record, "spelling")); out.append(",\"encode\":\"encode_"); out.append(text(side, at, "name")); out.push('_'); goose_wire_derive_emit::public_name(out, graph, meta, root); out.append("\"}"); } }
            out.append("],\"dependencies\":["); var first_dep = true;
            for item in identity.dependencies {
                if item.generator || item.runtime { continue; }
                if !first_dep { out.push(','); } first_dep = false;
                out.append("{\"module\":"); quote(out, goose_wire_derive_source_identity::path(identity, item));
                out.append(",\"digest\":\""); goose_wire_derive_hash::hex(out, item.digest); out.append("\"}");
            }
            out.append("]}"); at = side.tokens[at].next;
        }
    }
    out.push(']');
}
