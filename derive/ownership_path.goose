namespace goose_wire_derive_ownership_path;
import std;
import .graph;
import .input;
import .policy;
import .builtin;
import .capture;
import .conversion;
import .composition;
import .enums;
import goose_wire.model;
import goose_wire.tape;

// Multi-source BFS records one predecessor on first discovery, so a later
// short field beats an earlier deep declaration path. BFS is O(V + E); the
// existing bounded symbolic-policy resolution is charged separately.
// https://algs4.cs.princeton.edu/42digraph/BreadthFirstDirectedPaths.java.html
struct Link { source: u32, target: u32, record: u32, variant: u32, kind: u8, next: u32 = 0xFFFFFFFF }
fn fail(graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&,
        side: goose_wire_tape::DocumentOwner&, target: u32, message: const u8[:]) -> bool {
    let absent = goose_wire_derive_input::ABSENT;
    let root_marker: u32 = 0xFFFFFFFE;
    if !goose_wire_derive_graph::charge(graph, graph.nodes.len as u64 * 4) { return false; }
    var heads: u32[>..] = []; var tails: u32[>..] = []; var incoming: u32[>..] = [];
    heads.resize(graph.nodes.len, absent); tails.resize(graph.nodes.len, absent); incoming.resize(graph.nodes.len, absent);
    var links: Link[>..] = [];
    fn add(source: u32, child: u32, record: u32, variant: u32, kind: u8) -> bool {
        if !goose_wire_derive_graph::charge(graph) { return false; }
        if child >= graph.nodes.len { return goose_wire_derive_graph::fail(graph, "ownership explanation encountered an unresolved type dependency"); }
        if !graph.nodes[child].decode_needed { return true; }
        let index = links.len as u32;
        links.push(Link { source, child, record, variant, kind });
        if heads[source] == absent { heads[source] = index; } else { links[tails[source]].next = index; }
        tails[source] = index; return true;
    }
    fn bounds(source: u32, policy: u32, record: u32, variant: u32) -> bool {
        let bound = goose_wire_derive_input::member(side, policy, "bound");
        let values = goose_wire_derive_input::member(side, bound, "deserialize");
        if goose_wire_derive_input::kind(side, values) != goose_wire_model::SEQUENCE { return true; }
        var at = values + 1;
        while at < side.tokens[values].next {
            let child = goose_wire_derive_conversion::type_id(graph, meta, goose_wire_derive_input::text(side, at));
            if child == absent || !add(source, child, record, variant, 9) { return false; }
            at = side.tokens[at].next;
        }
        return true;
    }
    for node, index in graph.nodes {
        if !node.decode_needed { continue; }
        let id = index as u32;
        if !bounds(id, node.policy, absent, absent) { return false; }
        if goose_wire_derive_conversion::replaces(side, node.policy, false) {
            if !add(id, goose_wire_derive_conversion::wire_type(graph, meta, side, id, false), absent, absent, 2) { return false; }
            continue;
        }
        if goose_wire_derive_capture::kind(meta, node.record) != 0 { continue; }
        let builtin = goose_wire_derive_builtin::semantic_kind(meta, node.record);
        if builtin == goose_wire_model::SOME || builtin == goose_wire_model::NEWTYPE {
            if !add(id, goose_wire_derive_builtin::argument(meta, node.record, 0, 1), absent, absent, if builtin == goose_wire_model::SOME { 5 } else { 6 }) { return false; }
        } else if builtin == goose_wire_model::MAP {
            let types = goose_wire_derive_builtin::map_types(graph, meta, id);
            if !add(id, types.key, absent, absent, 7) || !add(id, types.value, absent, absent, 8) { return false; }
        } else if builtin == 0 {
            let kind = goose_wire_derive_input::string(meta, node.record, "kind");
            if kind != "struct" && kind != "enum" {
                for i in node.edge_count {
                    if !add(id, graph.edges[node.edge_start + i], absent, absent, if kind == "reference" { 4 } else { 3 }) { return false; }
                }
            }
        }
    }
    var dependencies: u32[>..] = []; var seen: bool[>..] = []; seen.resize(graph.nodes.len, false);
    for shape in plan.shapes {
        let node = graph.nodes[shape.type_id];
        if !node.decode_needed || goose_wire_derive_conversion::replaces(side, node.policy, false) ||
           goose_wire_derive_builtin::is_builtin(meta, node.record) || goose_wire_derive_capture::kind(meta, node.record) != 0 ||
           (shape.variant >= 0 && !goose_wire_derive_enums::enabled(side, shape.policy, false)) { continue; }
        let variant = if shape.variant >= 0 { shape.record } else { absent };
        if !bounds(shape.type_id, shape.policy, absent, variant) { return false; }
        for i in shape.field_count {
            if !goose_wire_derive_graph::charge(graph) { return false; }
            let field = plan.fields[shape.field_start + i];
            if !field.deserialize { continue; }
            if !bounds(shape.type_id, field.policy, field.record, variant) { return false; }
            if field.capture { continue; }
            if goose_wire_derive_composition::selected(side, field.policy) {
                if !goose_wire_derive_composition::replay_dependencies(graph, meta, side, field, dependencies, seen) { return false; }
                for child in dependencies {
                    if !add(shape.type_id, child, field.record, variant, 10) { return false; }
                    seen[child] = false;
                }
                dependencies.resize(0, 0);
                continue;
            }
            if goose_wire_derive_policy::hook(side, field.policy, "deserialize_with").len != 0 { continue; }
            let wire = goose_wire_derive_input::string(side, field.policy, "wire");
            if wire.len != 0 && !(wire == "bytes" && goose_wire_derive_input::string(meta, graph.nodes[field.type_id].record, "kind") == "array") { continue; }
            if !add(shape.type_id, field.type_id, field.record, variant, 1) { return false; }
        }
    }
    var queue: u32[>..] = [];
    for root in graph.roots {
        if graph.nodes[root].deserialize && incoming[root] == absent { incoming[root] = root_marker; queue.push(root); }
    }
    var position: i64 = 0;
    while position < queue.len && incoming[target] == absent {
        let parent = queue[position]; position++;
        var link = heads[parent];
        while link != absent {
            if !goose_wire_derive_graph::charge(graph) { return false; }
            let child = links[link].target;
            if incoming[child] == absent { incoming[child] = link; queue.push(child); }
            link = links[link].next;
        }
    }
    if incoming[target] == absent {
        if !goose_wire_derive_graph::charge(graph, message.len as u64 + goose_wire_derive_input::string(meta, graph.nodes[target].record, "spelling").len as u64 + 20) { return false; }
        goose_wire_derive_graph::fail(graph, message); graph.error.append("; conflicting type: ");
        graph.error.append(goose_wire_derive_input::string(meta, graph.nodes[target].record, "spelling"));
        return false;
    }
    var trail: u32[>..] = []; var root = target;
    while incoming[root] != root_marker {
        if !goose_wire_derive_graph::charge(graph) { return false; }
        let link = incoming[root]; trail.push(link); root = links[link].source;
    }
    var bytes = message.len as u64 + goose_wire_derive_input::string(meta, graph.nodes[root].record, "spelling").len as u64 + 20;
    for index in trail {
        let link = links[index];
        bytes += 16;
        if link.variant != absent { bytes += goose_wire_derive_input::string(meta, link.variant, "name").len as u64; }
        if link.record != absent { bytes += goose_wire_derive_input::string(meta, link.record, "name").len as u64; }
        if link.kind == 2 || link.kind == 9 { bytes += goose_wire_derive_input::string(meta, graph.nodes[link.target].record, "spelling").len as u64; }
    }
    if !goose_wire_derive_graph::charge(graph, bytes) { return false; }
    goose_wire_derive_graph::fail(graph, message); graph.error.append("; ownership path: ");
    graph.error.append(goose_wire_derive_input::string(meta, graph.nodes[root].record, "spelling"));
    for i in trail.len {
        let link = links[trail[trail.len - 1 - i]];
        if link.variant != absent { graph.error.push('.'); graph.error.append(goose_wire_derive_input::string(meta, link.variant, "name")); }
        if link.record != absent { graph.error.push('.'); graph.error.append(goose_wire_derive_input::string(meta, link.record, "name")); }
        if link.kind == 2 { graph.error.append(".from<"); graph.error.append(goose_wire_derive_input::string(meta, graph.nodes[link.target].record, "spelling")); graph.error.push('>'); }
        else if link.kind == 3 { graph.error.append("[]"); }
        else if link.kind == 4 { graph.error.append(".*"); }
        else if link.kind == 5 { graph.error.append(".Some.value"); }
        else if link.kind == 6 { graph.error.append(".Present.value"); }
        else if link.kind == 7 { graph.error.append("[key]"); }
        else if link.kind == 8 { graph.error.append("[value]"); }
        else if link.kind == 9 { graph.error.append(".bound<"); graph.error.append(goose_wire_derive_input::string(meta, graph.nodes[link.target].record, "spelling")); graph.error.push('>'); }
        else if link.kind == 10 { graph.error.append("[adapter]"); }
    }
    return false;
}
