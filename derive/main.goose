import std;
import os;
import goose_wire from "../goose_wire";
import goose_wire.json_format;
import goose_wire.tape;
import goose_wire.workspace;
import .derive;
import .input;
import .graph;
import .policy;
import .lookup;
import .manifest;
import .publication;
import .formatter;
import .validation;
import .diagnostics;
import .source_identity;

fn fail(message: const u8[:]) {
    ::write_stderr("goose_wire-derive: "); ::write_stderr(message); ::write_stderr("\n");
    abort("native serialization generation failed");
}
fn absolute(path: const u8[:]) -> bool {
    return path.len != 0 && (path[0] == '/' || (path.len > 2 && path[1] == ':' && (path[2] == '/' || path[2] == '\\')));
}
fn main() {
    let args = ::args();
    if args.len == 3 && (args[1] == "--manifest" || args[1] == "--source") {
        var source: u8[>..] = []; var manifest: u8[>..] = []; var path: u8[>..] = [];
        if !goose_wire_derive_publication::committed(args[2], source, manifest, path) { fail("generation facade or immutable source/manifest set is absent, stale, or corrupt"); }
        if args[1] == "--manifest" { ::write_stdout(manifest); } else { ::write_stdout(path); ::write_stdout("\n"); }
        return;
    }
    let check = args.len > 1 && args[1] == "--check";
    let start: i64 = if check { 2 } else { 1 };
    if args.len != start + 6 {
        fail("usage: derive/main.goose [--check] resolved-types.json goose_wire.json facade.goose model_module absolute-runtime-package-directory absolute-compiler-path; or --manifest/--source facade.goose");
    }
    if !goose_wire_derive_input::module_name(args[start + 3]) { fail("model import must be package-root-qualified, such as models, never relative or source code"); }
    if !absolute(args[start + 4]) { fail("runtime package directory must be absolute so immutable generated modules resolve identically"); }
    if !absolute(args[start + 5]) { fail("formatter/checker compiler path must be absolute"); }
    if args[start + 2] == args[start] || args[start + 2] == args[start + 1] { fail("input and facade paths must be distinct"); }
    for argument, index in args {
        if index < start { continue; }
        if argument.len == 0 { fail("empty generation argument"); }
        for c in argument { if c == 0 { fail("generation arguments cannot contain NUL"); } }
    }
    var metadata: u8[>..] = [];
    var policies: u8[>..] = [];
    if !::read_file(args[start], metadata) { fail("cannot read compiler resolved type export"); }
    if !::read_file(args[start + 1], policies) { fail("cannot read goose_wire.json policy file"); }
    var meta = goose_wire_tape::DocumentOwner {};
    var side = goose_wire_tape::DocumentOwner {};
    var meta_ws = goose_wire_workspace::DecodeWorkspace {};
    var side_ws = goose_wire_workspace::DecodeWorkspace {};
    if !goose_wire_json::parse_document(metadata, meta, meta_ws) { fail(meta_ws.error.detail); }
    if !goose_wire_json::parse_document(policies, side, side_ws) { fail(side_ws.error.detail); }
    var graph = goose_wire_derive_graph::Graph {};
    goose_wire_derive_diagnostics::context(graph, policies, args[start + 1]);
    var plan = goose_wire_derive_policy::Plan {};
    var tables = goose_wire_derive_lookup::Tables {};
    if !goose_wire_derive_graph::load(graph, meta) || !goose_wire_derive_graph::analyze(graph, meta) ||
       !goose_wire_derive_policy::build(graph, plan, meta, side) ||
       !goose_wire_derive::requirements(graph, plan, meta, side) ||
       !goose_wire_derive_lookup::configure(graph, side, tables) ||
       !goose_wire_derive_lookup::build(graph, plan, tables) { fail(graph.error); }
    let crate = goose_wire_derive_policy::crate_name(graph, side);
    var root_size = crate.len;
    for c, index in crate { if c == '.' { root_size = index; break; } }
    var runtime_root: u8[>..] = []; runtime_root.append(args[start + 4]); runtime_root.push('/'); runtime_root.append(crate[..root_size]); runtime_root.append(".goose");
    if !::file_exists(runtime_root) || ::is_dir(runtime_root) { fail("selected runtime package has no root module file for crate policy"); }
    var identity = goose_wire_derive_source_identity::Snapshot {};
    if !goose_wire_derive_source_identity::collect(identity, meta, metadata, policies, args[start + 3], args[start + 4], args[start + 5], graph.error) { fail(graph.error); }
    let export_digest = goose_wire_derive_input::digest(metadata);
    let policy_digest = goose_wire_derive_input::digest(policies);
    var raw: u8[>..] = [];
    if !goose_wire_derive::emit(graph, plan, meta, side, tables, export_digest, policy_digest, args[start + 3], args[start + 4], raw) { fail(graph.error); }
    var source: u8[>..] = [];
    if !goose_wire_derive_formatter::run(args[start + 5], raw, source, graph.error) { fail(graph.error); }
    if !goose_wire_derive_validation::run(graph, plan, meta, side, args[start + 5], args[start + 2], args[start + 4], source) { fail(graph.error); }
    var manifest: u8[>..] = [];
    if !goose_wire_derive_manifest::emit(manifest, graph, plan, tables, meta, side, identity, source) { fail(graph.error); }
    if !goose_wire_derive_publication::publish(args[start + 2], source, manifest, check) {
        fail(if check { "generated set is absent, corrupt, or stale; regenerate without --check" } else { "cannot publish immutable generation set and atomic facade; previous facade remains authoritative" });
    }
}
