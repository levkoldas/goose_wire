import std;
import model;
import error;
import workspace;
import tape;
import descriptor;
import postcard;
import postcard_stream;

fn primitive(graph: goose_wire_descriptor::DescriptorGraph&, kind: u8) {
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: graph.types.len as u32, kind: kind });
}
fn same_document(a: goose_wire_tape::DocumentOwner&, b: goose_wire_tape::DocumentOwner&) {
    assert(a.published && b.published && a.domain == goose_wire_model::Domain.Model && b.domain == goose_wire_model::Domain.Model);
    assert(a.tokens.len == b.tokens.len && a.bytes == b.bytes && a.profile == b.profile && a.max_depth == b.max_depth);
    assert(a.spans.len == b.spans.len && a.source_length == b.source_length);
    for token, i in a.tokens {
        let other = b.tokens[i];
        assert(token.kind == other.kind && token.flags == other.flags && token.reserved == other.reserved);
        assert(token.next == other.next && token.a == other.a && token.b == other.b && token.c == other.c);
        assert(a.spans[i].start == b.spans[i].start && a.spans[i].end == b.spans[i].end);
    }
}
fn valid(graph: goose_wire_descriptor::DescriptorGraph&, type_id: u32, input: const u8[:]) {
    var reference_ws = goose_wire_workspace::DecodeWorkspace {};
    var reference = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_postcard::decode_exact(input, graph, type_id, reference, reference_ws, goose_wire_model::Limits {}));
    var expected_work: u64 = 0;
    for split in 0..(input.len + 1) {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var doc = goose_wire_tape::DocumentOwner {};
        var p = goose_wire_postcard_stream::Parser {};
        assert(goose_wire_postcard_stream::begin(p, graph, type_id, doc, ws));
        let first = goose_wire_postcard_stream::feed(p, input[..split], false, graph, doc, ws);
        assert(first.status == goose_wire_postcard_stream::Status.NeedInput && first.consumed == split as u64);
        assert(!doc.published && ws.accounting.input_bytes == split as u64);
        let before = ws.accounting.work;
        let empty = goose_wire_postcard_stream::feed(p, [], false, graph, doc, ws);
        assert(empty.status == goose_wire_postcard_stream::Status.NeedInput && empty.consumed == 0);
        assert(ws.accounting.work == before);
        let second = goose_wire_postcard_stream::feed(p, input[split..], true, graph, doc, ws);
        assert(second.status == goose_wire_postcard_stream::Status.ValueComplete && second.consumed == (input.len - split) as u64);
        assert(p.root_end == input.len as u64 && p.offset == input.len as u64);
        assert(ws.accounting.input_bytes == input.len as u64 && ws.accounting.scratch_bytes == 0 && ws.frames.len == 0);
        if split == 0 { expected_work = ws.accounting.work; }
        assert(ws.accounting.work == expected_work);
        same_document(doc, reference);
        let work = ws.accounting.work;
        let epoch = doc.epoch;
        let again = goose_wire_postcard_stream::feed(p, [0xFF], true, graph, doc, ws);
        assert(again.status == goose_wire_postcard_stream::Status.ValueComplete && again.consumed == 0);
        assert(ws.accounting.work == work && doc.epoch == epoch);
    }
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var p = goose_wire_postcard_stream::Parser {};
    assert(goose_wire_postcard_stream::begin(p, graph, type_id, doc, ws));
    var transport: u8[1] = [0];
    for byte in input {
        transport[0] = byte;
        let result = goose_wire_postcard_stream::feed(p, transport, false, graph, doc, ws);
        assert(result.status == goose_wire_postcard_stream::Status.NeedInput && result.consumed == 1);
        transport[0] = 0xFF;
    }
    assert(goose_wire_postcard_stream::feed(p, [], true, graph, doc, ws).status == goose_wire_postcard_stream::Status.ValueComplete);
    same_document(doc, reference);
    assert(ws.accounting.work == expected_work);
}
fn scalar(kind: u8, input: const u8[:]) {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    primitive(graph, kind);
    valid(graph, 0, input);
}
fn invalid_graph(graph: goose_wire_descriptor::DescriptorGraph&, type_id: u32, input: const u8[:], category: goose_wire_error::Category,
                 expected_offset: i64 = -1) {
    var reference_ws = goose_wire_workspace::DecodeWorkspace {};
    var reference = goose_wire_tape::DocumentOwner {};
    assert(!goose_wire_postcard::decode_exact(input, graph, type_id, reference, reference_ws, goose_wire_model::Limits {}));
    assert(reference_ws.error.category == category);
    if category == goose_wire_error::Category.UnexpectedEnd { assert(reference_ws.error.offset == input.len as u64); }
    if expected_offset >= 0 { assert(reference_ws.error.offset == expected_offset as u64); }
    for split in 0..(input.len + 1) {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var doc = goose_wire_tape::DocumentOwner {};
        var p = goose_wire_postcard_stream::Parser {};
        assert(goose_wire_postcard_stream::begin(p, graph, type_id, doc, ws));
        var result = goose_wire_postcard_stream::feed(p, input[..split], false, graph, doc, ws);
        if result.status == goose_wire_postcard_stream::Status.NeedInput {
            assert(result.consumed == split as u64 && !doc.published);
            result = goose_wire_postcard_stream::feed(p, input[split..], true, graph, doc, ws);
        }
        assert(result.status == goose_wire_postcard_stream::Status.Error && ws.error.category == category && !doc.published);
        assert(ws.error.offset == reference_ws.error.offset);
        assert(ws.accounting.scratch_bytes == 0 && ws.frames.len == 0);
        let bytes = ws.accounting.input_bytes;
        let work = ws.accounting.work;
        for attempt in 0..3 {
            let again = goose_wire_postcard_stream::feed(p, [0], true, graph, doc, ws);
            assert(again.status == goose_wire_postcard_stream::Status.Error && again.consumed == 0);
            assert(ws.accounting.input_bytes == bytes && ws.accounting.work == work && ws.error.category == category);
        }
    }
}
fn invalid(kind: u8, input: const u8[:], category: goose_wire_error::Category, expected_offset: i64 = -1) {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    primitive(graph, kind);
    invalid_graph(graph, 0, input, category, expected_offset);
}
fn appendix_c_scalars() {
    scalar(goose_wire_model::BOOL, "\x00"); scalar(goose_wire_model::BOOL, "\x01");
    scalar(goose_wire_model::I8, "\x01"); scalar(goose_wire_model::I8, "\xFF"); scalar(goose_wire_model::U8, "\xFF");
    scalar(goose_wire_model::I16, "\x01"); scalar(goose_wire_model::I16, "\xFF\xFF\x03");
    scalar(goose_wire_model::U16, "\xFF\xFF\x03"); scalar(goose_wire_model::U16, "\x80\x00"); scalar(goose_wire_model::U16, "\x80\x80\x00");
    scalar(goose_wire_model::U32, "\xFF\xFF\xFF\xFF\x0F"); scalar(goose_wire_model::I32, "\xFF\xFF\xFF\xFF\x0F");
    scalar(goose_wire_model::U64, "\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x01");
    scalar(goose_wire_model::I64, "\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x01");
    scalar(goose_wire_model::U128, "\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x03");
    scalar(goose_wire_model::I128, "\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x03");
    scalar(goose_wire_model::F32, "\x00\x06\x00\xC2"); scalar(goose_wire_model::F64, "\x00\x00\x00\x00\xC0\x00\x40\xC0");
    scalar(goose_wire_model::F32, "\x01\x00\xC0\x7F"); scalar(goose_wire_model::F64, "\x01\x00\x00\x00\x00\x00\xF8\x7F");
    scalar(goose_wire_model::CHAR, "\x01A"); scalar(goose_wire_model::CHAR, "\x02\xC2\xA2");
    scalar(goose_wire_model::CHAR, "\x04\xF4\x8F\xBF\xBF");
    scalar(goose_wire_model::TEXT, "\x00"); scalar(goose_wire_model::TEXT, "\x02Hi");
    scalar(goose_wire_model::TEXT, "\x07\xE2\x82\xAC\xF0\x9F\x98\x80"); scalar(goose_wire_model::BYTES, "\x02\xFF\x00");
    scalar(goose_wire_model::UNIT, ""); scalar(goose_wire_model::UNIT_STRUCT, "");
    for kind in [goose_wire_model::U16, goose_wire_model::U32, goose_wire_model::U64, goose_wire_model::U128,
                 goose_wire_model::I16, goose_wire_model::I32, goose_wire_model::I64, goose_wire_model::I128] {
        let bits = goose_wire_postcard::width(kind);
        let bound = (bits + 6) / 7;
        var nonminimal: u8[>..<] = [];
        for i in 0..(bound - 1) { nonminimal.push(0x80); }
        nonminimal.push(0);
        scalar(kind, nonminimal);
        nonminimal[nonminimal.len - 1] = (1 as u32 << (bits - (bound - 1) * 7)) as u8;
        invalid(kind, nonminimal, goose_wire_error::Category.Range);
        nonminimal[nonminimal.len - 1] = 0x80;
        invalid(kind, nonminimal, goose_wire_error::Category.Range);
    }
    invalid(goose_wire_model::U16, "\x80\x80\x04", goose_wire_error::Category.Range);
    invalid(goose_wire_model::U16, "\x80\x80\x80\x00", goose_wire_error::Category.Range);
    invalid(goose_wire_model::U32, "\xFF\xFF\xFF\xFF\x10", goose_wire_error::Category.Range);
    invalid(goose_wire_model::U64, "\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x02", goose_wire_error::Category.Range);
    invalid(goose_wire_model::U128, "\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x80\x04", goose_wire_error::Category.Range);
    invalid(goose_wire_model::U16, "\x80", goose_wire_error::Category.UnexpectedEnd);
    invalid(goose_wire_model::F32, "\x00\x00\x00", goose_wire_error::Category.UnexpectedEnd);
    invalid(goose_wire_model::F64, "\x00\x00\x00", goose_wire_error::Category.UnexpectedEnd);
    invalid(goose_wire_model::BOOL, "\x02", goose_wire_error::Category.Syntax);
    invalid(goose_wire_model::CHAR, "\x00", goose_wire_error::Category.InvalidText);
    invalid(goose_wire_model::CHAR, "\x02AB", goose_wire_error::Category.InvalidText, 2);
    invalid(goose_wire_model::CHAR, "\x05\xF0\x9F\x98\x80A", goose_wire_error::Category.InvalidText, 5);
    invalid(goose_wire_model::CHAR, "\x03\xED\xA0\x80", goose_wire_error::Category.InvalidText);
    invalid(goose_wire_model::CHAR, "\x04\xF0\x9F", goose_wire_error::Category.UnexpectedEnd);
    invalid(goose_wire_model::TEXT, "\x02\xC0\x80", goose_wire_error::Category.InvalidText);
    invalid(goose_wire_model::TEXT, "\x01\xC2", goose_wire_error::Category.InvalidText);
    invalid(goose_wire_model::TEXT, "\x02A\x80", goose_wire_error::Category.InvalidText, 2);
    invalid(goose_wire_model::TEXT, "\x04\xE2\x82\xAC\x80", goose_wire_error::Category.InvalidText, 4);
    invalid(goose_wire_model::TEXT, "\x03AB", goose_wire_error::Category.UnexpectedEnd);
    invalid(goose_wire_model::TEXT, "\x03\xC0\x80", goose_wire_error::Category.UnexpectedEnd);
    invalid(goose_wire_model::UNIT, "\x00", goose_wire_error::Category.Syntax);
}
fn compound_graph(graph: goose_wire_descriptor::DescriptorGraph&) {
    primitive(graph, goose_wire_model::U8); primitive(graph, goose_wire_model::UNIT); primitive(graph, goose_wire_model::TEXT);
    graph.edges.append([0 as u32, 0, 2, 0, 2, 0, 0, 1]);
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 3, kind: goose_wire_model::SOME, edge_count: 1 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 4, kind: goose_wire_model::SEQUENCE, edge_count: 1 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 5, kind: goose_wire_model::TUPLE, edge_start: 1, edge_count: 2, arity: 2 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 6, kind: goose_wire_model::MAP, edge_start: 3, edge_count: 2 });
    graph.strings.append("xname");
    graph.fields.push(goose_wire_descriptor::FieldDescriptor { id: 0, declared_type_id: 0, type_id: 0, name_offset: 0, name_length: 1 });
    graph.fields.push(goose_wire_descriptor::FieldDescriptor { id: 1, declared_type_id: 2, type_id: 2, name_offset: 1, name_length: 4 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 7, kind: goose_wire_model::STRUCT, field_count: 2 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 8, kind: goose_wire_model::ENUM, variant_count: 4 });
    graph.variants.push(goose_wire_descriptor::VariantDescriptor { declaration_index: 0, payload_type: 1, kind: goose_wire_model::VARIANT_UNIT });
    graph.variants.push(goose_wire_descriptor::VariantDescriptor { declaration_index: 3, payload_type: 0, kind: goose_wire_model::VARIANT_NEWTYPE });
    graph.variants.push(goose_wire_descriptor::VariantDescriptor { declaration_index: 128, payload_type: 5, kind: goose_wire_model::VARIANT_TUPLE });
    graph.variants.push(goose_wire_descriptor::VariantDescriptor { declaration_index: 255, payload_type: 7, kind: goose_wire_model::VARIANT_STRUCT });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 9, kind: goose_wire_model::NEWTYPE, edge_count: 1 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 10, kind: goose_wire_model::UNIT_STRUCT });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 11, kind: goose_wire_model::TUPLE_STRUCT, edge_start: 1, edge_count: 2, arity: 2 });
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 12, kind: goose_wire_model::SEQUENCE, edge_start: 7, edge_count: 1 });
    graph.edges.append([3 as u32, 4, 5, 6, 7, 8, 9, 10, 11, 12]);
    graph.types.push(goose_wire_descriptor::TypeDescriptor { id: 13, kind: goose_wire_model::TUPLE, edge_start: 8, edge_count: 10, arity: 10 });
}
fn compounds() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    compound_graph(graph);
    let ids: u32[14] = [3, 3, 4, 5, 6, 7, 8, 8, 8, 8, 9, 10, 11, 12];
    let wires: const u8[:][14] = ["\x00", "\x01\x07", "\x03\x01\x02\x03", "\x07\x01A", "\x01\x07\x01A", "\x07\x01A", "\x00", "\x03\x07", "\x80\x01\x07\x01A", "\xFF\x01\x07\x01A", "\x07", "", "\x07\x01A", "\x03"];
    for i in ids.len { valid(graph, ids[i], wires[i]); }
    valid(graph, 4, "\x00"); valid(graph, 6, "\x00");
    valid(graph, 13, "\x01\x07\x03\x01\x02\x03\x07\x01A\x01\x07\x01A\x07\x01A\xFF\x01\x07\x01A\x07\x07\x01A\x03");
    // Nonminimal lengths and declaration indices retain bounded varint state.
    valid(graph, 4, "\x83\x00\x01\x02\x03"); valid(graph, 8, "\x83\x00\x07");
    invalid_graph(graph, 8, "\x01", goose_wire_error::Category.UnknownVariant, 0);
    invalid_graph(graph, 8, "\x80", goose_wire_error::Category.UnexpectedEnd);
    invalid_graph(graph, 8, "\xFF\xFF\xFF\xFF\x10", goose_wire_error::Category.Range);
    invalid_graph(graph, 3, "\x02", goose_wire_error::Category.Syntax, 0);
    invalid_graph(graph, 3, "\x01", goose_wire_error::Category.UnexpectedEnd);
    invalid_graph(graph, 4, "\x80", goose_wire_error::Category.UnexpectedEnd);
    invalid_graph(graph, 4, "\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\xFF\x02", goose_wire_error::Category.Range);
    invalid_graph(graph, 5, "\x07", goose_wire_error::Category.UnexpectedEnd);
    invalid_graph(graph, 6, "\x01\x07", goose_wire_error::Category.UnexpectedEnd);
    invalid_graph(graph, 7, "\x07\x03AB", goose_wire_error::Category.UnexpectedEnd);
    invalid_graph(graph, 7, "\x07\x02A\x80", goose_wire_error::Category.InvalidText, 3);
    graph.types[4].min_length = 2; graph.types[4].max_length = 2;
    invalid_graph(graph, 4, "\x01\x07", goose_wire_error::Category.InvalidLength, 0);
    invalid_graph(graph, 4, "\x03\x07\x08\x09", goose_wire_error::Category.InvalidLength, 0);
    valid(graph, 4, "\x02\x07\x08");
}
fn boundaries_and_reuse() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    compound_graph(graph);
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var p = goose_wire_postcard_stream::Parser {};
    assert(goose_wire_postcard_stream::begin(p, graph, 1, doc, ws, false));
    let unit = goose_wire_postcard_stream::feed(p, "\x07", false, graph, doc, ws);
    assert(unit.status == goose_wire_postcard_stream::Status.ValueComplete && unit.consumed == 0 && ws.accounting.input_bytes == 0);
    assert(doc.published && p.root_end == 0 && doc.tokens[0].kind == goose_wire_model::UNIT);
    assert(goose_wire_postcard_stream::reset(p, ws) && goose_wire_workspace::reset(ws));
    assert(goose_wire_postcard_stream::begin(p, graph, 0, doc, ws, false));
    let next = goose_wire_postcard_stream::feed(p, "\x07\x08", false, graph, doc, ws);
    assert(next.status == goose_wire_postcard_stream::Status.ValueComplete && next.consumed == 1 && doc.tokens[0].a == 7);
    assert(goose_wire_postcard_stream::reset(p, ws) && goose_wire_workspace::reset(ws));
    assert(goose_wire_postcard_stream::begin(p, graph, 0, doc, ws));
    assert(goose_wire_postcard_stream::feed(p, "\x07", false, graph, doc, ws).status == goose_wire_postcard_stream::Status.NeedInput);
    assert(p.root_complete && !doc.published);
    let trailing = goose_wire_postcard_stream::feed(p, "\x08", true, graph, doc, ws);
    assert(trailing.status == goose_wire_postcard_stream::Status.Error && trailing.consumed == 0 && !doc.published);
    assert(ws.error.category == goose_wire_error::Category.Syntax && ws.error.offset == 1);
    assert(goose_wire_postcard_stream::reset(p, ws) && goose_wire_workspace::reset(ws));
    assert(goose_wire_postcard_stream::begin(p, graph, 7, doc, ws));
    assert(goose_wire_postcard_stream::feed(p, "\x07\x04\xF0\x9F", false, graph, doc, ws).status == goose_wire_postcard_stream::Status.NeedInput);
    assert(!goose_wire_postcard_stream::cancel(p, graph, doc, ws));
    assert(p.state == goose_wire_model::State.Cancelled && ws.error.category == goose_wire_error::Category.Cancelled && !doc.published);
    assert(ws.frames.len == 0 && ws.accounting.scratch_bytes == 0);
    assert(goose_wire_postcard_stream::reset(p, ws) && goose_wire_workspace::reset(ws));
    assert(goose_wire_postcard_stream::begin(p, graph, 7, doc, ws));
    assert(goose_wire_postcard_stream::feed(p, "\x07\x01A", true, graph, doc, ws).status == goose_wire_postcard_stream::Status.ValueComplete);
    assert(doc.published && doc.tokens[0].kind == goose_wire_model::STRUCT && doc.tokens[0].c == 2);
}
fn limits_and_continuations() {
    var graph = goose_wire_descriptor::DescriptorGraph {};
    compound_graph(graph);
    for case_id in 0..6 {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var doc = goose_wire_tape::DocumentOwner {};
        var p = goose_wire_postcard_stream::Parser {};
        if case_id == 0 { ws.limits.elements = 2; }
        if case_id == 1 { ws.limits.depth = 0; }
        if case_id == 2 { ws.limits.members = 0; }
        if case_id == 3 { ws.limits.string_bytes = 0; }
        if case_id == 4 { ws.limits.input_bytes = 1; }
        if case_id == 5 { ws.limits.result_bytes = 48; }
        let type_id: u32 = if case_id == 2 { 6 } else if case_id == 3 || case_id == 4 { 2 } else { 12 };
        assert(goose_wire_postcard_stream::begin(p, graph, type_id, doc, ws));
        let wire: const u8[:] = if case_id == 2 { "\x01\x07\x01A" } else if case_id == 3 || case_id == 4 { "\x01A" } else { "\x03" };
        assert(goose_wire_postcard_stream::feed(p, wire, true, graph, doc, ws).status == goose_wire_postcard_stream::Status.Error);
        assert(ws.error.category == goose_wire_error::Category.LimitExceeded && !doc.published && ws.accounting.scratch_bytes == 0);
    }
    // Descriptor length constraints apply before materializing children.
    graph.types[4].min_length = 2; graph.types[4].max_length = 3;
    graph.types[2].min_length = 2; graph.types[2].max_length = 3;
    for type_id in [4 as u32, 2] {
        for wire in ["\x01", "\x04"] {
            var ws = goose_wire_workspace::DecodeWorkspace {};
            var doc = goose_wire_tape::DocumentOwner {};
            var p = goose_wire_postcard_stream::Parser {};
            assert(goose_wire_postcard_stream::begin(p, graph, type_id, doc, ws));
            assert(goose_wire_postcard_stream::feed(p, wire, true, graph, doc, ws).status == goose_wire_postcard_stream::Status.Error);
            assert(ws.error.category == goose_wire_error::Category.InvalidLength && !doc.published);
        }
    }
    // The graph is leased immutably for each operation; mutations here happen
    // only after the preceding operation has terminated.
    graph.types[2].min_length = 0;
    for case_id in 0..6 {
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var doc = goose_wire_tape::DocumentOwner {};
        var p = goose_wire_postcard_stream::Parser {};
        assert(goose_wire_postcard_stream::begin(p, graph, 2, doc, ws));
        assert(goose_wire_postcard_stream::feed(p, "\x03A", false, graph, doc, ws).status == goose_wire_postcard_stream::Status.NeedInput);
        if case_id == 0 { ws.options_id++; }
        if case_id == 1 { ws.limits.string_bytes--; }
        if case_id == 2 { p.exact = false; }
        if case_id == 3 { assert(goose_wire_workspace::reset(ws)); }
        if case_id == 4 { assert(goose_wire_tape::reset(doc, ws)); }
        if case_id == 5 { p.generation++; }
        let result = goose_wire_postcard_stream::feed(p, "BC", true, graph, doc, ws);
        assert(result.status == goose_wire_postcard_stream::Status.Error && result.consumed == 0 && ws.error.category == goose_wire_error::Category.APIState);
        assert(!doc.published);
    }
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var foreign_ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var foreign_doc = goose_wire_tape::DocumentOwner {};
    var p = goose_wire_postcard_stream::Parser {};
    assert(goose_wire_postcard_stream::begin(p, graph, 2, doc, ws));
    assert(goose_wire_postcard_stream::feed(p, "\x03A", false, graph, doc, ws).status == goose_wire_postcard_stream::Status.NeedInput);
    assert(goose_wire_postcard_stream::feed(p, "BC", true, graph, foreign_doc, foreign_ws).status == goose_wire_postcard_stream::Status.Error);
    assert(foreign_ws.error.category == goose_wire_error::Category.APIState && foreign_doc.tokens.len == 0 && doc.bytes == "A");
}
fn main() {
    appendix_c_scalars();
    compounds();
    boundaries_and_reuse();
    limits_and_continuations();
    print("Postcard resumable schema-directed split, scalar, compound, boundary and continuation fixtures passed");
}
