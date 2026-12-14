// Admission/cursor commits and failure cleanup are observable independently of
// failure-plan enumeration. Owned partial builders remain charged until reset.
import std;
import goose_wire from "../goose_wire";
import goose_wire.model;
import goose_wire.error;
import goose_wire.workspace;
import goose_wire.tape;
import goose_wire.json_format;
import goose_wire.cbor;
import goose_wire.msgpack;
import goose_wire.postcard;
import goose_wire.descriptor;

fn retained_then_reset(owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) {
    assert(!owner.published && ws.frames.len == 0 && ws.indices.len == 0 && ws.path.len == 0);
    assert(ws.accounting.scratch_bytes == 0);
    assert(ws.accounting.result_bytes == owner.billed_bytes && ws.accounting.retained_tokens == owner.billed_tokens);
    let accounting = ws.accounting;
    let first = ws.error;
    assert(goose_wire_tape::reset(owner, ws));
    assert(ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
    assert(ws.accounting.input_bytes == accounting.input_bytes && ws.accounting.work == accounting.work);
    assert(ws.accounting.tokens == accounting.tokens && ws.accounting.output_bytes == accounting.output_bytes);
    assert(ws.error.category == first.category && ws.error.offset == first.offset && ws.error.detail == first.detail);
    assert(ws.error.path == first.path);
}
fn json() {
    for input in ["[1,]", "[\"\\q\"]", "[truX]", "[true,x]"] {
        var owner = goose_wire_tape::DocumentOwner {};
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var parser = goose_wire_json::Parser {};
        assert(goose_wire_json::begin(parser, owner, ws));
        let result = goose_wire_json::feed(parser, input, true, owner, ws);
        assert(result.status == goose_wire_json::Status.Error && ws.error.category == goose_wire_error::Category.Syntax);
        assert(result.consumed == ws.accounting.input_bytes && parser.offset == result.consumed);
        assert(result.consumed == ws.error.offset + 1);
        retained_then_reset(owner, ws);
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_json::parse_document("[true]", owner, ws));
    }
    // The incomplete number's delimiter is examined but never admitted.
    var owner = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var parser = goose_wire_json::Parser {};
    assert(goose_wire_json::begin(parser, owner, ws));
    let result = goose_wire_json::feed(parser, "1e ", true, owner, ws);
    assert(result.status == goose_wire_json::Status.Error && result.consumed == 2);
    assert(ws.accounting.input_bytes == 2 && ws.error.offset == 2 && parser.root_end == 0);
    retained_then_reset(owner, ws);
}
fn cbor() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var cursor = goose_wire_cbor::Cursor {};
    ws.limits.work = 0;
    assert(!goose_wire_cbor::take("\x01", cursor, 1, ws));
    assert(cursor.position == 0 && ws.accounting.input_bytes == 0 && ws.accounting.work == 0);
    assert(goose_wire_workspace::reset(ws));
    var owner = goose_wire_tape::DocumentOwner {};
    let consumed, ok = goose_wire_cbor::decode_next("\x81\x18", owner, ws, goose_wire_model::Limits {});
    assert(!ok && consumed == 2 && ws.accounting.input_bytes == 2);
    assert(ws.error.category == goose_wire_error::Category.UnexpectedEnd && ws.error.offset == 2);
    retained_then_reset(owner, ws);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_cbor::parse_document("\x81\x01", owner, ws, goose_wire_model::Limits {}));
}
fn msgpack() {
    var owner = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var position: u64 = 0;
    assert(!goose_wire_msgpack::parse_inner("\x91\xA1\xFF", position, owner, ws, true, goose_wire_msgpack::Options {}));
    assert(position == 3 && ws.accounting.input_bytes == 3);
    assert(ws.error.category == goose_wire_error::Category.InvalidText && ws.error.offset == 2);
    assert(ws.error.path.len == 1 && ws.error.path[0].kind == goose_wire_error::SegmentKind.Index && ws.error.path[0].id == 0);
    retained_then_reset(owner, ws);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_msgpack::parse_document("\x91\xC3", owner, ws, goose_wire_msgpack::Options {}));
}
fn postcard() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::BOOL });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 1, kind: goose_wire_model::SEQUENCE, edge_count: 1 });
    graph.edges.push(0);
    var owner = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var cursor: i64 = 0;
    assert(!goose_wire_postcard::decode_next("\x02\x01\x02", cursor, graph, 1, owner, ws, goose_wire_model::Limits {}));
    assert(cursor == 3 && ws.accounting.input_bytes == 3);
    assert(ws.error.category == goose_wire_error::Category.Syntax && ws.error.offset == 2);
    assert(ws.error.path.len == 1 && ws.error.path[0].kind == goose_wire_error::SegmentKind.Index && ws.error.path[0].id == 1);
    retained_then_reset(owner, ws);
    assert(goose_wire_workspace::reset(ws));
    graph.types[0].kind = goose_wire_model::TEXT;
    cursor = 0;
    assert(!goose_wire_postcard::decode_next("\x01\x01\xFF", cursor, graph, 1, owner, ws, goose_wire_model::Limits {}));
    assert(cursor == 3 && ws.accounting.input_bytes == 3 && ws.error.offset == 2);
    assert(ws.error.category == goose_wire_error::Category.InvalidText && ws.error.path.len == 1 && ws.error.path[0].id == 0);
    retained_then_reset(owner, ws);
    assert(goose_wire_workspace::reset(ws));
    var token = goose_wire_model::Token { kind: goose_wire_model::TEXT };
    assert(goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Model, 0));
    ws.limits.work = 1;
    cursor = 0;
    assert(!goose_wire_postcard::scalar_decode("\x01A", cursor, graph.types[0], token, owner, ws));
    assert(cursor == 1 && ws.accounting.input_bytes == 1 && ws.accounting.work == 1);
    retained_then_reset(owner, ws);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_postcard::decode_exact("\x01\x01A", graph, 1, owner, ws, goose_wire_model::Limits {}));
}
fn fragment_routing() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var output: u8[>..<] = [];
    ws.output_is_scratch = true;
    ws.limits.output_bytes = 0;
    assert(goose_wire_msgpack::emit(output, 0x1234, 2, ws));
    assert(goose_wire_msgpack::emit_bytes(output, "Ada", ws));
    assert(goose_wire_postcard::write_byte(output, 255, ws));
    assert(output == "\x12\x34Ada\xFF" && ws.accounting.scratch_bytes == 6);
    assert(ws.accounting.output_bytes == 0);
    output.resize(0, 0);
    assert(goose_wire_workspace::release_scratch(ws, 6, 0));
    assert(goose_wire_workspace::reset(ws) && !ws.output_is_scratch);
    ws.limits = goose_wire_model::Limits { output_bytes: 2 };
    assert(!goose_wire_msgpack::emit_bytes(output, "Ada", ws));
    assert(output.len == 0 && ws.accounting.output_bytes == 0 && ws.accounting.scratch_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    ws.limits = goose_wire_model::Limits { scratch_bytes: 2, output_bytes: 0 };
    ws.output_is_scratch = true;
    assert(!goose_wire_msgpack::emit_bytes(output, "Ada", ws));
    assert(output.len == 0 && ws.accounting.scratch_bytes == 0 && ws.accounting.output_bytes == 0);
    assert(goose_wire_workspace::reset(ws) && !ws.output_is_scratch);
    ws.limits = goose_wire_model::Limits {};
    assert(goose_wire_postcard::write_byte(output, 255, ws));
    assert(output == "\xFF" && ws.accounting.output_bytes == 1 && ws.accounting.scratch_bytes == 0);
}
fn main() {
    json(); cbor(); msgpack(); postcard();
    fragment_routing();
    print("admitted source counts, owned diagnostics, retained builders and reclaimed scratch assertions complete");
}
