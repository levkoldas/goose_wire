import std;
import model;
import error;
import workspace;
import tape;
import descriptor;
import postcard;

fn primitive(graph: goose_wire_descriptor::DescriptorGraph&, kind: u8) {
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: graph.types.len as u32, kind: kind });
}
fn fixture(kind: u8, bytes: const u8[:], a: u64, b: u64, canonical: const u8[:]) {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    primitive(graph, kind);
    var owner = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_postcard::decode_exact(bytes, graph, 0, owner, ws, goose_wire_model::Limits {}));
    assert(owner.domain == goose_wire_model::Domain.Model && owner.tokens.len == 1);
    assert(owner.tokens[0].kind == kind && owner.tokens[0].a == a && owner.tokens[0].b == b);
    assert(goose_wire_workspace::reset(ws));
    var out: u8[>..<] = [];
    assert(goose_wire_postcard::encode(goose_wire_tape::root(owner), graph, 0, out, ws, goose_wire_model::Limits {}));
    assert(out == canonical);
}
fn rejected(kind: u8, bytes: const u8[:], category: goose_wire_error::Category) {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    primitive(graph, kind);
    var owner = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(!goose_wire_postcard::decode_exact(bytes, graph, 0, owner, ws, goose_wire_model::Limits {}));
    assert(ws.error.category == category && !owner.published);
}
fn compounds() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    primitive(graph, goose_wire_model::U8); // 0
    primitive(graph, goose_wire_model::UNIT); // 1
    primitive(graph, goose_wire_model::TEXT); // 2
    graph.edges.append([0 as u32, 0, 2, 0, 2, 0, 0, 1]);
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 3, kind: goose_wire_model::SOME, edge_start: 0, edge_count: 1 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 4, kind: goose_wire_model::SEQUENCE, edge_start: 0, edge_count: 1 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 5, kind: goose_wire_model::TUPLE, edge_start: 1, edge_count: 2, arity: 2 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 6, kind: goose_wire_model::MAP, edge_start: 3, edge_count: 2 });
    graph.strings.append("xname");
    graph.fields.push(goose_wire_descriptor::FieldDescriptor { id: 0, declared_type_id: 0, type_id: 0, name_offset: 0, name_length: 1 });
    graph.fields.push(goose_wire_descriptor::FieldDescriptor { id: 1, declared_type_id: 2, type_id: 2, name_offset: 1, name_length: 4 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 7, kind: goose_wire_model::STRUCT, field_count: 2 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 8, kind: goose_wire_model::ENUM, variant_count: 4 });
    graph.variants.push(goose_wire_descriptor::VariantDescriptor { declaration_index: 0, payload_type: 1, kind: goose_wire_model::VARIANT_UNIT });
    graph.variants.push(goose_wire_descriptor::VariantDescriptor { declaration_index: 3, payload_type: 0, kind: goose_wire_model::VARIANT_NEWTYPE });
    graph.variants.push(goose_wire_descriptor::VariantDescriptor { declaration_index: 128, payload_type: 5, kind: goose_wire_model::VARIANT_TUPLE });
    graph.variants.push(goose_wire_descriptor::VariantDescriptor { declaration_index: 255, payload_type: 7, kind: goose_wire_model::VARIANT_STRUCT });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 9, kind: goose_wire_model::NEWTYPE, edge_start: 0, edge_count: 1 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 10, kind: goose_wire_model::UNIT_STRUCT });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 11, kind: goose_wire_model::TUPLE_STRUCT, edge_start: 1, edge_count: 2, arity: 2 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 12, kind: goose_wire_model::SEQUENCE, edge_start: 7, edge_count: 1 });
    var owner = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let ids: u32[13] = [3, 3, 4, 5, 6, 7, 8, 8, 8, 8, 9, 10, 11];
    // These are independent exact wire fixtures, not output from the encoder.
    let wires: const u8[:][13] = ["\x00", "\x01\x07", "\x03\x01\x02\x03", "\x07\x01A", "\x01\x07\x01A", "\x07\x01A", "\x00", "\x03\x07", "\x80\x01\x07\x01A", "\xFF\x01\x07\x01A", "\x07", "", "\x07\x01A"];
    let kinds: u8[13] = [goose_wire_model::NONE, goose_wire_model::SOME, goose_wire_model::SEQUENCE, goose_wire_model::TUPLE, goose_wire_model::MAP, goose_wire_model::STRUCT, goose_wire_model::VARIANT_UNIT, goose_wire_model::VARIANT_NEWTYPE, goose_wire_model::VARIANT_TUPLE, goose_wire_model::VARIANT_STRUCT, goose_wire_model::NEWTYPE, goose_wire_model::UNIT_STRUCT, goose_wire_model::TUPLE_STRUCT];
    for i in ids.len {
        assert(goose_wire_postcard::decode_exact(wires[i], graph, ids[i], owner, ws, goose_wire_model::Limits {}));
        assert(owner.tokens[0].kind == kinds[i]);
        if kinds[i] == goose_wire_model::STRUCT || kinds[i] == goose_wire_model::VARIANT_STRUCT {
            assert(owner.tokens[0].c == 2 && owner.tokens.len == 5);
            assert(owner.tokens[1].kind == goose_wire_model::TEXT && owner.tokens[3].kind == goose_wire_model::TEXT);
        }
        assert(goose_wire_workspace::reset(ws));
        var out: u8[>..<] = [];
        assert(goose_wire_postcard::encode(goose_wire_tape::root(owner), graph, ids[i], out, ws, goose_wire_model::Limits {}));
        assert(out == wires[i]);
        assert(goose_wire_workspace::reset(ws));
    }
    assert(goose_wire_postcard::decode_exact("\x03", graph, 12, owner, ws, goose_wire_model::Limits {}));
    assert(owner.tokens.len == 4 && owner.tokens[0].c == 3);
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_postcard::decode_exact("\x01", graph, 8, owner, ws, goose_wire_model::Limits {}));
    assert(ws.error.category == goose_wire_error::Category.UnknownVariant);
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_postcard::decode_exact("\x02", graph, 3, owner, ws, goose_wire_model::Limits {}));
    assert(ws.error.category == goose_wire_error::Category.Syntax);
    assert(goose_wire_workspace::reset(ws));
    var limits = goose_wire_model::Limits {};
    limits.elements = 2;
    assert(!goose_wire_postcard::decode_exact("\x03", graph, 12, owner, ws, limits));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws));
    limits = goose_wire_model::Limits {};
    limits.depth = 0;
    assert(!goose_wire_postcard::decode_exact("\x00", graph, 4, owner, ws, limits));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_postcard::decode_exact("\x07", graph, 0, owner, ws, goose_wire_model::Limits {}));
    assert(goose_wire_workspace::reset(ws));
    var out: u8[>..<] = [99];
    assert(!goose_wire_postcard::encode(goose_wire_tape::root(owner), graph, 1, out, ws, goose_wire_model::Limits {}));
    assert(ws.error.category == goose_wire_error::Category.TypeMismatch && out.len == 1 && out[0] == 99);
}
fn descriptor_lengths() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    primitive(graph, goose_wire_model::U8);
    graph.edges.append([0 as u32, 0]);
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 1, kind: goose_wire_model::SEQUENCE, edge_count: 1 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 2, kind: goose_wire_model::MAP, edge_count: 2 });
    primitive(graph, goose_wire_model::TEXT);
    primitive(graph, goose_wire_model::BYTES);
    primitive(graph, goose_wire_model::CHAR);
    let short: const u8[:][5] = ["\x01\x07", "\x01\x07\x08", "\x01A", "\x01\xFF", "\x01A"];
    let exact: const u8[:][5] = ["\x02\x07\x08", "\x02\x07\x08\x09\x0A", "\x02AB", "\x02\xFF\x00", "\x02\xC2\xA2"];
    let long: const u8[:][5] = ["\x03\x07\x08\x09", "\x03\x07\x08\x09\x0A\x0B\x0C", "\x03ABC", "\x03\xFF\x00\x01", "\x03\xE2\x82\xAC"];
    for i in short.len {
        let id = i as u32 + 1;
        var owner = goose_wire_tape::DocumentOwner {};
        var ws = goose_wire_workspace::DecodeWorkspace {};
        for bytes in [short[i], long[i]] {
            graph.types[id].min_length = 0;
            graph.types[id].max_length = 3;
            assert(goose_wire_postcard::decode_exact(bytes, graph, id, owner, ws, goose_wire_model::Limits {}));
            assert(goose_wire_workspace::reset(ws));
            graph.types[id].min_length = 2;
            graph.types[id].max_length = 2;
            var out: u8[>..<] = [99];
            assert(!goose_wire_postcard::encode(goose_wire_tape::root(owner), graph, id, out, ws, goose_wire_model::Limits {}));
            assert(ws.error.category == goose_wire_error::Category.InvalidLength && out == "c" && ws.accounting.output_bytes == 0);
            assert(goose_wire_workspace::reset(ws));
            assert(!goose_wire_postcard::decode_exact(bytes, graph, id, owner, ws, goose_wire_model::Limits {}));
            assert(ws.error.category == goose_wire_error::Category.InvalidLength && !owner.published && ws.accounting.input_bytes == 1);
            assert(goose_wire_workspace::reset(ws));
        }
        assert(goose_wire_postcard::decode_exact(exact[i], graph, id, owner, ws, goose_wire_model::Limits {}));
        assert(goose_wire_workspace::reset(ws));
        var output: u8[>..<] = [];
        assert(goose_wire_postcard::encode(goose_wire_tape::root(owner), graph, id, output, ws, goose_wire_model::Limits {}));
        assert(output == exact[i]);
    }
}
fn registered_field_schema() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    primitive(graph, goose_wire_model::U16);
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 1, kind: goose_wire_model::STRUCT, field_count: 1 });
    graph.strings.append("n");
    graph.fields.push(goose_wire_descriptor::FieldDescriptor {
        id: 0, declared_type_id: 0, type_id: 0, name_length: 1, input_length: 1,
        encode_callable: 1, decode_callable: 2
    });
    var owner = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(!goose_wire_postcard::decode_exact("\xAC\x02", graph, 1, owner, ws, goose_wire_model::Limits {}));
    assert(ws.error.category == goose_wire_error::Category.UnsupportedCapability && !owner.published);
    assert(goose_wire_workspace::reset(ws));
    graph.fields[0].policies |= goose_wire_descriptor::EXPLICIT_WIRE;
    assert(goose_wire_postcard::decode_exact("\xAC\x02", graph, 1, owner, ws, goose_wire_model::Limits {}));
    assert(owner.tokens[0].kind == goose_wire_model::STRUCT && owner.tokens[0].c == 1);
    assert(owner.tokens[2].kind == goose_wire_model::U16 && owner.tokens[2].a == 300);
    assert(goose_wire_workspace::reset(ws));
    var output: u8[>..<] = [];
    assert(goose_wire_postcard::encode(goose_wire_tape::root(owner), graph, 1, output, ws, goose_wire_model::Limits {}));
    assert(output == "\xAC\x02");
    for forbidden in [goose_wire_descriptor::FLATTEN, goose_wire_descriptor::SKIP_SERIALIZING, goose_wire_descriptor::SKIP_DESERIALIZING] {
        assert(goose_wire_workspace::reset(ws));
        graph.fields[0].policies = 3 | goose_wire_descriptor::EXPLICIT_WIRE | forbidden;
        assert(!goose_wire_postcard::decode_exact("\xAC\x02", graph, 1, owner, ws, goose_wire_model::Limits {}));
        assert(ws.error.category == goose_wire_error::Category.UnsupportedCapability && !owner.published);
    }
}

