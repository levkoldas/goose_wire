namespace goose_wire_derive_validation;
import std;
import os;
import .input;
import .graph;
import .policy;
import .emit;
import .conversion;
import .backend;
import .resume;
import .source_map;
import .publication;
import .diagnostics;
import goose_wire.model;
import goose_wire.tape;
import goose_wire.json_format;
import goose_wire.workspace;

// Stage names are valid module identifiers. For an owned stage/check.goose,
// check creates an exclusive sibling root alias in the original package root,
// checks that alias, and removes it before returning. This preserves ordinary
// model imports (including nested modules) without declaring a model package.
// Streams are independently captured; no shell, code generation, or execution.
extern fn stage(parent: const u8[:], directory: u8[>..]&, diagnostic: u8[>..]&) -> bool = "gs_os_validation_stage";
extern fn check(compiler: const u8[:], root: const u8[:], diagnostics: u8[>..]&, diagnostic: u8[>..]&) -> bool = "gs_os_check_goose";
extern fn cleanup(directory: const u8[:], diagnostic: u8[>..]&) -> bool = "gs_os_validation_cleanup";

fn parameter(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, root: u32) {
    goose_wire_derive_emit::type_name(out, graph, meta, root);
    let kind = goose_wire_derive_input::string(meta, graph.nodes[root].record, "kind");
    if kind != "reference" && kind != "slice" { out.push('&'); }
}
fn values(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, root: u32) {
    out.append("    {\n    let values: "); parameter(out, graph, meta, root);
    out.append("[0] = [];\n    for value in values {\n");
}
fn encoder(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, root: u32, encoder_type: const u8[:], resumable: bool) {
    var name: u8[>..] = []; goose_wire_derive_emit::public_name(name, graph, meta, root);
    // The native witness predates these local owners. Its inexact lifetime
    // root cannot name a deeper-scope workspace/encoder (MayAliasRoots §5.2).
    values(out, graph, meta, root);
    format(out, "    var ws = goose_wire_workspace::DecodeWorkspace {};\n    var encoder = ", encoder_type, " {};\n    goose_wire_generated::encode_", name, "(value, encoder, ws, limits);\n    goose_wire_generated::encode(value, encoder, ws, limits);\n");
    if resumable {
        format(out, "    var state = goose_wire_generated::EncodeState_", name, "<", encoder_type, "> { value: value };\n    var output: u8[>..] = [];\n    var sink = goose_wire_stream::SinkLease<u8[>..]> { output };\n    goose_wire_generated::encode_resume_", name, "(state, encoder, ws, sink, limits, goose_wire_derive_validation_witness::validation_poll);\n    goose_wire_generated::cancel_encode_", name, "(state, encoder, ws);\n");
    }
    out.append("    }\n    }\n");
}
fn decoder(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, root: u32) {
    var name: u8[>..] = []; goose_wire_derive_emit::public_name(name, graph, meta, root);
    let owned = goose_wire_derive_conversion::caller_owned(graph, meta, side, root);
    if owned {
        values(out, graph, meta, root);
        out.append("    var ws = goose_wire_workspace::DecodeWorkspace {};\n");
    }
    for mode in ["", "borrowed_", "retained_"] {
        format(out, "    goose_wire_generated::decode_", mode, if owned { "into_" } else { "" }, name, "(value_ref, ");
        if owned { out.append("value, "); }
        if mode == "borrowed_" { out.append("lease, "); }
        if mode != "" { out.append("retained, "); }
        out.append("ws);\n");
    }
    if owned { out.append("    }\n    }\n"); }
    for format_name in ["json", "cbor", "msgpack", "postcard"] {
        if !goose_wire_derive_policy::selected_format(side, format_name) { continue; }
        let parser = if format_name == "json" { "goose_wire_json" } else if format_name == "cbor" { "goose_wire_cbor_stream" } else if format_name == "msgpack" { "goose_wire_msgpack_stream" } else { "goose_wire_postcard_stream" };
        if owned { values(out, graph, meta, root); } else { out.append("    {\n"); }
        format(out, "    var parser = ", parser, "::Parser {};\n    var decode_document = goose_wire_tape::DocumentOwner {};\n    var codec_ws = goose_wire_workspace::DecodeWorkspace {};\n    var ws = goose_wire_workspace::DecodeWorkspace {};\n");
        format(out, "    var state = goose_wire_generated::DecodeState_", name, "<", parser, "::Parser> { parser: parser");
        if owned { out.append(", target: value"); }
        out.append(" };\n");
        for operation in ["begin", "feed", "cancel"] {
            format(out, "    goose_wire_generated::", operation, "_decode_", format_name, "_", name, "(state, ");
            if operation == "feed" { out.append("\"\", true, "); }
            out.append("decode_document, codec_ws, ");
            if graph.nodes[root].decode_borrows { out.append("retained, "); }
            out.append("ws");
            if format_name == "postcard" { out.append(", descriptors"); }
            out.append(");\n");
        }
        out.append(if owned { "    }\n    }\n" } else { "    }\n" });
        if goose_wire_derive_resume::item_root(graph, meta, side, root) {
            out.append("    {\n    var item_document = goose_wire_tape::DocumentOwner {};\n    var item_ws = goose_wire_workspace::DecodeWorkspace {};\n    var item_count: u64 = 0;\n");
            if format_name == "json" { out.append("    var visitor = goose_wire_json_items::Visitor {};\n"); }
            else { format(out, "    var parser = ", parser, "::Parser {};\n    var visitor = goose_wire_binary_items::Visitor<", parser, "::Parser> { parser: parser };\n"); }
            format(out, "    goose_wire_generated::feed_decode_", format_name, "_items_", name, "(visitor, \"\", true, ");
            if format_name == "postcard" { out.append("descriptors, "); }
            out.append("document, ws, item_document, item_ws, ");
            if graph.nodes[root].decode_borrows { out.append("retained, "); }
            out.append("item_count, goose_wire_derive_validation_witness::validation_item);\n    }\n");
        }
    }
}
fn describe(out: u8[>..]&, format_name: const u8[:], profile: const u8[:], model_human_readable: bool = false) {
    for direction in ["Serialization", "Deserialization"] {
        format(out, "    goose_wire_generated::describe(descriptors, options, goose_wire_schema::Direction.", direction,
            ", ws, goose_wire_descriptor::MappingContext { format: goose_wire_model::Format.", format_name,
            ", profile: ", profile, ", model_human_readable: ", model_human_readable, " });\n");
    }
}
fn witness(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, staged_module: const u8[:], runtime: const u8[:]) {
    let crate = goose_wire_derive_policy::crate_name(graph, side);
    var crate_end = crate.len; for c, index in crate { if c == '.' { crate_end = index; break; } }
    out.append("namespace goose_wire_derive_validation_witness;\nimport std;\nimport "); out.append(crate[..crate_end]); out.append(" from "); goose_wire_derive_input::literal(out, runtime);
    format(out, ";\nimport .", staged_module, ".codecs;\n");
    for module in ["model", "error", "workspace", "tape", "descriptor", "schema", "raw", "borrowed", "stream"] { format(out, "import ", crate, ".", module, ";\n"); }
    if goose_wire_derive_policy::selected_format(side, "json") { format(out, "import ", crate, ".direct_json;\nimport ", crate, ".json_format;\nimport ", crate, ".json_items;\n"); }
    for format_name in ["cbor", "msgpack", "postcard"] {
        if goose_wire_derive_policy::selected_format(side, format_name) { format(out, "import ", crate, ".direct_binary;\nimport ", crate, ".binary_items;\nimport ", crate, ".", format_name, "_stream;\n"); }
    }
    // These are real buffering/counting consumers in a check-only harness, not
    // fabricated native T values or callbacks published in the runtime product.
    out.append("fn validation_poll(bytes: u8[>..]&, input: const u8[:]) -> goose_wire_stream::SinkPoll {\n    bytes.append(input);\n    return goose_wire_stream::SinkPoll { input.len as u64, goose_wire_stream::PollStatus.Ready };\n}\nfn validation_item<T>(count: u64&, value: const T&, ws: goose_wire_workspace::DecodeWorkspace&) -> bool {\n    count += 1;\n    return ws.error.category == goose_wire_error::Category.None;\n}\nfn ::main() {\n    var ws = goose_wire_workspace::DecodeWorkspace {};\n    let limits = goose_wire_model::Limits {};\n    var document = goose_wire_tape::DocumentOwner {};\n    let value_ref = goose_wire_tape::ValueRef { document, document.epoch, 0 };\n    var lease = goose_wire_raw::InputLease { \"\", goose_wire_model::issue_identity() };\n    var retained = goose_wire_borrowed::RetainedTextOwner {};\n    var descriptors = goose_wire_descriptor::DescriptorGraph {};\n    var options = goose_wire_schema::Options {};\n    var schema = goose_wire_schema::Export {};\n");
    if goose_wire_derive_policy::uses_model(side) { describe(out, "Model", "0"); describe(out, "Model", "0", true); }
    if goose_wire_derive_policy::selected_format(side, "json") { describe(out, "JSON", "1"); describe(out, "JSON", "2"); }
    if goose_wire_derive_policy::selected_format(side, "cbor") { describe(out, "CBOR", "1"); describe(out, "CBOR", "2"); }
    if goose_wire_derive_policy::selected_format(side, "msgpack") { describe(out, "MessagePack", "1"); describe(out, "MessagePack", "2"); }
    if goose_wire_derive_policy::selected_format(side, "postcard") { describe(out, "Postcard", "0"); }
    for root in graph.roots {
        var name: u8[>..] = []; goose_wire_derive_emit::public_name(name, graph, meta, root);
        format(out, "    goose_wire_generated::descriptor_", name, "();\n    goose_wire_generated::schema_", name, "(schema, descriptors, options, goose_wire_schema::Direction.Serialization, ws, limits);\n");
        if graph.nodes[root].serialize {
            if goose_wire_derive_policy::uses_model(side) { encoder(out, graph, meta, root, "goose_wire_tape::DocumentOwner", false); }
            if goose_wire_derive_policy::selected_format(side, "json") { encoder(out, graph, meta, root, "goose_wire_direct_json::Encoder", true); }
            if goose_wire_derive_policy::selected_format(side, "cbor") { encoder(out, graph, meta, root, "goose_wire_direct_binary::Encoder<goose_wire_direct_binary::CBOR>", true); }
            if goose_wire_derive_policy::selected_format(side, "msgpack") { encoder(out, graph, meta, root, "goose_wire_direct_binary::Encoder<goose_wire_direct_binary::MessagePack>", true); }
            if goose_wire_derive_policy::selected_format(side, "postcard") { encoder(out, graph, meta, root, "goose_wire_direct_binary::Encoder<goose_wire_direct_binary::Postcard>", true); }
        }
        if graph.nodes[root].deserialize { decoder(out, graph, meta, side, root); }
    }
    let backends = goose_wire_derive_input::member(side, 0, "backends");
    if backends != goose_wire_derive_input::ABSENT {
        var at = backends + 1;
        while at < side.tokens[backends].next {
            let encoder_id = goose_wire_derive_backend::find_type(graph, meta, goose_wire_derive_input::string(side, at, "encoder"));
            for root in graph.roots {
                if !goose_wire_derive_backend::selected(side, at, meta, graph, root) { continue; }
                values(out, graph, meta, root);
                out.append("    let backends: "); goose_wire_derive_emit::type_name(out, graph, meta, encoder_id); out.append("&[0] = [];\n    for backend in backends {\n    var ws = goose_wire_workspace::DecodeWorkspace {};\n    goose_wire_generated::encode_"); out.append(goose_wire_derive_input::string(side, at, "name")); out.push('_'); goose_wire_derive_emit::public_name(out, graph, meta, root);
                out.append("(value, backend, ws, limits);\n    }\n    }\n    }\n");
            }
            at = side.tokens[at].next;
        }
    }
    out.append("}\n");
}

