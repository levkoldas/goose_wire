namespace goose_wire_derive;
import std;
import .input;
import .graph;
import .policy;
import .emit;
import .runtime_source;
import .lookup;
import .descriptors;
import .builtin;
import .flatten;
import .enums;
import .conversion;
import .resume;
import .backend;
import .composition;
import .source_map;
import .borrowed;
import .capture;
import .struct_tag;
import .ownership_path;
import goose_wire.model;
import goose_wire.tape;

struct DescriptorLink { target: u32, next: u32 }
// Restrict publication to requested codecs and their schema dependencies.
// Flat adjacency/worklist traversal follows graph.goose's iterative reachability
// walk: O(V + E + F + W) time and O(V + W) auxiliary storage after resolving
// W registered wire identities. Reuse the codec worklist; allocate supplementary
// adjacency only when a wire edge exists.
fn emission_scope(graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
                  meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&,
                  pending: u32[>..<]&) -> bool {
    // Without a roots override, the analyzed compiler-root closure is unchanged.
    if goose_wire_derive_input::member(side, 0, "roots") == goose_wire_derive_input::ABSENT { return true; }
    var heads: u32[>..<] = [];
    var links: DescriptorLink[>..<] = [];
    for shape in plan.shapes {
        // Include a variant adapter's wire schema even when it replaces all
        // native payload fields and its wire type needs no generated codec.
        for i in shape.field_count + 1 {
            if !goose_wire_derive_graph::charge(graph) { return false; }
            let policy = if i == shape.field_count { shape.policy } else { plan.fields[shape.field_start + i].policy };
            let wire = goose_wire_derive_policy::registered_wire_type(graph, meta, side, policy);
            if wire == goose_wire_derive_input::ABSENT { continue; }
            if heads.len == 0 { heads.resize(graph.nodes.len, goose_wire_derive_input::ABSENT); }
            links.push(DescriptorLink { wire, heads[shape.type_id] });
            heads[shape.type_id] = (links.len - 1) as u32;
        }
    }
    pending.resize(0, 0);
    for node, id in graph.nodes {
        if !goose_wire_derive_graph::charge(graph) { return false; }
        let needed = node.encode_needed || node.decode_needed || node.span_needed;
        graph.nodes[id].reachable = needed;
        if needed { pending.push(id as u32); }
    }
    for root in graph.roots {
        if !graph.nodes[root].reachable { graph.nodes[root].reachable = true; pending.push(root); }
    }
    var at: i64 = 0;
    while at < pending.len {
        let id = pending[at]; at++;
        let node = graph.nodes[id];
        for i in node.edge_count {
            if !goose_wire_derive_graph::charge(graph) { return false; }
            let child = graph.edges[node.edge_start + i];
            if !graph.nodes[child].reachable { graph.nodes[child].reachable = true; pending.push(child); }
        }
        var link = if heads.len == 0 { goose_wire_derive_input::ABSENT } else { heads[id] };
        while link != goose_wire_derive_input::ABSENT {
            if !goose_wire_derive_graph::charge(graph) { return false; }
            let edge = links[link];
            if !graph.nodes[edge.target].reachable { graph.nodes[edge.target].reachable = true; pending.push(edge.target); }
            link = edge.next;
        }
    }
    return true;
}

