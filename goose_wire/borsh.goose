namespace goose_wire_borsh;
import std;
import model;
import descriptor;
import workspace;
import tape;
import rust_binary_schema;
import rust_binary;
import rust_binary_write;

// https://borsh.io/#specification. Strict increasing key order is mandatory
// (corresponds to borsh-rs de_strict_order). OR SET into a Sequence type's
// capabilities for HashSet/BTreeSet; all Maps sort. Fixed Sequence/Bytes use
// min_length == max_length, LENGTH_PREFIX distinguishes a constrained Vec.
// Enum declaration_index is its u8 wire tag. RESULT maps Ok=0 / Err=1 model
// indices to Borsh's reversed tags while retaining Rust's key ordering.
let LENGTH_PREFIX: u64 = goose_wire_rust_binary_schema::LENGTH_PREFIX;
let SET: u64 = goose_wire_rust_binary_schema::SET;
let RESULT: u64 = goose_wire_rust_binary_schema::RESULT;
struct Options { size_limit: u64 = 0xFFFFFFFFFFFFFFFF }
fn config(options: Options) -> goose_wire_rust_binary_schema::Config {
    return goose_wire_rust_binary_schema::Config { format: goose_wire_model::Format.Borsh, size_limit: options.size_limit };
}
// Continue with goose_wire_rust_binary::feed / cancel, keeping graph immutable.
fn begin(p: goose_wire_rust_binary::Parser&, graph: goose_wire_descriptor::DescriptorGraph&, root_type: u32,
         doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, exact: bool = true, options: Options = Options {}) -> bool {
    return goose_wire_rust_binary::begin(p, graph, root_type, doc, ws, exact, config(options));
}
fn parse_next(input: const u8[:], graph: goose_wire_descriptor::DescriptorGraph&, root_type: u32,
              doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, options: Options = Options {}) -> u64, bool {
    return goose_wire_rust_binary::parse(input, graph, root_type, doc, ws, false, config(options));
}
fn parse_document(input: const u8[:], graph: goose_wire_descriptor::DescriptorGraph&, root_type: u32,
                  doc: goose_wire_tape::DocumentOwner&, ws: goose_wire_workspace::DecodeWorkspace&, options: Options = Options {}) -> bool {
    let count, ok = goose_wire_rust_binary::parse(input, graph, root_type, doc, ws, true, config(options));
    return ok;
}
fn write_value(root: goose_wire_tape::ValueRef, graph: goose_wire_descriptor::DescriptorGraph&, root_type: u32,
               out: u8[>..<]&, ws: goose_wire_workspace::DecodeWorkspace&, options: Options = Options {}) -> bool {
    return goose_wire_rust_binary_write::write_value(root, graph, root_type, out, ws, config(options));
}
fn encoded_size(root: goose_wire_tape::ValueRef, graph: goose_wire_descriptor::DescriptorGraph&, root_type: u32,
                ws: goose_wire_workspace::DecodeWorkspace&, options: Options = Options {}) -> u64, bool {
    return goose_wire_rust_binary_write::encoded_size(root, graph, root_type, ws, config(options));
}
