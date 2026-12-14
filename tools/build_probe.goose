import std;
import os;
import goose_wire from "../goose_wire";
import goose_wire.model;
import goose_wire.access;
import goose_wire.decode;
import goose_wire.encode;
import goose_wire.error;
import goose_wire.workspace;
import goose_wire.descriptor;
import goose_wire.tape;
import goose_wire.integer;
import goose_wire.postcard;
import goose_wire.direct_binary;
import derive from "../derive";
import derive.graph;
import derive.policy;
import derive.lookup;

fn capabilities(out: u8[>..]&, name: const u8[:], format_id: goose_wire_model::Format) {
    let c = goose_wire_model::capabilities(format_id);
    format(out, "{\"format\":\"", name, "\",\"self_describing\":", c.self_describing,
        ",\"native_bytes\":", c.native_bytes, ",\"arbitrary_keys\":", c.arbitrary_keys,
        ",\"indefinite_output\":", c.indefinite_output, ",\"raw_spans\":", c.raw_spans,
        ",\"human_readable\":", c.human_readable, ",\"integer_bits\":", c.integer_bits,
        ",\"tags\":", c.tags, ",\"extensions\":", c.extensions,
        ",\"contiguous_borrow\":", c.contiguous_borrow, "}");
}
fn lookup(out: u8[>..]&, count: u32, long_names: bool) {
    var graph = goose_wire_derive_graph::Graph {};
    var plan = goose_wire_derive_policy::Plan {};
    for i in count {
        let start = plan.strings.len as u32;
        // Distinct one-byte keys make the 65-key table's initial masked
        // FNV images injective, so the displacement success path is required.
        if count == 65 && !long_names { plan.strings.push((i + 32) as u8); }
        else {
            if long_names { for j in 5000 { plan.strings.push('x'); } }
            format(plan.strings, "field_", i);
        }
        plan.accepted.push(goose_wire_derive_policy::Accepted { start, plan.strings.len as u32 - start, i });
    }
    plan.shapes.push(goose_wire_derive_policy::Shape { record: 0, policy: 0xFFFFFFFF, type_id: 0, name_start: 0, name_count: count });
    var tables = goose_wire_derive_lookup::Tables {};
    assert(goose_wire_derive_lookup::build(graph, plan, tables));
    let table = tables.items[0];
    if long_names { assert(table.fallback && table.algorithm == 1); }
    else if count <= 8 { assert(table.algorithm == 0 && !table.fallback); }
    else if count <= 64 { assert(table.algorithm == 1 && !table.fallback); }
    else { assert(table.algorithm == 2 || table.fallback); }
    if table.algorithm == 2 {
        for i in count {
            let name = plan.accepted[i];
            let bytes = goose_wire_derive_policy::span(plan, name.start, name.size);
            let bucket = goose_wire_derive_lookup::hash(bytes, goose_wire_derive_lookup::SEED1) % count;
            let displacement = tables.displacements[table.displacement_start + bucket];
            let slot = goose_wire_derive_lookup::hash(bytes, goose_wire_derive_lookup::SEED2 ^ displacement) & (table.slot_count - 1);
            assert(tables.slots[table.slot_start + slot] == i);
        }
    }
    format(out, "{\"accepted_names\":", count, ",\"long_names\":", long_names,
        ",\"algorithm_id\":", table.algorithm, ",\"table_size\":", table.slot_count,
        ",\"displacement_count\":", table.displacement_count, ",\"construction_work\":", table.work,
        ",\"fallback\":", table.fallback, ",\"seed1\":", goose_wire_derive_lookup::SEED1,
        ",\"seed2\":", goose_wire_derive_lookup::SEED2, ",\"slot_mapping_checked\":", table.algorithm == 2, "}");
}
fn never_visit<T>(calls: u64&, value: T, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {
    calls++;
    return false;
}
fn rejected_capabilities(out: u8[>..]&) {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::U8 });
    var document = goose_wire_tape::DocumentOwner {};
    var parse_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_postcard::decode_exact("\x07", graph, 0, document, parse_ws, goose_wire_model::Limits {}));
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(document), ws);
    var calls: u64 = 0;
    assert(made && !goose_wire_access::read_any(cursor, calls, ws, never_visit));
    assert(calls == 0 && ws.error.category == goose_wire_error::Category.UnsupportedCapability);
    assert(ws.cursors[cursor.slot].phase == 0 && ws.cursors[cursor.slot].position == 0);
    for signed in [false, true] {
        var encoder = goose_wire_direct_binary::Encoder<goose_wire_direct_binary::MessagePack> {};
        var encode_ws = goose_wire_workspace::DecodeWorkspace {};
        assert(goose_wire_encode::begin(encoder, encode_ws, goose_wire_model::Limits {}));
        let accepted = if signed {
            goose_wire_encode::signed128(encoder, encode_ws, goose_wire_integer::Int128 { 7, 0 })
        } else {
            goose_wire_encode::unsigned(encoder, encode_ws, goose_wire_model::U128, goose_wire_integer::UInt128 { 7, 0 })
        };
        assert(!accepted && encode_ws.error.category == goose_wire_error::Category.UnsupportedCapability);
        goose_wire_encode::abort(encoder, encode_ws);
    }
    out.append("{\"postcard_read_any\":\"UnsupportedCapability\",\"postcard_callback_calls\":0,\"postcard_cursor_unchanged\":true,\"msgpack_i128\":\"UnsupportedCapability\",\"msgpack_u128\":\"UnsupportedCapability\"}");
}
fn main() {
    var out: u8[>..] = [];
    out.append("{\"schema\":\"goose.build-probe/1\",\"capabilities\":[");
    capabilities(out, "model", goose_wire_model::Format.Model); out.push(',');
    capabilities(out, "json", goose_wire_model::Format.JSON); out.push(',');
    capabilities(out, "cbor", goose_wire_model::Format.CBOR); out.push(',');
    capabilities(out, "msgpack", goose_wire_model::Format.MessagePack); out.push(',');
    capabilities(out, "postcard", goose_wire_model::Format.Postcard);
    out.append("],\"lookup\":[");
    var first = true;
    let counts: u32[5] = [8, 9, 64, 65, 129];
    for count in counts {
        if !first { out.push(','); } first = false;
        lookup(out, count, false);
    }
    out.push(','); lookup(out, 65, true);
    out.append("],\"rejections\":"); rejected_capabilities(out); out.append("}\n");
    ::write_stdout(out);
}
