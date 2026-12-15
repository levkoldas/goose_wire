namespace goose_wire_derive_manifest;
import std;
import .input;
import .graph;
import .policy;
import .emit;
import .lookup;
import .enums;
import .conversion;
import .backend;
import .composition;
import .resume;
import .source_map;
import .construction;
import .hash;
import .source_identity;
import goose_wire.descriptor;
import goose_wire.tape;
import goose_wire.model;

fn quote(out: u8[>..]&, value: const u8[:]) {
    let digits = "0123456789abcdef";
    out.push('"');
    for c in value {
        if c == '"' { out.append("\\\""); }
        else if c == '\\' { out.append("\\\\"); }
        else if c < 32 { out.append("\\u00"); out.push(digits[c >> 4]); out.push(digits[c & 15]); }
        else { out.push(c); }
    }
    out.push('"');
}
fn source(out: u8[>..]&, meta: goose_wire_tape::DocumentOwner&, record: u32) {
    let at = goose_wire_derive_input::member(meta, record, "source");
    out.append("{\"file\":"); quote(out, goose_wire_derive_input::string(meta, at, "file"));
    let line, line_ok = goose_wire_derive_input::integer(meta, at, "line");
    let column, column_ok = goose_wire_derive_input::integer(meta, at, "column");
    format(out, ",\"line\":", if line_ok { line } else { 0 }, ",\"column\":", if column_ok { column } else { 0 }, "}");
}
fn emit(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&,
        tables: goose_wire_derive_lookup::Tables&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&,
        identity: goose_wire_derive_source_identity::Snapshot&, generated: const u8[:]) -> bool {
    var native = goose_wire_derive_composition::NativeFacts {};
    var context_index: u32 = 5;
    var context_name: const u8[:] = "model";
    for name, index in ["json", "cbor", "msgpack", "postcard"] {
        if goose_wire_derive_policy::selected_format(side, name) {
            context_name = name; context_index = if index == 3 { 4 } else { index as u32 }; break;
        }
    }
    let context = goose_wire_descriptor::mapping_context(context_index);
    var composed = false;
    for field in plan.fields { if goose_wire_derive_composition::selected(side, field.policy) { composed = true; break; } }
    if composed && !goose_wire_derive_composition::native_summaries(graph, meta, side, false, native, context) { return false; }
    out.append("{\n\"schema\":\"goose.goose_wire-generation/1\",\"schema_revision\":1,\"generator\":\"native-goose\",\n\"compiler_commit\":");
    quote(out, goose_wire_derive_input::string(meta, 0, "compiler_commit"));
    out.append(",\"effects\":");
    let effects = goose_wire_derive_input::member(side, 0, "effects");
    if effects == goose_wire_derive_input::ABSENT { out.append("{}"); } else { goose_wire_derive_backend::json(out, side, effects); }
    out.append(",\n\"digest_algorithm\":\"sha256\",\"export_digest\":\""); goose_wire_derive_hash::hex(out, identity.export_digest);
    out.append("\",\"policy_digest\":\""); goose_wire_derive_hash::hex(out, identity.policy_digest);
    out.append("\",\"generator_source_revision\":\""); goose_wire_derive_hash::hex(out, identity.generator_digest);
    out.append("\",\"compiler_executable_digest\":\""); goose_wire_derive_hash::hex(out, identity.compiler_digest);
    out.append("\",\"input_digest\":\""); goose_wire_derive_hash::hex(out, identity.input_digest);
    out.append("\",\"generated_source_digest\":\""); let source_digest = goose_wire_derive_hash::digest(generated); goose_wire_derive_hash::hex(out, source_digest);
    out.append("\",\n\"settings\":{\"model_module\":"); quote(out, goose_wire_derive_source_identity::model_module(identity));
    out.append(",\"runtime_directory\":"); quote(out, goose_wire_derive_source_identity::runtime_directory(identity));
    format(out, ",\"lookup\":{\"linear_max\":", tables.linear_max, ",\"tree_max\":", tables.tree_max, "}");
    out.append("},\n\"dependencies\":[");
    for item, index in identity.dependencies {
        if index != 0 { out.push(','); }
        out.append("{\"module\":"); quote(out, goose_wire_derive_source_identity::path(identity, item));
        out.append(",\"kind\":"); quote(out, if item.generator { "generator_source" } else if item.configuration { "build_configuration" } else if item.runtime { "runtime_source" } else { "source" });
        out.append(",\"digest\":\""); goose_wire_derive_hash::hex(out, item.digest); out.append("\"}");
    }
    format(out, "],\n\"generator_work\":", graph.work, ",\"components\":", graph.components, ",\n\"transport\":\"statically-dispatched-encoder-roots-and-validated-document-cursors\",\n\"direct_backend_codegen\":true,\n\"source_map\":");
    goose_wire_derive_source_map::manifest(out, generated, meta);
    out.append(",\n\"runtime_crate\":"); quote(out, goose_wire_derive_policy::crate_name(graph, side));
    out.append(",\n\"document_formats\":[");
    let formats = goose_wire_derive_input::member(side, 0, "formats");
    if formats != goose_wire_derive_input::ABSENT {
        var at = formats + 1;
        var comma = false;
        while at < side.tokens[formats].next {
            let name = goose_wire_derive_input::text(side, at);
            if goose_wire_derive_policy::document_format(name) {
                if comma { out.push(','); }
                quote(out, name);
                comma = true;
            }
            at = side.tokens[at].next;
        }
    }
    out.push(']');
    out.append(",\n\"roots\":[");
    for root, index in graph.roots {
        if index != 0 { out.push(','); }
        let node = graph.nodes[root];
        format(out, "{\"type_id\":", root, ",\"type\":"); quote(out, goose_wire_derive_input::string(meta, node.record, "spelling"));
        format(out, ",\"serialize\":", node.serialize, ",\"deserialize\":", node.deserialize, ",\"ownership_bits\":", node.ownership);
        format(out, ",\"registration\":{\"id_source\":\"build-local type_id\",\"variant\":\"RegisteredRoot.Root_", root, "\"");
        if node.serialize { out.append(",\"encoder\":\"dispatch_encoder\""); }
        if node.deserialize {
            if goose_wire_derive_conversion::caller_owned(graph, meta, side, root) { out.append(",\"decoder_into\":\"dispatch_decoder_into\""); }
            else { out.append(",\"decoder\":\"dispatch_decoder\""); }
        }
        out.push('}');
        out.append(",\"descriptor\":\"descriptor_"); goose_wire_derive_emit::public_name(out, graph, meta, root);
        out.append("\",\"schema\":\"schema_"); goose_wire_derive_emit::public_name(out, graph, meta, root); out.push('"');
        if node.serialize {
            out.append(",\"encode\":\"encode_"); goose_wire_derive_emit::public_name(out, graph, meta, root);
            out.append("\",\"encode_state\":\"EncodeState_"); goose_wire_derive_emit::public_name(out, graph, meta, root);
            out.append("\",\"encode_resume\":\"encode_resume_"); goose_wire_derive_emit::public_name(out, graph, meta, root);
            out.append("\",\"cancel_encode\":\"cancel_encode_"); goose_wire_derive_emit::public_name(out, graph, meta, root); out.push('"');
        }
        if node.deserialize {
            if goose_wire_derive_conversion::caller_owned(graph, meta, side, root) {
                out.append(",\"decode_into\":\"decode_into_"); goose_wire_derive_emit::public_name(out, graph, meta, root);
                out.append("\",\"outcome\":\"UpdateOutcome..\",\"caller_owned\":true,\"may_partially_update_on_constructor_failure\":true");
            } else {
                out.append(",\"decode\":\"decode_"); goose_wire_derive_emit::public_name(out, graph, meta, root);
                out.append("\",\"outcome\":\"Outcome_"); goose_wire_derive_emit::public_name(out, graph, meta, root); out.append("..\"");
            }
            let into = goose_wire_derive_conversion::caller_owned(graph, meta, side, root);
            out.append(if into { ",\"decode_borrowed_into\":\"decode_borrowed_into_" } else { ",\"decode_borrowed\":\"decode_borrowed_" }); goose_wire_derive_emit::public_name(out, graph, meta, root); out.push('"');
            out.append(if into { ",\"decode_retained_into\":\"decode_retained_into_" } else { ",\"decode_retained\":\"decode_retained_" }); goose_wire_derive_emit::public_name(out, graph, meta, root); out.push('"');
            out.append(",\"publishes_partial_value\":false,\"decode_requires_borrow_context\":"); format(out, node.decode_borrows);
            out.append(",\"result_contains_native_borrows\":"); format(out, (node.ownership & 6) != 0);
            out.append(",\"decode_state\":\"DecodeState_"); goose_wire_derive_emit::public_name(out, graph, meta, root); out.append("\",\"decode_formats\":{");
            var first_format = true;
            for format_name in ["json", "cbor", "msgpack", "postcard"] {
                if !goose_wire_derive_policy::selected_format(side, format_name) { continue; }
                if !first_format { out.push(','); } first_format = false;
                quote(out, format_name); out.append(":{\"begin\":\"begin_decode_"); out.append(format_name); out.push('_'); goose_wire_derive_emit::public_name(out, graph, meta, root);
                out.append("\",\"feed\":\"feed_decode_"); out.append(format_name); out.push('_'); goose_wire_derive_emit::public_name(out, graph, meta, root);
                out.append("\",\"cancel\":\"cancel_decode_"); out.append(format_name); out.push('_'); goose_wire_derive_emit::public_name(out, graph, meta, root); out.append("\"}");
            }
            out.push('}');
            if goose_wire_derive_resume::item_root(graph, meta, side, root) {
                for format_name in ["json", "cbor", "msgpack", "postcard"] {
                    if !goose_wire_derive_policy::selected_format(side, format_name) { continue; }
                    format(out, ",\"", format_name, "_items\":{\"feed\":\"feed_decode_", format_name, "_items_");
                    goose_wire_derive_emit::public_name(out, graph, meta, root);
                    out.append("\",\"prefix_commit\":true,\"retained_owner_before_state\":"); format(out, node.decode_borrows); out.push('}');
                }
            }
        }
        out.push('}');
    }
    out.append("],\n\"external_backends\":"); goose_wire_derive_backend::manifest(out, graph, meta, side, identity);
    out.append(",\n\"resumption\":{\"encoder\":\"finite-typed-frame-dispatcher\",\"json_output_retention\":\"append-only-root-prefix\",\"binary_output_retention\":\"complete-encoded-root-spool\",\"atomic_typed_decode_retention\":\"validated-root\",\"json_root_arrays\":\"explicit-prefix-commit-largest-unfinished-item\",\"binary_root_arrays\":\"explicit-prefix-commit-largest-unfinished-item\"},\n\"types\":[");
    var first = true;
    for node, id in graph.nodes {
        if !node.reachable { continue; }
        if !first { out.push(','); } first = false;
        format(out, "\n{\"id\":", id, ",\"type\":"); quote(out, goose_wire_derive_input::string(meta, node.record, "spelling"));
        out.append(",\"ordering_key\":"); quote(out, goose_wire_derive_input::string(meta, node.record, "ordering_key"));
        out.append(",\"kind\":"); quote(out, goose_wire_derive_input::string(meta, node.record, "kind"));
        format(out, ",\"component\":", node.component, ",\"recursive\":", node.cyclic, ",\"ownership_bits\":", node.ownership,
            ",\"encode_generated\":", node.encode_needed, ",\"decode_generated\":", node.decode_needed, ",\"source\":");
        source(out, meta, node.record);
        out.append(",\"construction_plan\":"); goose_wire_derive_construction::manifest(out, graph, plan, meta, side, id as u32);
        out.append(",\"shapes\":[");
        var first_shape = true;
        for shape, shape_id in plan.shapes {
            if shape.type_id != id as u32 { continue; }
            if !first_shape { out.push(','); } first_shape = false;
            format(out, "{\"variant_index\":", shape.variant, ",\"representation\":");
            quote(out, if goose_wire_derive_input::string(meta, shape.record, "payload") == "unit" { "unit" } else if shape.payload_kind == goose_wire_model::NEWTYPE { "newtype" } else if shape.payload_kind == goose_wire_model::TUPLE { "tuple" } else { "struct" });
            format(out, ",\"transparent\":", shape.transparent, ",\"deny_unknown_fields\":", shape.deny_unknown, ",\"lookup\":{");
            let table = tables.items[shape_id];
            out.append("\"algorithm\":"); quote(out, if shape.payload_kind != goose_wire_model::STRUCT || shape.transparent { "not-applicable" } else if table.algorithm == 0 { "length-filtered-linear" } else if table.algorithm == 1 { "balanced-exact-byte-decision-tree" } else { "bounded-displacement-hash" });
            out.append(",\"matcher\":");
            if node.decode_needed && goose_wire_derive_enums::enabled(side, shape.policy, false) &&
               shape.payload_kind == goose_wire_model::STRUCT && !shape.transparent {
                format(out, "\"goose_wire_generated::field_", shape_id, "\"");
            } else { out.append("null"); }
            out.append(",\"presence\":");
            var packed = node.decode_needed && !shape.transparent && shape.payload_kind == goose_wire_model::STRUCT && goose_wire_derive_input::string(meta, shape.record, "payload") != "unit";
            for i in shape.field_count { if plan.fields[shape.field_start + i].flatten { packed = false; } }
            goose_wire_derive_construction::presence(out, shape.field_count, packed);
            format(out, ",\"accepted_names\":", shape.name_count, ",\"table_size\":", table.slot_count, ",\"seed1\":\""); goose_wire_derive_input::hex(out, goose_wire_derive_lookup::SEED1);
            out.append("\",\"seed2\":\""); goose_wire_derive_input::hex(out, goose_wire_derive_lookup::SEED2);
            format(out, "\",\"construction_work\":", table.work, ",\"fallback\":", table.fallback, ",\"fallback_reason\":"); quote(out, if table.fallback { "1024 displacements or 262144 hash-byte work cap exhausted" } else { "" });
            out.append("},\"construction_order\":\"declaration\",\"fields\":[");
            for i in shape.field_count {
                if i != 0 { out.push(','); }
                let field = plan.fields[shape.field_start + i];
                format(out, "{\"field_id\":", field.index, ",\"type_id\":", field.type_id, ",\"declared_name\":"); quote(out, goose_wire_derive_input::string(meta, field.record, "name"));
                out.append(",\"output_name\":"); quote(out, goose_wire_derive_policy::span(plan, field.output_start, field.output_size));
                out.append(",\"input_name\":"); quote(out, goose_wire_derive_policy::span(plan, field.input_start, field.input_size));
                format(out, ",\"serialize\":", field.serialize, ",\"deserialize\":", field.deserialize, ",\"capture\":", field.capture, ",\"required\":", !field.capture && field.deserialize && !goose_wire_derive_emit::has_default(meta, side, field),
                    ",\"has_default\":", !field.capture && goose_wire_derive_emit::has_default(meta, side, field), ",\"wire\":"); quote(out, goose_wire_derive_input::string(side, field.policy, "wire"));
                out.append(",\"serialize_with\":"); quote(out, goose_wire_derive_policy::hook(side, field.policy, "serialize_with"));
                out.append(",\"deserialize_with\":"); quote(out, goose_wire_derive_policy::hook(side, field.policy, "deserialize_with"));
                out.append(",\"default_callable\":");
                let explicit_default = goose_wire_derive_input::member(side, field.policy, "default");
                quote(out, if goose_wire_derive_input::kind(side, explicit_default) == goose_wire_model::TEXT {
                    goose_wire_derive_input::text(side, explicit_default)
                } else { goose_wire_derive_input::string(meta, goose_wire_derive_input::member(meta, field.record, "default"), "helper_name") });
                if goose_wire_derive_composition::selected(side, field.policy) {
                    let mapping = goose_wire_derive_composition::summary(graph, meta, side, field, false, native, context);
                    format(out, ",\"composition\":{\"policy_token\":", goose_wire_derive_input::member(side, field.policy, "as"),
                        ",\"direction\":\"deserialization\",\"context\":{\"format\":"); quote(out, context_name);
                    format(out, ",\"profile\":", context.profile, ",\"model_human_readable\":", context.model_human_readable, "},\"kind\":", mapping.kind,
                        ",\"fidelity\":", mapping.fidelity, ",\"ownership_bits\":", mapping.ownership,
                        ",\"replayable\":", mapping.replayable, ",\"runtime_checks\":", mapping.runtime_checks, "}");
                }
                out.append(",\"accepted_names\":[");
                var first_name = true;
                for j in shape.name_count {
                    let name = plan.accepted[shape.name_start + j];
                    if name.field != field.index { continue; }
                    if !first_name { out.push(','); } first_name = false;
                    quote(out, goose_wire_derive_policy::span(plan, name.start, name.size));
                }
                out.append("],\"source\":"); source(out, meta, field.record); out.push('}');
            }
            out.append("]}");
        }
        out.append("]}");
    }
    out.append("\n],\n\"formatter\":\"goose format -\",\n\"algorithm_sources\":[\"https://algs4.cs.princeton.edu/42digraph/KosarajuSharirSCC.java.html\",\"https://www.gnu.org/software/gperf/manual/html_node/Description.html\",\"https://cmph.sourceforge.net/chd.html\",\"https://github.com/serde-rs/serde/blob/master/serde_derive/src/internals/case.rs\"]\n}\n");
    return true;
}
