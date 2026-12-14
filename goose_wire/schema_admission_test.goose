import std;
import model;
import error;
import workspace;
import descriptor;
import schema;
import cbor_keys;

fn setup(graph: goose_wire_descriptor::DescriptorGraph&) {
    graph.strings.append("ledger.Bool");
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::BOOL, name_length: graph.strings.len as u64 });
}
fn output_admissions() {
    var graph = goose_wire_descriptor::DescriptorGraph {}; setup(graph);
    var options = goose_wire_schema::Options {};
    var baseline = goose_wire_schema::Export {}; var baseline_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_schema::export_schema(baseline, graph, 0, goose_wire_schema::Direction.Serialization, options, baseline_ws, goose_wire_model::Limits {}));
    let bytes = baseline.bytes.len as u64;
    let reports = baseline.nodes.len as u64 * storage_size(goose_wire_schema::NodeReport { 0 });
    let total = bytes + reports;
    assert(bytes > 100 && baseline.nodes.len == 1);
    assert(baseline_ws.accounting.output_bytes == bytes && baseline_ws.accounting.result_bytes == total);
    assert(baseline_ws.accounting.result_components.byte_spool == bytes && baseline_ws.accounting.result_components.normalization_metadata == reports);
    assert(baseline_ws.accounting.scratch_bytes == 0);
    var exact = goose_wire_schema::Export {}; var exact_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_schema::export_schema(exact, graph, 0, goose_wire_schema::Direction.Serialization, options, exact_ws,
        goose_wire_model::Limits { output_bytes: bytes, result_bytes: total }));
    assert(exact.bytes == baseline.bytes && exact_ws.accounting.peak_result_bytes == total);
    var short = goose_wire_schema::Export {}; var short_ws = goose_wire_workspace::DecodeWorkspace {};
    assert(!goose_wire_schema::export_schema(short, graph, 0, goose_wire_schema::Direction.Serialization, options, short_ws,
        goose_wire_model::Limits { output_bytes: bytes - 1, result_bytes: total }));
    assert(!short.complete && short.bytes.len == 0 && short.nodes.len == 0 && short_ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(short_ws.accounting.result_bytes == 0 && short_ws.accounting.scratch_bytes == 0 && short_ws.accounting.output_bytes == 0);
    assert(short_ws.accounting.result_components.byte_spool == 0 && short_ws.accounting.result_components.normalization_metadata == 0);
    assert(short_ws.accounting.peak_result_bytes <= total && short_ws.accounting.work > 0);
    var occupied = goose_wire_schema::Export {}; var occupied_ws = goose_wire_workspace::DecodeWorkspace {};
    occupied_ws.accounting.result_bytes = 31;
    assert(!goose_wire_schema::export_schema(occupied, graph, 0, goose_wire_schema::Direction.Serialization, options, occupied_ws,
        goose_wire_model::Limits { output_bytes: bytes, result_bytes: 31 + total - 1 }));
    assert(occupied.bytes.len == 0 && occupied.nodes.len == 0 && !occupied.complete);
    assert(occupied_ws.error.category == goose_wire_error::Category.LimitExceeded && occupied_ws.accounting.result_bytes == 31);
    assert(occupied_ws.accounting.scratch_bytes == 0 && occupied_ws.accounting.output_bytes == 0);
    assert(occupied_ws.accounting.peak_result_bytes <= 31 + total - 1);
    assert(goose_wire_workspace::reset(occupied_ws));
    assert(!goose_wire_schema::export_schema(occupied, graph, 0, goose_wire_schema::Direction.Serialization, options, occupied_ws, goose_wire_model::Limits {}));
    assert(occupied_ws.error.category == goose_wire_error::Category.APIState);
}
fn cancelled_output() {
    var graph = goose_wire_descriptor::DescriptorGraph {}; setup(graph);
    var options = goose_wire_schema::Options {};
    for _ in 65536 { options.schema_id.push('a'); }
    var result = goose_wire_schema::Export {}; var ws = goose_wire_workspace::DecodeWorkspace {};
    let threshold = options.schema_id.len as u64 * 2 + 512;
    assert(goose_wire_workspace::configure_test_cancellation(ws, threshold));
    assert(!goose_wire_schema::export_schema(result, graph, 0, goose_wire_schema::Direction.Serialization, options, ws, goose_wire_model::Limits {}));
    assert(ws.error.category == goose_wire_error::Category.Cancelled && ws.test_cancellation_plan.fired);
    assert(ws.test_cancellation_plan.observed_work >= threshold && ws.test_cancellation_plan.observed_work <= threshold + goose_wire_model::CANCELLATION_PROBE_WORK);
    assert(ws.accounting.max_probe_block <= goose_wire_model::CANCELLATION_PROBE_WORK);
    assert(ws.accounting.peak_components.byte_spool > 1024 && ws.accounting.peak_components.byte_spool < options.schema_id.len as u64);
    assert(!result.complete && result.bytes.len == 0 && result.nodes.len == 0);
    assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0 && ws.accounting.output_bytes == 0);
    assert(ws.accounting.result_components.byte_spool == 0 && ws.accounting.result_components.normalization_metadata == 0);
}
fn completed_comparison_work() {
    var left: u8[1024] = ['a'; 1024]; var right: u8[1024] = ['a'; 1024];
    var cancelled = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_workspace::configure_test_cancellation(cancelled, 257));
    let order, compared = goose_wire_cbor_keys::bytes_compare(left, right, cancelled);
    assert(!compared && cancelled.error.category == goose_wire_error::Category.Cancelled);
    assert(cancelled.accounting.key_work == 384 && cancelled.accounting.work == 384);
    assert(cancelled.accounting.cancellation_probe_work == 384 && cancelled.accounting.max_probe_block == 128);
    var early = goose_wire_workspace::DecodeWorkspace {}; right[130] = 'b';
    let difference, accepted = goose_wire_cbor_keys::bytes_compare(left, right, early);
    assert(accepted && difference == -1 && early.accounting.key_work == 131);
    assert(early.accounting.cancellation_probe_work == 131 && early.accounting.max_probe_block == 128);
    var empty = goose_wire_workspace::DecodeWorkspace {}; empty.cancelled = true;
    let ignored, empty_ok = goose_wire_cbor_keys::bytes_compare("", "", empty);
    assert(!empty_ok && empty.error.category == goose_wire_error::Category.Cancelled);
}
fn unpublished(result: goose_wire_schema::Export&, ws: goose_wire_workspace::DecodeWorkspace&, category: goose_wire_error::Category) {
    assert(ws.error.category == category && !result.complete);
    assert(result.bytes.len == 0 && result.nodes.len == 0 && ws.accounting.output_bytes == 0);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    assert(ws.accounting.scratch_components.duplicate_indexes == 0 && ws.accounting.scratch_components.normalization_metadata == 0);
    assert(ws.accounting.result_components.normalization_metadata == 0 && ws.accounting.result_components.byte_spool == 0);
}
fn concrete_names() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    graph.strings.append("pkg.Type\x00\xc3\xa9pkg.Type\x00\xc3\xa9");
    // Overlapping prefixes, embedded NUL and a complete multibyte suffix.
    for length in [8, 9, 11] {
        graph.types.push(goose_wire_descriptor::TypeDescriptor {
            id: graph.types.len as u32, kind: goose_wire_model::BOOL, name_length: length as u64
        });
    }
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var options = goose_wire_schema::Options {};
    var result = goose_wire_schema::Export {};
    let direction = goose_wire_schema::Direction.Serialization;
    assert(goose_wire_schema::export_schema(result, graph, 0, direction, options, ws, goose_wire_model::Limits {}));
    assert(result.complete && result.fidelity == goose_wire_schema::Fidelity.Exact);
    assert(find(result.bytes, "serialize_strict_json_706b672e5479706500c3a9") >= 0);
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 3, kind: goose_wire_model::TEXT, name_offset: 11, name_length: 11 });
    assert(goose_wire_workspace::reset(ws));
    var rejected = goose_wire_schema::Export {};
    assert(!goose_wire_schema::export_schema(rejected, graph, 0, direction, options, ws, goose_wire_model::Limits {}));
    unpublished(rejected, ws, goose_wire_error::Category.Conversion);
    graph.types[3].name_length = 10;
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_schema::export_schema(rejected, graph, 0, direction, options, ws, goose_wire_model::Limits {}));
    unpublished(rejected, ws, goose_wire_error::Category.InvalidText);
}
fn chain_admissions() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    var options = goose_wire_schema::Options {};
    let count: u64 = 512;
    let direction = goose_wire_schema::Direction.Serialization;
    for i in count {
        let start = graph.strings.len as u64;
        graph.strings.append("pkg.SharedPrefix");
        format(graph.strings, i);
        let leaf = i + 1 == count;
        graph.types.push(goose_wire_descriptor::TypeDescriptor {
            id: i as u32, kind: if leaf { goose_wire_model::BOOL } else { goose_wire_model::NEWTYPE },
            name_offset: start, name_length: graph.strings.len as u64 - start,
            edge_start: graph.edges.len as u32, edge_count: if leaf { 0 } else { 1 }
        });
        if !leaf { graph.edges.push((i + 1) as u32); }
        options.type_fidelity.push(goose_wire_schema::TypeFidelity { type_id: i as u32, directions: goose_wire_descriptor::DESERIALIZE });
    }
    // Stop at first output admission to measure preparatory work with an
    // exact leaf. Making only the leaf approximate must reach every parent.
    var control = goose_wire_schema::Export {}; var before = goose_wire_workspace::DecodeWorkspace {};
    assert(!goose_wire_schema::export_schema(control, graph, 0, direction, options, before, goose_wire_model::Limits { output_bytes: 0 }));
    unpublished(control, before, goose_wire_error::Category.LimitExceeded);
    graph.types[count - 1].kind = goose_wire_model::I8;
    var result = goose_wire_schema::Export {}; var ws = goose_wire_workspace::DecodeWorkspace {};
    let limits = goose_wire_model::Limits { work: count * 768, key_work: graph.strings.len as u64 + count };
    assert(goose_wire_schema::export_schema(result, graph, 0, direction, options, ws, limits));
    assert(result.fidelity == goose_wire_schema::Fidelity.Approximate && result.reasons == goose_wire_schema::INTEGER_LEXEME);
    assert(result.nodes.len as u64 == count && ws.accounting.work - ws.accounting.output_bytes < count * 128);
    for node, i in result.nodes {
        assert(node.type_id == i as u32 && node.fidelity == result.fidelity && node.reasons == result.reasons);
    }
    assert(ws.accounting.key_work > 0 && ws.accounting.peak_components.duplicate_indexes != 0);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.scratch_components.normalization_metadata == 0);
    var exact_limits = goose_wire_model::Limits { scratch_bytes: ws.accounting.peak_scratch_bytes,
        work: ws.accounting.work, key_work: ws.accounting.key_work };
    var exact = goose_wire_schema::Export {}; var check = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_schema::export_schema(exact, graph, 0, direction, options, check, exact_limits));
    assert(exact.bytes == result.bytes);
    var short = goose_wire_schema::Export {};
    assert(goose_wire_workspace::reset(check));
    exact_limits.key_work--;
    assert(!goose_wire_schema::export_schema(short, graph, 0, direction, options, check, exact_limits));
    unpublished(short, check, goose_wire_error::Category.LimitExceeded);
    assert(check.accounting.key_work == exact_limits.key_work && check.accounting.peak_result_bytes == 0);
    assert(goose_wire_workspace::reset(check));
    exact_limits.key_work++;
    exact_limits.scratch_bytes--;
    assert(!goose_wire_schema::export_schema(short, graph, 0, direction, options, check, exact_limits));
    unpublished(short, check, goose_wire_error::Category.LimitExceeded);
    assert(check.accounting.peak_scratch_bytes <= exact_limits.scratch_bytes);
    assert(goose_wire_workspace::reset(check));
    let work = before.accounting.work + count / 2;
    assert(!goose_wire_schema::export_schema(short, graph, 0, direction, options, check, goose_wire_model::Limits { work: work }));
    unpublished(short, check, goose_wire_error::Category.LimitExceeded);
    assert(check.accounting.work == work && check.accounting.peak_components.byte_spool == 0);
    // Interrupt one export during prefix indexing and another during reverse
    // propagation, after report allocation but before the first output byte.
    for threshold in [graph.strings.len as u64 * 2 + count * 5, before.accounting.cancellation_probe_work + count / 2] {
        assert(goose_wire_workspace::reset(check));
        assert(goose_wire_workspace::configure_test_cancellation(check, threshold));
        assert(!goose_wire_schema::export_schema(short, graph, 0, direction, options, check, limits));
        unpublished(short, check, goose_wire_error::Category.Cancelled);
        assert(check.test_cancellation_plan.fired && check.test_cancellation_plan.observed_work == threshold);
        assert(check.accounting.max_probe_block <= goose_wire_model::CANCELLATION_PROBE_WORK && check.accounting.peak_components.byte_spool == 0);
        if threshold < before.accounting.cancellation_probe_work {
            assert(check.accounting.peak_result_bytes == 0 && check.accounting.key_work > 0 && check.accounting.key_work < ws.accounting.key_work);
        } else { assert(check.accounting.peak_result_bytes == count * storage_size(goose_wire_schema::NodeReport { 0 })); }
    }
}
fn directional_cycle() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    graph.strings.append("ABCDE");
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::STRUCT, name_length: 1, field_count: 2 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 1, kind: goose_wire_model::ENUM, name_offset: 1, name_length: 1, variant_count: 3 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 2, kind: goose_wire_model::I8, name_offset: 2, name_length: 1 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 3, kind: goose_wire_model::F32, name_offset: 3, name_length: 1 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 4, kind: goose_wire_model::TEXT, name_offset: 4, name_length: 1, min_length: 1 });
    graph.fields.push(goose_wire_descriptor::FieldDescriptor { id: 0, declared_type_id: 1, type_id: 1, name_length: 1, input_length: 1 });
    graph.fields.push(goose_wire_descriptor::FieldDescriptor { id: 1, declared_type_id: 4, type_id: 4,
        name_offset: 1, name_length: 1, input_offset: 1, input_length: 1, encode_callable: 1, decode_callable: 2 });
    graph.variants.push(goose_wire_descriptor::VariantDescriptor { declaration_index: 0, payload_type: 4,
        kind: goose_wire_model::VARIANT_UNIT, name_length: 1, input_length: 1 });
    graph.variants.push(goose_wire_descriptor::VariantDescriptor { declaration_index: 1, payload_type: 0,
        kind: goose_wire_model::VARIANT_NEWTYPE, name_offset: 1, name_length: 1, input_offset: 1, input_length: 1 });
    graph.variants.push(goose_wire_descriptor::VariantDescriptor { declaration_index: 2, payload_type: 3,
        kind: goose_wire_model::VARIANT_NEWTYPE, name_offset: 2, name_length: 1, input_offset: 2, input_length: 1,
        policies: 3 | goose_wire_descriptor::SKIP_DESERIALIZING });
    var options = goose_wire_schema::Options {};
    options.enums.push(goose_wire_schema::EnumMapping { 1, goose_wire_schema::EnumShape.External });
    options.adapters.push(goose_wire_schema::Adapter { field_index: 1, wire_type: 2, directions: goose_wire_descriptor::SERIALIZE });
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var encoded = goose_wire_schema::Export {};
    assert(goose_wire_schema::export_schema(encoded, graph, 0, goose_wire_schema::Direction.Serialization, options, ws, goose_wire_model::Limits {}));
    var decoded = goose_wire_schema::Export {};
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_schema::export_schema(decoded, graph, 0, goose_wire_schema::Direction.Deserialization, options, ws, goose_wire_model::Limits {}));
    for id in 2 {
        assert(encoded.nodes[id].fidelity == goose_wire_schema::Fidelity.Approximate);
        assert(encoded.nodes[id].reasons == (goose_wire_schema::INTEGER_LEXEME | goose_wire_schema::FLOAT_ROUNDING));
        assert(decoded.nodes[id].fidelity == goose_wire_schema::Fidelity.Opaque && decoded.nodes[id].reasons == goose_wire_schema::CUSTOM_HOOK);
    }
    assert(decoded.nodes[4].reasons == goose_wire_schema::UTF8_BYTE_LENGTH);
    // The local hook makes the struct opaque. The enum inherits its report,
    // but the known external discriminator must still constrain its inputs.
    assert(find(decoded.bytes, "\"anyOf\":[{\"const\":\"A\"}") >= 0);
    assert(find(decoded.bytes, "\"required\":[\"B\"]") >= 0);
    assert(find(encoded.bytes, "\"required\":[\"C\"]") >= 0 && find(decoded.bytes, "\"required\":[\"C\"]") < 0);
}
fn main() {
    output_admissions(); cancelled_output(); completed_comparison_work();
    concrete_names(); chain_admissions(); directional_cycle();
    print("schema exact/one-past/shared-result admissions and mid-output cancellation passed");
}
