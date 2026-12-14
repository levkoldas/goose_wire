namespace goose_wire_derive_publication;
import std;
import os;
import .input;
import .hash;
import goose_wire.json_format;
import goose_wire.tape;
import goose_wire.workspace;

let PREFIX = "// goose.goose_wire-generation/1\nimport ._goose_wire_generated.";
let SUFFIX = ".codecs;\n";
fn parent(path: const u8[:]) -> const u8[:] {
    var last: i64 = -1;
    for c, index in path { if c == '/' || c == '\\' { last = index; } }
    return if last < 0 { "." } else if last == 0 { path[..1] } else { path[..last] };
}
fn identity(out: u8[>..]&, source: const u8[:], manifest: const u8[:]) {
    out.push('g');
    goose_wire_derive_hash::hex(out, goose_wire_derive_hash::digest(source));
    goose_wire_derive_hash::hex(out, goose_wire_derive_hash::digest(manifest));
}
fn facade(out: u8[>..]&, id: const u8[:]) { out.append(PREFIX); out.append(id); out.append(SUFFIX); }
fn directory(out: u8[>..]&, path: const u8[:], id: const u8[:]) {
    out.append(parent(path)); out.append("/_goose_wire_generated/"); out.append(id);
}
fn valid_manifest(source: const u8[:], manifest: const u8[:]) -> bool {
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    if !goose_wire_json::parse_document(manifest, doc, ws) { return false; }
    var digest: u8[>..] = [];
    goose_wire_derive_hash::hex(digest, goose_wire_derive_hash::digest(source));
    let revision, revision_ok = goose_wire_derive_input::integer(doc, 0, "schema_revision");
    return revision_ok && revision == 1 && goose_wire_derive_input::string(doc, 0, "schema") == "goose.goose_wire-generation/1" &&
        goose_wire_derive_input::string(doc, 0, "digest_algorithm") == "sha256" &&
        goose_wire_derive_input::string(doc, 0, "generated_source_digest") == digest;
}
fn committed(path: const u8[:], source: u8[>..]&, manifest: u8[>..]&, source_path: u8[>..]&) -> bool {
    var entry: u8[>..] = [];
    if !::read_file(path, entry) || entry.len != PREFIX.len + 129 + SUFFIX.len { return false; }
    if entry[..PREFIX.len] != PREFIX || entry[entry.len - SUFFIX.len..] != SUFFIX { return false; }
    let id = entry[PREFIX.len..PREFIX.len + 129];
    if id[0] != 'g' { return false; }
    for c in id[1..] { if !((c >= '0' && c <= '9') || (c >= 'a' && c <= 'f')) { return false; } }
    var dir: u8[>..] = []; directory(dir, path, id);
    source_path.append(dir); source_path.append("/codecs.goose");
    var manifest_path: u8[>..] = []; manifest_path.append(dir); manifest_path.append("/manifest.json");
    if !::read_file(source_path, source) || !::read_file(manifest_path, manifest) || !valid_manifest(source, manifest) { return false; }
    var actual: u8[>..] = []; identity(actual, source, manifest);
    return actual == id;
}
fn immutable(path: const u8[:], data: const u8[:]) -> bool {
    if ::file_exists(path) {
        var previous: u8[>..] = [];
        return ::read_file(path, previous) && previous == data;
    }
    return ::write_file_atomic(path, data);
}
fn publish(path: const u8[:], source: const u8[:], manifest: const u8[:], check: bool) -> bool {
    if !valid_manifest(source, manifest) { return false; }
    var id: u8[>..] = []; identity(id, source, manifest);
    var entry: u8[>..] = []; facade(entry, id);
    if check {
        var actual_source: u8[>..] = []; var actual_manifest: u8[>..] = []; var actual_path: u8[>..] = [];
        return committed(path, actual_source, actual_manifest, actual_path) && actual_source == source && actual_manifest == manifest;
    }
    var root: u8[>..] = []; root.append(parent(path)); root.append("/_goose_wire_generated");
    if !::make_dir(root) { return false; }
    var dir: u8[>..] = []; directory(dir, path, id);
    if !::make_dir(dir) { return false; }
    var source_path: u8[>..] = []; source_path.append(dir); source_path.append("/codecs.goose");
    var manifest_path: u8[>..] = []; manifest_path.append(dir); manifest_path.append("/manifest.json");
    if !immutable(source_path, source) || !immutable(manifest_path, manifest) { return false; }
    // This is the sole publication point. No fallible operation follows it.
    return ::write_file_atomic(path, entry);
}
