namespace goose_wire_bincode;
import std;
import model;
import descriptor;
import workspace;
import tape;
import rust_binary_schema;
import rust_binary;
import rust_binary_write;

// https://docs.rs/bincode/2.0.1/bincode/config/index.html
// usize/isize use U64/I64. Exact-bounds Sequence and Bytes are arrays;
// set LENGTH_PREFIX for an exact-bounds Vec. Option is a SOME descriptor.
// size_limit bounds wire bytes; materialization has separate workspace limits.
let LENGTH_PREFIX: u64 = goose_wire_rust_binary_schema::LENGTH_PREFIX;
struct Options {
    big_endian: bool = false,
    fixed_int: bool = false,
    require_minimal: bool = false,
    size_limit: u64 = 0xFFFFFFFFFFFFFFFF
}
fn standard() -> Options { Options {} }
fn legacy() -> Options { Options { fixed_int: true } }
fn config(options: Options) -> goose_wire_rust_binary_schema::Config {
    return goose_wire_rust_binary_schema::Config { goose_wire_model::Format.Bincode, options.big_endian, !options.fixed_int, options.require_minimal, options.size_limit };
}
// Continue with goose_wire_rust_binary::feed / cancel. The descriptor graph
// is immutable for the entire operation, including suspended calls.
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
