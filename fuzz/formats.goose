namespace harness_formats;
import std;
import os;
import goose_wire from "../goose_wire";
import goose_wire.model;
import goose_wire.error;
import goose_wire.workspace;
import goose_wire.tape;
import goose_wire.descriptor;
import goose_wire.json_format;
import goose_wire.cbor;
import goose_wire.msgpack;
import goose_wire.postcard;

// Postcard always has an explicit declaration; the default campaign is Seq<U64>.
fn graph(out: goose_wire_descriptor::DescriptorGraph&, kind: u8 = goose_wire_model::SEQUENCE) {
    if kind == goose_wire_model::SEQUENCE {
        out.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::U64 });
        out.edges.push(0);
        out.types.push(goose_wire_descriptor::TypeDescriptor { id: 1, kind: goose_wire_model::SEQUENCE, edge_count: 1 });
    } else { out.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: kind }); }
}
fn root_type(schema: goose_wire_descriptor::DescriptorGraph&) -> u32 { assert(schema.types.len != 0); return schema.types.len as u32 - 1; }
fn postcard_kind(name: const u8[:]) -> u8 {
    if name == "postcard" || name == "sequence-u64" { return goose_wire_model::SEQUENCE; }
    if name == "postcard-u16" || name == "u16" { return goose_wire_model::U16; }
    if name == "postcard-i8" || name == "i8" { return goose_wire_model::I8; }
    if name == "postcard-i16" || name == "i16" { return goose_wire_model::I16; }
    if name == "postcard-char" || name == "char" { return goose_wire_model::CHAR; }
    if name == "postcard-u128" || name == "u128" { return goose_wire_model::U128; }
    if name == "postcard-unit" || name == "unit" { return goose_wire_model::UNIT; }
    abort("unsupported explicit Postcard fuzz schema");
}
fn format(name: const u8[:]) -> u8 {
    if name == "json" { return 0; }
    if name == "cbor" { return 1; }
    if name == "msgpack" { return 2; }
    if name == "postcard" || name == "postcard-u16" || name == "postcard-i8" || name == "postcard-i16" || name == "postcard-char" || name == "postcard-u128" || name == "postcard-unit" { return 3; }
    abort("format must be json, cbor, msgpack or postcard");
}
fn parse(kind: u8, input: const u8[:], doc: goose_wire_tape::DocumentOwner&,
         ws: goose_wire_workspace::DecodeWorkspace&, schema: goose_wire_descriptor::DescriptorGraph&) -> bool {
    if kind == 0 { return goose_wire_json::parse_document(input, doc, ws); }
    if kind == 1 { return goose_wire_cbor::parse_document(input, doc, ws, ws.limits); }
    if kind == 2 { return goose_wire_msgpack::parse_document(input, doc, ws, goose_wire_msgpack::Options {}); }
    assert(kind == 3);
    return goose_wire_postcard::decode_exact(input, schema, root_type(schema), doc, ws, ws.limits);
}
fn encode(kind: u8, doc: goose_wire_tape::DocumentOwner&, out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&,
          schema: goose_wire_descriptor::DescriptorGraph&) -> bool {
    if kind == 0 { return goose_wire_json::write_document(doc, out, ws); }
    if kind == 1 { return goose_wire_cbor::encode_append(goose_wire_tape::root(doc), out, ws, goose_wire_cbor::Options {}, ws.limits); }
    if kind == 2 { return goose_wire_msgpack::write_document(goose_wire_tape::root(doc), out, ws, goose_wire_msgpack::Options {}); }
    assert(kind == 3);
    return goose_wire_postcard::encode(goose_wire_tape::root(doc), schema, root_type(schema), out, ws, ws.limits);
}
fn check_parse(ok: bool, doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) {
    if ok {
        assert(doc.published && ws.state == goose_wire_model::State.Complete);
        assert(ws.error.category == goose_wire_error::Category.None);
    } else {
        assert(!doc.published && ws.state == goose_wire_model::State.Failed);
        assert(ws.error.category != goose_wire_error::Category.None);
        // No misuse is expected in the payload path. Never hide a harness bug.
        assert(ws.error.category != goose_wire_error::Category.APIState);
        assert(ws.error.category != goose_wire_error::Category.IO);
        assert(ws.error.category != goose_wire_error::Category.Cancelled);
    }
}
fn same(left: goose_wire_tape::DocumentOwner&, right: goose_wire_tape::DocumentOwner&) {
    assert(left.tokens.len == right.tokens.len && left.bytes == right.bytes);
    for item, i in left.tokens {
        let other = right.tokens[i];
        assert(item.kind == other.kind && item.flags == other.flags && item.next == other.next);
        assert(item.a == other.a && item.b == other.b && item.c == other.c);
    }
}

fn argument(index: i64) -> u8[>..] {
    var text: u8[>..] = [];
    arg(index, text);
    return text;
}
