import std;
import model;
import descriptor;
import error;
import workspace;
import tape;
import rust_binary;
import borsh;
import bincode;

fn reject(g: goose_wire_descriptor::DescriptorGraph&, id: u32, input: const u8[:], category: goose_wire_error::Category) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(!goose_wire_borsh::parse_document(input, g, id, doc, ws));
    assert(!doc.published && doc.tokens.len == 0 && doc.bytes.len == 0 && ws.error.category == category);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.retained_tokens == 0 && ws.accounting.result_bytes == 0);
}
fn split(g: goose_wire_descriptor::DescriptorGraph&, id: u32, input: const u8[:]) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var p = goose_wire_rust_binary::Parser {};
    for i in (input.len + 1) {
        assert(goose_wire_borsh::begin(p, g, id, doc, ws));
        let partial = goose_wire_rust_binary::feed(p, input[..i], false, g, doc, ws);
        assert(partial.status == goose_wire_rust_binary::Status.NeedInput && partial.consumed == i as u64);
        let final = goose_wire_rust_binary::feed(p, input[i..], true, g, doc, ws);
        assert(final.status == goose_wire_rust_binary::Status.ValueComplete);
        assert(ws.accounting.input_bytes == input.len as u64 && ws.accounting.scratch_bytes == 0 && doc.published);
        assert(doc.domain == goose_wire_model::Domain.Model && doc.format == goose_wire_model::Format.Borsh);
        assert(doc.spans[0].start == 0 && doc.spans[0].end == input.len as u64);
        assert(goose_wire_workspace::reset(ws));
    }
    let size, ok = goose_wire_borsh::encoded_size(goose_wire_tape::root(doc), g, id, ws);
    assert(ok && size == input.len as u64 && ws.accounting.output_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    var out: u8[>..<] = [];
    assert(goose_wire_borsh::write_value(goose_wire_tape::root(doc), g, id, out, ws));
    assert(out == input && ws.state == goose_wire_model::State.Complete && ws.accounting.scratch_bytes == 0);
}
fn ordered(g: goose_wire_descriptor::DescriptorGraph&, id: u32, bincode: const u8[:], expected: const u8[:]) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_bincode::parse_document(bincode, g, id, doc, ws));
    assert(goose_wire_workspace::reset(ws));
    var out: u8[>..<] = [63];
    assert(goose_wire_borsh::write_value(goose_wire_tape::root(doc), g, id, out, ws));
    assert(out[1..] == expected && ws.accounting.scratch_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    out.resize(1, 0);
    assert(goose_wire_bincode::write_value(goose_wire_tape::root(doc), g, id, out, ws));
    assert(out[1..] == bincode);
    assert(goose_wire_workspace::reset(ws));
    out.resize(1, 0);
    ws.limits.key_work = 1;
    assert(!goose_wire_borsh::write_value(goose_wire_tape::root(doc), g, id, out, ws));
    assert(out == "?" && ws.error.category == goose_wire_error::Category.LimitExceeded && ws.accounting.scratch_bytes == 0);
    split(g, id, expected);
}
fn no_output(g: goose_wire_descriptor::DescriptorGraph&, id: u32, bincode: const u8[:], category: goose_wire_error::Category) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_bincode::parse_document(bincode, g, id, doc, ws));
    assert(goose_wire_workspace::reset(ws));
    var output: u8[>..<] = [97];
    assert(!goose_wire_borsh::write_value(goose_wire_tape::root(doc), g, id, output, ws));
    assert(output == "a" && ws.error.category == category && ws.accounting.scratch_bytes == 0);
}
fn collections() {
    var g = goose_wire_descriptor::DescriptorGraph {};
    g.types.push(goose_wire_descriptor::TypeDescriptor { 0, goose_wire_model::I16 });
    g.types.push(goose_wire_descriptor::TypeDescriptor { 1, goose_wire_model::U8 });
    g.types.push(goose_wire_descriptor::TypeDescriptor { 2, goose_wire_model::TEXT });
    g.edges.append([0, 1, 2, 1, 5, 1, 7, 8, 1, 10]);
    g.types.push(goose_wire_descriptor::TypeDescriptor { id: 3, kind: goose_wire_model::MAP, edge_count: 2 });
    g.types.push(goose_wire_descriptor::TypeDescriptor { id: 4, kind: goose_wire_model::MAP, edge_start: 2, edge_count: 2 });
    g.types.push(goose_wire_descriptor::TypeDescriptor { id: 5, kind: goose_wire_model::SEQUENCE, edge_start: 1, edge_count: 1, capabilities: 3 | goose_wire_borsh::SET });
    g.types.push(goose_wire_descriptor::TypeDescriptor { id: 6, kind: goose_wire_model::MAP, edge_start: 4, edge_count: 2 });
    g.types.push(goose_wire_descriptor::TypeDescriptor { 7, goose_wire_model::UNIT });
    g.types.push(goose_wire_descriptor::TypeDescriptor { id: 8, kind: goose_wire_model::NEWTYPE, edge_start: 6, edge_count: 1 });
    g.types.push(goose_wire_descriptor::TypeDescriptor { id: 9, kind: goose_wire_model::SEQUENCE, edge_start: 7, edge_count: 1 });
    g.types.push(goose_wire_descriptor::TypeDescriptor { id: 10, kind: goose_wire_model::SEQUENCE, edge_start: 1, edge_count: 1, min_length: 3, max_length: 3 });
    g.types.push(goose_wire_descriptor::TypeDescriptor { id: 11, kind: goose_wire_model::SEQUENCE, edge_start: 9, edge_count: 1 });
    // LE bytes sort 256 before 1 and -1 last; Rust compares signed numbers.
    ordered(g, 3, "\x03\xfb\0\x02C\x01A\x02B", "\x03\0\0\0\xff\xffA\x01\0B\0\x01C");
    ordered(g, 4, "\x02\x01zB\x02aaA", "\x02\0\0\0\x02\0\0\0aaA\x01\0\0\0zB");
    ordered(g, 5, "\x05dbcea", "\x05\0\0\0abcde");
    // Set keys force bottom-up normalization, lexicographic prefix comparison
    // and correct association of each value with its reordered key.
    ordered(g, 6, "\x03\x01bC\x02zaB\x01aA", "\x03\0\0\0\x01\0\0\0aA\x02\0\0\0azB\x01\0\0\0bC");
    no_output(g, 6, "\x02\x02baA\x02abB", goose_wire_error::Category.DuplicateField);
    no_output(g, 5, "\x03aba", goose_wire_error::Category.DuplicateField);
    reject(g, 3, "\x02\0\0\0\0\x01C\x01\0B", goose_wire_error::Category.Syntax);
    reject(g, 4, "\x02\0\0\0\x01\0\0\0xA\x01\0\0\0xB", goose_wire_error::Category.DuplicateField);
    // Reject the duplicate immediately, before consuming its missing value.
    reject(g, 4, "\x02\0\0\0\x01\0\0\0xA\x01\0\0\0x", goose_wire_error::Category.DuplicateField);
    reject(g, 5, "\x02\0\0\0ba", goose_wire_error::Category.Syntax);
    reject(g, 5, "\x02\0\0\0aa", goose_wire_error::Category.DuplicateField);
    reject(g, 5, "\xff\xff\xff\xff", goose_wire_error::Category.LimitExceeded);
    reject(g, 9, "\0\0\0\0", goose_wire_error::Category.UnsupportedCapability);
    split(g, 11, "\x02\0\0\0abcdef");
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    // Two i16/u8 pairs need six body bytes. A non-final count alone
    // establishes failure; don't wait for a body that can never fit.
    var parser = goose_wire_rust_binary::Parser {};
    assert(goose_wire_borsh::begin(parser, g, 3, doc, ws, true, goose_wire_borsh::Options { size_limit: 9 }));
    let result = goose_wire_rust_binary::feed(parser, "\x02\0\0\0", false, g, doc, ws);
    assert(result.status == goose_wire_rust_binary::Status.Error && ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(!doc.published && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_borsh::parse_document("\x02\0\0\0\x01\0A\x02\0B", g, 3, doc, ws, goose_wire_borsh::Options { size_limit: 10 }));
    assert(goose_wire_workspace::reset(ws));
    ws.limits.depth = 1;
    assert(!goose_wire_borsh::parse_document("\x01\0\0\0abc", g, 11, doc, ws));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && !doc.published && ws.frames.len == 0);
    assert(goose_wire_workspace::reset(ws));
    let canonical = "\x1a\0\0\0abcdefghijklmnopqrstuvwxyz";
    assert(goose_wire_borsh::parse_document(canonical, g, 5, doc, ws));
    assert(goose_wire_workspace::reset(ws));
    // A canonical set needs one frame and a collection slot, not 26 indices.
    ws.limits.scratch_bytes = 64;
    var out: u8[>..<] = [];
    assert(goose_wire_borsh::write_value(goose_wire_tape::root(doc), g, 5, out, ws));
    assert(out == canonical && ws.accounting.scratch_bytes == 0);
}
fn nested_option_keys() {
    // Rust BTreeMap<Option<Option<i128>>, u8>: None < Some(None) < Some(Some(_)).
    var g = goose_wire_descriptor::DescriptorGraph {};
    g.types.push(goose_wire_descriptor::TypeDescriptor { id: 0, kind: goose_wire_model::MAP, edge_count: 2 });
    g.types.push(goose_wire_descriptor::TypeDescriptor { id: 1, kind: goose_wire_model::SOME, edge_start: 2, edge_count: 1 });
    g.types.push(goose_wire_descriptor::TypeDescriptor { id: 2, kind: goose_wire_model::SOME, edge_start: 3, edge_count: 1 });
    g.types.push(goose_wire_descriptor::TypeDescriptor { 3, goose_wire_model::I128 });
    g.types.push(goose_wire_descriptor::TypeDescriptor { 4, goose_wire_model::U8 });
    g.edges.append([1,4,2,3]);
    ordered(g, 0,
        "\x04\x01\x01\xfe\xfe\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\x04\x01\0\x02\x01\x01\xfe\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\x03\0\x01",
        "\x04\0\0\0\0\x01\x01\0\x02\x01\x01\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\x80\x03\x01\x01\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\xff\x7f\x04");
    no_output(g, 0, "\x03\x01\0A\0B\x01\0C", goose_wire_error::Category.DuplicateField);
    reject(g, 0, "\x02\0\0\0\x01\0A\x01\0B", goose_wire_error::Category.DuplicateField);
}
fn scalars() {
    var g = goose_wire_descriptor::DescriptorGraph {};
    for k in [goose_wire_model::F32, goose_wire_model::F64, goose_wire_model::CHAR, goose_wire_model::I128,
              goose_wire_model::TEXT, goose_wire_model::BOOL, goose_wire_model::U8] {
        g.types.push(goose_wire_descriptor::TypeDescriptor { g.types.len as u32, k });
    }
    g.types.push(goose_wire_descriptor::TypeDescriptor { id: 7, kind: goose_wire_model::U16, capabilities: 3 | goose_wire_descriptor::NONZERO });
    g.types.push(goose_wire_descriptor::TypeDescriptor { id: 8, kind: goose_wire_model::ENUM, variant_count: 2, capabilities: 3 | goose_wire_borsh::RESULT });
    g.variants.push(goose_wire_descriptor::VariantDescriptor { 0, 4, goose_wire_model::VARIANT_NEWTYPE });
    g.variants.push(goose_wire_descriptor::VariantDescriptor { 1, 6, goose_wire_model::VARIANT_NEWTYPE });
    g.types.push(goose_wire_descriptor::TypeDescriptor { id: 9, kind: goose_wire_model::ENUM, variant_start: 2, variant_count: 1 });
    g.variants.push(goose_wire_descriptor::VariantDescriptor { 255, 6, goose_wire_model::VARIANT_UNIT });
    split(g, 0, "\0\0\x80\xff");
    split(g, 1, "\0\0\0\0\0\0\0\x80");
    split(g, 3, "\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\x80");
    split(g, 4, "\x04\0\0\0𐀀");
    split(g, 8, "\x01\x03\0\0\0abc");
    split(g, 8, "\0A");
    split(g, 9, "\xff");
    reject(g, 0, "\x01\0\x80\x7f", goose_wire_error::Category.Range);
    reject(g, 1, "\x01\0\0\0\0\0\xf8\xff", goose_wire_error::Category.Range);
    no_output(g, 0, "\x01\0\xc0\xff", goose_wire_error::Category.Range);
    reject(g, 2, "A", goose_wire_error::Category.UnsupportedCapability);
    reject(g, 4, "\x03\0\0\0\xed\xa0\x80", goose_wire_error::Category.InvalidText);
    reject(g, 4, "\x02\0\0\0A", goose_wire_error::Category.UnexpectedEnd);
    reject(g, 5, "\x02", goose_wire_error::Category.Syntax);
    reject(g, 6, "xy", goose_wire_error::Category.Syntax);
    reject(g, 7, "\0\0", goose_wire_error::Category.Range);
    reject(g, 9, "\x02", goose_wire_error::Category.UnknownVariant);
    g.variants[2].declaration_index = 256;
    reject(g, 9, "\0", goose_wire_error::Category.Range);
}
fn main() {
    scalars();
    collections();
    nested_option_keys();
    print("Borsh: strict canonical order, nested keys, zero sizes, floats and enum tags passed");
}
