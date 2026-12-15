namespace goose_wire_derive_enums;
import std;
import .input;
import .graph;
import .policy;
import .emit;
import .builtin;
import .conversion;
import .composition;
import .source_map;
import .diagnostics;
import .borrowed;
import goose_wire.model;
import goose_wire.schema;
import goose_wire.descriptor;
import goose_wire.tape;

fn selected(side: goose_wire_tape::DocumentOwner&, policy: u32) -> bool {
    return true;
}
fn identifier(side: goose_wire_tape::DocumentOwner&, policy: u32) -> bool {
    return goose_wire_derive_input::truth(side, policy, "field_identifier") ||
           goose_wire_derive_input::truth(side, policy, "variant_identifier");
}
fn enabled(side: goose_wire_tape::DocumentOwner&, policy: u32, encode: bool) -> bool {
    return !goose_wire_derive_input::truth(side, policy, "skip") &&
           !goose_wire_derive_input::truth(side, policy, if encode { "skip_serializing" } else { "skip_deserializing" });
}
fn speculative(side: goose_wire_tape::DocumentOwner&, node: goose_wire_derive_graph::Node,
               shape: goose_wire_derive_policy::Shape) -> bool {
    return goose_wire_derive_input::truth(side, node.policy, "untagged") ||
           goose_wire_derive_input::truth(side, shape.policy, "untagged");
}
fn trials(plan: goose_wire_derive_policy::Plan&, side: goose_wire_tape::DocumentOwner&, id: u32) -> bool {
    for shape in plan.shapes {
        if shape.type_id == id && enabled(side, shape.policy, false) &&
           goose_wire_derive_input::truth(side, shape.policy, "untagged") { return true; }
    }
    return false;
}
// 0 = exact, 1 = approximate, 2 = opaque. Identifier integer alternatives and mixed wire
// representations cannot be expressed by the runtime EnumShape metadata.
fn schema_fidelity(side: goose_wire_tape::DocumentOwner&, policy: u32, encode: bool) -> u8 {
    if identifier(side, policy) { return 2; }
    var fidelity: u8 = 0;
    let variants = goose_wire_derive_input::member(side, policy, "variants");
    if goose_wire_derive_input::kind(side, variants) == goose_wire_model::MAP {
        var at = variants + 1;
        while at < side.tokens[variants].next {
            let value = at + 1;
            if enabled(side, value, encode) && goose_wire_derive_input::truth(side, value, "untagged") { return 2; }
            if enabled(side, value, encode) && goose_wire_derive_policy::hook(side, value, if encode { "serialize_with" } else { "deserialize_with" }).len != 0 {
                let declared = goose_wire_derive_input::string(side, goose_wire_derive_policy::registration(side, value), "fidelity");
                if declared == "approximate" { fidelity = 1; }
                else if declared != "exact" { return 2; }
            }
            at = side.tokens[value].next;
        }
    }
    return fidelity;
}
// Descriptor emission uses native variant payload descriptors; only the wire
// mapping changes. Preserve this mapping when serializing schema options.
fn mapping(side: goose_wire_tape::DocumentOwner&, policy: u32, id: u32) -> goose_wire_schema::EnumMapping {
    let untagged = goose_wire_derive_input::truth(side, policy, "untagged");
    let tagged = goose_wire_derive_input::member(side, policy, "tag") != goose_wire_derive_input::ABSENT;
    let adjacent = goose_wire_derive_input::member(side, policy, "content") != goose_wire_derive_input::ABSENT;
    var result = goose_wire_schema::EnumMapping { id,
        if untagged { goose_wire_schema::EnumShape.Untagged } else if adjacent { goose_wire_schema::EnumShape.Adjacent }
        else if tagged { goose_wire_schema::EnumShape.Internal } else { goose_wire_schema::EnumShape.External } };
    if tagged { result.tag.append(goose_wire_derive_input::string(side, policy, "tag")); }
    if adjacent { result.content.append(goose_wire_derive_input::string(side, policy, "content")); }
    return result;
}
fn declared_helper(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&,
                   record: u32, name: const u8[:]) -> bool {
    let fields = goose_wire_derive_input::member(meta, record, "fields");
    if goose_wire_derive_input::kind(meta, fields) != goose_wire_model::SEQUENCE { return false; }
    var at = fields + 1;
    while at < meta.tokens[fields].next {
        if !goose_wire_derive_graph::charge(graph) { return false; }
        let declared = goose_wire_derive_input::member(meta, at, "default");
        if goose_wire_derive_input::string(meta, declared, "helper_name") == name { return true; }
        at = meta.tokens[at].next;
    }
    return false;
}
fn exported(graph: goose_wire_derive_graph::Graph&,
            meta: goose_wire_tape::DocumentOwner&, name: const u8[:]) -> bool {
    let all = goose_wire_derive_input::member(meta, 0, "callables");
    if goose_wire_derive_input::kind(meta, all) == goose_wire_model::SEQUENCE {
        var at = all + 1;
        while at < meta.tokens[all].next {
            if !goose_wire_derive_graph::charge(graph) { return false; }
            if goose_wire_derive_input::string(meta, at, "name") == name { return true; }
            at = meta.tokens[at].next;
        }
    }
    for node in graph.nodes {
        if !goose_wire_derive_graph::charge(graph) { return false; }
        if declared_helper(graph, meta, node.record, name) { return true; }
        let variants = goose_wire_derive_input::member(meta, node.record, "variants");
        if goose_wire_derive_input::kind(meta, variants) != goose_wire_model::SEQUENCE { continue; }
        var at = variants + 1;
        while at < meta.tokens[variants].next {
            if declared_helper(graph, meta, at, name) { return true; }
            at = meta.tokens[at].next;
        }
    }
    return false;
}
fn replayable(graph: goose_wire_derive_graph::Graph&, side: goose_wire_tape::DocumentOwner&, name: const u8[:]) -> bool {
    if name.len == 0 { return true; }
    let effects = goose_wire_derive_input::member(side, 0, "effects");
    let effect = goose_wire_derive_input::string(side, effects, name);
    if effect == "replayable" { return true; }
    if effect == "transactional" { return goose_wire_derive_graph::fail(graph, "untagged transactional defaults/hooks require a custom enum decoder with transaction callbacks"); }
    return goose_wire_derive_graph::fail(graph, "untagged defaults/hooks require an explicit replayable effect; contextual or undeclared effects cannot be speculated");
}
fn replay_defaults(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, root: u32) -> bool {
    var pending: u32[>..] = [root];
    var seen: bool[>..] = [];
    seen.resize(graph.nodes.len, false);
    seen[root] = true;
    var position: i64 = 0;
    while position < pending.len {
        if !goose_wire_derive_graph::charge(graph) { return false; }
        let id = pending[position]; position++;
        let record = graph.nodes[id].record;
        let kind = goose_wire_derive_input::string(meta, record, "kind");
        if kind == "array" {
            if goose_wire_derive_input::string(meta, record, "array_kind") != "fixed" { continue; }
            let child, ok = goose_wire_derive_input::integer(meta, record, "element");
            if !ok { return goose_wire_derive_graph::fail(graph, "native array default has no resolved element"); }
            if !seen[child] { seen[child] = true; pending.push(child as u32); }
            continue;
        }
        var fields = goose_wire_derive_input::member(meta, record, "fields");
        if kind == "enum" {
            let variants = goose_wire_derive_input::member(meta, record, "variants");
            if meta.tokens[variants].c == 0 { return goose_wire_derive_graph::fail(graph, "an empty enum has no native default"); }
            fields = goose_wire_derive_input::member(meta, variants + 1, "fields");
        }
        if fields == goose_wire_derive_input::ABSENT { continue; }
        var field = fields + 1;
        while field < meta.tokens[fields].next {
            if !goose_wire_derive_input::truth(meta, field, "padding") {
                let declared = goose_wire_derive_input::member(meta, field, "default");
                if goose_wire_derive_input::kind(meta, declared) == goose_wire_model::MAP {
                    if !replayable(graph, side, goose_wire_derive_input::string(meta, declared, "helper_name")) { return false; }
                } else {
                    let child, ok = goose_wire_derive_input::integer(meta, field, "type");
                    if !ok { return goose_wire_derive_graph::fail(graph, "native field default has no resolved type"); }
                    if !seen[child] { seen[child] = true; pending.push(child as u32); }
                }
            }
            field = meta.tokens[field].next;
        }
    }
    return true;
}
fn replay_graph(graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
                meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, root: u32,
                composed: bool[>..]&) -> bool {
    var pending: u32[>..] = [root];
    var seen: bool[>..] = [];
    seen.resize(graph.nodes.len, false);
    seen[root] = true;
    var at: i64 = 0;
    while at < pending.len {
        if !goose_wire_derive_graph::charge(graph) { return false; }
        let id = pending[at]; at++;
        let node = graph.nodes[id];
        let kind = goose_wire_derive_input::string(meta, node.record, "kind");
        if goose_wire_derive_conversion::replaces(side, node.policy, false) {
            if !goose_wire_derive_conversion::replayable(graph, meta, side, id) { return goose_wire_derive_graph::fail(graph, "untagged conversion requires explicitly replayable effects"); }
            let wire = goose_wire_derive_conversion::wire_type(graph, meta, side, id, false);
            if !seen[wire] { seen[wire] = true; pending.push(wire); }
            continue;
        }
        if (kind == "struct" || kind == "enum") && !goose_wire_derive_builtin::is_builtin(meta, node.record) {
            for shape in plan.shapes {
                if shape.type_id != id || (kind == "enum" && !enabled(side, shape.policy, false)) { continue; }
                let variant_hook = goose_wire_derive_policy::hook(side, shape.policy, "deserialize_with");
                if variant_hook.len != 0 {
                    if !replayable(graph, side, variant_hook) { return false; }
                    continue;
                }
                if !replayable(graph, side, goose_wire_derive_input::string(side, shape.policy, "default")) { return false; }
                if goose_wire_derive_input::truth(side, shape.policy, "default") && !replay_defaults(graph, meta, side, id) { return false; }
                for i in shape.field_count {
                    let field = plan.fields[shape.field_start + i];
                    let factory = goose_wire_derive_input::string(side, field.policy, "default");
                    let declared = goose_wire_derive_input::member(meta, field.record, "default");
                    if !field.container_default && !replayable(graph, side, if factory.len != 0 { factory } else { goose_wire_derive_input::string(meta, declared, "helper_name") }) { return false; }
                    if goose_wire_derive_input::truth(side, field.policy, "default") && goose_wire_derive_input::kind(meta, declared) != goose_wire_model::MAP {
                        let registered = goose_wire_derive_input::string(side, graph.nodes[field.type_id].policy, "default");
                        if registered.len != 0 { if !replayable(graph, side, registered) { return false; } }
                        else if !replay_defaults(graph, meta, side, field.type_id) { return false; }
                    }
                    if !field.deserialize { continue; }
                    if goose_wire_derive_composition::selected(side, field.policy) {
                        if composed.len == 0 { composed.resize(plan.fields.len, false); }
                        composed[shape.field_start + i] = true;
                        if !goose_wire_derive_composition::replay_dependencies(graph, meta, side, field, pending, seen) { return false; }
                        continue;
                    }
                    let hook = goose_wire_derive_policy::hook(side, field.policy, "deserialize_with");
                    if !replayable(graph, side, hook) { return false; }
                    if hook.len == 0 && goose_wire_derive_input::string(side, field.policy, "wire").len == 0 && !seen[field.type_id] {
                        seen[field.type_id] = true; pending.push(field.type_id);
                    }
                }
            }
        } else {
            for i in node.edge_count {
                let child = graph.edges[node.edge_start + i];
                if !seen[child] { seen[child] = true; pending.push(child); }
            }
        }
    }
    return true;
}
fn validate(graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
            meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) -> bool {
    let effects = goose_wire_derive_input::member(side, 0, "effects");
    if effects != goose_wire_derive_input::ABSENT {
        if goose_wire_derive_input::kind(side, effects) != goose_wire_model::MAP { return goose_wire_derive_graph::fail(graph, "effects must be an object keyed by compiler-exported qualified callable/helper names"); }
        var at = effects + 1;
        while at < side.tokens[effects].next {
            let name = goose_wire_derive_input::text(side, at);
            let effect = goose_wire_derive_input::text(side, at + 1);
            if !goose_wire_derive_input::identifier(name, true) || !exported(graph, meta, name) { return goose_wire_derive_graph::fail(graph, "effect declaration names a callable/helper absent from compiler metadata"); }
            if effect != "replayable" && effect != "contextual" && effect != "transactional" { return goose_wire_derive_graph::fail(graph, "effect must be replayable, contextual or transactional"); }
            at = side.tokens[at + 1].next;
        }
    }
    var composed: bool[>..] = [];
    for node, id in graph.nodes {
        if !node.reachable { continue; }
        let kind = goose_wire_derive_input::string(meta, node.record, "kind");
        let identifiers = identifier(side, node.policy);
        if identifiers && kind != "enum" { return goose_wire_derive_graph::fail(graph, "identifier policies require an enum"); }
        var fallback = false;
        var trailing = false;
        for shape in plan.shapes {
            if shape.type_id != id as u32 { continue; }
            let unit = goose_wire_derive_input::string(meta, shape.record, "payload") == "unit";
            for key in ["other", "untagged", "skip", "skip_serializing", "skip_deserializing"] {
                let value = goose_wire_derive_input::member(side, shape.policy, key);
                if value != goose_wire_derive_input::ABSENT && goose_wire_derive_input::kind(side, value) != goose_wire_model::BOOL { return goose_wire_derive_graph::fail(graph, "variant selection policies must be boolean"); }
            }
            let trial = goose_wire_derive_input::truth(side, shape.policy, "untagged");
            if trailing && !trial { return goose_wire_derive_graph::fail(graph, "untagged variants must be trailing in declaration order"); }
            trailing = trailing || trial;
            if identifiers && !unit { return goose_wire_derive_graph::fail(graph, "identifier enum variants must be unit variants"); }
            if goose_wire_derive_input::truth(side, shape.policy, "other") {
                if fallback { return goose_wire_derive_graph::fail(graph, "other fallback must be unique"); }
                fallback = true;
                if !unit || !enabled(side, shape.policy, false) || trial ||
                   goose_wire_derive_input::truth(side, node.policy, "untagged") {
                    return goose_wire_derive_graph::fail(graph, "other fallback requires a deserializable tagged unit variant");
                }
                if !identifiers && goose_wire_derive_input::member(side, node.policy, "tag") == goose_wire_derive_input::ABSENT {
                    return goose_wire_derive_graph::fail(graph, "other fallback requires an identifier, internally tagged or adjacently tagged enum");
                }
            }
        }
        for key in ["field_identifier", "variant_identifier"] {
            let value = goose_wire_derive_input::member(side, node.policy, key);
            if value != goose_wire_derive_input::ABSENT && goose_wire_derive_input::kind(side, value) != goose_wire_model::BOOL { return goose_wire_derive_graph::fail(graph, "identifier policies must be boolean"); }
        }
        if goose_wire_derive_input::truth(side, node.policy, "field_identifier") && goose_wire_derive_input::truth(side, node.policy, "variant_identifier") { return goose_wire_derive_graph::fail(graph, "field_identifier conflicts with variant_identifier"); }
        if identifiers && (goose_wire_derive_input::member(side, node.policy, "tag") != goose_wire_derive_input::ABSENT ||
            goose_wire_derive_input::member(side, node.policy, "content") != goose_wire_derive_input::ABSENT ||
            goose_wire_derive_input::truth(side, node.policy, "untagged") || trailing) { return goose_wire_derive_graph::fail(graph, "identifier policies conflict with tagged or untagged representations"); }
        if trailing && node.decode_needed && !replay_graph(graph, plan, meta, side, id as u32, composed) { return false; }
        let tag_at = goose_wire_derive_input::member(side, node.policy, "tag");
        let content_at = goose_wire_derive_input::member(side, node.policy, "content");
        let untagged_at = goose_wire_derive_input::member(side, node.policy, "untagged");
        if tag_at == goose_wire_derive_input::ABSENT && content_at == goose_wire_derive_input::ABSENT && untagged_at == goose_wire_derive_input::ABSENT { continue; }
        if goose_wire_derive_input::string(meta, node.record, "kind") == "struct" && tag_at != goose_wire_derive_input::ABSENT &&
           content_at == goose_wire_derive_input::ABSENT && untagged_at == goose_wire_derive_input::ABSENT { continue; }
        if goose_wire_derive_input::string(meta, node.record, "kind") != "enum" { return goose_wire_derive_graph::fail(graph, "tag/content/untagged policies require an enum"); }
        if (tag_at != goose_wire_derive_input::ABSENT && goose_wire_derive_input::kind(side, tag_at) != goose_wire_model::TEXT) ||
           (content_at != goose_wire_derive_input::ABSENT && goose_wire_derive_input::kind(side, content_at) != goose_wire_model::TEXT) ||
           (untagged_at != goose_wire_derive_input::ABSENT && goose_wire_derive_input::kind(side, untagged_at) != goose_wire_model::BOOL) { return goose_wire_derive_graph::fail(graph, "tag/content must be strings and untagged must be boolean"); }
        let tag = goose_wire_derive_input::text(side, tag_at);
        let content = goose_wire_derive_input::text(side, content_at);
        let untagged = goose_wire_derive_input::truth(side, node.policy, "untagged");
        if content_at != goose_wire_derive_input::ABSENT && tag_at == goose_wire_derive_input::ABSENT { return goose_wire_derive_graph::fail(graph, "adjacent content requires a tag"); }
        if untagged && (tag_at != goose_wire_derive_input::ABSENT || content_at != goose_wire_derive_input::ABSENT) {
            return goose_wire_derive_diagnostics::fail_two(graph, meta, side, "untagged conflicts with tag/content",
                goose_wire_derive_diagnostics::Site { type_record: node.record, record: node.record, policy_token: untagged_at },
                goose_wire_derive_diagnostics::Site { type_record: node.record, record: node.record,
                    policy_token: if tag_at != goose_wire_derive_input::ABSENT { tag_at } else { content_at } });
        }
        if tag.len > 256 || content.len > 256 { return goose_wire_derive_graph::fail(graph, "enum tag/content exceeds descriptor name capacity"); }
        if content_at != goose_wire_derive_input::ABSENT && content == tag {
            return goose_wire_derive_diagnostics::fail_two(graph, meta, side, "enum tag/content must be distinct names",
                goose_wire_derive_diagnostics::Site { type_record: node.record, record: node.record, policy_token: tag_at },
                goose_wire_derive_diagnostics::Site { type_record: node.record, record: node.record, policy_token: content_at });
        }
        if untagged && node.decode_needed && !replay_graph(graph, plan, meta, side, id as u32, composed) { return false; }
        if tag_at == goose_wire_derive_input::ABSENT || content_at != goose_wire_derive_input::ABSENT { continue; }
        for shape in plan.shapes {
            if shape.type_id != id as u32 || speculative(side, node, shape) { continue; }
            if shape.transparent { return goose_wire_derive_graph::fail(graph, "internally tagged enum variants require an ordinary struct payload, not transparent payloads"); }
            for i in shape.field_count {
                let field = plan.fields[shape.field_start + i];
                if enabled(side, shape.policy, true) && field.serialize && goose_wire_derive_policy::span(plan, field.output_start, field.output_size) == tag {
                    return goose_wire_derive_diagnostics::fail_two(graph, meta, side, "internal enum tag collides with a serialized field name",
                        goose_wire_derive_diagnostics::Site { type_record: node.record, record: node.record, policy_token: tag_at },
                        goose_wire_derive_policy::field_site(field, true));
                }
            }
            for i in shape.name_count {
                let accepted = plan.accepted[shape.name_start + i];
                if enabled(side, shape.policy, false) && goose_wire_derive_policy::span(plan, accepted.start, accepted.size) == tag {
                    return goose_wire_derive_diagnostics::fail_two(graph, meta, side, "internal enum tag collides with an accepted field name or alias",
                        goose_wire_derive_diagnostics::Site { type_record: node.record, record: node.record, policy_token: tag_at },
                        accepted.site);
                }
            }
        }
    }
    if composed.len != 0 {
        var cache = goose_wire_derive_composition::NativeFacts {};
        for index in goose_wire_descriptor::MAPPING_CONTEXT_COUNT {
            let context = goose_wire_descriptor::mapping_context(index as u32);
            if !goose_wire_derive_composition::native_summaries(graph, meta, side, false, cache, context) { return false; }
            for field, index in plan.fields {
                if composed[index] && !goose_wire_derive_composition::summary(graph, meta, side, field, false, cache, context).replayable {
                    return goose_wire_derive_graph::fail(graph, "untagged composed adapters require explicitly replayable parse effects");
                }
            }
        }
    }
    return true;
}
fn discriminator(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
                 meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32, variant: i64, tag: const u8[:]) {
    out.append("    if !goose_wire_encode::text(doc, ws, "); goose_wire_derive_input::literal(out, tag);
    out.append(") || !goose_wire_encode::text(doc, ws, ");
    var name: u8[>..] = [];
    goose_wire_derive_emit::wire_name(name, graph, plan, meta, side, id, variant);
    goose_wire_derive_input::literal(out, name); out.append(") { return false; }\n");
}
fn native_header(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
                 meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, shape: goose_wire_derive_policy::Shape, unit: bool) {
    out.append("    let token = goose_wire_encode::position(doc);\n");
    if unit { format(out, "    if !goose_wire_encode::scalar(doc, ws, goose_wire_model::VARIANT_UNIT, ", shape.variant, ", 0) { return false; }\n"); }
    else { format(out, "    if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::VARIANT_NEWTYPE, true, 1, ", shape.variant, ") { return false; }\n"); }
    format(out, "    if !goose_wire_encode::typed_identity(doc, ws, token, model_type_", shape.type_id, ", ");
    var type_name: u8[>..] = []; goose_wire_derive_emit::wire_name(type_name, graph, plan, meta, side, shape.type_id);
    goose_wire_derive_input::literal(out, type_name); out.append(", ");
    var name: u8[>..] = []; goose_wire_derive_emit::wire_name(name, graph, plan, meta, side, shape.type_id, shape.variant);
    goose_wire_derive_input::literal(out, name); out.append(") { return false; }\n");
}
// Goose's typed hook receives the selected enum itself, including all native
// fields. An internal hook emits members inside the tagged map; an adjacent
// hook emits its content value. A positional variant always uses the payload value.
fn write_custom(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
                meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&,
                shape: goose_wire_derive_policy::Shape, hook: const u8[:]) {
    let node = graph.nodes[shape.type_id];
    let untagged = speculative(side, node, shape);
    if !untagged {
        let tagged = goose_wire_derive_input::member(side, node.policy, "tag") != goose_wire_derive_input::ABSENT;
        if tagged { out.append("    if goose_wire_model::positional_variants(ws.format) {\n"); }
        native_header(out, graph, plan, meta, side, shape, false);
        if tagged {
            let adjacent = goose_wire_derive_input::member(side, node.policy, "content") != goose_wire_derive_input::ABSENT;
            out.append("    } else {\n    if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::MAP, ");
            out.append(if adjacent { "true, 2" } else { "false, 0" }); out.append(", 0) { return false; }\n");
            discriminator(out, graph, plan, meta, side, shape.type_id, shape.variant, goose_wire_derive_input::string(side, node.policy, "tag"));
            if adjacent {
                out.append("    if !goose_wire_encode::text(doc, ws, "); goose_wire_derive_input::literal(out, goose_wire_derive_input::string(side, node.policy, "content")); out.append(") { return false; }\n");
            }
            out.append("    }\n");
        }
    }
    goose_wire_derive_source_map::marker(out, shape.record);
    goose_wire_derive_conversion::callback_guard(out);
    out.append("    if !"); out.append(hook); out.append("(doc, ws, value) {\n        if ws.error.category == goose_wire_error::Category.None { goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"custom variant serializer returned false without a diagnostic\"); }\n        return false;\n    }\n    if ws.error.category != goose_wire_error::Category.None { return false; }\n");
    if !untagged { out.append("    if !goose_wire_encode::end_compound(doc, ws) { return false; }\n"); }
}
fn writer(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
          meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32) -> bool {
    let node = graph.nodes[id];
    if !selected(side, node.policy) { return false; }
    let tag = goose_wire_derive_input::string(side, node.policy, "tag");
    let adjacent = goose_wire_derive_input::member(side, node.policy, "content") != goose_wire_derive_input::ABSENT;
    out.append("    match value {\n");
    for shape, index in plan.shapes {
        if shape.type_id != id { continue; }
        let untagged = speculative(side, node, shape);
        let external = !untagged && goose_wire_derive_input::member(side, node.policy, "tag") == goose_wire_derive_input::ABSENT;
        let unit = goose_wire_derive_input::string(meta, shape.record, "payload") == "unit";
        out.append("        "); out.append(goose_wire_derive_input::string(meta, shape.record, "name"));
        if !unit { out.append(if goose_wire_derive_input::string(meta, node.record, "storage") == "variable" { " &payload" } else { " payload" }); }
        out.append(" => {\n");
        var scope: u8[>..] = []; format(scope, "path_variant_", index);
        goose_wire_derive_emit::path_begin(out, scope, "Variant", shape.variant as u64, goose_wire_derive_input::string(meta, shape.record, "name"));
        if !enabled(side, shape.policy, true) {
            out.append("    return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownVariant, 0, \"variant is skipped for serialization\");\n");
            goose_wire_derive_emit::path_end(out); out.append("        },\n");
            continue;
        }
        let hook = goose_wire_derive_policy::hook(side, shape.policy, "serialize_with");
        if hook.len != 0 {
            write_custom(out, graph, plan, meta, side, shape, hook);
            out.append("    return true;\n");
            goose_wire_derive_emit::path_end(out); out.append("        },\n"); continue;
        }
        let identifiers = identifier(side, node.policy);
        if !untagged {
            if !external || identifiers { out.append("    if goose_wire_model::positional_variants(ws.format) {\n"); }
            if unit {
                native_header(out, graph, plan, meta, side, shape, true);
                out.append("    return true;\n");
            } else {
                out.append("    let value .= payload;\n");
                goose_wire_derive_emit::write_shape(out, graph, plan, meta, side, index as u32);
            }
            if external && !identifiers {
                goose_wire_derive_emit::path_end(out); out.append("        },\n"); continue;
            }
            out.append("    }\n");
        }
        if identifier(side, node.policy) {
            out.append("    return goose_wire_encode::text(doc, ws, ");
            var name: u8[>..] = []; goose_wire_derive_emit::wire_name(name, graph, plan, meta, side, id, shape.variant);
            goose_wire_derive_input::literal(out, name); out.append(");\n");
            goose_wire_derive_emit::path_end(out); out.append("        },\n"); continue;
        }
        if !unit { out.append("    let value .= payload;\n"); }
        if !untagged && (adjacent || unit) {
            format(out, "    if !goose_wire_encode::begin_compound(doc, ws, goose_wire_model::MAP, true, ", if unit { 1 } else { 2 }, ", 0) { return false; }\n");
            discriminator(out, graph, plan, meta, side, id, shape.variant, tag);
        }
        if unit {
            out.append(if untagged { "    return goose_wire_encode::unit(doc, ws);\n" } else { "    return goose_wire_encode::end_compound(doc, ws);\n" });
        } else if adjacent && !untagged {
            out.append("    if !goose_wire_encode::text(doc, ws, "); goose_wire_derive_input::literal(out, goose_wire_derive_input::string(side, node.policy, "content")); out.append(") { return false; }\n");
            format(out, "    if !enum_payload_", id, "_", shape.variant, "(doc, ws, value) { return false; }\n    return goose_wire_encode::end_compound(doc, ws);\n");
        } else { goose_wire_derive_emit::write_shape(out, graph, plan, meta, side, index as u32, if untagged { "\xFF" } else { tag }, true); }
        goose_wire_derive_emit::path_end(out);
        out.append("        },\n");
    }
    out.append("    }\n");
    return true;
}
fn tag_condition(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
                 meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, shape: goose_wire_derive_policy::Shape) {
    var name: u8[>..] = [];
    goose_wire_derive_emit::wire_name(name, graph, plan, meta, side, shape.type_id, shape.variant, false);
    out.append("enum_tag_equal(cursor.value.owner, checked_tag_index, "); goose_wire_derive_input::literal(out, name); out.append(", ws, Failure)");
    let aliases = goose_wire_derive_input::member(side, shape.policy, "alias");
    if goose_wire_derive_input::kind(side, aliases) == goose_wire_model::SEQUENCE {
        var at = aliases + 1;
        while at < side.tokens[aliases].next { out.append(" || enum_tag_equal(cursor.value.owner, checked_tag_index, "); goose_wire_derive_input::literal(out, goose_wire_derive_input::text(side, at)); out.append(", ws, Failure)"); at = side.tokens[at].next; }
    }
}
// Keep selection state scalar. The matcher borrows document bytes only after
// admitting work, so a failure callback can restore workspace cursor storage
// without a Cursor-derived byte view live across that call.
fn select_variant(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
                  meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32, numeric: bool) {
    out.append("    var selected_variant: u32 = 0xFFFFFFFF;\n");
    for shape in plan.shapes {
        if shape.type_id != id || !enabled(side, shape.policy, false) ||
           speculative(side, graph.nodes[id], shape) || goose_wire_derive_input::truth(side, shape.policy, "other") { continue; }
        out.append("    if selected_variant == 0xFFFFFFFF && (");
        if numeric { format(out, "(numeric && variant_index == ", shape.variant, ") || (!numeric && ("); }
        tag_condition(out, graph, plan, meta, side, shape);
        if numeric { out.append("))"); }
        format(out, ") { selected_variant = ", shape.variant, "; }\n");
    }
}
fn decode_scope(out: u8[>..]&, meta: goose_wire_tape::DocumentOwner&, shape: goose_wire_derive_policy::Shape) {
    out.append("    let variant_path = ws.path.len;\n    if !model_path(ws, goose_wire_error::SegmentKind.Variant, ");
    format(out, shape.variant, ", "); goose_wire_derive_input::literal(out, goose_wire_derive_input::string(meta, shape.record, "name"));
    out.append(") { Failure(); }\n    defer model_path_pop(ws, variant_path);\n");
}
fn fallback(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
            meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32, tagged: bool = false) {
    for shape, index in plan.shapes {
        if shape.type_id != id || !goose_wire_derive_input::truth(side, shape.policy, "other") { continue; }
        out.append("    {\n"); decode_scope(out, meta, shape);
        if tagged && shape.deny_unknown { out.append("    if unknown { goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownField, 0, \"unknown enum member\"); Failure(); }\n"); }
        out.append("    if !goose_wire_decode::consume(cursor, ws) { Failure(); }\n    return ");
        goose_wire_derive_emit::construct(out, graph, plan, meta, side, index as u32); out.append(";\n    }\n");
    }
}
fn external_reader(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
                   meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32, native: bool = false) -> bool {
    let identifiers = !native && identifier(side, graph.nodes[id].policy);
    out.append("    let token, ok = goose_wire_decode::peek(cursor, ws);\n    if !ok { Failure(); }\n    var payload = cursor.value.index;\n    var tag_index = cursor.value.index;\n    var numeric = false;\n    var variant_index: u64 = 0;\n");
    if native {
        out.append("    if token.kind < goose_wire_model::VARIANT_UNIT || token.kind > goose_wire_model::VARIANT_STRUCT { goose_wire_decode::mismatch(ws, goose_wire_model::ENUM, token.kind); Failure(); }\n    numeric = true; variant_index = token.a;\n");
    } else if identifiers {
        out.append("    if token.kind != goose_wire_model::TEXT {\n        let integer_cursor = field_cursor(cursor, ws, tag_index, Failure);\n        let number, valid = goose_wire_decode::unsigned(integer_cursor, ws, 64);\n        if !valid { Failure(); }\n        numeric = true; variant_index = number;\n    }\n");
    } else {
        out.append("    if token.kind >= goose_wire_model::VARIANT_UNIT && token.kind <= goose_wire_model::VARIANT_STRUCT { numeric = true; variant_index = token.a; }\n    else if token.kind == goose_wire_model::MAP {\n        if token.c != 1 { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"external enum requires one member\"); Failure(); }\n        tag_index++; payload = cursor.value.owner.tokens[tag_index].next;\n    } else if token.kind != goose_wire_model::TEXT { goose_wire_decode::mismatch(ws, goose_wire_model::TEXT, token.kind); Failure(); }\n");
    }
    if !native {
        out.append("    let checked_tag_index = if numeric { tag_index } else { checked_name(cursor.value.owner, tag_index, ws, Failure) };\n");
        select_variant(out, graph, plan, meta, side, id, true);
    }
    for shape, index in plan.shapes {
        if shape.type_id != id || !enabled(side, shape.policy, false) || speculative(side, graph.nodes[id], shape) ||
           (!native && goose_wire_derive_input::truth(side, shape.policy, "other")) { continue; }
        format(out, "    if ", if native { "variant_index" } else { "selected_variant" }, " == ", shape.variant, " {\n");
        let custom = goose_wire_derive_policy::hook(side, shape.policy, "deserialize_with").len != 0;
        let unit = goose_wire_derive_input::string(meta, shape.record, "payload") == "unit";
        if unit && !custom {
            decode_scope(out, meta, shape);
            if !identifiers { out.append("    if token.kind == goose_wire_model::MAP || (numeric && token.kind != goose_wire_model::VARIANT_UNIT) { goose_wire_decode::mismatch(ws, goose_wire_model::VARIANT_UNIT, token.kind); Failure(); }\n"); }
            out.append("    if !goose_wire_decode::consume(cursor, ws) { Failure(); }\n    return ");
            goose_wire_derive_emit::construct(out, graph, plan, meta, side, index as u32); out.append(";\n");
        } else {
            var dynamic_mapping = false;
            if !custom && shape.payload_kind == goose_wire_model::STRUCT {
                for field_index in shape.field_count {
                    let field = plan.fields[shape.field_start + field_index];
                    if field.flatten || field.capture { dynamic_mapping = true; }
                }
            }
            let kind = if custom { goose_wire_model::VARIANT_NEWTYPE } else { goose_wire_derive_policy::variant_kind(shape) };
            format(out, "    if token.kind != goose_wire_model::MAP && token.kind != ", kind);
            if dynamic_mapping { out.append(" && token.kind != goose_wire_model::VARIANT_NEWTYPE"); }
            format(out, " { goose_wire_decode::mismatch(ws, ", kind, ", token.kind); Failure(); }\n");
            if dynamic_mapping {
                out.append("    if numeric && token.kind == goose_wire_model::VARIANT_NEWTYPE {\n        if token.c != 1 { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"dynamic variant requires one map payload\"); Failure(); }\n        payload++;\n        if cursor.value.owner.tokens[payload].kind != goose_wire_model::MAP { goose_wire_decode::mismatch(ws, goose_wire_model::MAP, cursor.value.owner.tokens[payload].kind); Failure(); }\n    }\n");
            } else if kind == goose_wire_model::VARIANT_NEWTYPE {
                out.append("    if numeric {\n        if token.c != 1 { goose_wire_workspace::fail(ws, goose_wire_error::Category.InvalidLength, 0, \"newtype variant requires one payload\"); Failure(); }\n        payload++;\n    }\n");
            }
            out.append("    let payload_cursor = field_cursor(cursor, ws, payload, Failure);\n");
            format(out, "    let result = read_variant_", id, "_", shape.variant, "(payload_cursor, ws, borrowing, Failure);\n    if !goose_wire_decode::consume(cursor, ws) { Failure(); }\n    return result;\n");
        }
        out.append("    }\n");
    }
    if !native { fallback(out, graph, plan, meta, side, id); }
    out.append("    goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownVariant, 0, \"unknown enum variant\");\n    Failure();\n");
    return true;
}
fn candidate_trial(out: u8[>..]&, id: u32, variant: i64, tagged: bool = false) {
    out.append("    {\n");
    goose_wire_derive_borrowed::result_components_snapshot(out, "candidate_components_mark");
    out.append("    let candidate_result_mark = ws.accounting.result_bytes;\n    let candidate_token_mark = ws.accounting.retained_tokens;\n    let retention_mark, retention_opened = goose_wire_borrowed::checkpoint(borrowing, ws);\n    if !retention_opened { Failure(); }\n    var retention_live = true;\n    var retention_success = false;\n    var transferred_bytes: u64 = 0;\n    var transferred_tokens: u64 = 0;\n    fn cleanup() -> bool {\n        var retention_restored = true;\n        if retention_live {\n            retention_restored = if retention_success { goose_wire_borrowed::commit(borrowing, retention_mark, ws) } else { goose_wire_borrowed::rollback(borrowing, retention_mark, ws) };\n            retention_live = false;\n        }\n        if !retention_success {\n");
    goose_wire_derive_borrowed::result_components_rollback(out, "candidate_components_mark", "return false;");
    out.append("        }\n        if !retention_restored { return false; }\n        if !goose_wire_workspace::restore(ws, saved) { return false; }\n        let retained_bytes = candidate_result_mark + transferred_bytes;\n        let retained_tokens = candidate_token_mark + transferred_tokens;\n        if ws.accounting.result_bytes < retained_bytes || ws.accounting.retained_tokens < retained_tokens { return goose_wire_workspace::fail(ws, goose_wire_error::Category.APIState, 0, \"candidate reservation underflow\"); }\n        if !goose_wire_workspace::release_result(ws, ws.accounting.result_bytes - retained_bytes, 0) { return false; }\n        return goose_wire_workspace::release_tokens(ws, ws.accounting.retained_tokens - retained_tokens, 0);\n    }\n    fn failed() {\n        if !cleanup() { Failure(); }\n        Failure();\n    }\n    if !goose_wire_workspace::begin_candidate(ws, 0) { failed(); }\n    let candidate = ");
    if tagged { format(out, "enum_tagged_candidate_", id); }
    else { format(out, "enum_candidate_", id, "_", variant); }
    out.append("(cursor, ws, borrowing, failed);\n    match candidate {\n        Value &payload => {\n            if !goose_wire_decode::consume(cursor, ws) { failed(); }\n            let copy_tokens = ws.accounting.retained_tokens - candidate_token_mark;\n            let copy_bytes = storage_size(payload.value);\n            let external_bytes, external_valid = goose_wire_borrowed::retained_delta(borrowing, retention_mark, ws);\n            if !external_valid { failed(); }\n            if !goose_wire_workspace::work(ws, copy_bytes, 0) || !goose_wire_workspace::reserve_result(ws, copy_bytes, 0) { failed(); }\n            if !goose_wire_workspace::retain_tokens(ws, copy_tokens, 0) { failed(); }\n            transferred_bytes = copy_bytes + external_bytes;\n            retention_success = true;\n            transferred_tokens = copy_tokens;\n            if !cleanup() { Failure(); }\n            return copy(payload.value);\n        },\n        Mismatch => {},\n    }\n    if !cleanup() { Failure(); }\n    }\n");
}
fn reader(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
          meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, id: u32, tagged_only: bool = false) -> bool {
    let node = graph.nodes[id];
    if !selected(side, node.policy) { return false; }
    if !tagged_only && (goose_wire_derive_input::truth(side, node.policy, "untagged") || trials(plan, side, id)) {
        out.append("    let token, valid = goose_wire_decode::peek(cursor, ws);\n    if !valid { Failure(); }\n    let saved = goose_wire_workspace::mark(ws);\n    var errors = goose_wire_error::CandidateErrors {};\n");
        if !goose_wire_derive_input::truth(side, node.policy, "untagged") {
            candidate_trial(out, id, -1, true);
            out.append("    if !goose_wire_workspace::retain_candidate(errors, ws, 0xFFFFFFFF, if ws.error.has_token { ws.error.token } else { cursor.value.index }) { Failure(); }\n    goose_wire_error::clear(ws.error);\n    ws.state = goose_wire_model::State.Active;\n");
        }
        for shape in plan.shapes {
            if shape.type_id != id || !enabled(side, shape.policy, false) || !speculative(side, node, shape) { continue; }
            // A bare integer can only consume an integer, retained decimal or
            // CBOR bignum. Leave all range, tag and overlap decisions to it.
            var integer = false;
            if shape.payload_kind == goose_wire_model::NEWTYPE && shape.field_count == 1 &&
               goose_wire_derive_policy::hook(side, shape.policy, "deserialize_with").len == 0 {
                let field = plan.fields[shape.field_start];
                let child = graph.nodes[field.type_id];
                integer = field.deserialize && field.policy == goose_wire_derive_input::ABSENT &&
                    goose_wire_derive_input::string(meta, child.record, "kind") == "integer" &&
                    !goose_wire_derive_conversion::replaces(side, child.policy, false);
            }
            if integer {
                out.append("    if !goose_wire_workspace::work(ws, 1, 0) { Failure(); }\n    if (token.kind >= goose_wire_model::I8 && token.kind <= goose_wire_model::U128) || token.kind == goose_wire_model::DECIMAL || token.kind == goose_wire_model::TAG {\n");
            }
            candidate_trial(out, id, shape.variant);
            format(out, "    if !goose_wire_workspace::retain_candidate(errors, ws, ", shape.variant, ", if ws.error.has_token { ws.error.token } else { cursor.value.index }) { Failure(); }\n");
            out.append("    goose_wire_error::clear(ws.error);\n    ws.state = goose_wire_model::State.Active;\n");
            if integer { out.append("    }\n"); }
        }
        out.append("    ws.error = goose_wire_error::no_matching(errors, ws.format, 0);\n    ws.state = goose_wire_model::State.Failed;\n    Failure();\n");
        return true;
    }
    if identifier(side, node.policy) || goose_wire_derive_input::member(side, node.policy, "tag") != goose_wire_derive_input::ABSENT {
        out.append("    if goose_wire_model::positional_variants(cursor.value.owner.format) {\n");
        external_reader(out, graph, plan, meta, side, id, true);
        out.append("    }\n");
    }
    if goose_wire_derive_input::member(side, node.policy, "tag") == goose_wire_derive_input::ABSENT {
        return external_reader(out, graph, plan, meta, side, id);
    }
    let adjacent = goose_wire_derive_input::member(side, node.policy, "content") != goose_wire_derive_input::ABSENT;
    out.append("    let token, ok = goose_wire_decode::peek(cursor, ws);\n    if !ok { Failure(); }\n    if token.kind != goose_wire_model::MAP && token.kind != goose_wire_model::STRUCT { goose_wire_decode::mismatch(ws, goose_wire_model::MAP, token.kind); Failure(); }\n    var tag_index: u32 = 0xFFFFFFFF;\n    var content_index: u32 = 0xFFFFFFFF;\n    var unknown = false;\n    var position = cursor.value.index + 1;\n    while position < token.next {\n        if !goose_wire_workspace::work(ws, 1, 0) { Failure(); }\n        let key = name_at(cursor.value.owner, checked_name(cursor.value.owner, position, ws, Failure));\n        let value = cursor.value.owner.tokens[position].next;\n        if key == ");
    goose_wire_derive_input::literal(out, goose_wire_derive_input::string(side, node.policy, "tag"));
    out.append(" {\n            if tag_index != 0xFFFFFFFF { goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, 0, key); Failure(); }\n            tag_index = value;\n        }");
    if adjacent {
        out.append(" else if key == "); goose_wire_derive_input::literal(out, goose_wire_derive_input::string(side, node.policy, "content"));
        out.append(" {\n            if content_index != 0xFFFFFFFF { goose_wire_workspace::fail(ws, goose_wire_error::Category.DuplicateField, 0, key); Failure(); }\n            content_index = value;\n        }");
    }
    out.append(" else { unknown = true; }\n        position = cursor.value.owner.tokens[value].next;\n    }\n    if tag_index == 0xFFFFFFFF { goose_wire_workspace::fail(ws, goose_wire_error::Category.MissingField, 0, \"missing enum tag\"); Failure(); }\n    let checked_tag_index = checked_name(cursor.value.owner, tag_index, ws, Failure);\n");
    select_variant(out, graph, plan, meta, side, id, false);
    for shape, index in plan.shapes {
        if shape.type_id != id || !enabled(side, shape.policy, false) || speculative(side, node, shape) ||
           goose_wire_derive_input::truth(side, shape.policy, "other") { continue; }
        format(out, "    if selected_variant == ", shape.variant, " {\n");
        let custom = goose_wire_derive_policy::hook(side, shape.policy, "deserialize_with").len != 0;
        let unit = !custom && goose_wire_derive_input::string(meta, shape.record, "payload") == "unit";
        if unit { decode_scope(out, meta, shape); }
        if shape.deny_unknown && (adjacent || unit) { out.append("        if unknown { goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownField, 0, \"unknown enum member\"); Failure(); }\n"); }
        if unit {
            if adjacent { out.append("        if content_index != 0xFFFFFFFF {\n            let content_cursor = field_cursor(cursor, ws, content_index, Failure);\n            if !goose_wire_decode::unit(content_cursor, ws) { Failure(); }\n        }\n"); }
            out.append("        if !goose_wire_decode::consume(cursor, ws) { Failure(); }\n        return "); goose_wire_derive_emit::construct(out, graph, plan, meta, side, index as u32); out.append(";\n");
        } else {
            if adjacent {
                out.append("        if content_index == 0xFFFFFFFF { goose_wire_workspace::fail(ws, goose_wire_error::Category.MissingField, 0, \"missing enum content\"); Failure(); }\n        let payload_cursor = field_cursor(cursor, ws, content_index, Failure);\n");
                format(out, "        let result = read_variant_", id, "_", shape.variant, "(payload_cursor, ws, borrowing, Failure);\n        if !goose_wire_decode::consume(cursor, ws) { Failure(); }\n        return result;\n");
            } else { format(out, "        return ", if custom { "read_variant_" } else { "enum_internal_" }, id, "_", shape.variant, "(cursor, ws, borrowing, Failure);\n"); }
        }
        out.append("    }\n");
    }
    fallback(out, graph, plan, meta, side, id, true);
    out.append("    goose_wire_workspace::fail(ws, goose_wire_error::Category.UnknownVariant, 0, \"unknown enum variant\");\n    Failure();\n");
    return true;
}
fn custom_reader(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&,
                 shape: goose_wire_derive_policy::Shape, hook: const u8[:]) {
    goose_wire_derive_source_map::marker(out, shape.record);
    format(out, "fn read_variant_", shape.type_id, "_", shape.variant, "<Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, borrowing: goose_wire_borrowed::Context) -> ");
    goose_wire_derive_emit::type_name(out, graph, meta, shape.type_id); out.append(" {\n");
    decode_scope(out, meta, shape);
    out.append("    fn failed() { goose_wire_decode::decorate_error(cursor.value, ws); Failure(); }\n    if !goose_wire_workspace::test_failure(ws, goose_wire_model::TestFailurePoint.Conversion, 0) { failed(); }\n    let result = ");
    out.append(hook); out.append("(cursor, ws");
    let node = graph.nodes[shape.type_id];
    if (node.ownership & 6) != 0 { out.append(", borrowing"); }
    let variable = goose_wire_derive_input::string(meta, node.record, "storage") == "variable";
    out.append(");\n    if ws.error.category != goose_wire_error::Category.None { failed(); }\n    match result {\n        None => { goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, \"custom variant decoder rejected the payload\"); failed(); },\n        Some ");
    out.append(if variable { "&payload" } else { "payload" });
    out.append(" => {\n            if !goose_wire_decode::value_complete(cursor, ws) { failed(); }\n            match payload.value {\n                ");
    out.append(goose_wire_derive_input::string(meta, shape.record, "name"));
    if goose_wire_derive_input::string(meta, shape.record, "payload") != "unit" { out.append(if variable { " &fields" } else { " fields" }); }
    out.append(" => {},\n                _ => { goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, \"custom decoder returned a different variant\"); failed(); },\n            }\n");
    if goose_wire_derive_input::string(meta, node.record, "placement") == "fixed" { out.append("            return payload.value;\n"); }
    else { out.append("            let n = storage_size(payload.value) as u64;\n            if !goose_wire_workspace::work(ws, n, 0) || !goose_wire_workspace::reserve_result(ws, n, 0) { failed(); }\n            return copy(payload.value);\n"); }
    out.append("        },\n    }\n}\n\n");
}
fn helpers(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
           meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) -> bool {
    for node, id in graph.nodes {
        if goose_wire_derive_input::string(meta, node.record, "kind") != "enum" || !selected(side, node.policy) { continue; }
        let untagged = goose_wire_derive_input::truth(side, node.policy, "untagged");
        let adjacent = goose_wire_derive_input::member(side, node.policy, "content") != goose_wire_derive_input::ABSENT;
        if (untagged || trials(plan, side, id as u32)) && node.decode_needed {
            goose_wire_derive_source_map::marker(out, node.record);
            format(out, "enum EnumCandidate_", id, " { Value { value: "); goose_wire_derive_emit::type_name(out, graph, meta, id as u32); out.append(" }, Mismatch }\n");
        }
        if !untagged && trials(plan, side, id as u32) && node.decode_needed {
            goose_wire_derive_source_map::marker(out, node.record);
            format(out, "fn enum_tagged_", id, "<Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, borrowing: goose_wire_borrowed::Context) -> ");
            goose_wire_derive_emit::type_name(out, graph, meta, id as u32); out.append(" {\n");
            reader(out, graph, plan, meta, side, id as u32, true); out.append("}\n");
            goose_wire_derive_source_map::marker(out, node.record);
            format(out, "fn enum_tagged_candidate_", id, "<Failure>(parent: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, borrowing: goose_wire_borrowed::Context) -> EnumCandidate_", id, ".. {\n    fn mismatch() {\n        if !goose_wire_error::candidate_mismatch(ws.error.category) { Failure(); }\n        return EnumCandidate_", id, ".Mismatch {} from enum_tagged_candidate_", id, ";\n    }\n    let cursor = field_cursor(parent, ws, parent.value.index, mismatch);\n    return EnumCandidate_", id, ".Value { value: enum_tagged_", id, "(cursor, ws, borrowing, mismatch) };\n}\n");
        }
        for shape, index in plan.shapes {
            if shape.type_id != id as u32 { continue; }
            let unit = goose_wire_derive_input::string(meta, shape.record, "payload") == "unit";
            if adjacent && node.encode_needed && !unit && enabled(side, shape.policy, true) &&
               !speculative(side, node, shape) && goose_wire_derive_policy::hook(side, shape.policy, "serialize_with").len == 0 {
                goose_wire_derive_source_map::marker(out, shape.record);
                format(out, "fn enum_payload_", id, "_", shape.variant, "<E>(doc: E&, ws: goose_wire_workspace::DecodeWorkspace&, value: ");
                goose_wire_derive_emit::constructor_name(out, graph, meta, id as u32);
                out.push('.'); out.append(goose_wire_derive_input::string(meta, shape.record, "name")); out.append("&) -> bool {\n");
                goose_wire_derive_emit::write_shape(out, graph, plan, meta, side, index as u32, "\xFF", true); out.append("}\n\n");
            }
            if !node.decode_needed || !enabled(side, shape.policy, false) { continue; }
            let hook = goose_wire_derive_policy::hook(side, shape.policy, "deserialize_with");
            if hook.len != 0 { custom_reader(out, graph, meta, shape, hook); }
            if hook.len == 0 && !speculative(side, node, shape) && !adjacent && !unit &&
               goose_wire_derive_input::member(side, node.policy, "tag") != goose_wire_derive_input::ABSENT {
                goose_wire_derive_source_map::marker(out, shape.record);
                format(out, "fn enum_match_", index, "(key: const u8[:], ws: goose_wire_workspace::DecodeWorkspace&) -> u32 {\n    if key == ");
                goose_wire_derive_input::literal(out, goose_wire_derive_input::string(side, node.policy, "tag"));
                format(out, " { return 0xFFFFFFFE; }\n    return field_", index, "(key, ws);\n}\n");
                goose_wire_derive_source_map::marker(out, shape.record);
                format(out, "fn enum_internal_", id, "_", shape.variant, "<Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, borrowing: goose_wire_borrowed::Context) -> ");
                goose_wire_derive_emit::type_name(out, graph, meta, id as u32); out.append(" {\n");
                decode_scope(out, meta, shape);
                var matcher: u8[>..] = []; format(matcher, "enum_match_", index);
                goose_wire_derive_emit::read_shape(out, graph, plan, meta, side, index as u32, matcher); out.append("}\n\n");
            }
            if !speculative(side, node, shape) { continue; }
            goose_wire_derive_source_map::marker(out, shape.record);
            format(out, "fn enum_candidate_", id, "_", shape.variant, "<Failure>(parent: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, borrowing: goose_wire_borrowed::Context) -> EnumCandidate_", id, ".. {\n    fn mismatch() {\n        if !goose_wire_error::candidate_mismatch(ws.error.category) { Failure(); }\n        return EnumCandidate_", id, ".Mismatch {} from enum_candidate_", id, "_", shape.variant, ";\n    }\n    let cursor = field_cursor(parent, ws, parent.value.index, mismatch);\n");
            if unit && hook.len == 0 {
                decode_scope(out, meta, shape);
                out.append("    if !goose_wire_decode::unit(cursor, ws) { mismatch(); }\n");
                format(out, "    return EnumCandidate_", id, ".Value { value: "); goose_wire_derive_emit::construct(out, graph, plan, meta, side, index as u32); out.append(" };\n");
            } else { format(out, "    return EnumCandidate_", id, ".Value { value: read_variant_", id, "_", shape.variant, "(cursor, ws, borrowing, mismatch) };\n"); }
            out.append("}\n\n");
        }
    }
    goose_wire_derive_source_map::clear(out);
    return true;
}