fn main() {
    fixture(goose_wire_model::U16, "\x80\x00", 0, 0, "\x00");
    fixture(goose_wire_model::U16, "\x80\x80\x00", 0, 0, "\x00");
    fixture(goose_wire_model::U16, "\xFF\xFF\x03", 65535, 0, "\xFF\xFF\x03");
    rejected(goose_wire_model::U16, "\x80\x80\x04", goose_wire_error::Category.Range);
    rejected(goose_wire_model::U16, "\x80\x80\x80\x00", goose_wire_error::Category.Range);
    rejected(goose_wire_model::U32, "\xFF\xFF\xFF\xFF\x10", goose_wire_error::Category.Range);
    rejected(goose_wire_model::U64, "\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x02", goose_wire_error::Category.Range);
    rejected(goose_wire_model::U16, "\x80", goose_wire_error::Category.UnexpectedEnd);
    fixture(goose_wire_model::BOOL, "\x01", 1, 0, "\x01");
    fixture(goose_wire_model::U8, "\xFF", 255, 0, "\xFF");
    fixture(goose_wire_model::U32, "\xFF\xFF\xFF\xFF\x0F", 0xFFFFFFFF, 0, "\xFF\xFF\xFF\xFF\x0F");
    fixture(goose_wire_model::U64, "\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x01", 0xFFFFFFFFFFFFFFFF, 0, "\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x01");
    fixture(goose_wire_model::I32, "\xFF\xFF\xFF\xFF\x0F", 0xFFFFFFFF80000000, 0xFFFFFFFFFFFFFFFF, "\xFF\xFF\xFF\xFF\x0F");
    fixture(goose_wire_model::I64, "\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x01", 0x8000000000000000, 0xFFFFFFFFFFFFFFFF, "\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x01");
    fixture(goose_wire_model::TEXT, "\x02Hi", 0, 2, "\x02Hi");
    fixture(goose_wire_model::BYTES, "\x02\xFF\x00", 0, 2, "\x02\xFF\x00");
    fixture(goose_wire_model::I8, "\x01", 1, 0, "\x01");
    fixture(goose_wire_model::I8, "\xFF", 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF, "\xFF");
    fixture(goose_wire_model::I16, "\x01", 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF, "\x01");
    fixture(goose_wire_model::I16, "\xFF\xFF\x03", 0xFFFFFFFFFFFF8000, 0xFFFFFFFFFFFFFFFF, "\xFF\xFF\x03");
    fixture(goose_wire_model::U128, "\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x03", 0xFFFFFFFFFFFFFFFF, 0xFFFFFFFFFFFFFFFF, "\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x03");
    fixture(goose_wire_model::I128, "\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x03", 0, 0x8000000000000000, "\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x03");
    rejected(goose_wire_model::U128, "\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x04", goose_wire_error::Category.Range);
    fixture(goose_wire_model::CHAR, "\x02\xC2\xA2", 0xA2, 0, "\x02\xC2\xA2");
    fixture(goose_wire_model::CHAR, "\x04\xF4\x8F\xBF\xBF", 0x10FFFF, 0, "\x04\xF4\x8F\xBF\xBF");
    rejected(goose_wire_model::CHAR, "\x00", goose_wire_error::Category.InvalidText);
    rejected(goose_wire_model::CHAR, "\x02AB", goose_wire_error::Category.InvalidText);
    rejected(goose_wire_model::CHAR, "\x03\xED\xA0\x80", goose_wire_error::Category.InvalidText);
    rejected(goose_wire_model::TEXT, "\x02\xC0\x80", goose_wire_error::Category.InvalidText);
    rejected(goose_wire_model::TEXT, "\x03AB", goose_wire_error::Category.UnexpectedEnd);
    rejected(goose_wire_model::BOOL, "\x02", goose_wire_error::Category.Syntax);
    fixture(goose_wire_model::F32, "\x00\x06\x00\xC2", 0xC2000600, 0, "\x00\x06\x00\xC2");
    fixture(goose_wire_model::F64, "\x00\x00\x00\x00\xC0\x00\x40\xC0", 0xC04000C000000000, 0, "\x00\x00\x00\x00\xC0\x00\x40\xC0");
    fixture(goose_wire_model::UNIT, "", 0, 0, "");
    rejected(goose_wire_model::UNIT, "\x00", goose_wire_error::Category.Syntax);
    var graph = goose_wire_descriptor::DescriptorGraph {};
    primitive(graph, goose_wire_model::UNIT);
    var owner = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var cursor: i64 = 0;
    assert(goose_wire_postcard::decode_next("\x07", cursor, graph, 0, owner, ws, goose_wire_model::Limits {}));
    assert(cursor == 0 && ws.accounting.input_bytes == 0);
    compounds();
    descriptor_lengths();
    registered_field_schema();
    print("Postcard exact schema, varint, scalar, compound and limit fixtures passed");
}
