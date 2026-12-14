import std;
import goose_wire from "../../goose_wire";
import goose_wire.api;
import goose_wire.model;
import goose_wire.error;
import goose_wire.workspace;
import goose_wire.descriptor;
import goose_wire.encode;
import goose_wire.decode;
import goose_wire.integer;

// A recursive application graph owns one flat pool, never independently growable
// child owners. The wire tuple is [root_id, [[value, next_id], ...]]. NO_NODE
// terminates a chain; other IDs are checked against the completed pool.
type NodeId = u32;
let NO_NODE: NodeId = 0xFFFFFFFF;
struct Node { value: u16, next: NodeId }
// Replacement may shrink the pool; only value IDs, never node views, escape.
root struct Chain { root: NodeId = NO_NODE, nodes: Node[>..<] = [] }

fn valid(chain: Chain&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    if chain.root != NO_NODE && chain.root as u64 >= chain.nodes.len as u64 {
        return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "root NodeId is outside the pool");
    }
    for node in chain.nodes {
        if node.next != NO_NODE && node.next as u64 >= chain.nodes.len as u64 {
            return goose_wire_workspace::fail(ws, goose_wire_error::Category.Conversion, 0, "next NodeId is outside the pool");
        }
    }
    return true;
}
fn encode_chain<E>(chain: Chain&, encoder: E&, ws: goose_wire_workspace::DecodeWorkspace&,
                   limits: goose_wire_model::Limits) -> bool {
    if !goose_wire_encode::begin(encoder, ws, limits) { return false; }
    fn failure() { goose_wire_encode::abort(encoder, ws); return false from encode_chain; }
    if !valid(chain, ws) { failure(); }
    if !goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::TUPLE, true, 2, 0) ||
       !goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U32, goose_wire_integer::from_u64(chain.root)) ||
       !goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::SEQUENCE, true, chain.nodes.len as u64, 0) { failure(); }
    for node in chain.nodes {
        if !goose_wire_encode::begin_compound(encoder, ws, goose_wire_model::TUPLE, true, 2, 0) ||
           !goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U16, goose_wire_integer::from_u64(node.value)) ||
           !goose_wire_encode::unsigned(encoder, ws, goose_wire_model::U32, goose_wire_integer::from_u64(node.next)) ||
           !goose_wire_encode::end_compound(encoder, ws) { failure(); }
    }
    if !goose_wire_encode::end_compound(encoder, ws) || !goose_wire_encode::end_compound(encoder, ws) ||
       !goose_wire_encode::finish(encoder, ws) { failure(); }
    return true;
}
fn element(parent: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&) -> goose_wire_decode::Cursor, bool {
    let cursor, found = goose_wire_decode::next_element(parent, ws);
    if !found { goose_wire_decode::fail_value(parent, ws, goose_wire_error::Category.InvalidLength, "missing pool tuple element"); }
    return cursor, found;
}
// This explicit replacement seed constructs a caller-owned pool. Failure may
// expose a partially populated replacement, as decode_with_seed permits;
// callers requiring rollback must supply a transactional seed instead.
fn decode_chain(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&, chain: Chain&) -> bool {
    chain.root = NO_NODE;
    chain.nodes.resize(0, Node { 0, NO_NODE });
    if !goose_wire_decode::open(cursor, ws, false) { return false; }
    let root, have_root = element(cursor, ws);
    if !have_root { return false; }
    let root_id, root_ok = goose_wire_decode::unsigned(root, ws, 32);
    if !root_ok || !goose_wire_decode::finish_child(cursor, root, ws) { return false; }
    let nodes, have_nodes = element(cursor, ws);
    if !have_nodes || !goose_wire_decode::open(nodes, ws, false) { return false; }
    loop {
        let item, found = goose_wire_decode::next_element(nodes, ws);
        if !found { break; }
        if !goose_wire_decode::open(item, ws, false) { return false; }
        let value, have_value = element(item, ws);
        if !have_value { return false; }
        let number, value_ok = goose_wire_decode::unsigned(value, ws, 16);
        if !value_ok || !goose_wire_decode::finish_child(item, value, ws) { return false; }
        let next, have_next = element(item, ws);
        if !have_next { return false; }
        let next_id, next_ok = goose_wire_decode::unsigned(next, ws, 32);
        if !next_ok || !goose_wire_decode::finish_child(item, next, ws) ||
           !goose_wire_decode::close(item, ws) || !goose_wire_decode::finish_child(nodes, item, ws) { return false; }
        let node = Node { number as u16, next_id as NodeId };
        if !goose_wire_workspace::reserve_result(ws, storage_size(node) as u64, 0) { return false; }
        chain.nodes.push(node);
    }
    if !goose_wire_decode::close(nodes, ws) || !goose_wire_decode::finish_child(cursor, nodes, ws) ||
       !goose_wire_decode::close(cursor, ws) { return false; }
    chain.root = root_id as NodeId;
    return valid(chain, ws);
}
fn main() {
    let wire = "[0,[[7,1],[9,4294967295]]]";
    var chain = Chain {};
    chain.nodes.push(Node { 65535, NO_NODE });
    var graph = goose_wire_descriptor::DescriptorGraph {};
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    var decode_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_api::decode_with_seed(wire, goose_wire_model::Format.JSON, chain, graph, 0,
        parse_ws, decode_ws, goose_wire_api::Options {}, decode_chain));
    assert(chain.root == 0 && chain.nodes.len == 2);
    assert(chain.nodes[chain.root].value == 7 && chain.nodes[chain.root].next == 1);
    assert(chain.nodes[chain.nodes[chain.root].next].value == 9 && chain.nodes[1].next == NO_NODE);
    assert(goose_wire_workspace::reset(parse_ws));
    // Nodes own their values and IDs; no input or parser-tape view survives.
    assert(chain.nodes[1].value == 9);
    var encode_ws = goose_wire_workspace::DecodeWorkspace {};
    let output = goose_wire_api::to_bytes(chain, goose_wire_model::Format.JSON, encode_ws,
        goose_wire_model::Limits {}, goose_wire_api::Options {}, encode_chain);
    match output { Value item => assert(item.value == wire), Error item => abort(item.error.detail) }
    assert(encode_ws.accounting.model_tokens == 0);
    var invalid = Chain {};
    assert(goose_wire_workspace::reset(decode_ws));
    assert(!goose_wire_api::decode_with_seed("[0,[[7,2]]]", goose_wire_model::Format.JSON, invalid, graph, 0,
        parse_ws, decode_ws, goose_wire_api::Options {}, decode_chain));
    assert(decode_ws.error.category == goose_wire_error::Category.Conversion);
    assert(invalid.nodes.len == 1 && invalid.nodes[0].next == 2);
    assert(goose_wire_workspace::reset(encode_ws));
    var prefix: u8[>..<] = "prefix";
    let rejected = goose_wire_api::encode_append(invalid, goose_wire_model::Format.JSON, prefix, encode_ws,
        goose_wire_model::Limits {}, goose_wire_api::Options {}, encode_chain);
    assert(!rejected.success && rejected.bytes_written == 0 && prefix == "prefix");
    assert(encode_ws.error.category == goose_wire_error::Category.Conversion);
    print("caller-owned recursive NodeId pool, custom seed construction and exact output complete");
}