fn request(graph: goose_wire_derive_graph::Graph&, id: u32, encode: bool, pending: u32[>..<]&) -> bool {
    if encode {
        if !graph.nodes[id].serialize { return goose_wire_derive_graph::fail(graph, "serialize dependency explicitly disables serialize derivation"); }
        if !graph.nodes[id].encode_needed { graph.nodes[id].encode_needed = true; pending.push(id); }
    } else {
        if !graph.nodes[id].deserialize { return goose_wire_derive_graph::fail(graph, "deserialize dependency explicitly disables deserialize derivation"); }
        if !graph.nodes[id].decode_needed { graph.nodes[id].decode_needed = true; pending.push(id); }
    }
    return true;
}
fn bound_requests(graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, policy: u32,
                  encode: bool, decode: bool, pending: u32[>..<]&) -> bool {
    let bound = goose_wire_derive_input::member(side, policy, "bound");
    for output in [true, false] {
        if !(if output { encode } else { decode }) { continue; }
        let requirements = goose_wire_derive_input::member(side, bound, if output { "serialize" } else { "deserialize" });
        if requirements == goose_wire_derive_input::ABSENT { continue; }
        var at = requirements + 1;
        while at < side.tokens[requirements].next {
            let type_id = goose_wire_derive_conversion::type_id(graph, meta, goose_wire_derive_input::text(side, at));
            if type_id == goose_wire_derive_input::ABSENT || !request(graph, type_id, output, pending) { return false; }
            at = side.tokens[at].next;
        }
    }
    return true;
}
fn shape_needed(side: goose_wire_tape::DocumentOwner&, node: goose_wire_derive_graph::Node, shape: goose_wire_derive_policy::Shape, encode: bool) -> bool {
    return (if encode { node.encode_needed } else { node.decode_needed }) &&
        !goose_wire_derive_conversion::replaces(side, node.policy, encode) &&
        (shape.variant < 0 || goose_wire_derive_enums::enabled(side, shape.policy, encode));
}
fn variant_hook(side: goose_wire_tape::DocumentOwner&, shape: goose_wire_derive_policy::Shape, encode: bool) -> bool {
    return shape.variant >= 0 && goose_wire_derive_policy::hook(side, shape.policy, if encode { "serialize_with" } else { "deserialize_with" }).len != 0;
}
fn requirements(graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
                meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) -> bool {
    if !goose_wire_derive_conversion::validate(graph, plan, meta, side) { return false; }
    var pending: u32[>..<] = [];
    for root in graph.roots {
        if graph.nodes[root].serialize && !request(graph, root, true, pending) { return false; }
        if graph.nodes[root].deserialize && !request(graph, root, false, pending) { return false; }
    }
    var at: i64 = 0;
    while at < pending.len {
        if !goose_wire_derive_graph::charge(graph) { return false; }
        let id = pending[at]; at++;
        let node = graph.nodes[id];
        let kind = goose_wire_derive_input::string(meta, node.record, "kind");
        if !bound_requests(graph, meta, side, node.policy, node.encode_needed, node.decode_needed, pending) { return false; }
        if !goose_wire_derive_conversion::requirements(graph, meta, side, id, pending) { return false; }
        let encode = node.encode_needed && !goose_wire_derive_conversion::replaces(side, node.policy, true);
        let decode = node.decode_needed && !goose_wire_derive_conversion::replaces(side, node.policy, false);
        if !encode && !decode { continue; }
        if goose_wire_derive_capture::kind(meta, node.record) != 0 { continue; }
        if goose_wire_derive_builtin::is_builtin(meta, node.record) {
            if !goose_wire_derive_builtin::requirements(graph, meta, id, pending, encode, decode) { return false; }
        } else if kind == "struct" || kind == "enum" {
            for item in plan.shapes {
                if item.type_id != id { continue; }
                let variant_encode = encode && (kind != "enum" || goose_wire_derive_enums::enabled(side, item.policy, true));
                let variant_decode = decode && (kind != "enum" || goose_wire_derive_enums::enabled(side, item.policy, false));
                if !bound_requests(graph, meta, side, item.policy, variant_encode, variant_decode, pending) { return false; }
                let shape_encode = variant_encode && !variant_hook(side, item, true);
                let shape_decode = variant_decode && !variant_hook(side, item, false);
                if !shape_encode && !shape_decode { continue; }
                for i in item.field_count {
                    let field = plan.fields[item.field_start + i];
                    if !bound_requests(graph, meta, side, field.policy, shape_encode && field.serialize, shape_decode && field.deserialize, pending) { return false; }
                    if field.capture { continue; }
                    let wire = goose_wire_derive_input::string(side, field.policy, "wire");
                    if goose_wire_derive_composition::selected(side, field.policy) {
                        if !goose_wire_derive_composition::validate_field(graph, meta, side, field) ||
                           !goose_wire_derive_composition::requirements(graph, meta, side, field, pending, shape_encode, shape_decode) { return false; }
                        continue;
                    }
                    if shape_encode && field.serialize && wire.len == 0 && goose_wire_derive_policy::hook(side, field.policy, "serialize_with").len == 0 &&
                       !request(graph, field.type_id, true, pending) { return false; }
                    if shape_decode && field.deserialize && goose_wire_derive_policy::hook(side, field.policy, "deserialize_with").len == 0 {
                        if goose_wire_derive_conversion::caller_owned(graph, meta, side, field.type_id) { return goose_wire_derive_graph::fail(graph, "nested caller-owned fields require an enclosing caller-owned constructor"); }
                        if wire.len != 0 {
                            graph.nodes[field.type_id].span_needed = true;
                            if wire == "bytes" && goose_wire_derive_input::string(meta, graph.nodes[field.type_id].record, "kind") == "array" &&
                               !request(graph, field.type_id, false, pending) { return false; }
                        }
                        else if !request(graph, field.type_id, false, pending) { return false; }
                    }
                }
            }
        } else {
            for i in node.edge_count {
                let child = graph.edges[node.edge_start + i];
                if encode && !request(graph, child, true, pending) { return false; }
                if decode && !request(graph, child, false, pending) { return false; }
            }
        }
    }
    for node, type_id in graph.nodes {
        if !node.encode_needed && !node.decode_needed && !node.span_needed { continue; }
        let kind = goose_wire_derive_input::string(meta, node.record, "kind");
        let encode = node.encode_needed && !goose_wire_derive_conversion::replaces(side, node.policy, true);
        let decode = node.decode_needed && !goose_wire_derive_conversion::replaces(side, node.policy, false);
        if !encode && !decode && !node.span_needed { continue; }
        if goose_wire_derive_builtin::is_builtin(meta, node.record) && !goose_wire_derive_builtin::validate(graph, meta, side, type_id as u32) { return false; }
        if kind != "boolean" && kind != "integer" && kind != "float" && kind != "array" && kind != "slice" && kind != "struct" && kind != "enum" && kind != "reference" {
            return goose_wire_derive_graph::fail(graph, "concrete type requires a handwritten codec; this generator supports scalars, arrays, structs and external enums");
        }
        if kind == "integer" {
            let bits, ok = goose_wire_derive_input::integer(meta, node.record, "bits");
            if !ok || (bits != 8 && bits != 16 && bits != 32 && bits != 64) { return goose_wire_derive_graph::fail(graph, "native integer storage must be 8/16/32/64 bits; wide wrappers require typed adapters"); }
            if goose_wire_derive_input::member(meta, node.record, "index_bound") != goose_wire_derive_input::ABSENT { return goose_wire_derive_graph::fail(graph, "index-constrained integers require a checked construction adapter"); }
        }
        if decode {
            if kind == "reference" { return goose_wire_derive_ownership_path::fail(graph, plan, meta, side, type_id as u32, "reference construction requires an explicit pool/owner adapter; raw references are encode-only"); }
            if kind == "slice" { return goose_wire_derive_ownership_path::fail(graph, plan, meta, side, type_id as u32, "borrowed slices require an explicit text/bytes field policy; a raw sequence cannot supply a contiguous typed borrow"); }
            let placement = goose_wire_derive_input::string(meta, node.record, "placement");
            if placement == "root" || placement == "resizable" { return goose_wire_derive_ownership_path::fail(graph, plan, meta, side, type_id as u32, "ordinary decode outcome cannot own root/resizable storage in an enum payload; use a frozen model or a handwritten owner constructor"); }
            if node.cyclic { return goose_wire_derive_ownership_path::fail(graph, plan, meta, side, type_id as u32, "recursive borrowed construction requires an explicit caller-owned pool constructor"); }
        }
        if node.span_needed && goose_wire_derive_input::string(meta, node.record, "placement") == "root" { return goose_wire_derive_graph::fail(graph, "text/bytes adapter cannot construct root storage by value"); }
        if node.span_needed && kind == "slice" && !goose_wire_derive_input::truth(meta, node.record, "const") {
            return goose_wire_derive_graph::fail(graph, "borrowed text/bytes results require const slices; immutable document storage cannot produce writable views");
        }
        if kind == "array" && decode {
            let extent, ok = goose_wire_derive_input::integer(meta, node.record, "extent");
            if ok && extent > 4096 && goose_wire_derive_input::string(meta, node.record, "array_kind") == "fixed" { return goose_wire_derive_graph::fail(graph, "fixed-array source expansion exceeds 4096 elements; supply a typed constructor adapter"); }
            if goose_wire_derive_input::string(meta, node.record, "array_kind") == "limited" && !ok { return goose_wire_derive_graph::fail(graph, "runtime-capacity arrays require a constructor supplying the capacity"); }
        }
    }
    for item in plan.shapes {
        let node = graph.nodes[item.type_id];
        if !shape_needed(side, node, item, false) || variant_hook(side, item, false) { continue; }
        for i in item.field_count {
            let field = plan.fields[item.field_start + i];
            if field.container_default && (graph.nodes[field.type_id].ownership & 6) != 0 {
                return goose_wire_derive_graph::fail(graph, "container default extraction cannot return borrowed local factory storage; supply stable-root field factories");
            }
            let declared = goose_wire_derive_input::member(meta, field.record, "default");
            if goose_wire_derive_input::kind(meta, declared) == goose_wire_model::MAP &&
               goose_wire_derive_input::kind(side, goose_wire_derive_input::member(side, field.policy, "default")) != goose_wire_model::TEXT {
                if !goose_wire_derive_input::identifier(goose_wire_derive_input::string(meta, declared, "helper_name"), true) ||
                   goose_wire_derive_input::string(meta, declared, "helper_source").len == 0 {
                    return goose_wire_derive_graph::fail(graph, "compiler export lacks a declaration-context default helper; rebuild exporter and regenerate metadata");
                }
            }
            if goose_wire_derive_input::truth(side, field.policy, "borrow") && (graph.nodes[field.type_id].ownership & 6) == 0 { return goose_wire_derive_graph::fail(graph, "borrow policy selects a field with no borrowed storage"); }
        }
    }
    if !(format_restrictions(graph, plan, meta, side) && validate_enums(graph, plan, meta, side) &&
        goose_wire_derive_flatten::validate(graph, plan, meta, side) && goose_wire_derive_struct_tag::validate(graph, plan, meta, side) &&
        goose_wire_derive_enums::validate(graph, plan, meta, side) &&
        goose_wire_derive_backend::validate(graph, plan, meta, side) && goose_wire_derive_capture::validate(graph, plan, meta, side) &&
        goose_wire_derive_borrowed::analyze(graph, plan, meta, side)) { return false; }
    return emission_scope(graph, plan, meta, side, pending);
}
fn validate_enums(graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
                  meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) -> bool {
    for node, id in graph.nodes {
        if !node.reachable || goose_wire_derive_input::string(meta, node.record, "kind") != "enum" { continue; }
        for item, index in plan.shapes {
            if item.type_id != id as u32 { continue; }
            var output: u8[>..] = [];
            var input: u8[>..] = [];
            if !goose_wire_derive_emit::wire_name(output, graph, plan, meta, side, id as u32, item.variant, true) ||
               !goose_wire_derive_emit::wire_name(input, graph, plan, meta, side, id as u32, item.variant, false) { return goose_wire_derive_graph::fail(graph, "invalid enum rename convention or non-ASCII automatic rename"); }
            let output_tagged = goose_wire_derive_enums::enabled(side, item.policy, true) && !goose_wire_derive_enums::speculative(side, node, item);
            let input_tagged = goose_wire_derive_enums::enabled(side, item.policy, false) && !goose_wire_derive_enums::speculative(side, node, item);
            let aliases = goose_wire_derive_input::member(side, item.policy, "alias");
            if aliases != goose_wire_derive_input::ABSENT && goose_wire_derive_input::kind(side, aliases) != goose_wire_model::SEQUENCE { return goose_wire_derive_graph::fail(graph, "variant alias must be an array"); }
            var names: u32[>..] = [];
            if aliases != goose_wire_derive_input::ABSENT {
                var alias = aliases + 1;
                while alias < side.tokens[aliases].next {
                    if goose_wire_derive_input::kind(side, alias) != goose_wire_model::TEXT { return goose_wire_derive_graph::fail(graph, "variant aliases must be strings"); }
                    let name = goose_wire_derive_input::text(side, alias);
                    if name == input { return goose_wire_derive_graph::fail(graph, "duplicate variant alias"); }
                    for previous in names { if goose_wire_derive_input::text(side, previous) == name { return goose_wire_derive_graph::fail(graph, "duplicate variant alias"); } }
                    names.push(alias);
                    alias = side.tokens[alias].next;
                }
            }
            for other_index in index + 1..plan.shapes.len {
                let other = plan.shapes[other_index];
                if other.type_id != id as u32 { continue; }
                var other_output: u8[>..] = [];
                var other_input: u8[>..] = [];
                if !goose_wire_derive_emit::wire_name(other_output, graph, plan, meta, side, id as u32, other.variant, true) ||
                   !goose_wire_derive_emit::wire_name(other_input, graph, plan, meta, side, id as u32, other.variant, false) { return goose_wire_derive_graph::fail(graph, "invalid enum naming policy"); }
                let other_output_tagged = goose_wire_derive_enums::enabled(side, other.policy, true) && !goose_wire_derive_enums::speculative(side, node, other);
                let other_input_tagged = goose_wire_derive_enums::enabled(side, other.policy, false) && !goose_wire_derive_enums::speculative(side, node, other);
                if (output_tagged && other_output_tagged && output == other_output) || (input_tagged && other_input_tagged && input == other_input) { return goose_wire_derive_graph::fail(graph, "conflicting enum variant names"); }
                if !input_tagged || !other_input_tagged { continue; }
                for name in names { if goose_wire_derive_input::text(side, name) == other_input { return goose_wire_derive_graph::fail(graph, "variant alias collides with another variant"); } }
                let other_aliases = goose_wire_derive_input::member(side, other.policy, "alias");
                if goose_wire_derive_input::kind(side, other_aliases) == goose_wire_model::SEQUENCE {
                    var alias = other_aliases + 1;
                    while alias < side.tokens[other_aliases].next {
                        let name = goose_wire_derive_input::text(side, alias);
                        if name == input { return goose_wire_derive_graph::fail(graph, "variant alias collides with another variant"); }
                        for previous in names { if goose_wire_derive_input::text(side, previous) == name { return goose_wire_derive_graph::fail(graph, "conflicting variant aliases"); } }
                        alias = side.tokens[alias].next;
                    }
                }
            }
        }
    }
    return true;
}
fn defaults(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
            meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) {
    var seen: u32[>..] = [];
    for item in plan.shapes {
        if !shape_needed(side, graph.nodes[item.type_id], item, false) || variant_hook(side, item, false) { continue; }
        for i in item.field_count {
            let field = plan.fields[item.field_start + i];
            let value = goose_wire_derive_input::member(meta, field.record, "default");
            if goose_wire_derive_input::kind(meta, value) != goose_wire_model::MAP { continue; }
            let name = goose_wire_derive_input::string(meta, value, "helper_name");
            var exists = false;
            for previous in seen { if goose_wire_derive_input::string(meta, previous, "helper_name") == name { exists = true; break; } }
            if !exists { seen.push(value); goose_wire_derive_source_map::marker(out, field.record); out.append(goose_wire_derive_input::string(meta, value, "helper_source")); out.push('\n'); }
        }
    }
}
// Only the build-local type ID crosses the runtime dispatch boundary. The
// visitor gets a type witness and a compile-time codec, never an erased model.
// Keep caller-owned constructors separate from value-returning decoders.
fn root_dispatch(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) {
    goose_wire_derive_source_map::clear(out);
    out.append("struct RootType<T> {}\nenum RegisteredRoot { Unknown");
    for root in graph.roots { format(out, ", Root_", root); }
    out.append(" }\nfn registered_root(type_id: u32) -> RegisteredRoot {\n    match type_id {\n");
    for root in graph.roots {
        format(out, "        ", root, " => { return RegisteredRoot.Root_", root, "; },\n");
    }
    out.append("        _ => { return RegisteredRoot.Unknown; },\n    }\n}\n\n");
    for operation in ["encoder", "decoder", "decoder_into"] {
        let encode = operation == "encoder";
        let into = operation == "decoder_into";
        var emitted = false;
        for root in graph.roots {
            let node = graph.nodes[root];
            if encode {
                if !node.serialize { continue; }
            } else if !node.deserialize || goose_wire_derive_conversion::caller_owned(graph, meta, side, root) != into { continue; }
            if !emitted {
                format(out, "fn dispatch_", operation, "<Visit>(type_id: u32, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {\n    match registered_root(type_id) {\n");
                emitted = true;
            }
            goose_wire_derive_source_map::marker(out, node.record);
            format(out, "        Root_", root, " => { return Visit(RootType<");
            goose_wire_derive_emit::type_name(out, graph, meta, root);
            out.append("> {}, ws, ");
            out.append(if encode { "encode_" } else if into { "decode_context_into_" } else { "decode_context_" });
            goose_wire_derive_emit::public_name(out, graph, meta, root);
            out.append("); },\n");
        }
        if emitted {
            goose_wire_derive_source_map::clear(out);
            format(out, "        _ => { return goose_wire_workspace::fail(ws, goose_wire_error::Category.UnsupportedCapability, 0, \"no registered ", operation, " for this build-local root type ID\"); },\n    }\n}\n\n");
        }
    }
}
fn registrations(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) {
    root_dispatch(out, graph, meta, side);
    var updates = false;
    for root in graph.roots { if graph.nodes[root].deserialize && goose_wire_derive_conversion::caller_owned(graph, meta, side, root) { updates = true; } }
    if updates { out.append("enum UpdateOutcome { Value, Error { error: goose_wire_error::Error } }\n\n"); }
    for root in graph.roots {
        let node = graph.nodes[root];
        goose_wire_derive_source_map::marker(out, node.record);
        if node.serialize {
            out.append("fn encode_"); goose_wire_derive_emit::public_name(out, graph, meta, root);
            out.append("<E>(value: "); goose_wire_derive_emit::type_name(out, graph, meta, root); if goose_wire_derive_input::string(meta, node.record, "kind") != "reference" && goose_wire_derive_input::string(meta, node.record, "kind") != "slice" { out.push('&'); }
            out.append(", doc: E&, ws: goose_wire_workspace::DecodeWorkspace&, limits: goose_wire_model::Limits) -> bool {\n    if !goose_wire_encode::begin(doc, ws, limits) { return false; }\n");
            format(out, "    if !write_", root, "(doc, ws, value) { goose_wire_encode::abort(doc, ws); return false; }\n    if !goose_wire_encode::finish(doc, ws) { goose_wire_encode::abort(doc, ws); return false; }\n    return true;\n}\n\n");
            out.append("fn encode<E>(value: "); goose_wire_derive_emit::type_name(out, graph, meta, root); if goose_wire_derive_input::string(meta, node.record, "kind") != "reference" && goose_wire_derive_input::string(meta, node.record, "kind") != "slice" { out.push('&'); }
            out.append(", doc: E&, ws: goose_wire_workspace::DecodeWorkspace&, limits: goose_wire_model::Limits) -> bool {\n    return encode_"); goose_wire_derive_emit::public_name(out, graph, meta, root); out.append("(value, doc, ws, limits);\n}\n\n");
        }
        if node.deserialize {
            if goose_wire_derive_conversion::caller_owned(graph, meta, side, root) {
                out.append("fn decode_context_into_"); goose_wire_derive_emit::public_name(out, graph, meta, root);
                out.append("(value: goose_wire_tape::ValueRef, target: "); goose_wire_derive_emit::type_name(out, graph, meta, root);
                out.append("&, ws: goose_wire_workspace::DecodeWorkspace&, borrowing: goose_wire_borrowed::Context) -> UpdateOutcome.. {\n    let scratch_mark = goose_wire_workspace::mark(ws);\n    fn attempt() -> UpdateOutcome.. {\n    fn failure() {\n        goose_wire_decode::decorate_error(value, ws);\n        return UpdateOutcome.Error { error: copy(ws.error) } from attempt;\n    }\n    if !goose_wire_workspace::begin(ws, value.owner.format, ws.limits, value.owner.profile) { failure(); }\n    let cursor, made = goose_wire_decode::make(value, ws, borrowing);\n    if !made { failure(); }\n");
                goose_wire_derive_borrowed::publication_begin(out, true);
                format(out, "    if !read_owner_", root, "(cursor, ws, target, borrowing, bound_failure) { bound_failure(); }\n    if !goose_wire_decode::complete(cursor, ws) { bound_failure(); }\n    if !goose_wire_borrowed::publish(borrowing, publication, ws) { failure(); }\n    return UpdateOutcome.Value;\n    }\n    let outcome = attempt();\n    if !goose_wire_workspace::restore(ws, scratch_mark) { return UpdateOutcome.Error { error: copy(ws.error) }; }\n    return outcome;\n}\n\n");
                goose_wire_derive_borrowed::aliases(out, graph, meta, root, true);
                continue;
            }
            out.append("enum Outcome_"); goose_wire_derive_emit::public_name(out, graph, meta, root); out.append(" { Value { value: "); goose_wire_derive_emit::type_name(out, graph, meta, root); out.append(" }, Error { error: goose_wire_error::Error } }\n");
            out.append("fn root_read_"); goose_wire_derive_emit::public_name(out, graph, meta, root); out.append("<Failure>(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, borrowing: goose_wire_borrowed::Context) -> "); goose_wire_derive_emit::type_name(out, graph, meta, root);
            format(out, " {\n    let result = read_", root, "(cursor, ws, borrowing, Failure);\n    if !goose_wire_decode::complete(cursor, ws) { Failure(); }\n    return result;\n}\n");
            out.append("fn decode_context_"); goose_wire_derive_emit::public_name(out, graph, meta, root);
            out.append("(value: goose_wire_tape::ValueRef, ws: goose_wire_workspace::DecodeWorkspace&, borrowing: goose_wire_borrowed::Context) -> Outcome_"); goose_wire_derive_emit::public_name(out, graph, meta, root);
            out.append(".. {\n    let scratch_mark = goose_wire_workspace::mark(ws);\n    let result_mark = ws.accounting.result_bytes;\n    let token_mark = ws.accounting.retained_tokens;\n    fn attempt() -> Outcome_"); goose_wire_derive_emit::public_name(out, graph, meta, root);
            out.append(".. {\n        fn failure() {\n            goose_wire_decode::decorate_error(value, ws);\n            return Outcome_"); goose_wire_derive_emit::public_name(out, graph, meta, root);
            out.append(".Error { error: copy(ws.error) } from attempt;\n        }\n        if !goose_wire_workspace::begin(ws, value.owner.format, ws.limits, value.owner.profile) { failure(); }\n        let cursor, made = goose_wire_decode::make(value, ws, borrowing);\n        if !made { failure(); }\n");
            goose_wire_derive_borrowed::publication_begin(out, false);
            out.append("    let result = root_read_"); goose_wire_derive_emit::public_name(out, graph, meta, root);
            out.append("(cursor, ws, borrowing, bound_failure);\n    if !goose_wire_workspace::restore(ws, scratch_mark) { bound_failure(); }\n    if !goose_wire_borrowed::publish(borrowing, publication, ws) { bound_failure(); }\n    return Outcome_"); goose_wire_derive_emit::public_name(out, graph, meta, root);
            out.append(".Value { value: result };\n    }\n    let outcome = attempt();\n    let failed = match outcome { Error error => true, _ => false };\n    if failed {\n        let restored = goose_wire_workspace::restore(ws, scratch_mark);\n        let released_result = ws.accounting.result_bytes <= result_mark || goose_wire_workspace::release_result(ws, ws.accounting.result_bytes - result_mark, 0);\n        let released_tokens = ws.accounting.retained_tokens <= token_mark || goose_wire_workspace::release_tokens(ws, ws.accounting.retained_tokens - token_mark, 0);\n        if !restored || !released_result || !released_tokens { return Outcome_"); goose_wire_derive_emit::public_name(out, graph, meta, root);
            out.append(".Error { error: copy(ws.error) }; }\n        return Outcome_"); goose_wire_derive_emit::public_name(out, graph, meta, root);
            out.append(".Error { error: copy(ws.error) };\n    }\n    return outcome;\n}\n\n");
            goose_wire_derive_borrowed::aliases(out, graph, meta, root, false);
        }
    }
}
fn emit(graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
        meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&,
        tables: goose_wire_derive_lookup::Tables&,
        export_digest: u64, policy_digest: u64, model_import: const u8[:], goose_wire_path: const u8[:],
        out: u8[>..]&) -> bool {
    out.append("// Generated by native Goose goose_wire derive; do not edit.\n// Compiler export FNV-1a64: "); goose_wire_derive_input::hex(out, export_digest); out.append("; policy FNV-1a64: "); goose_wire_derive_input::hex(out, policy_digest); out.append("\nnamespace goose_wire_generated;\nimport std;\nimport ");
    let crate = goose_wire_derive_policy::crate_name(graph, side);
    var root_size = crate.len;
    for c, index in crate { if c == '.' { root_size = index; break; } }
    out.append(crate[..root_size]); out.append(" from "); goose_wire_derive_input::literal(out, goose_wire_path); out.append(";\n");
    let modules = ["model", "error", "workspace", "tape", "integer", "encode", "decode", "descriptor", "schema", "value", "unicode", "adapters", "api", "raw", "borrowed", "presence"];
    for name in modules { out.append("import "); out.append(crate); out.push('.'); out.append(name); out.append(";\n"); }
    var captured = false;
    for node in graph.nodes {
        if node.reachable && goose_wire_derive_capture::kind(meta, node.record) != 0 { captured = true; break; }
    }
    var tracked_names = captured;
    for shape, index in plan.shapes {
        if graph.nodes[shape.type_id].reachable && goose_wire_derive_flatten::has_fields(plan, index as u32) { tracked_names = true; break; }
    }
    if tracked_names { out.append("import "); out.append(crate); out.append(".capture;\n"); }
    if captured { out.append("import "); out.append(crate); out.append(".capture_primitives;\n"); }
    if goose_wire_derive_policy::selected_format(side, "json") { out.append("import "); out.append(crate); out.append(".direct_json;\n"); }
    if goose_wire_derive_policy::selected_format(side, "cbor") || goose_wire_derive_policy::selected_format(side, "msgpack") || goose_wire_derive_policy::selected_format(side, "postcard") { out.append("import "); out.append(crate); out.append(".direct_binary;\n"); }
    out.append("import "); out.append(model_import); out.append(";\n\n");
    defaults(out, graph, plan, meta, side);
    goose_wire_derive_source_map::clear(out);
    goose_wire_derive_runtime_source::emit(out);
    goose_wire_derive_lookup::helpers(out);
    for item, index in plan.shapes {
        let owner = graph.nodes[item.type_id];
        let shape_encode = shape_needed(side, owner, item, true) && !variant_hook(side, item, true);
        let shape_decode = shape_needed(side, owner, item, false) && !variant_hook(side, item, false);
        if !shape_encode && !shape_decode { continue; }
        for i in item.field_count {
            let field = plan.fields[item.field_start + i];
            if goose_wire_derive_composition::selected(side, field.policy) {
                goose_wire_derive_composition::helpers(out, graph, meta, side, field, field.record, shape_encode, shape_decode);
            }
        }
        if shape_decode && item.payload_kind == goose_wire_model::STRUCT && !item.transparent { goose_wire_derive_source_map::marker(out, item.record); goose_wire_derive_lookup::emit(out, graph, plan, tables, index as u32); }
    }
    goose_wire_derive_emit::predicates(out, graph, plan, meta, side);
    if !goose_wire_derive_emit::writers(out, graph, plan, meta, side) || !goose_wire_derive_emit::readers(out, graph, plan, meta, side) { return false; }
    if !goose_wire_derive_flatten::helpers(out, graph, plan, meta, side) || !goose_wire_derive_enums::helpers(out, graph, plan, meta, side) { return false; }
    goose_wire_derive_capture::helpers(out, graph, plan, meta, side);
    registrations(out, graph, meta, side);
    if !goose_wire_derive_descriptors::emit(out, graph, plan, meta, side) { return false; }
    goose_wire_derive_backend::emit(out, graph, plan, meta, side);
    return goose_wire_derive_resume::emit(out, graph, plan, meta, side);
}
fn positional_error(graph: goose_wire_derive_graph::Graph&, name: const u8[:], detail: const u8[:]) -> bool {
    if graph.error.len == 0 { graph.error.append(name); graph.error.append(detail); }
    return false;
}
fn format_restrictions(graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
                       meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&) -> bool {
    let positional = if goose_wire_derive_policy::selected_format(side, "postcard") { "Postcard" }
        else if goose_wire_derive_policy::selected_format(side, "bincode") { "Bincode" }
        else if goose_wire_derive_policy::selected_format(side, "borsh") { "Borsh" } else { "" };
    if positional.len == 0 { return true; }
    for shape in plan.shapes {
        let node = graph.nodes[shape.type_id];
        let encode = shape_needed(side, node, shape, true);
        let decode = shape_needed(side, node, shape, false);
        if !encode && !decode { continue; }
        let custom_encode = encode && variant_hook(side, shape, true);
        let custom_decode = decode && variant_hook(side, shape, false);
        if (custom_encode || custom_decode) && goose_wire_derive_policy::registered_wire_type(graph, meta, side, shape.policy) == goose_wire_derive_input::ABSENT {
            return positional_error(graph, positional, " variant hooks require an explicit schema-aware adapter with a registered wire type");
        }
        let write_fields = encode && !custom_encode;
        let read_fields = decode && !custom_decode;
        if !write_fields && !read_fields { continue; }
        for i in shape.field_count {
            let field = plan.fields[shape.field_start + i];
            if read_fields && field.deserialize && field.capture {
                return positional_error(graph, positional, " cannot decode arbitrary captured values without a concrete value schema");
            }
            let omitted = !shape.transparent && ((write_fields && (!field.serialize ||
                goose_wire_derive_input::member(side, field.policy, "skip_serializing_if") != goose_wire_derive_input::ABSENT)) ||
                (read_fields && !field.deserialize));
            let hook = (write_fields && field.serialize && goose_wire_derive_policy::hook(side, field.policy, "serialize_with").len != 0) ||
                (read_fields && field.deserialize && goose_wire_derive_policy::hook(side, field.policy, "deserialize_with").len != 0);
            if omitted || field.presence || field.flatten ||
               (hook && goose_wire_derive_policy::registered_wire_type(graph, meta, side, field.policy) == goose_wire_derive_input::ABSENT) {
                return positional_error(graph, positional, " requires a fixed shared positional mapping; omission and custom hooks need an explicit schema-aware adapter");
            }
        }
    }
    for node, id in graph.nodes {
        if !node.decode_needed || goose_wire_derive_conversion::replaces(side, node.policy, false) { continue; }
        if goose_wire_derive_input::string(meta, node.record, "kind") == "enum" &&
           (goose_wire_derive_input::truth(side, node.policy, "untagged") || goose_wire_derive_enums::trials(plan, side, id as u32)) {
            return positional_error(graph, positional, " cannot decode untagged enum candidates without a shared discriminant; use an explicit schema-aware conversion or custom decoder");
        }
        if goose_wire_derive_capture::kind(meta, node.record) != 0 { return positional_error(graph, positional, " cannot decode an arbitrary captured-value bag without a concrete value schema"); }
    }
    return true;
}
