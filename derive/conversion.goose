// Compiler-identity conversion plans. Design revision 2 sections 7, 11, 14,
// and 20; Serde conversion semantics: https://serde.rs/container-attrs.html
// Application source is never injected: every emitted call comes from the
// resolved callable graph and every constructed type from its nominal record.
namespace goose_wire_derive_conversion;
import std;
import .input;
import .graph;
import .policy;
import .builtin;
import .flatten;
import .source_map;
import .struct_tag;
import .borrowed;
import .diagnostics;
import goose_wire.model;
import goose_wire.tape;

struct Direction {
    wire_type: u32 = 0xFFFFFFFF,
    callable_id: u32 = 0,
    fidelity: u8 = 2,
    caller_owned: bool = false,
    replayable: bool = false
}
fn has(side: goose_wire_tape::DocumentOwner&, policy: u32, key: const u8[:]) -> bool {
    return goose_wire_derive_input::member(side, policy, key) != goose_wire_derive_input::ABSENT;
}
fn selected(side: goose_wire_tape::DocumentOwner&, policy: u32) -> bool {
    return has(side, policy, "from") || has(side, policy, "try_from") || has(side, policy, "into") || has(side, policy, "remote") || has(side, policy, "constructor");
}
fn replaces(side: goose_wire_tape::DocumentOwner&, policy: u32, encode: bool) -> bool {
    return has(side, policy, "remote") || (if encode { has(side, policy, "into") } else { has(side, policy, "from") || has(side, policy, "try_from") || has(side, policy, "constructor") });
}
fn rule(side: goose_wire_tape::DocumentOwner&, policy: u32, encode: bool) -> u32 {
    return goose_wire_derive_input::member(side, policy, if encode { "into" } else if has(side, policy, "try_from") { "try_from" } else { "from" });
}
fn type_id(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, spelling: const u8[:]) -> u32 {
    if spelling.len == 0 { return goose_wire_derive_input::ABSENT; }
    for node, id in graph.nodes {
        if node.reachable && goose_wire_derive_input::string(meta, node.record, "spelling") == spelling { return id as u32; }
    }
    return goose_wire_derive_input::ABSENT;
}
fn wire_type(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32, encode: bool) -> u32 {
    let policy = graph.nodes[id].policy;
    if !replaces(side, policy, encode) { return goose_wire_derive_input::ABSENT; }
    let spelling = if has(side, policy, "remote") { goose_wire_derive_input::string(side, policy, "remote") }
        else { goose_wire_derive_input::string(side, rule(side, policy, encode), "type") };
    return type_id(graph, meta, spelling);
}
fn caller_owned(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32) -> bool {
    let placement = goose_wire_derive_input::string(meta, graph.nodes[id].record, "placement");
    return replaces(side, graph.nodes[id].policy, false) && (placement == "root" || placement == "resizable");
}
fn fail(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32,
        message: const u8[:], policy_token: u32, record: u32 = 0xFFFFFFFF, callable: u32 = 0xFFFFFFFF) -> bool {
    if graph.error.len != 0 { return false; }
    let native = graph.nodes[id].record;
    graph.error.append(message); graph.error.append("; target: ");
    goose_wire_derive_diagnostics::site(graph.error, graph, meta, side,
        goose_wire_derive_diagnostics::Site { type_record: native, record: native, policy_token: policy_token });
    if record != goose_wire_derive_input::ABSENT && record != native {
        graph.error.append("; field: ");
        goose_wire_derive_diagnostics::site(graph.error, graph, meta, side,
            goose_wire_derive_diagnostics::Site { type_record: native, record: record });
    }
    if callable != goose_wire_derive_input::ABSENT {
        graph.error.append("; callable: "); graph.error.append(goose_wire_derive_input::string(meta, callable, "name"));
        goose_wire_derive_diagnostics::native_source(graph.error, meta, callable);
    }
    return false;
}
fn item_type(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, callable: u32, key: const u8[:], index: u32) -> u32 {
    let all = goose_wire_derive_input::member(meta, callable, key);
    if goose_wire_derive_input::kind(meta, all) != goose_wire_model::SEQUENCE || index as u64 >= meta.tokens[all].c { return goose_wire_derive_input::ABSENT; }
    var at = all + 1;
    for i in index { at = meta.tokens[at].next; }
    let id, ok = goose_wire_derive_input::number(meta, at);
    return if ok && id < graph.nodes.len { id as u32 } else { goose_wire_derive_input::ABSENT };
}
fn count(meta: goose_wire_tape::DocumentOwner&, callable: u32, key: const u8[:]) -> u64 {
    let all = goose_wire_derive_input::member(meta, callable, key);
    return if goose_wire_derive_input::kind(meta, all) == goose_wire_model::SEQUENCE { meta.tokens[all].c } else { 0xFFFFFFFFFFFFFFFF };
}
// Match a compiler identity, never spelling substrings. Nonoptional references
// are explicit and by-value inputs are legal only for fixed storage.
fn input_matches(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, actual: u32, expected: u32, reference_only: bool = false) -> bool {
    if actual >= graph.nodes.len || expected >= graph.nodes.len { return false; }
    let record = graph.nodes[actual].record;
    if actual == expected { return !reference_only && goose_wire_derive_input::string(meta, record, "placement") == "fixed"; }
    let target, ok = goose_wire_derive_input::integer(meta, record, "pointee");
    return goose_wire_derive_input::string(meta, record, "kind") == "reference" && ok && target == expected &&
        !goose_wire_derive_input::truth(meta, record, "optional");
}
fn bool_result(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, actual: u32) -> bool {
    return actual < graph.nodes.len && goose_wire_derive_input::string(meta, graph.nodes[actual].record, "kind") == "boolean";
}
fn call_token(side: goose_wire_tape::DocumentOwner&, policy: u32, encode: bool) -> u32 {
    if !encode && has(side, policy, "constructor") { return goose_wire_derive_input::member(side, policy, "constructor"); }
    let object = rule(side, policy, encode);
    let callable = goose_wire_derive_input::member(side, object, "callable");
    return if callable != goose_wire_derive_input::ABSENT { callable } else if object != goose_wire_derive_input::ABSENT { object } else { policy };
}
fn call_name(side: goose_wire_tape::DocumentOwner&, policy: u32, encode: bool) -> const u8[:] {
    return goose_wire_derive_input::text(side, call_token(side, policy, encode));
}
// Modes: 0 conversion, 1 checked conversion, 2 getter, 3 owner constructor,
// 4 encoding projection (owned value or reference retained during encoding).
fn resolve(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32,
           name: const u8[:], input: u32, output: u32, mode: u8, policy_token: u32, record: u32, borrow: bool = false) -> u32 {
    if graph.error.len != 0 { return goose_wire_derive_input::ABSENT; }
    if !goose_wire_derive_input::identifier(name, true) {
        fail(graph, meta, side, id, "conversion requires a qualified compiler-exported callable identity, not source code", policy_token, record);
        return goose_wire_derive_input::ABSENT;
    }
    let all = goose_wire_derive_input::member(meta, 0, "callables");
    var result = goose_wire_derive_input::ABSENT;
    var named = goose_wire_derive_input::ABSENT;
    if goose_wire_derive_input::kind(meta, all) == goose_wire_model::SEQUENCE {
        var at = all + 1;
        while at < meta.tokens[all].next {
            if !goose_wire_derive_graph::charge(graph) { return goose_wire_derive_input::ABSENT; }
            if goose_wire_derive_input::string(meta, at, "name") == name {
                named = at;
                let actual = item_type(graph, meta, at, "arguments", 0);
                let returned = item_type(graph, meta, at, "results", 0);
                var matches = count(meta, at, "results") == 1;
                if mode == 3 {
                    matches = matches && count(meta, at, "arguments") == 2 && input_matches(graph, meta, actual, output, true) &&
                        !goose_wire_derive_input::truth(meta, graph.nodes[actual].record, "const") &&
                        input_matches(graph, meta, item_type(graph, meta, at, "arguments", 1), input) && bool_result(graph, meta, returned);
                } else {
                    matches = matches && count(meta, at, "arguments") == 1 && input_matches(graph, meta, actual, input, borrow) &&
                        (if mode == 1 { returned < graph.nodes.len && goose_wire_derive_policy::option_result(graph, meta, returned, output) }
                         else if mode == 2 || mode == 4 { returned == output || input_matches(graph, meta, returned, output, true) } else { returned == output });
                }
                let effects = goose_wire_derive_input::member(meta, at, "effects");
                matches = matches && goose_wire_derive_input::string(meta, effects, "declaration") == "goose-static-effects" &&
                    !goose_wire_derive_input::truth(meta, effects, "thread") && count(meta, effects, "return_from") == 0;
                if matches {
                    if result != goose_wire_derive_input::ABSENT {
                        fail(graph, meta, side, id, "conversion overload is ambiguous for the resolved argument/result identities", policy_token, record, at);
                        graph.error.append("; other callable: "); graph.error.append(goose_wire_derive_input::string(meta, result, "name"));
                        goose_wire_derive_diagnostics::native_source(graph.error, meta, result);
                        return goose_wire_derive_input::ABSENT;
                    }
                    result = at;
                }
            }
            at = meta.tokens[at].next;
        }
    }
    if result == goose_wire_derive_input::ABSENT {
        fail(graph, meta, side, id, "missing/inaccessible callable or incompatible compiler argument/result/effect signature; export it with --callable", policy_token, record, named);
    }
    return result;
}
fn resolved_call(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32, encode: bool) -> u32 {
    let policy = graph.nodes[id].policy;
    let wire = wire_type(graph, meta, side, id, encode);
    let mode: u8 = if encode { 4 } else if caller_owned(graph, meta, side, id) { 3 } else if has(side, policy, "try_from") { 1 } else { 0 };
    return resolve(graph, meta, side, id, call_name(side, policy, encode), if encode { id } else { wire }, if encode { wire } else { id }, mode,
        call_token(side, policy, encode), graph.nodes[id].record, encode && goose_wire_derive_input::string(side, rule(side, policy, true), "ownership") != "copy");
}
fn getter_record(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32, field: u32) -> u32 {
    let fields = goose_wire_derive_input::member(side, graph.nodes[id].policy, "fields");
    let policy = goose_wire_derive_input::member(side, fields, goose_wire_derive_input::string(meta, field, "name"));
    let target, ok = goose_wire_derive_input::integer(meta, field, "type");
    let token = goose_wire_derive_input::member(side, policy, "getter");
    let site = if token != goose_wire_derive_input::ABSENT { token } else if policy != goose_wire_derive_input::ABSENT { policy } else { goose_wire_derive_input::member(side, graph.nodes[id].policy, "remote") };
    if !ok || target >= graph.nodes.len { fail(graph, meta, side, id, "remote field has no resolved compiler type", site, field); return goose_wire_derive_input::ABSENT; }
    return resolve(graph, meta, side, id, goose_wire_derive_input::text(side, token), id, target as u32, 2, site, field, true);
}
fn keys(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32, object: u32, allowed: const u8[:][:]) -> bool {
    if goose_wire_derive_input::kind(side, object) != goose_wire_model::MAP { return fail(graph, meta, side, id, "conversion/getter policy must be an object", object); }
    var at = object + 1;
    while at < side.tokens[object].next {
        if !goose_wire_derive_graph::charge(graph) { return false; }
        var found = false;
        for key in allowed { if goose_wire_derive_input::text(side, at) == key { found = true; } }
        if !found { return fail(graph, meta, side, id, "unknown conversion/getter policy key", at); }
        at = side.tokens[at + 1].next;
    }
    return true;
}
fn validate(graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) -> bool {
    for node, index in graph.nodes {
        let id = index as u32;
        let policy = node.policy;
        let field_policies = goose_wire_derive_input::member(side, policy, "fields");
        if !has(side, policy, "remote") && goose_wire_derive_input::kind(side, field_policies) == goose_wire_model::MAP {
            var field = field_policies + 1;
            while field < side.tokens[field_policies].next {
                if has(side, field + 1, "getter") { return fail(graph, meta, side, id, "getter requires an explicit remote surrogate mapping", goose_wire_derive_input::member(side, field + 1, "getter")); }
                field = side.tokens[field + 1].next;
            }
        }
        if !selected(side, policy) { continue; }
        if !node.reachable { return fail(graph, meta, side, id, "conversion target must be exported as a reachable --type root", policy); }
        if has(side, policy, "from") && has(side, policy, "try_from") { return fail(graph, meta, side, id, "from and try_from are mutually exclusive", goose_wire_derive_input::member(side, policy, "try_from")); }
        if has(side, policy, "remote") && (has(side, policy, "from") || has(side, policy, "try_from") || has(side, policy, "into")) { return fail(graph, meta, side, id, "remote conflicts with explicit directional conversions", goose_wire_derive_input::member(side, policy, "remote")); }
        if has(side, policy, "constructor") && !has(side, policy, "remote") { return fail(graph, meta, side, id, "constructor requires a remote surrogate type", goose_wire_derive_input::member(side, policy, "constructor")); }
        for key in ["transparent", "flatten", "default", "tag", "content", "untagged", "variants", "rename_all_fields"] {
            if has(side, policy, key) { return fail(graph, meta, side, id, "conversion conflicts with native construction/representation policies", goose_wire_derive_input::member(side, policy, key)); }
        }
        for encode in [true, false] {
            if !replaces(side, policy, encode) { continue; }
            let direction = if has(side, policy, "remote") { goose_wire_derive_input::member(side, policy, "remote") } else { rule(side, policy, encode) };
            if (encode && !node.serialize) || (!encode && !node.deserialize) {
                if has(side, policy, "remote") { continue; }
                return fail(graph, meta, side, id, "conversion configured for a disabled derive direction", direction);
            }
            let wire = wire_type(graph, meta, side, id, encode);
            if wire >= graph.nodes.len || wire == id { return fail(graph, meta, side, id, "conversion needs a distinct reachable compiler wire type; export it with --type", direction); }
            let wire_record = graph.nodes[wire].record;
            let placement = goose_wire_derive_input::string(meta, wire_record, "placement");
            if placement == "root" || placement == "resizable" {
                return fail(graph, meta, side, id, "conversion surrogate requires fixed/frozen storage; root/resizable wire storage needs a caller-owned construction plan", direction);
            }
            var dependency = wire;
            var steps: i64 = 0;
            while dependency < graph.nodes.len && replaces(side, graph.nodes[dependency].policy, encode) {
                if !goose_wire_derive_graph::charge(graph) { return false; }
                if dependency == id || steps >= graph.nodes.len { return fail(graph, meta, side, id, "directional conversion dependency cycle", direction); }
                dependency = wire_type(graph, meta, side, dependency, encode);
                steps++;
            }
            if !has(side, policy, "remote") {
                let object = rule(side, policy, encode);
                if !keys(graph, meta, side, id, object, ["type", "callable", "ownership", "fidelity"]) { return false; }
                let ownership = goose_wire_derive_input::string(side, object, "ownership");
                if has(side, object, "ownership") && (!encode || (ownership != "borrow" && ownership != "copy")) { return fail(graph, meta, side, id, "only into accepts ownership borrow or copy", goose_wire_derive_input::member(side, object, "ownership")); }
                let fidelity = goose_wire_derive_input::string(side, object, "fidelity");
                if has(side, object, "fidelity") && fidelity != "exact" && fidelity != "approximate" && fidelity != "opaque" { return fail(graph, meta, side, id, "conversion fidelity must be exact, approximate or opaque", goose_wire_derive_input::member(side, object, "fidelity")); }
                if resolved_call(graph, meta, side, id, encode) == goose_wire_derive_input::ABSENT { return false; }
            } else if encode {
                if goose_wire_derive_input::string(meta, wire_record, "kind") != "struct" { return fail(graph, meta, side, id, "remote wire type must be a struct with getter-addressable fields", direction); }
                if replaces(side, graph.nodes[wire].policy, true) || goose_wire_derive_builtin::is_builtin(meta, wire_record) {
                    return fail(graph, meta, side, id, "remote getters require a structural surrogate; use into for a converted or builtin surrogate", direction);
                }
                let fields = goose_wire_derive_input::member(meta, wire_record, "fields");
                var at = fields + 1;
                while at < meta.tokens[fields].next {
                    if !goose_wire_derive_input::truth(meta, at, "padding") && getter_record(graph, meta, side, id, at) == goose_wire_derive_input::ABSENT { return false; }
                    at = meta.tokens[at].next;
                }
                let configured = goose_wire_derive_input::member(side, policy, "fields");
                if configured != goose_wire_derive_input::ABSENT {
                    if goose_wire_derive_input::kind(side, configured) != goose_wire_model::MAP { return fail(graph, meta, side, id, "remote getter fields must be an object", configured); }
                    var entry = configured + 1;
                    while entry < side.tokens[configured].next {
                        var found = false;
                        var field = fields + 1;
                        while field < meta.tokens[fields].next {
                            if goose_wire_derive_input::string(meta, field, "name") == goose_wire_derive_input::text(side, entry) && !goose_wire_derive_input::truth(meta, field, "padding") { found = true; }
                            field = meta.tokens[field].next;
                        }
                        if !found { return fail(graph, meta, side, id, "getter policy names a missing remote surrogate field", entry); }
                        if !keys(graph, meta, side, id, entry + 1, ["getter"]) { return false; }
                        entry = side.tokens[entry + 1].next;
                    }
                }
            } else if resolved_call(graph, meta, side, id, false) == goose_wire_derive_input::ABSENT { return false; }
        }
    }
    return true;
}
// Called instead of structural dependency traversal for a replaced direction.
fn requirements(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32, pending: u32[>..<]&) -> bool {
    let node = graph.nodes[id];
    for encode in [true, false] {
        if !(if encode { node.encode_needed } else { node.decode_needed }) || !replaces(side, node.policy, encode) { continue; }
        let wire = wire_type(graph, meta, side, id, encode);
        if wire >= graph.nodes.len { return fail(graph, meta, side, id, "conversion dependency has no resolved wire identity", graph.nodes[id].policy); }
        if !goose_wire_derive_builtin::require_child(graph, wire, encode, pending) { return false; }
    }
    return true;
}
fn name(out: u8[>..]&, meta: goose_wire_tape::DocumentOwner&, callable: u32) { out.append(goose_wire_derive_input::string(meta, callable, "name")); }
// Getter expression hook for integrators that already own struct emission.
fn getter(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32, field: u32, base: const u8[:]) -> bool {
    let callable = getter_record(graph, meta, side, id, field);
    if callable == goose_wire_derive_input::ABSENT { return false; }
    name(out, meta, callable); out.push('('); out.append(base); out.push(')');
    return true;
}
// Expression-only getter callers emit this immediately before evaluating the
// getter; keeping the guard separate preserves reference-valued expressions.
fn callback_guard(out: u8[>..]&, read: bool = false, indent: const u8[:] = "    ") {
    out.append(indent);
    out.append("if !goose_wire_workspace::test_failure(ws, goose_wire_model::TestFailurePoint.Conversion, 0) { ");
    out.append(if read { "Failure();" } else { "return false;" });
    out.append(" }\n");
}
fn reference_result(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, callable: u32) -> bool {
    let result = item_type(graph, meta, callable, "results", 0);
    return result < graph.nodes.len && goose_wire_derive_input::string(meta, graph.nodes[result].record, "kind") == "reference";
}
fn writer(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32) -> bool {
    let policy = graph.nodes[id].policy;
    let wire = wire_type(graph, meta, side, id, true);
    if !has(side, policy, "remote") {
        let callable = resolved_call(graph, meta, side, id, true);
        if callable == goose_wire_derive_input::ABSENT { return false; }
        callback_guard(out);
        out.append(if reference_result(graph, meta, callable) { "    let surrogate .= " } else { "    let surrogate = " });
        name(out, meta, callable); out.append("(");
        if goose_wire_derive_input::string(side, rule(side, policy, true), "ownership") == "copy" { out.append("copy(value)"); }
        else { out.append("value"); }
        out.append(");\n");
    } else {
        var shape_index = goose_wire_derive_input::ABSENT;
        for item, index in plan.shapes { if item.type_id == wire && item.variant < 0 { shape_index = index as u32; } }
        if shape_index == goose_wire_derive_input::ABSENT { return fail(graph, meta, side, id, "remote surrogate has no resolved struct construction plan", goose_wire_derive_input::member(side, policy, "remote")); }
        let shape = plan.shapes[shape_index];
        let flattened = goose_wire_derive_flatten::has_fields(plan, shape_index);
        let tracked = flattened && goose_wire_derive_flatten::has_map(plan, graph, meta, shape_index);
        if flattened { out.append("    var flags: bool[>..] = [];\n    defer ws.accounting.scratch_bytes -= flags.len as u64;\n"); }
        let tagged = goose_wire_derive_struct_tag::selected(meta, side, graph.nodes[wire]);
        out.append(if tagged { "    var count: u64 = 1;\n" } else { "    var count: u64 = 0;\n" });
        for i in shape.field_count {
            let field = plan.fields[shape.field_start + i];
            if !field.serialize { continue; }
            let callable = getter_record(graph, meta, side, id, field.record);
            if callable == goose_wire_derive_input::ABSENT { return false; }
            goose_wire_derive_source_map::marker(out, field.record);
            format(out, "    let remote_path_", i, " = ws.path.len;\n    if !model_path(ws, goose_wire_error::SegmentKind.Field, ", field.index, ", ");
            goose_wire_derive_input::literal(out, goose_wire_derive_input::string(meta, field.record, "name"));
            format(out, ") { return false; }\n    defer model_path_pop(ws, remote_path_", i, ");\n");
            callback_guard(out);
            format(out, "    let remote_", i, if reference_result(graph, meta, callable) { " .= " } else { " = " });
            name(out, meta, callable); out.append("(value)");
            out.append(";\n");
            let predicate = goose_wire_derive_input::string(side, field.policy, "skip_serializing_if");
            if predicate.len != 0 {
                callback_guard(out);
                format(out, "    let omit_", i, " = "); out.append(predicate); format(out, "(remote_", i, ");\n");
            }
            format(out, "    let emit_", i, " = ");
            if field.presence {
                format(out, "presence_present_", field.type_id, "(remote_", i, ")");
                if predicate.len != 0 { out.append(" && "); }
            }
            if predicate.len != 0 { format(out, "!omit_", i); }
            else if !field.presence { out.append("true"); }
            format(out, ";\n    if emit_", i, " {\n");
            if !field.flatten { out.append("        let add: u64 = 1;\n"); }
            else if goose_wire_derive_flatten::map(meta, graph.nodes[field.type_id].record) {
                format(out, "        let add = remote_", i, ".entries.len as u64;\n");
            } else {
                format(out, "        let add, counted = flat_count_", goose_wire_derive_flatten::child_shape(plan, field), "(remote_", i, ", ws, flags);\n        if !counted { return false; }\n");
                if goose_wire_derive_struct_tag::selected(meta, side, graph.nodes[field.type_id]) {
                    out.append("        if count >= ws.limits.members { return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, \"flattened remote tag exceeds the member budget\"); }\n        count++;\n");
                }
            }
            out.append("        if !goose_wire_model::within(count, add, ws.limits.members) { return goose_wire_workspace::fail(ws, goose_wire_error::Category.LimitExceeded, 0, \"flattened remote field count exceeded\"); }\n        count += add;\n    }\n");
            // Eager success-pop preserves the captured value's outer scope.
            format(out, "    model_path_pop(ws, remote_path_", i, ");\n");
        }
        if !shape.transparent {
            format(out, "    let token = goose_wire_encode::position(doc);\n    if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::STRUCT, true, count, 0) { return false; }\n    if !goose_wire_encode::typed_identity(doc, ws, token, model_type_", wire, ", ");
            let spelling = goose_wire_derive_policy::directional(side, graph.nodes[wire].policy, "rename", true);
            goose_wire_derive_input::literal(out, if goose_wire_derive_policy::specified(side, graph.nodes[wire].policy, "rename", true) { spelling } else { goose_wire_derive_input::string(meta, graph.nodes[wire].record, "origin") });
            out.append(", \"\") { return false; }\n");
        }
        if flattened { out.append("    var flag_index: i64 = 0;\n"); }
        if tracked { out.append("    var names = goose_wire_capture::OutputNames {};\n    defer goose_wire_capture::release_names(names, ws);\n"); }
        if tagged { goose_wire_derive_struct_tag::flat_write(out, graph, plan, meta, side, wire, tracked); }
        for i in shape.field_count {
            let field = plan.fields[shape.field_start + i];
            if !field.serialize { continue; }
            goose_wire_derive_source_map::marker(out, field.record);
            format(out, "    if emit_", i, " {\n");
            format(out, "        let path_mark = ws.path.len;\n        if !model_path(ws, goose_wire_error::SegmentKind.Field, ", field.index, ", ");
            goose_wire_derive_input::literal(out, goose_wire_derive_input::string(meta, field.record, "name"));
            out.append(") { return false; }\n        defer model_path_pop(ws, path_mark);\n");
            if field.flatten {
                if goose_wire_derive_flatten::map(meta, graph.nodes[field.type_id].record) {
                    let types = goose_wire_derive_builtin::map_types(graph, meta, field.type_id);
                    let text = goose_wire_derive_builtin::semantic_kind(meta, graph.nodes[types.key].record) == goose_wire_model::TEXT;
                    format(out, "        for &entry, index in remote_", i, ".entries {\n            let key_mark = ws.path.len;\n            if !model_path(ws, goose_wire_error::SegmentKind.Key, index as u64, ");
                    out.append(if text { "entry.key.bytes" } else { "\"\"" });
                    out.append(") { return false; }\n            defer model_path_pop(ws, key_mark);\n");
                    if tracked && text { out.append("            if !flat_name(names, entry.key.bytes, ws) { return false; }\n"); }
                    format(out, "            if !write_", types.key, "(doc, ws, entry.key) || !write_", types.value, "(doc, ws, entry.value) { return false; }\n        }\n");
                } else {
                    if goose_wire_derive_struct_tag::selected(meta, side, graph.nodes[field.type_id]) {
                        goose_wire_derive_struct_tag::flat_write(out, graph, plan, meta, side, field.type_id, tracked);
                    }
                    format(out, "        if !flat_emit_", goose_wire_derive_flatten::child_shape(plan, field), if tracked { "_tracked" } else { "" }, "(doc, ws, remote_", i, ", flags, flag_index");
                    if tracked { out.append(", names"); }
                    out.append(") { return false; }\n");
                }
                out.append("    }\n");
                continue;
            }
            if tracked {
                out.append("        if !flat_name(names, ");
                goose_wire_derive_input::literal(out, goose_wire_derive_policy::span(plan, field.output_start, field.output_size));
                out.append(", ws) { return false; }\n");
            }
            if !shape.transparent {
                out.append("        if !goose_wire_encode::text(doc, ws, ");
                goose_wire_derive_input::literal(out, goose_wire_derive_policy::span(plan, field.output_start, field.output_size));
                out.append(") { return false; }\n");
            }
            let hook = goose_wire_derive_policy::hook(side, field.policy, "serialize_with");
            if hook.len != 0 { callback_guard(out, false, "        "); }
            out.append("        if !");
            let field_wire = goose_wire_derive_input::string(side, field.policy, "wire");
            if hook.len != 0 { out.append(hook); }
            else if field_wire.len != 0 { out.append("goose_wire_encode::"); out.append(field_wire); }
            else { format(out, "write_", field.type_id); }
            format(out, "(doc, ws, remote_", i, ") { ");
            if hook.len != 0 { out.append("if ws.error.category == goose_wire_error::Category.None { goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"remote custom serializer returned false without a diagnostic\"); } "); }
            out.append("return false; }\n    }\n");
        }
        goose_wire_derive_source_map::marker(out, graph.nodes[id].record);
        out.append(if shape.transparent { "    return true;\n" } else { "    return goose_wire_encode::end_compound(doc, ws);\n" });
        return true;
    }
    format(out, "    return write_", wire, "(doc, ws, surrogate);\n");
    return true;
}
// Positional and descriptor-directed RON readers restore delegated NEWTYPEs.
// Named projections can erase that boundary. Consume the wrapper exactly once;
// an unwrapped surrogate can reuse the current cursor without opening a child.
fn delegated_index(out: u8[>..]&, failure: const u8[:] = "Failure", surrogate: bool = false) {
    out.append("    var delegated_index = cursor.value.index;\n    if goose_wire_model::positional_variants(cursor.value.owner.format) || cursor.value.owner.format == goose_wire_model::Format.RON {\n        let wrapper, wrapper_ok = goose_wire_decode::peek(cursor, ws);\n        if !wrapper_ok { ");
    out.append(failure); out.append("(); }\n        if wrapper.kind == goose_wire_model::NEWTYPE {\n            if wrapper.c != 1 { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"delegated newtype requires exactly one value\"); ");
    out.append(failure); out.append("(); }\n            delegated_index++;\n        }\n    }\n    if ");
    if surrogate { out.append("delegated_index != cursor.value.index && "); }
    out.append("!goose_wire_decode::consume(cursor, ws) { "); out.append(failure); out.append("(); }\n");
}
fn read_surrogate(out: u8[>..]&, wire: u32, failure: const u8[:] = "Failure") {
    delegated_index(out, failure, true);
    format(out, "    let wire_cursor = if delegated_index == cursor.value.index { cursor } else { field_cursor(cursor, ws, delegated_index, ", failure, ") };\n    let surrogate = read_", wire, "(wire_cursor, ws, borrowing, ", failure, ");\n");
}
fn reader(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32) -> bool {
    if caller_owned(graph, meta, side, id) { return fail(graph, meta, side, id, "caller-owned conversion cannot be emitted as an ordinary value reader", call_token(side, graph.nodes[id].policy, false)); }
    let callable = resolved_call(graph, meta, side, id, false);
    if callable == goose_wire_derive_input::ABSENT { return false; }
    read_surrogate(out, wire_type(graph, meta, side, id, false));
    callback_guard(out, true);
    if !has(side, graph.nodes[id].policy, "try_from") { out.append("    return "); name(out, meta, callable); out.append("(surrogate);\n"); return true; }
    out.append("    let converted = "); name(out, meta, callable); out.append("(surrogate);\n    match converted {\n        None => { goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, ");
    var message: u8[>..] = [];
    message.append("checked conversion rejected input: "); name(message, meta, callable);
    goose_wire_derive_input::literal(out, message); out.append("); Failure(); },\n        Some");
    let result = item_type(graph, meta, callable, "results", 0);
    out.append(if goose_wire_derive_input::string(meta, graph.nodes[result].record, "storage") == "variable" { " &payload" } else { " payload" });
    out.append(" => { return copy(payload.value); },\n    }\n");
    return true;
}
// Body of read_owner_N<Failure>(cursor,ws,target:T&,borrowing:Context). The target is supplied by
// the caller and failure has explicit partial-update semantics, never an owned
// outcome containing a root. The constructor is invoked exactly once.
fn owner_reader(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32) -> bool {
    if !caller_owned(graph, meta, side, id) { return fail(graph, meta, side, id, "owner reader requires root/resizable conversion target", call_token(side, graph.nodes[id].policy, false)); }
    let callable = resolved_call(graph, meta, side, id, false);
    if callable == goose_wire_derive_input::ABSENT { return false; }
    if (graph.nodes[id].ownership & 6) == 0 {
        // As for ordinary owned conversion results, borrowed surrogate storage
        // is temporary when the actual native target cannot retain views.
        // Unwind constructor/surrogate locals before closing that wire scope.
        goose_wire_derive_borrowed::result_components_snapshot(out, "wire_components_mark");
        out.append("    let wire_result_mark = ws.accounting.result_bytes;\n    let wire_retention, wire_ready = goose_wire_borrowed::checkpoint(borrowing, ws);\n    if !wire_ready { Failure(); }\n    fn construct_wire() -> bool {\n    fn wire_failed() { return false from construct_wire; }\n");
        read_surrogate(out, wire_type(graph, meta, side, id, false), "wire_failed");
        callback_guard(out);
        out.append("    if !");
        name(out, meta, callable);
        out.append("(target, surrogate) { goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, \"caller-owned constructor rejected input; target may be partially updated\"); return false; }\n    return true;\n    }\n    let constructed = construct_wire();\n    let wire_restored = goose_wire_borrowed::rollback(borrowing, wire_retention, ws);\n");
        goose_wire_derive_borrowed::result_components_rollback(out, "wire_components_mark", "Failure();");
        out.append("    if ws.accounting.result_bytes < wire_result_mark { goose_wire_workspace::fail(ws, goose_wire_error::Category.InternalInvariant, 0, \"constructor wire result accounting crossed its scope\"); Failure(); }\n    let wire_released = goose_wire_workspace::release_result(ws, ws.accounting.result_bytes - wire_result_mark, 0);\n    if !wire_restored || !wire_released || !constructed { Failure(); }\n    return true;\n");
        return true;
    }
    read_surrogate(out, wire_type(graph, meta, side, id, false));
    callback_guard(out, true);
    out.append("    if !");
    name(out, meta, callable); out.append("(target, surrogate) { goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, \"caller-owned constructor rejected input; target may be partially updated\"); Failure(); }\n    return true;\n");
    return true;
}
fn descriptor(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32, encode: bool) -> Direction {
    if (encode && !graph.nodes[id].serialize) || (!encode && !graph.nodes[id].deserialize) {
        return Direction {};
    }
    let policy = graph.nodes[id].policy;
    var result = Direction { wire_type: wire_type(graph, meta, side, id, encode), caller_owned: !encode && caller_owned(graph, meta, side, id) };
    if result.wire_type == goose_wire_derive_input::ABSENT { return result; }
    let fidelity = goose_wire_derive_input::string(side, rule(side, policy, encode), "fidelity");
    result.fidelity = if fidelity == "exact" { 0 } else if fidelity == "approximate" { 1 } else { 2 };
    if !encode || !has(side, policy, "remote") {
        let callable = resolved_call(graph, meta, side, id, encode);
        if callable == goose_wire_derive_input::ABSENT { return result; }
        let identity, ok = goose_wire_derive_input::integer(meta, callable, "id");
        if ok { result.callable_id = identity as u32 + 1; }
        result.replayable = goose_wire_derive_input::string(side, goose_wire_derive_input::member(side, 0, "effects"), goose_wire_derive_input::string(meta, callable, "name")) == "replayable";
    }
    return result;
}
// Integrate into untagged replay traversal, then traverse the returned wire
// dependency rather than native fields. A contextual effect is never replayed.
fn replayable(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32) -> bool {
    if !replaces(side, graph.nodes[id].policy, false) { return true; }
    if caller_owned(graph, meta, side, id) { return fail(graph, meta, side, id, "caller-owned construction cannot participate in speculative enum replay", call_token(side, graph.nodes[id].policy, false)); }
    if descriptor(graph, meta, side, id, false).replayable { return true; }
    return fail(graph, meta, side, id, "speculative conversion requires an explicit replayable effect declaration", call_token(side, graph.nodes[id].policy, false));
}