fn origin(graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, record: u32) -> goose_wire_derive_diagnostics::Site {
    for field in plan.fields {
        if field.record == record {
            var site = field.site;
            // Unlike a wire-name collision, a checked body can concern any
            // mapping on this field. Point at the whole original field policy.
            if field.policy != goose_wire_derive_input::ABSENT { site.policy_token = field.policy; }
            return site;
        }
    }
    for shape in plan.shapes {
        if shape.record == record { return goose_wire_derive_diagnostics::Site { type_record: graph.nodes[shape.type_id].record, record: record, policy_token: shape.policy }; }
    }
    for node in graph.nodes {
        if node.record == record { return goose_wire_derive_diagnostics::Site { type_record: record, record: record, policy_token: node.policy }; }
    }
    return goose_wire_derive_diagnostics::Site { type_record: record, record: record };
}
fn location(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, mappings: goose_wire_tape::DocumentOwner&, diagnostics: goose_wire_tape::DocumentOwner&, at: u32, source_path: const u8[:]) {
    if goose_wire_derive_input::string(diagnostics, at, "file") != source_path { return; }
    let line, has_line = goose_wire_derive_input::integer(diagnostics, at, "line");
    if !has_line { return; }
    var range: u32 = 1;
    while range < mappings.tokens[0].next {
        let start, has_start = goose_wire_derive_input::integer(mappings, range, "generated_start");
        let end, has_end = goose_wire_derive_input::integer(mappings, range, "generated_end");
        if has_start && has_end && line >= start && line <= end {
            let record, has_record = goose_wire_derive_input::integer(mappings, range, "record");
            if has_record {
                format(out, "\n  generated ", source_path, ":", line);
                let column, has_column = goose_wire_derive_input::integer(diagnostics, at, "col");
                if has_column { format(out, ":", column); }
                out.append(" maps to ");
                goose_wire_derive_diagnostics::site(out, graph, meta, side, origin(graph, plan, meta, record as u32));
            }
            return;
        }
        range = mappings.tokens[range].next;
    }
}
fn translate(out: u8[>..]&, graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, source: const u8[:], source_path: const u8[:], compiler_json: const u8[:]) {
    var diagnostics = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    if !goose_wire_json::parse_document(compiler_json, diagnostics, ws) || goose_wire_derive_input::kind(diagnostics, 0) != goose_wire_model::SEQUENCE {
        out.append("\ncompiler did not return a diagnostics JSON array:\n"); out.append(compiler_json);
        return;
    }
    var map_json: u8[>..] = [];
    goose_wire_derive_source_map::manifest(map_json, source, meta);
    var mappings = goose_wire_tape::DocumentOwner {};
    var map_ws = goose_wire_workspace::DecodeWorkspace {};
    if !goose_wire_json::parse_document(map_json, mappings, map_ws) {
        out.append("\ncannot decode generated source map: "); out.append(map_ws.error.detail);
        out.append("\ncompiler diagnostics:\n"); out.append(compiler_json);
        return;
    }
    var at: u32 = 1;
    while at < diagnostics.tokens[0].next {
        out.push('\n');
        let text = goose_wire_derive_input::string(diagnostics, at, "text");
        out.append(if text.len != 0 { text } else { goose_wire_derive_input::string(diagnostics, at, "message") });
        location(out, graph, plan, meta, side, mappings, diagnostics, at, source_path);
        let related = goose_wire_derive_input::member(diagnostics, at, "related");
        if goose_wire_derive_input::kind(diagnostics, related) == goose_wire_model::SEQUENCE {
            var item = related + 1;
            while item < diagnostics.tokens[related].next {
                location(out, graph, plan, meta, side, mappings, diagnostics, item, source_path);
                item = diagnostics.tokens[item].next;
            }
        }
        at = diagnostics.tokens[at].next;
    }
}
fn run(graph: goose_wire_derive_graph::Graph&, plan: goose_wire_derive_policy::Plan&, meta: goose_wire_tape::DocumentOwner&, side: goose_wire_tape::DocumentOwner&, compiler: const u8[:], facade: const u8[:], runtime: const u8[:], source: const u8[:]) -> bool {
    var directory: u8[>..] = [];
    if !stage(goose_wire_derive_publication::parent(facade), directory, graph.error) { return false; }
    var source_path: u8[>..] = []; format(source_path, directory, "/codecs.goose");
    var root_path: u8[>..] = []; format(root_path, directory, "/check.goose");
    var root: u8[>..] = [];
    var module_start: i64 = 0;
    for c, index in directory { if c == '/' || c == '\\' { module_start = index + 1; } }
    witness(root, graph, meta, side, directory[module_start..], runtime);
    var valid = false;
    if !::write_file_atomic(source_path, source) || !::write_file_atomic(root_path, root) {
        graph.error.append("cannot write private compiler validation sources");
    } else {
        var compiler_json: u8[>..] = [];
        var diagnostic: u8[>..] = [];
        valid = check(compiler, root_path, compiler_json, diagnostic);
        if !valid {
            graph.error.append("generated signatures failed actual compiler validation");
            translate(graph.error, graph, plan, meta, side, source, source_path, compiler_json);
            if diagnostic.len != 0 { graph.error.push('\n'); graph.error.append(diagnostic); }
        }
    }
    var cleanup_error: u8[>..] = [];
    if !cleanup(directory, cleanup_error) {
        if graph.error.len != 0 { graph.error.push('\n'); }
        graph.error.append("cannot remove private compiler validation directory: "); graph.error.append(cleanup_error);
        return false;
    }
    return valid;
}
