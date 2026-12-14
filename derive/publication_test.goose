import std;
import goose_wire from "../goose_wire";
import .publication;

fn main() {
    let manifest = "{\"schema\":\"goose.goose_wire-generation/1\",\"schema_revision\":1,\"digest_algorithm\":\"sha256\",\"generated_source_digest\":\"ca978112ca1bbdcafac231b39a23dc4da786eff8147c4e72b9807785afee48bb\"}";
    assert(goose_wire_derive_publication::valid_manifest("a", manifest));
    assert(!goose_wire_derive_publication::valid_manifest("b", manifest));
    assert(!goose_wire_derive_publication::valid_manifest("a", "{\"schema\":1,\"schema\":2}"));
    var id: u8[>..] = [];
    goose_wire_derive_publication::identity(id, "a", manifest);
    assert(id.len == 129);
    var same: u8[>..] = [];
    goose_wire_derive_publication::identity(same, "a", manifest);
    assert(same == id);
    var changed: u8[>..] = [];
    goose_wire_derive_publication::identity(changed, "b", manifest);
    assert(changed != id);
    var changed_manifest: u8[>..] = [];
    goose_wire_derive_publication::identity(changed_manifest, "a", "different manifest bytes");
    assert(changed_manifest != id);
    assert(!goose_wire_derive_publication::valid_manifest("a", "{\"schema\":\"goose.goose_wire-generation/1\",\"schema_revision\":1,\"digest_algorithm\":\"fnv1a64\",\"generated_source_digest\":\"af63dc4c8601ec8c\"}"));
    var path: u8[>..] = [];
    goose_wire_derive_publication::directory(path, "/build/codecs.goose", id);
    let prefix = "/build/_goose_wire_generated/g";
    assert(path[..prefix.len] == prefix);
    print("native publication integrity cases complete");
}
