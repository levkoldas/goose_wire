namespace goose_wire_derive_graph;
import std;
import .input;
import .capture;
import goose_wire.model;
import goose_wire.tape;

struct Node {
    record: u32,
    policy: u32 = 0xFFFFFFFF,
    edge_start: u32 = 0,
    edge_count: u32 = 0,
    reverse_start: u32 = 0,
    reverse_count: u32 = 0,
    component: u32 = 0xFFFFFFFF,
    reachable: bool = false,
    serialize: bool = true,
    deserialize: bool = true,
    encode_needed: bool = false,
    decode_needed: bool = false,
    decode_borrows: bool = false,
    span_needed: bool = false,
    ownership: u8 = 1,
    cyclic: bool = false
}
struct Walk { node: u32, next: u32 = 0 }
root struct Graph {
    nodes: Node[>..<] = [],
    edges: u32[>..<] = [],
    reverse: u32[>..<] = [],
    roots: u32[>..<] = [],
    components: u32 = 0,
    work: u64 = 0,
    work_limit: u64 = 10000000,
    error: u8[>..] = [],
    policy_source: u8[>..] = [],
    policy_path: u8[>..] = []
}
fn fail(graph: Graph&, message: const u8[:]) -> bool {
    if graph.error.len == 0 { graph.error.append(message); }
    return false;
}
fn charge(graph: Graph&, count: u64 = 1) -> bool {
    if count > graph.work_limit - graph.work { return fail(graph, "generator work limit exceeded"); }
    graph.work += count;
    return true;
}
fn edge(graph: Graph&, doc: goose_wire_tape::DocumentOwner&, at: u32) -> bool {
    let id, ok = goose_wire_derive_input::number(doc, at);
    if !ok || id >= graph.nodes.len { return fail(graph, "unresolved compiler type edge"); }
    graph.edges.push(id as u32);
    return charge(graph);
}
fn field_edges(graph: Graph&, doc: goose_wire_tape::DocumentOwner&, record: u32) -> bool {
    if goose_wire_derive_capture::kind(doc, record) != 0 { return true; }
    let fields = goose_wire_derive_input::member(doc, record, "fields");
    if goose_wire_derive_input::kind(doc, fields) != goose_wire_model::SEQUENCE { return fail(graph, "compiler fields must be an array"); }
    var at = fields + 1;
    var index: i64 = 0;
    while at < doc.tokens[fields].next {
        let actual, ok = goose_wire_derive_input::integer(doc, at, "index");
        if !ok || actual != index { return fail(graph, "compiler fields are not in declaration order"); }
        let target = goose_wire_derive_input::member(doc, at, "type");
        if goose_wire_derive_input::kind(doc, target) != goose_wire_model::NULL && !edge(graph, doc, target) { return false; }
        at = doc.tokens[at].next;
        index++;
    }
    return true;
}
fn load(graph: Graph&, doc: goose_wire_tape::DocumentOwner&) -> bool {
    if goose_wire_derive_input::string(doc, 0, "schema") != "goose.describe-types/1" {
        return fail(graph, "expected compiler export schema goose.describe-types/1; regenerate resolved metadata");
    }
    let revision, revision_ok = goose_wire_derive_input::integer(doc, 0, "schema_revision");
    if !revision_ok || revision != 1 { return fail(graph, "unsupported compiler export schema revision"); }
    var expected_digest: u8[>..] = [];
    goose_wire_derive_input::hex(expected_digest, goose_wire_derive_input::digest("goose.describe-types/1:resolved-graph:declaration-field-defaults:typed-native-helpers:fnv1a64"));
    if goose_wire_derive_input::string(doc, 0, "schema_digest") != expected_digest {
        return fail(graph, "compiler export contract digest differs; rebuild generator/exporter together");
    }
    if goose_wire_derive_input::string(doc, 0, "compiler_commit").len == 0 ||
       goose_wire_derive_input::string(doc, 0, "compiler_commit") == "unknown" ||
       goose_wire_derive_input::string(doc, 0, "digest_algorithm") != "fnv1a64" {
        return fail(graph, "compiler export lacks pinned provenance or uses an unsupported digest");
    }
    let target = goose_wire_derive_input::member(doc, 0, "target");
    if goose_wire_derive_input::string(doc, target, "model") != "native-c-packed" {
        return fail(graph, "unsupported compiler target model");
    }
    let pointer_bits, pointer_ok = goose_wire_derive_input::integer(doc, target, "pointer_bits");
    if !pointer_ok || (pointer_bits != 32 && pointer_bits != 64) ||
       goose_wire_derive_input::string(doc, target, "byte_order") != "little" {
        return fail(graph, "unsupported compiler target pointer width or byte order");
    }
    let types = goose_wire_derive_input::member(doc, 0, "types");
    if goose_wire_derive_input::kind(doc, types) != goose_wire_model::SEQUENCE { return fail(graph, "compiler types must be an array"); }
    var at = types + 1;
    var previous: u32 = goose_wire_derive_input::ABSENT;
    while at < doc.tokens[types].next {
        if !charge(graph) { return false; }
        let id, ok = goose_wire_derive_input::integer(doc, at, "id");
        if !ok || id != graph.nodes.len || id >= 100000 { return fail(graph, "compiler type IDs must be dense and ordered (maximum 100000 types)"); }
        if previous != goose_wire_derive_input::ABSENT &&
           goose_wire_derive_input::compare(goose_wire_derive_input::string(doc, previous, "ordering_key"), goose_wire_derive_input::string(doc, at, "ordering_key")) >= 0 {
            return fail(graph, "compiler type ordering keys must be unique and sorted");
        }
        if goose_wire_derive_input::string(doc, at, "spelling").len == 0 { return fail(graph, "compiler type is missing its resolved spelling"); }
        graph.nodes.push(Node { record: at });
        previous = at;
        at = doc.tokens[at].next;
    }
    for node in graph.nodes {
        let start = graph.edges.len as u32;
        let record = node.record;
        let kind = goose_wire_derive_input::string(doc, record, "kind");
        if kind == "struct" {
            if !field_edges(graph, doc, record) { return false; }
        } else if kind == "enum" {
            let variants = goose_wire_derive_input::member(doc, record, "variants");
            if goose_wire_derive_input::kind(doc, variants) != goose_wire_model::SEQUENCE { return fail(graph, "compiler variants must be an array"); }
            var variant = variants + 1;
            var index: i64 = 0;
            while variant < doc.tokens[variants].next {
                let actual, ok = goose_wire_derive_input::integer(doc, variant, "index");
                if !ok || actual != index { return fail(graph, "variant indices must follow declaration order"); }
                if !field_edges(graph, doc, variant) { return false; }
                variant = doc.tokens[variant].next;
                index++;
            }
        } else if kind == "array" || kind == "slice" {
            if !edge(graph, doc, goose_wire_derive_input::member(doc, record, "element")) { return false; }
        } else if kind == "reference" {
            if !edge(graph, doc, goose_wire_derive_input::member(doc, record, "pointee")) { return false; }
        } else if kind == "variant" {
            if !edge(graph, doc, goose_wire_derive_input::member(doc, record, "enum")) { return false; }
        } else if kind != "integer" && kind != "float" && kind != "boolean" && kind != "unit" && kind != "function" {
            return fail(graph, "export contains an unresolved or unknown type kind");
        }
        // Iteration yields values; update by compiler-issued identity.
        let id, ok = goose_wire_derive_input::integer(doc, record, "id");
        if !ok { return false; }
        graph.nodes[id].edge_start = start;
        graph.nodes[id].edge_count = graph.edges.len as u32 - start;
    }
    let roots = goose_wire_derive_input::member(doc, 0, "roots");
    if goose_wire_derive_input::kind(doc, roots) != goose_wire_model::SEQUENCE { return fail(graph, "compiler roots must be an array"); }
    at = roots + 1;
    while at < doc.tokens[roots].next {
        let id, ok = goose_wire_derive_input::number(doc, at);
        if !ok || id >= graph.nodes.len { return fail(graph, "unresolved root type"); }
        graph.roots.push(id as u32);
        at = doc.tokens[at].next;
    }
    if graph.roots.len == 0 { return fail(graph, "compiler export has no concrete roots"); }
    return true;
}
// Iterative Kosaraju: each edge is visited O(1) times, including transpose
// construction. Reference: Sedgewick/Wayne, Algorithms 4e, section 4.2.
// https://algs4.cs.princeton.edu/42digraph/KosarajuSharirSCC.java.html
fn analyze(graph: Graph&, doc: goose_wire_tape::DocumentOwner&) -> bool {
    var pending: u32[>..<] = [];
    for root in graph.roots { if !graph.nodes[root].reachable { graph.nodes[root].reachable = true; pending.push(root); } }
    var cursor: i64 = 0;
    while cursor < pending.len {
        let node = graph.nodes[pending[cursor]];
        cursor++;
        for i in node.edge_count {
            if !charge(graph) { return false; }
            let child = graph.edges[node.edge_start + i];
            if !graph.nodes[child].reachable { graph.nodes[child].reachable = true; pending.push(child); }
        }
    }
    for child in graph.edges { graph.nodes[child].reverse_count++; }
    var total: u32 = 0;
    var positions: u32[>..<] = [];
    for node, id in graph.nodes {
        graph.nodes[id].reverse_start = total;
        positions.push(total);
        total += node.reverse_count;
    }
    graph.reverse.resize(total as i64, 0);
    for node, id in graph.nodes {
        for i in node.edge_count {
            let child = graph.edges[node.edge_start + i];
            graph.reverse[positions[child]] = id as u32;
            positions[child]++;
        }
    }
    var visited: bool[>..<] = [];
    visited.resize(graph.nodes.len, false);
    var order: u32[>..<] = [];
    var stack: Walk[>..<] = [];
    for root, id in graph.nodes {
        if !root.reachable || visited[id] { continue; }
        visited[id] = true;
        stack.push(Walk { id as u32 });
        while stack.len != 0 {
            if !charge(graph) { return false; }
            let frame = stack[stack.len - 1];
            let node = graph.nodes[frame.node];
            if frame.next < node.edge_count {
                stack[stack.len - 1].next++;
                let child = graph.edges[node.edge_start + frame.next];
                if !visited[child] { visited[child] = true; stack.push(Walk { child }); }
            } else {
                order.push(frame.node);
                stack.resize(stack.len - 1, Walk { 0 });
            }
        }
    }
    var remaining = order.len;
    while remaining != 0 {
        remaining--;
        let root = order[remaining];
        if graph.nodes[root].component != 0xFFFFFFFF { continue; }
        pending.resize(0, 0);
        pending.push(root);
        graph.nodes[root].component = graph.components;
        cursor = 0;
        while cursor < pending.len {
            if !charge(graph) { return false; }
            let node = graph.nodes[pending[cursor]];
            cursor++;
            for i in node.reverse_count {
                let child = graph.reverse[node.reverse_start + i];
                if graph.nodes[child].reachable && graph.nodes[child].component == 0xFFFFFFFF {
                    graph.nodes[child].component = graph.components;
                    pending.push(child);
                }
            }
        }
        if pending.len > 1 { for id in pending { graph.nodes[id].cyclic = true; } }
        else {
            let node = graph.nodes[root];
            for i in node.edge_count { if graph.edges[node.edge_start + i] == root { graph.nodes[root].cyclic = true; } }
        }
        graph.components++;
    }
    for node, id in graph.nodes {
        let kind = goose_wire_derive_input::string(doc, node.record, "kind");
        if goose_wire_derive_capture::kind(doc, node.record) == 2 { graph.nodes[id].ownership = 5; continue; }
        if kind == "slice" { graph.nodes[id].ownership = 4; }
        else if kind == "reference" { graph.nodes[id].ownership = 2; }
        else if goose_wire_derive_input::string(doc, node.record, "placement") == "root" { graph.nodes[id].ownership = 8; }
    }
    // Monotone worklist propagation on transpose edges; facts never retract.
    pending.resize(0, 0);
    for node, id in graph.nodes { if node.reachable { pending.push(id as u32); } }
    cursor = 0;
    while cursor < pending.len {
        let id = pending[cursor];
        cursor++;
        let node = graph.nodes[id];
        for i in node.reverse_count {
            if !charge(graph) { return false; }
            let parent = graph.reverse[node.reverse_start + i];
            let facts = graph.nodes[parent].ownership | node.ownership;
            if facts != graph.nodes[parent].ownership { graph.nodes[parent].ownership = facts; pending.push(parent); }
        }
    }
    return true;
}
