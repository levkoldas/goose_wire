namespace goose_wire_protobuf;
import std;
import model;
import error;
import workspace;
import descriptor;
import protobuf_wire;
import protobuf_schema;
import protobuf_compile;

namespace Graph = goose_wire_descriptor;
namespace Model = goose_wire_model;
namespace Work = goose_wire_workspace;

// A generated field ID is local to a particular build, not a wire number.
// Bind by exported name and require every assignment explicitly. The same
// mechanism handles symbolic unit variants, including negative enum values.
struct Binding { type_name: const u8[:], member: const u8[:], number: i32 }
fn identifier_output(out: u8[>..<]&, name: const u8[:], ws: Work::DecodeWorkspace&) -> bool {
    if name.len == 0 || !alpha(name[0]) { return syntax(ws, out.len, "expected protobuf identifier"); }
    for c in name {
        if !Work::work(ws, 1, out.len as u64) { return false; }
        if !alpha(c) && !digit(c) { return syntax(ws, out.len, "invalid protobuf identifier"); }
    }
    return output(out, name, ws);
}
fn model_type(graph: Graph::DescriptorGraph&, id: u32, map_key: bool, out: u8[>..<]&, ws: Work::DecodeWorkspace&) -> bool {
    let t = graph.types[id];
    let k = t.kind;
    if k == Model::BOOL { return output(out, "bool", ws); }
    if k == Model::TEXT { return output(out, "string", ws); }
    if k >= Model::I8 && k <= Model::I32 { return output(out, "int32", ws); }
    if k == Model::I64 { return output(out, "int64", ws); }
    if k >= Model::U8 && k <= Model::U32 { return output(out, "uint32", ws); }
    if k == Model::U64 { return output(out, "uint64", ws); }
    if map_key { return syntax(ws, out.len, "invalid protobuf map key type"); }
    if k == Model::BYTES { return output(out, "bytes", ws); }
    if k == Model::F32 { return output(out, "float", ws); }
    if k == Model::F64 { return output(out, "double", ws); }
    if k == Model::STRUCT || k == Model::ENUM {
        return identifier_output(out, Graph::name(graph, t.name_offset, t.name_length), ws);
    }
    return Work::fail(ws, goose_wire_error::Category.UnsupportedCapability, id, "model type has no protobuf field equivalent");
}
fn model_field(graph: Graph::DescriptorGraph&, field: Graph::FieldDescriptor, out: u8[>..<]&, ws: Work::DecodeWorkspace&) -> bool {
    if (field.policies & (Graph::FLATTEN | Graph::SKIP_SERIALIZING | Graph::SKIP_DESERIALIZING | Graph::CAPTURE)) != 0 ||
       (field.encode_callable != 0 || field.decode_callable != 0) && (field.policies & Graph::EXPLICIT_WIRE) == 0 {
        return Work::fail(ws, goose_wire_error::Category.UnsupportedCapability, field.id, "protobuf requires an explicit, symmetric wire type");
    }
    let t = graph.types[field.type_id];
    if t.kind == Model::MAP {
        if t.edge_count != 2 { return syntax(ws, out.len, "protobuf map needs two types"); }
        return output(out, "map<", ws) && model_type(graph, graph.edges[t.edge_start], true, out, ws) &&
            output(out, ", ", ws) && model_type(graph, graph.edges[t.edge_start + 1], false, out, ws) && output(out, ">", ws);
    }
    if t.kind == Model::SEQUENCE || t.kind == Model::SOME {
        if t.edge_count != 1 { return syntax(ws, out.len, "expected single protobuf element type"); }
        return output(out, if t.kind == Model::SEQUENCE { "repeated " } else { "optional " }, ws) &&
            model_type(graph, graph.edges[t.edge_start], false, out, ws);
    }
    if (field.policies & Graph::PRESENCE) != 0 && !output(out, "optional ", ws) { return false; }
    return model_type(graph, field.type_id, false, out, ws);
}
fn binding_output(bindings: const Binding[:], name: const u8[:], member: const u8[:], out: u8[>..<]&, ws: Work::DecodeWorkspace&) -> bool {
    var selected: i64 = -1;
    for binding, i in bindings {
        if !Work::key_work(ws, 1 + name.len as u64 + member.len as u64, 0) { return false; }
        if binding.type_name == name && binding.member == member {
            if selected >= 0 { return syntax(ws, out.len, "duplicate protobuf number assignment"); }
            selected = i;
        }
    }
    if selected < 0 { return Work::fail(ws, goose_wire_error::Category.MissingField, out.len as u64, member); }
    var number: u8[..11] = [];
    format(number, bindings[selected].number);
    return identifier_output(out, member, ws) && output(out, " = ", ws) && output(out, number, ws) && output(out, ";\n", ws);
}
fn validate_model_source(source: const u8[:], ws: Work::DecodeWorkspace&) -> bool {
    var validation = Schema {};
    let result = ws.accounting.result_bytes;
    defer assert(Work::release_result(ws, ws.accounting.result_bytes - result, 0));
    return parse_file(validation, "", source, ws) && link(validation, ws);
}
fn export_model(graph: Graph::DescriptorGraph&, bindings: const Binding[:], out: u8[>..<]&, ws: Work::DecodeWorkspace&) -> bool {
    if !begin(ws) || !Graph::validate(graph, ws) { return false; }
    let start = out.len;
    defer { if ws.state != Model::State.Complete { rollback_output(out, start, ws); } }
    if !output(out, "syntax = \"proto3\";\n", ws) { return false; }
    var used: i64 = 0;
    for t in graph.types {
        if !Work::work(ws, 1, 0) { return false; }
        if t.kind != Model::STRUCT && t.kind != Model::ENUM { continue; }
        let name = Graph::name(graph, t.name_offset, t.name_length);
        if !output(out, if t.kind == Model::STRUCT { "message " } else { "enum " }, ws) ||
           !identifier_output(out, name, ws) || !output(out, " {\n", ws) { return false; }
        if t.kind == Model::STRUCT {
            for i in t.field_count {
                let f = graph.fields[t.field_start + i];
                if !output(out, "  ", ws) || !model_field(graph, f, out, ws) || !output(out, " ", ws) ||
                   !binding_output(bindings, name, Graph::name(graph, f.name_offset, f.name_length), out, ws) { return false; }
                used++;
            }
        } else {
            for i in t.variant_count {
                let v = graph.variants[t.variant_start + i];
                if v.kind != Model::VARIANT_UNIT { return syntax(ws, out.len, "protobuf enum must have unit variants"); }
                if !output(out, "  ", ws) || !binding_output(bindings, name, Graph::name(graph, v.name_offset, v.name_length), out, ws) { return false; }
                used++;
            }
        }
        if !output(out, "}\n", ws) { return false; }
    }
    if used != bindings.len { return syntax(ws, start, "unmatched protobuf number assignment"); }
    // Validate generated names, tag ranges, enum defaults and references with
    // the same compiler as imported sources before committing the output.
    if !validate_model_source(out[start..], ws) { return false; }
    ws.state = Model::State.Complete;
    return true;
}
