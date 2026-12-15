import std;
import os;
import goose_wire from "../goose_wire";
import goose_wire.model;
import goose_wire.workspace;
import goose_wire.descriptor;
import goose_wire.tape;
import goose_wire.bincode;
import goose_wire.borsh;
import goose_wire.rust_binary;

fn field(g: goose_wire_descriptor::DescriptorGraph&, name: const u8[:], id: u32) {
    g.fields.push(goose_wire_descriptor::FieldDescriptor { id: g.fields.len as u32, type_id: id, declared_type_id: id,
        name_offset: g.strings.len as u64, name_length: name.len as u64 });
    g.strings.append(name);
}
fn shape(g: goose_wire_descriptor::DescriptorGraph&, kind: u8, types: const u32[:], extent: u64 = 0, flags: u64 = 0) {
    var d = goose_wire_descriptor::TypeDescriptor { id: g.types.len as u32, kind: kind,
        edge_start: g.edges.len as u32, edge_count: types.len as u32, capabilities: 3 | flags };
    if kind == goose_wire_model::TUPLE { d.arity = types.len as u64; }
    if extent != 0 { d.min_length = extent; d.max_length = extent; }
    g.types.push(d);
    g.edges.append(types);
}
fn graph(g: goose_wire_descriptor::DescriptorGraph&) {
    g.types.push(goose_wire_descriptor::TypeDescriptor { 0, goose_wire_model::UNIT });
    for i in 1..17 { g.types.push(goose_wire_descriptor::TypeDescriptor { i as u32, i as u8 }); }
    shape(g, goose_wire_model::TUPLE, [6, 10]); // 17 Pair
    field(g, "label", 15); field(g, "delta", 3);
    g.types.push(goose_wire_descriptor::TypeDescriptor { id: 18, kind: goose_wire_model::STRUCT, field_count: 2 });
    g.variants.push(goose_wire_descriptor::VariantDescriptor { 0, 0, goose_wire_model::VARIANT_UNIT });
    g.variants.push(goose_wire_descriptor::VariantDescriptor { 1, 1, goose_wire_model::VARIANT_NEWTYPE });
    g.variants.push(goose_wire_descriptor::VariantDescriptor { 2, 17, goose_wire_model::VARIANT_TUPLE });
    g.variants.push(goose_wire_descriptor::VariantDescriptor { 3, 18, goose_wire_model::VARIANT_STRUCT });
    g.types.push(goose_wire_descriptor::TypeDescriptor { id: 19, kind: goose_wire_model::ENUM, variant_count: 4 });
    shape(g, goose_wire_model::SEQUENCE, [19]); // 20 events
    shape(g, goose_wire_model::SEQUENCE, [8], 3);
    shape(g, goose_wire_model::SEQUENCE, [11]);
    shape(g, goose_wire_model::SOME, [4]);
    shape(g, goose_wire_model::SOME, [23]);
    g.variants.push(goose_wire_descriptor::VariantDescriptor { 0, 15, goose_wire_model::VARIANT_NEWTYPE });
    g.variants.push(goose_wire_descriptor::VariantDescriptor { 1, 7, goose_wire_model::VARIANT_NEWTYPE });
    g.types.push(goose_wire_descriptor::TypeDescriptor { id: 25, kind: goose_wire_model::ENUM, variant_start: 4, variant_count: 2, capabilities: 3 | goose_wire_borsh::RESULT });
    shape(g, goose_wire_model::TUPLE, [3, 15]);
    shape(g, goose_wire_model::SEQUENCE, [2]);
    shape(g, goose_wire_model::MAP, [26, 27]);
    shape(g, goose_wire_model::SEQUENCE, [8], 0, goose_wire_borsh::SET);
    shape(g, goose_wire_model::SEQUENCE, [29], 0, goose_wire_borsh::SET);
    field(g, "extent", 10); field(g, "signed", 5); field(g, "fixed", 21); field(g, "bytes", 16);
    field(g, "numbers", 22); field(g, "events", 20); field(g, "option", 24); field(g, "result", 25);
    field(g, "small", 12); field(g, "large", 13); field(g, "map", 28); field(g, "set", 30);
    g.types.push(goose_wire_descriptor::TypeDescriptor { id: 31, kind: goose_wire_model::STRUCT, field_start: 2, field_count: 12 });
    shape(g, goose_wire_model::SEQUENCE, [14], 4);
    shape(g, goose_wire_model::TUPLE, [31, 32, 13]);
}
fn main() {
    assert(arg_count() == 2);
    var dir: u8[>..] = []; arg(1, dir);
    var g = goose_wire_descriptor::DescriptorGraph {};
    graph(g);
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var reference = goose_wire_tape::DocumentOwner {};
    var borsh_path: u8[>..] = []; borsh_path.append(dir); borsh_path.append("/borsh");
    var borsh: u8[>..] = []; assert(read_file(borsh_path, borsh));
    assert(goose_wire_borsh::parse_document(borsh, g, 31, reference, ws));
    assert(reference.tokens[2].a == 65536 && reference.tokens[4].a == 0xFFFFFFFF00000000);
    let names: const u8[:][4] = ["standard", "big", "legacy", "fixed-big"];
    for name, i in names {
        var path: u8[>..] = []; path.append(dir); path.append("/"); path.append(name);
        var input: u8[>..] = []; assert(read_file(path, input));
        assert(goose_wire_workspace::reset(ws));
        let options = goose_wire_bincode::Options { big_endian: i % 2 != 0, fixed_int: i >= 2 };
        var p = goose_wire_rust_binary::Parser {};
        assert(goose_wire_bincode::begin(p, g, 33, doc, ws, true, options));
        for j in input.len {
            let last = j + 1 == input.len;
            let result = goose_wire_rust_binary::feed(p, input[j..(j + 1)], last, g, doc, ws);
            assert(result.status == (if last { goose_wire_rust_binary::Status.ValueComplete } else { goose_wire_rust_binary::Status.NeedInput }));
        }
        let chars = doc.tokens[1].next;
        assert(doc.tokens[chars + 4].a == 65536 && doc.tokens[chars + 5].a == 0xFFF0000000000012);
        assert(goose_wire_workspace::reset(ws));
        var encoded: u8[>..<] = [];
        // Cross-format comparison prevents a symmetric decoder/encoder bug
        // from passing merely by reproducing the original bytes.
        let record = goose_wire_tape::ValueRef { doc, doc.epoch, 1 };
        assert(goose_wire_borsh::write_value(record, g, 31, encoded, ws));
        assert(encoded == borsh);
        if i == 0 { borsh_path.append(".goose"); assert(write_file(borsh_path, encoded)); }
        assert(goose_wire_workspace::reset(ws));
        encoded.resize(0, 0);
        assert(goose_wire_bincode::write_value(goose_wire_tape::root(reference), g, 31, encoded, ws, options));
        assert(encoded == input[..(doc.spans[1].end as i64)]);
        assert(goose_wire_workspace::reset(ws));
        encoded.resize(0, 0);
        assert(goose_wire_bincode::write_value(goose_wire_tape::root(doc), g, 33, encoded, ws, options));
        assert(encoded == input);
        path.append(".goose"); assert(write_file(path, encoded));
    }
    print("Rust binary interop: four bincode 2 profiles and Borsh cross-transcoded");
}
