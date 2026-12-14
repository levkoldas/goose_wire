// Independent fixed expectations for design §23's targeted mutation checks.
import std;
import os;
import binary;
import goose_wire from "../goose_wire";
import goose_wire.model;
import goose_wire.error;
import goose_wire.workspace;
import goose_wire.tape;
import goose_wire.json_format;
import goose_wire.postcard;
import goose_wire.descriptor;
import goose_wire.number;

fn limits() {
    assert(goose_wire_model::within(0, 0, 0));
    assert(goose_wire_model::within(1, 2, 3));
    assert(!goose_wire_model::within(1, 3, 3));
    assert(goose_wire_model::within(0xFFFFFFFFFFFFFFFE, 1, 0xFFFFFFFFFFFFFFFF));
    assert(!goose_wire_model::within(0xFFFFFFFFFFFFFFFF, 1, 0xFFFFFFFFFFFFFFFF));
    var ws = goose_wire_workspace::DecodeWorkspace {};
    ws.limits.result_bytes = 3;
    assert(goose_wire_workspace::reserve_result(ws, 3, 0));
    assert(!goose_wire_workspace::reserve_result(ws, 1, 0));
    assert(ws.accounting.result_bytes == 3 && ws.error.category == goose_wire_error::Category.LimitExceeded);
}
fn duplicates() {
    for text in ["{\"a\":1,\"\\u0061\":2}", "{\"a\":1,\"a\":1}"] {
        var owner = goose_wire_tape::DocumentOwner {};
        var ws = goose_wire_workspace::DecodeWorkspace {};
        assert(!goose_wire_json::parse_document(text, owner, ws));
        assert(ws.error.category == goose_wire_error::Category.DuplicateField && !owner.published);
    }
    var owner = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_json::parse_document("{\"a\":1,\"b\":2}", owner, ws));
}
fn varints() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::U16 });
    for text in ["\x80\x80\x04", "\xFF\xFF\x07"] {
        var owner = goose_wire_tape::DocumentOwner {};
        var ws = goose_wire_workspace::DecodeWorkspace {};
        assert(!goose_wire_postcard::decode_exact(text, graph, 0, owner, ws, goose_wire_model::Limits {}));
        assert(ws.error.category == goose_wire_error::Category.Range && !owner.published);
    }
    var owner = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_postcard::decode_exact("\xFF\xFF\x03", graph, 0, owner, ws, goose_wire_model::Limits {}));
    assert(owner.tokens[0].a == 65535);
    // Final model-width validation also rejects narrow-width mutants. Only a
    // full UInt128 overflow can lose its high bit and look like a valid zero.
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 1, kind: goose_wire_model::U128 });
    var overflow = goose_wire_tape::DocumentOwner {};
    var overflow_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(!goose_wire_postcard::decode_exact("\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x04",
        graph, 1, overflow, overflow_ws, goose_wire_model::Limits {}));
    assert(overflow_ws.error.category == goose_wire_error::Category.Range && !overflow.published);
    var maximum = goose_wire_tape::DocumentOwner {};
    var maximum_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_postcard::decode_exact("\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x03",
        graph, 1, maximum, maximum_ws, goose_wire_model::Limits {}));
    let expected: u64 = 0xFFFFFFFFFFFFFFFF;
    assert(maximum.tokens[0].a == expected && maximum.tokens[0].b == expected);
}
fn ties() {
    let texts = ["1.000000059604644775390625", "1.000000178813934326171875",
        "1.000000059604644775390625000000000000000001",
        "1.000000178813934326171874999999999999999999"];
    let expected: u32[4] = [0x3F800000, 0x3F800002, 0x3F800001, 0x3F800001];
    for text, index in texts {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        let value, ok = goose_wire_number::parse_f32(text, ws);
        assert(ok && binary::bits_of_f32(value) == expected[index]);
    }
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let wide, ok = goose_wire_number::parse_f64("1.00000000000000011102230246251565404236316680908203125", ws);
    assert(ok && binary::bits_of_f64(wide) == 0x3FF0000000000000);
}
fn main() {
    let arguments = args();
    assert(arguments.len == 2);
    if arguments[1] == "limit" { limits(); }
    else if arguments[1] == "duplicate" { duplicates(); }
    else if arguments[1] == "varint" { varints(); }
    else { assert(arguments[1] == "float"); ties(); }
    print("targeted mutation behavior assertions complete: ", arguments[1]);
}
