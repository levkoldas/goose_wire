import std;
import os;
import goose_wire from "../goose_wire";
import .hash;
import .source_identity;
import .source_map;

fn main() {
    var snapshot = goose_wire_derive_source_identity::Snapshot {};
    snapshot.generator_digest = goose_wire_derive_source_identity::revision(snapshot);
    var out: u8[>..] = []; out.append("{\"revision\":\"");
    goose_wire_derive_hash::hex(out, snapshot.generator_digest); out.append("\",\"sources\":[");
    for item, index in snapshot.dependencies {
        assert(item.generator);
        if index != 0 { out.push(','); }
        out.append("{\"module\":"); goose_wire_derive_source_map::quote(out, goose_wire_derive_source_identity::path(snapshot, item));
        out.append(",\"digest\":\""); goose_wire_derive_hash::hex(out, item.digest); out.append("\"}");
    }
    out.append("]}\n"); ::write_stdout(out);
}
