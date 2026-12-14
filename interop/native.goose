import std;
import os;
import goose_wire from "../goose_wire";
import goose_wire.model;
import goose_wire.workspace;
import goose_wire.tape;
import goose_wire.descriptor;
import goose_wire.decode;
import goose_wire.json_format;
import goose_wire.cbor;
import goose_wire.msgpack;
import goose_wire.postcard;

// IDs 0..36 are kind-1. Compound descriptors below use the same declarations
// as Record, Event, TaggedOption and the concrete options in reference.rs.
fn graph_init(graph: goose_wire_descriptor::DescriptorGraph&) {
    for i in 37 { graph.types.push(goose_wire_descriptor::TypeDescriptor { id: i as u32, kind: (i + 1) as u8 }); }
    graph.edges.append([goose_wire_model::U16 as u32 - 1, goose_wire_model::U8 as u32 - 1,
        goose_wire_model::I16 as u32 - 1, goose_wire_model::TEXT as u32 - 1, 18, 40, 6]);
    graph.types[17].edge_count = 1;
    graph.types[21].edge_start = 1; graph.types[21].edge_count = 1;
    graph.types[22].edge_start = 2; graph.types[22].edge_count = 2; graph.types[22].arity = 2;
    let names: const u8[:][8] = ["label", "count", "delta", "enabled", "Idle", "Count", "Pair", "Named"];
    for name in names { graph.strings.append(name); }
    graph.fields.push(goose_wire_descriptor::FieldDescriptor { id: 0, declared_type_id: 14, type_id: 14, name_offset: 0, name_length: 5 });
    graph.fields.push(goose_wire_descriptor::FieldDescriptor { id: 1, declared_type_id: 9, type_id: 9, name_offset: 5, name_length: 5 });
    graph.fields.push(goose_wire_descriptor::FieldDescriptor { id: 2, declared_type_id: 4, type_id: 4, name_offset: 10, name_length: 5 });
    graph.fields.push(goose_wire_descriptor::FieldDescriptor { id: 3, declared_type_id: 0, type_id: 0, name_offset: 15, name_length: 7 });
    graph.types[25].field_count = 3;
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 37, kind: goose_wire_model::STRUCT, field_start: 3, field_count: 1 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 38, kind: goose_wire_model::SOME, edge_start: 4, edge_count: 1 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 39, kind: goose_wire_model::SOME, edge_start: 5, edge_count: 1 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 40, kind: goose_wire_model::SOME, edge_start: 6, edge_count: 1 });
    graph.variants.push(goose_wire_descriptor::VariantDescriptor { declaration_index: 0, payload_type: 18, kind: goose_wire_model::VARIANT_UNIT, name_offset: 22, name_length: 4 });
    graph.variants.push(goose_wire_descriptor::VariantDescriptor { declaration_index: 1, payload_type: 8, kind: goose_wire_model::VARIANT_NEWTYPE, name_offset: 26, name_length: 5 });
    graph.variants.push(goose_wire_descriptor::VariantDescriptor { declaration_index: 2, payload_type: 22, kind: goose_wire_model::VARIANT_TUPLE, name_offset: 31, name_length: 4 });
    graph.variants.push(goose_wire_descriptor::VariantDescriptor { declaration_index: 3, payload_type: 37, kind: goose_wire_model::VARIANT_STRUCT, name_offset: 35, name_length: 5 });
    graph.types[36].variant_count = 4;
    graph.strings.append("AbsentPresent");
    graph.variants.push(goose_wire_descriptor::VariantDescriptor { declaration_index: 0, payload_type: 18, kind: goose_wire_model::VARIANT_UNIT, name_offset: 40, name_length: 6 });
    graph.variants.push(goose_wire_descriptor::VariantDescriptor { declaration_index: 1, payload_type: 18, kind: goose_wire_model::VARIANT_NEWTYPE, name_offset: 46, name_length: 7 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 41, kind: goose_wire_model::ENUM, variant_start: 4, variant_count: 2 });
}
fn leaf(owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, kind: u8, a: u64 = 0, b: u64 = 0) {
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: kind, next: owner.tokens.len as u32 + 1, a: a, b: b }));
}
fn text(owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, bytes: const u8[:], kind: u8 = goose_wire_model::TEXT) {
    let at = owner.bytes.len as u64;
    assert(goose_wire_tape::append_bytes(owner, ws, bytes, 0));
    leaf(owner, ws, kind, at, bytes.len as u64);
}
fn start(owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, kind: u8, count: u64, a: u64 = 0, b: u64 = 0) {
    assert(goose_wire_tape::append(owner, ws, goose_wire_model::Token { kind: kind, c: count, a: a, b: b }));
}
fn fixture(name: const u8[:], owner: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&) -> u32 {
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.Model, ws.limits, 0));
    assert(goose_wire_tape::begin(owner, ws, goose_wire_model::Domain.Model, 0));
    var kind: u8 = 0;
    var a: u64 = 0; var b: u64 = 0;
    if name == "bool" { kind = goose_wire_model::BOOL; a = 1; }
    else if name == "i8_min" { kind = goose_wire_model::I8; a = 0xFFFFFFFFFFFFFF80; b = 0xFFFFFFFFFFFFFFFF; }
    else if name == "i8_max" { kind = goose_wire_model::I8; a = 127; }
    else if name == "i16_min" { kind = goose_wire_model::I16; a = 0xFFFFFFFFFFFF8000; b = 0xFFFFFFFFFFFFFFFF; }
    else if name == "i16_max" { kind = goose_wire_model::I16; a = 32767; }
    else if name == "i32_min" { kind = goose_wire_model::I32; a = 0xFFFFFFFF80000000; b = 0xFFFFFFFFFFFFFFFF; }
    else if name == "i32_max" { kind = goose_wire_model::I32; a = 2147483647; }
    else if name == "i64_min" { kind = goose_wire_model::I64; a = 0x8000000000000000; b = 0xFFFFFFFFFFFFFFFF; }
    else if name == "i64_max" { kind = goose_wire_model::I64; a = 0x7FFFFFFFFFFFFFFF; }
    else if name == "i128_min" { kind = goose_wire_model::I128; b = 0x8000000000000000; }
    else if name == "u8_max" { kind = goose_wire_model::U8; a = 255; }
    else if name == "u16_max" { kind = goose_wire_model::U16; a = 65535; }
    else if name == "u32_max" { kind = goose_wire_model::U32; a = 0xFFFFFFFF; }
    else if name == "u64_max" { kind = goose_wire_model::U64; a = 0xFFFFFFFFFFFFFFFF; }
    else if name == "u128_max" { kind = goose_wire_model::U128; a = 0xFFFFFFFFFFFFFFFF; b = 0xFFFFFFFFFFFFFFFF; }
    else if name == "zero" { kind = goose_wire_model::U32; }
    else if name == "f32" { kind = goose_wire_model::F32; a = 0x3FC00000; }
    else if name == "f32_negzero" { kind = goose_wire_model::F32; a = 0x80000000; }
    else if name == "f32_min" { kind = goose_wire_model::F32; a = 0xFF7FFFFF; }
    else if name == "f32_subnormal" { kind = goose_wire_model::F32; a = 1; }
    else if name == "f64" { kind = goose_wire_model::F64; a = 0xC05ED00000000000; }
    else if name == "f64_negzero" { kind = goose_wire_model::F64; a = 0x8000000000000000; }
    else if name == "f64_max" { kind = goose_wire_model::F64; a = 0x7FEFFFFFFFFFFFFF; }
    else if name == "f64_subnormal" { kind = goose_wire_model::F64; a = 1; }
    else if name == "char" { kind = goose_wire_model::CHAR; a = 0x1F642; }
    else if name == "unit" { kind = goose_wire_model::UNIT; }
    else if name == "named_unit" { kind = goose_wire_model::UNIT_STRUCT; }
    else if name == "none" { kind = goose_wire_model::NONE; }
    if kind != 0 {
        leaf(owner, ws, kind, a, b);
        if kind == goose_wire_model::UNIT_STRUCT {
            let label = "NamedUnit";
            assert(goose_wire_tape::append_bytes(owner, ws, label, 0));
            assert(goose_wire_tape::annotate(owner, ws, goose_wire_tape::Annotation { token: 0, type_offset: 0, type_length: label.len as u64 }));
        }
        assert(goose_wire_tape::finalize(owner, ws));
        return if kind == goose_wire_model::NONE { 17 as u32 } else { kind as u32 - 1 };
    }
    var root: u32 = 0;
    if name == "unicode" { root = 14; text(owner, ws, "Goose \0\n\"\\ café € 🙂 𐀀"); }
    else if name == "bytes" { root = 15; text(owner, ws, "\x00\x01\x7F\x80\xFF", goose_wire_model::BYTES); }
    else if name == "u8_sequence" {
        root = 21; start(owner, ws, goose_wire_model::SEQUENCE, 5);
        for byte in "\x00\x01\x7F\x80\xFF" { leaf(owner, ws, goose_wire_model::U8, byte); }
    } else if name == "some" {
        root = 17; start(owner, ws, goose_wire_model::SOME, 1); leaf(owner, ws, goose_wire_model::U16, 65535);
    } else if name == "some_unit" {
        root = 38; start(owner, ws, goose_wire_model::SOME, 1); leaf(owner, ws, goose_wire_model::UNIT);
    } else if name == "nested_none" {
        root = 39; start(owner, ws, goose_wire_model::SOME, 1); leaf(owner, ws, goose_wire_model::NONE);
    } else if name == "record" {
        root = 25; start(owner, ws, goose_wire_model::STRUCT, 3, root);
        text(owner, ws, "label"); text(owner, ws, "named Ω");
        text(owner, ws, "count"); leaf(owner, ws, goose_wire_model::U64, 0xFFFFFFFFFFFFFFFF);
        text(owner, ws, "delta"); leaf(owner, ws, goose_wire_model::I64, 0x8000000000000000, 0xFFFFFFFFFFFFFFFF);
    } else {
        root = if name == "tag_absent" || name == "tag_present" { 41 as u32 } else { 36 as u32 };
        var variant: const u8[:] = "";
        if name == "enum_unit" || name == "tag_absent" {
            variant = if name == "enum_unit" { "Idle" } else { "Absent" };
            leaf(owner, ws, goose_wire_model::VARIANT_UNIT, 0, root);
        } else if name == "enum_newtype" {
            variant = "Count"; start(owner, ws, goose_wire_model::VARIANT_NEWTYPE, 1, 1, root);
            leaf(owner, ws, goose_wire_model::U32, 0xFFFFFFFF);
        } else if name == "enum_tuple" {
            variant = "Pair"; start(owner, ws, goose_wire_model::VARIANT_TUPLE, 2, 2, root);
            leaf(owner, ws, goose_wire_model::I16, 0xFFFFFFFFFFFF8000, 0xFFFFFFFFFFFFFFFF); text(owner, ws, "雪");
        } else if name == "enum_struct" {
            variant = "Named"; start(owner, ws, goose_wire_model::VARIANT_STRUCT, 1, 3, root);
            text(owner, ws, "enabled"); leaf(owner, ws, goose_wire_model::BOOL, 1);
        } else {
            assert(name == "tag_present"); variant = "Present";
            start(owner, ws, goose_wire_model::VARIANT_NEWTYPE, 1, 1, root); leaf(owner, ws, goose_wire_model::UNIT);
        }
        let offset = owner.bytes.len as u64;
        assert(goose_wire_tape::append_bytes(owner, ws, variant, 0));
        assert(goose_wire_tape::annotate(owner, ws, goose_wire_tape::Annotation { token: 0, variant_offset: offset, variant_length: variant.len as u64 }));
    }
    owner.tokens[0].next = owner.tokens.len as u32;
    assert(goose_wire_tape::finalize(owner, ws));
    return root;
}
// The wire tape stays Wire: declaration-order arrays acquire field meaning only
// in this explicitly selected typed reader, never in the MessagePack parser.
fn field(cursor: goose_wire_decode::Cursor, ws: goose_wire_workspace::DecodeWorkspace&,
         name: const u8[:], named: bool) -> goose_wire_decode::Cursor {
    if named {
        let key, found = goose_wire_decode::next_key(cursor, ws); assert(found);
        let actual, valid = goose_wire_decode::text(key, ws); assert(valid && actual == name);
        assert(goose_wire_decode::finish_child(cursor, key, ws));
        let value, found_value = goose_wire_decode::next_value(cursor, ws); assert(found_value);
        return value;
    }
    let value, found = goose_wire_decode::next_element(cursor, ws); assert(found);
    return value;
}
fn check_msgpack_profile(name: const u8[:], owner: goose_wire_tape::DocumentOwner&,
                         ws: goose_wire_workspace::DecodeWorkspace&, named: bool) {
    if name != "record" && name != "enum_struct" && name != "named_unit" { return; }
    assert(owner.profile == (if named { 1 } else { 2 }));
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_workspace::begin(ws, goose_wire_model::Format.MessagePack, ws.limits, owner.profile));
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(owner), ws); assert(made);
    if name == "named_unit" {
        let token, valid = goose_wire_decode::peek(cursor, ws);
        assert(valid && token.kind == goose_wire_model::SEQUENCE && token.c == 0);
        assert(goose_wire_decode::open(cursor, ws, false));
    } else if name == "record" {
        let token, valid = goose_wire_decode::peek(cursor, ws);
        assert(valid && token.kind == (if named { goose_wire_model::MAP } else { goose_wire_model::SEQUENCE }));
        assert(token.c == 3 && goose_wire_decode::open(cursor, ws, named));
        let label = field(cursor, ws, "label", named);
        let text_value, text_ok = goose_wire_decode::text(label, ws);
        assert(text_ok && text_value == "named Ω");
        assert(goose_wire_decode::finish_child(cursor, label, ws));
        let count = field(cursor, ws, "count", named);
        let unsigned_value, unsigned_ok = goose_wire_decode::unsigned(count, ws, 64);
        assert(unsigned_ok && unsigned_value == 0xFFFFFFFFFFFFFFFF);
        assert(goose_wire_decode::finish_child(cursor, count, ws));
        let delta = field(cursor, ws, "delta", named);
        let signed_value, signed_ok = goose_wire_decode::signed(delta, ws, 64);
        assert(signed_ok && signed_value == 0x8000000000000000 as i64);
        assert(goose_wire_decode::finish_child(cursor, delta, ws));
    } else {
        assert(goose_wire_decode::open(cursor, ws, true));
        let key, found_key = goose_wire_decode::next_key(cursor, ws); assert(found_key);
        let variant, variant_ok = goose_wire_decode::text(key, ws); assert(variant_ok && variant == "Named");
        assert(goose_wire_decode::finish_child(cursor, key, ws));
        let payload, found_payload = goose_wire_decode::next_value(cursor, ws); assert(found_payload);
        let token, valid = goose_wire_decode::peek(payload, ws);
        assert(valid && token.kind == (if named { goose_wire_model::MAP } else { goose_wire_model::SEQUENCE }));
        assert(token.c == 1 && goose_wire_decode::open(payload, ws, named));
        let enabled = field(payload, ws, "enabled", named);
        let value, valid_value = goose_wire_decode::boolean(enabled, ws); assert(valid_value && value);
        assert(goose_wire_decode::finish_child(payload, enabled, ws));
        assert(goose_wire_decode::close(payload, ws));
        assert(goose_wire_decode::finish_child(cursor, payload, ws));
    }
    assert(goose_wire_decode::close(cursor, ws));
    assert(goose_wire_decode::complete(cursor, ws));
}
fn encode(format: const u8[:], profile: const u8[:], owner: goose_wire_tape::DocumentOwner&,
          graph: goose_wire_descriptor::DescriptorGraph&, root: u32, ws: goose_wire_workspace::DecodeWorkspace&, out: u8[>..<]&) {
    assert(goose_wire_workspace::reset(ws));
    if format == "json" { assert(goose_wire_json::write_document(owner, out, ws)); }
    else if format == "cbor" { assert(goose_wire_cbor::encode_append(goose_wire_tape::root(owner), out, ws, goose_wire_cbor::Options {}, goose_wire_model::Limits {})); }
    else if format == "msgpack" { assert(goose_wire_msgpack::write_document(goose_wire_tape::root(owner), out, ws, goose_wire_msgpack::Options { named_structs: profile == "named" })); }
    else { assert(format == "postcard"); assert(goose_wire_postcard::encode(goose_wire_tape::root(owner), graph, root, out, ws, goose_wire_model::Limits {})); }
}
fn main() {
    assert(arg_count() == 7);
    var name: u8[>..] = []; arg(1, name);
    var format: u8[>..] = []; arg(2, format);
    var profile: u8[>..] = []; arg(3, profile);
    if format == "msgpack" { assert(profile == "named" || profile == "positional"); }
    else { assert(profile == "default"); }
    var input_path: u8[>..] = []; arg(4, input_path);
    var own_path: u8[>..] = []; arg(5, own_path);
    var parsed_path: u8[>..] = []; arg(6, parsed_path);
    var graph = goose_wire_descriptor::DescriptorGraph {}; graph_init(graph);
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var expected = goose_wire_tape::DocumentOwner {};
    let root = fixture(name, expected, ws);
    var own: u8[>..<] = []; encode(format, profile, expected, graph, root, ws, own);
    assert(write_file(own_path, own));
    var input: u8[>..] = []; assert(read_file(input_path, input));
    assert(goose_wire_workspace::reset(ws));
    var parsed = goose_wire_tape::DocumentOwner {};
    if format == "json" { assert(goose_wire_json::parse_document(input, parsed, ws)); }
    else if format == "cbor" { assert(goose_wire_cbor::parse_document(input, parsed, ws, goose_wire_model::Limits {})); }
    else if format == "msgpack" { assert(goose_wire_msgpack::parse_document(input, parsed, ws, goose_wire_msgpack::Options { named_structs: profile == "named" })); }
    else { assert(goose_wire_postcard::decode_exact(input, graph, root, parsed, ws, goose_wire_model::Limits {})); }
    if format == "msgpack" { check_msgpack_profile(name, parsed, ws, profile == "named"); }
    var roundtrip: u8[>..<] = []; encode(format, profile, parsed, graph, root, ws, roundtrip);
    assert(write_file(parsed_path, roundtrip));
}
