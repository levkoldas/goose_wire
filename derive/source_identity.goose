namespace goose_wire_derive_source_identity;
import std;
import os;
import .hash;
import .input;
import goose_wire.model;
import goose_wire.tape;

struct Dependency { offset: u32, length: u32, digest: u8[32], configuration: bool = false, runtime: bool = false, generator: bool = false }
root struct Snapshot {
    generator_digest: u8[32] = [0; 32], export_digest: u8[32] = [0; 32], policy_digest: u8[32] = [0; 32],
    compiler_digest: u8[32] = [0; 32], input_digest: u8[32] = [0; 32],
    settings_offset: u32 = 0, model_length: u32 = 0, runtime_length: u32 = 0,
    names: u8[>..] = [], dependencies: Dependency[>..] = []
}
struct Revision { state: goose_wire_derive_hash::State, target: Snapshot& }
fn implementation(revision: Revision&, name: const u8[:], bytes: const u8[:]) {
    let digest = goose_wire_derive_hash::digest(bytes);
    goose_wire_derive_hash::frame(revision.state, name); goose_wire_derive_hash::frame(revision.state, digest);
    // This finite compiled registry has only literal paths, not user input.
    assert(revision.target.names.len as u64 + name.len as u64 <= 0xFFFFFFFF);
    revision.target.dependencies.push(Dependency { offset: revision.target.names.len as u32, length: name.len as u32, digest: digest, generator: true });
    revision.target.names.append(name);
}
fn revision(snapshot: Snapshot&) -> u8[32] {
    var state = Revision { state: goose_wire_derive_hash::State {}, target: snapshot };
    goose_wire_derive_hash::frame(state.state, "goose.goose_wire-generator-source/2");
    // Build-time snapshots, not files adjacent to the eventual AOT executable.
    // Include this registry itself: changing the implementation set changes identity.
    implementation(state, "derive/backend.goose", embed_file("backend.goose"));
    implementation(state, "derive/borrowed.goose", embed_file("borrowed.goose"));
    implementation(state, "derive/builtin.goose", embed_file("builtin.goose"));
    implementation(state, "derive/capture.goose", embed_file("capture.goose"));
    implementation(state, "derive/composition.goose", embed_file("composition.goose"));
    implementation(state, "derive/construction.goose", embed_file("construction.goose"));
    implementation(state, "derive/conversion.goose", embed_file("conversion.goose"));
    implementation(state, "derive/derive.goose", embed_file("derive.goose"));
    implementation(state, "derive/descriptors.goose", embed_file("descriptors.goose"));
    implementation(state, "derive/diagnostics.goose", embed_file("diagnostics.goose"));
    implementation(state, "derive/emit.goose", embed_file("emit.goose"));
    implementation(state, "derive/enums.goose", embed_file("enums.goose"));
    implementation(state, "derive/flatten.goose", embed_file("flatten.goose"));
    implementation(state, "derive/flatten_enum.goose", embed_file("flatten_enum.goose"));
    implementation(state, "derive/formatter.goose", embed_file("formatter.goose"));
    implementation(state, "derive/graph.goose", embed_file("graph.goose"));
    implementation(state, "derive/hash.goose", embed_file("hash.goose"));
    implementation(state, "derive/input.goose", embed_file("input.goose"));
    implementation(state, "derive/lookup.goose", embed_file("lookup.goose"));
    implementation(state, "derive/main.goose", embed_file("main.goose"));
    implementation(state, "derive/manifest.goose", embed_file("manifest.goose"));
    implementation(state, "derive/ownership_path.goose", embed_file("ownership_path.goose"));
    implementation(state, "derive/policy.goose", embed_file("policy.goose"));
    implementation(state, "derive/publication.goose", embed_file("publication.goose"));
    implementation(state, "derive/resume.goose", embed_file("resume.goose"));
    implementation(state, "derive/runtime_source.goose", embed_file("runtime_source.goose"));
    implementation(state, "derive/source_identity.goose", embed_file("source_identity.goose"));
    implementation(state, "derive/source_map.goose", embed_file("source_map.goose"));
    implementation(state, "derive/struct_tag.goose", embed_file("struct_tag.goose"));
    implementation(state, "derive/validation.goose", embed_file("validation.goose"));
    // Imported native runtime implementation is also part of the compiled generator.
    implementation(state, "goose_wire/access.goose", embed_file("../goose_wire/access.goose"));
    implementation(state, "goose_wire/adapters.goose", embed_file("../goose_wire/adapters.goose"));
    implementation(state, "goose_wire/api.goose", embed_file("../goose_wire/api.goose"));
    implementation(state, "goose_wire/avl.goose", embed_file("../goose_wire/avl.goose"));
    implementation(state, "goose_wire/binary_items.goose", embed_file("../goose_wire/binary_items.goose"));
    implementation(state, "goose_wire/borrowed.goose", embed_file("../goose_wire/borrowed.goose"));
    implementation(state, "goose_wire/capture.goose", embed_file("../goose_wire/capture.goose"));
    implementation(state, "goose_wire/capture_primitives.goose", embed_file("../goose_wire/capture_primitives.goose"));
    implementation(state, "goose_wire/cbor.goose", embed_file("../goose_wire/cbor.goose"));
    implementation(state, "goose_wire/cbor_keys.goose", embed_file("../goose_wire/cbor_keys.goose"));
    implementation(state, "goose_wire/cbor_stream.goose", embed_file("../goose_wire/cbor_stream.goose"));
    implementation(state, "goose_wire/decimal_wire.goose", embed_file("../goose_wire/decimal_wire.goose"));
    implementation(state, "goose_wire/decode.goose", embed_file("../goose_wire/decode.goose"));
    implementation(state, "goose_wire/descriptor.goose", embed_file("../goose_wire/descriptor.goose"));
    implementation(state, "goose_wire/direct_binary.goose", embed_file("../goose_wire/direct_binary.goose"));
    implementation(state, "goose_wire/direct_json.goose", embed_file("../goose_wire/direct_json.goose"));
    implementation(state, "goose_wire/encode.goose", embed_file("../goose_wire/encode.goose"));
    implementation(state, "goose_wire/error.goose", embed_file("../goose_wire/error.goose"));
    implementation(state, "goose_wire/float_adapter.goose", embed_file("../goose_wire/float_adapter.goose"));
    implementation(state, "goose_wire/framing.goose", embed_file("../goose_wire/framing.goose"));
    implementation(state, "goose_wire/integer.goose", embed_file("../goose_wire/integer.goose"));
    implementation(state, "goose_wire/json_format.goose", embed_file("../goose_wire/json_format.goose"));
    implementation(state, "goose_wire/json_items.goose", embed_file("../goose_wire/json_items.goose"));
    implementation(state, "goose_wire/leased.goose", embed_file("../goose_wire/leased.goose"));
    implementation(state, "goose_wire/model.goose", embed_file("../goose_wire/model.goose"));
    implementation(state, "goose_wire/msgpack.goose", embed_file("../goose_wire/msgpack.goose"));
    implementation(state, "goose_wire/msgpack_stream.goose", embed_file("../goose_wire/msgpack_stream.goose"));
    implementation(state, "goose_wire/name_index.goose", embed_file("../goose_wire/name_index.goose"));
    implementation(state, "goose_wire/numeric_limb.goose", embed_file("../goose_wire/numeric_limb.goose"));
    implementation(state, "goose_wire/numeric_ryu.goose", embed_file("../goose_wire/numeric_ryu.goose"));
    implementation(state, "goose_wire/number.goose", embed_file("../goose_wire/number.goose"));
    implementation(state, "goose_wire/piece_graph.goose", embed_file("../goose_wire/piece_graph.goose"));
    implementation(state, "goose_wire/piece_stream.goose", embed_file("../goose_wire/piece_stream.goose"));
    implementation(state, "goose_wire/postcard.goose", embed_file("../goose_wire/postcard.goose"));
    implementation(state, "goose_wire/postcard_stream.goose", embed_file("../goose_wire/postcard_stream.goose"));
    implementation(state, "goose_wire/presence.goose", embed_file("../goose_wire/presence.goose"));
    implementation(state, "goose_wire/raw.goose", embed_file("../goose_wire/raw.goose"));
    implementation(state, "goose_wire/schema.goose", embed_file("../goose_wire/schema.goose"));
    implementation(state, "goose_wire/goose_wire.goose", embed_file("../goose_wire/goose_wire.goose"));
    implementation(state, "goose_wire/siphash.goose", embed_file("../goose_wire/siphash.goose"));
    implementation(state, "goose_wire/source.goose", embed_file("../goose_wire/source.goose"));
    implementation(state, "goose_wire/stream.goose", embed_file("../goose_wire/stream.goose"));
    implementation(state, "goose_wire/tape.goose", embed_file("../goose_wire/tape.goose"));
    implementation(state, "goose_wire/tokens.goose", embed_file("../goose_wire/tokens.goose"));
    implementation(state, "goose_wire/transcode.goose", embed_file("../goose_wire/transcode.goose"));
    implementation(state, "goose_wire/transcode_events.goose", embed_file("../goose_wire/transcode_events.goose"));
    implementation(state, "goose_wire/unicode.goose", embed_file("../goose_wire/unicode.goose"));
    implementation(state, "goose_wire/value.goose", embed_file("../goose_wire/value.goose"));
    implementation(state, "goose_wire/workspace.goose", embed_file("../goose_wire/workspace.goose"));
    implementation(state, "stdlib/std.goose", embed_file("../compiler/stdlib/std.goose"));
    implementation(state, "stdlib/os.goose", embed_file("../compiler/stdlib/os.goose"));
    implementation(state, "stdlib/binary.goose", embed_file("../compiler/stdlib/binary.goose"));
    implementation(state, "stdlib/json.goose", embed_file("../compiler/stdlib/json.goose"));
    return goose_wire_derive_hash::finish(state.state);
}
fn path(snapshot: Snapshot&, item: Dependency) -> const u8[:] { snapshot.names[(item.offset as i64)..((item.offset + item.length) as i64)] }
fn failure(diagnostic: u8[>..]&, message: const u8[:], file: const u8[:]) -> bool {
    diagnostic.append(message); diagnostic.append(file); return false;
}
fn remember(snapshot: Snapshot&, file: const u8[:], digest: u8[32], configuration: bool, runtime: bool, diagnostic: u8[>..]&) -> bool {
    if file.len > 0xFFFFFFFF || snapshot.names.len as u64 + file.len as u64 > 0xFFFFFFFF { return failure(diagnostic, "source identity path storage limit exceeded: ", file); }
    snapshot.dependencies.push(Dependency { offset: snapshot.names.len as u32, length: file.len as u32, digest: digest, configuration: configuration, runtime: runtime });
    snapshot.names.append(file); return true;
}
fn dependency(snapshot: Snapshot&, file: const u8[:], expected: const u8[:], configuration: bool, runtime: bool, diagnostic: u8[>..]&) -> bool {
    var bytes: u8[>..] = [];
    if !::read_file(file, bytes) { return failure(diagnostic, "cannot read source identity input: ", file); }
    if expected.len != 0 {
        let bom = !configuration && bytes.len >= 3 && bytes[0] == 0xEF && bytes[1] == 0xBB && bytes[2] == 0xBF;
        let content: const u8[:] = if bom { bytes[3..] } else { bytes };
        var actual: u8[>..] = []; goose_wire_derive_input::hex(actual, goose_wire_derive_input::digest(content));
        if actual != expected { return failure(diagnostic, "resolved export is stale for source dependency: ", file); }
    }
    return remember(snapshot, file, goose_wire_derive_hash::digest(bytes), configuration, runtime, diagnostic);
}
fn model_module(snapshot: Snapshot&) -> const u8[:] { snapshot.names[(snapshot.settings_offset as i64)..((snapshot.settings_offset + snapshot.model_length) as i64)] }
fn runtime_directory(snapshot: Snapshot&) -> const u8[:] {
    let start = snapshot.settings_offset + snapshot.model_length;
    return snapshot.names[(start as i64)..((start + snapshot.runtime_length) as i64)];
}
fn collect(snapshot: Snapshot&, meta: goose_wire_tape::DocumentOwner&, metadata: const u8[:], policies: const u8[:],
           model: const u8[:], runtime: const u8[:], compiler: const u8[:], diagnostic: u8[>..]&) -> bool {
    if snapshot.names.len != 0 || snapshot.dependencies.len != 0 { diagnostic.append("source identity snapshot must be empty"); return false; }
    snapshot.generator_digest = revision(snapshot); snapshot.export_digest = goose_wire_derive_hash::digest(metadata); snapshot.policy_digest = goose_wire_derive_hash::digest(policies);
    if snapshot.names.len as u64 + model.len as u64 + runtime.len as u64 > 0xFFFFFFFF { diagnostic.append("source identity settings storage limit exceeded"); return false; }
    snapshot.settings_offset = snapshot.names.len as u32; snapshot.model_length = model.len as u32; snapshot.runtime_length = runtime.len as u32;
    snapshot.names.append(model); snapshot.names.append(runtime);
    var compiler_bytes: u8[>..] = [];
    if !::read_file(compiler, compiler_bytes) { return failure(diagnostic, "cannot read selected compiler executable: ", compiler); }
    snapshot.compiler_digest = goose_wire_derive_hash::digest(compiler_bytes);
    let dependencies = goose_wire_derive_input::member(meta, 0, "dependencies");
    if goose_wire_derive_input::kind(meta, dependencies) != goose_wire_model::SEQUENCE { diagnostic.append("resolved export has no dependency source list"); return false; }
    var at = dependencies + 1;
    while at < meta.tokens[dependencies].next {
        let file = goose_wire_derive_input::string(meta, at, "module");
        let configuration = goose_wire_derive_input::string(meta, at, "kind") == "build_configuration";
        let expected = goose_wire_derive_input::string(meta, at, "digest");
        if file.len == 0 || expected.len != 16 { diagnostic.append("resolved dependency requires a source path and declared FNV checksum"); return false; }
        if !dependency(snapshot, file, expected, configuration, false, diagnostic) { return false; }
        at = meta.tokens[at].next;
    }
    // Hash the selected runtime package, including codecs not imported by the model.
    var listing: u8[>..] = [];
    if !::list_dir(runtime, listing) { return failure(diagnostic, "cannot enumerate runtime source identity inputs: ", runtime); }
    var start: i64 = 0;
    for c, index in listing {
        if c != '\n' { continue; }
        let name = listing[start..index]; start = index + 1;
        if name.len < 6 || name[name.len - 6..] != ".goose" || (name.len >= 11 && name[name.len - 11..] == "_test.goose") { continue; }
        var file: u8[>..] = []; file.append(runtime); file.push('/'); file.append(name);
        var present = false;
        for item in snapshot.dependencies { if path(snapshot, item) == file { present = true; break; } }
        if !present && !dependency(snapshot, file, "", false, true, diagnostic) { return false; }
    }
    var state = goose_wire_derive_hash::State {};
    goose_wire_derive_hash::frame(state, "goose.goose_wire-inputs/2");
    goose_wire_derive_hash::frame(state, snapshot.generator_digest); goose_wire_derive_hash::frame(state, snapshot.export_digest);
    goose_wire_derive_hash::frame(state, snapshot.policy_digest); goose_wire_derive_hash::frame(state, snapshot.compiler_digest);
    goose_wire_derive_hash::frame(state, model); goose_wire_derive_hash::frame(state, runtime);
    for item in snapshot.dependencies {
        goose_wire_derive_hash::frame(state, path(snapshot, item)); goose_wire_derive_hash::frame(state, item.digest);
        goose_wire_derive_hash::frame(state, if item.generator { "generator_source" } else if item.configuration { "build_configuration" } else if item.runtime { "runtime_source" } else { "source" });
    }
    snapshot.input_digest = goose_wire_derive_hash::finish(state); return true;
}
