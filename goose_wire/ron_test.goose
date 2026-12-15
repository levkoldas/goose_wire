import std;
import ron;
import model;
import error;
import workspace;
import tape;
import descriptor;
import encode;
import stream;
namespace r = goose_wire_ron;
namespace m = goose_wire_model;
namespace e = goose_wire_error;
namespace w = goose_wire_workspace;
namespace t = goose_wire_tape;
namespace d = goose_wire_descriptor;
namespace s = goose_wire_stream;

fn render(input: const u8[:], expected: const u8[:], options: r::Options = r::Options {}) {
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    assert(r::parse_document(input, doc, ws));
    assert(doc.published && doc.format == m::Format.RON && ws.state == m::State.Complete);
    assert(ws.accounting.input_bytes == input.len as u64 && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws));
    var out: u8[>..<] = [];
    assert(r::write_value(t::root(doc), out, ws, options));
    assert(out == expected);
    assert(ws.accounting.result_bytes == out.len as u64);
    assert(ws.state == m::State.Complete && ws.accounting.output_bytes == out.len as u64 && ws.accounting.scratch_bytes == 0);
}
fn reject(input: const u8[:], category: e::Category = e::Category.Syntax) {
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    assert(!r::parse_document(input, doc, ws));
    assert(!doc.published && ws.error.category == category);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
}
fn directed() {
    var graph = d::DescriptorGraph {};
    graph.strings.append("ChoiceGoWrapPointxyIdPairFields");
    graph.types.push(d::TypeDescriptor { id: 0, kind: m::ENUM, name_length: 6, variant_count: 4 });
    graph.types.push(d::TypeDescriptor { id: 1, kind: m::STRUCT, name_offset: 12, name_length: 5, field_count: 2 });
    graph.types.push(d::TypeDescriptor { id: 2, kind: m::I32 });
    graph.types.push(d::TypeDescriptor { id: 3, kind: m::SOME, edge_count: 1 });
    graph.types.push(d::TypeDescriptor { id: 4, kind: m::NEWTYPE, name_offset: 19, name_length: 2, edge_start: 1, edge_count: 1 });
    graph.types.push(d::TypeDescriptor { id: 5, kind: m::BYTES, max_length: 3 });
    graph.types.push(d::TypeDescriptor { id: 6, kind: m::TUPLE, edge_start: 2, edge_count: 2, arity: 2 });
    graph.fields.push(d::FieldDescriptor { id: 0, declared_type_id: 2, type_id: 2, name_offset: 17, name_length: 1, policies: 7 });
    graph.fields.push(d::FieldDescriptor { 1, 3, 3, 18, 1 });
    graph.edges.push(4); graph.edges.push(2);
    graph.edges.push(2); graph.edges.push(3);
    graph.variants.push(d::VariantDescriptor { 7, 2, m::VARIANT_UNIT, 6, 2 });
    graph.variants.push(d::VariantDescriptor { 9, 1, m::VARIANT_NEWTYPE, 8, 4 });
    graph.variants.push(d::VariantDescriptor { 11, 6, m::VARIANT_TUPLE, 21, 4 });
    graph.variants.push(d::VariantDescriptor { 15, 1, m::VARIANT_STRUCT, 25, 6 });
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    assert(r::parse_typed("Go", graph, 0, doc, ws));
    assert(doc.tokens[0].kind == m::VARIANT_UNIT && doc.tokens[0].a == 7);
    assert(w::reset(ws));
    assert(r::parse_typed("Wrap(Point(x:1,y:Some(Id(2))))", graph, 0, doc, ws));
    assert(doc.tokens[0].kind == m::VARIANT_NEWTYPE && doc.tokens[0].a == 9);
    assert(doc.tokens[1].kind == m::STRUCT && doc.tokens[3].kind == m::I32);
    assert(doc.tokens[5].kind == m::SOME && doc.tokens[6].kind == m::NEWTYPE && doc.tokens[7].a == 2);
    var out: u8[>..<] = [];
    assert(w::reset(ws));
    let opts = r::Options { extensions: r::UNWRAP_NEWTYPES | r::IMPLICIT_SOME | r::UNWRAP_VARIANT_NEWTYPES | r::EXPLICIT_STRUCT_NAMES };
    assert(r::write_value(t::root(doc), out, ws, opts));
    assert(w::reset(ws));
    assert(r::parse_typed(out, graph, 0, doc, ws));
    assert(doc.tokens[0].kind == m::VARIANT_NEWTYPE && doc.tokens[1].kind == m::STRUCT);
    assert(doc.tokens[5].kind == m::SOME && doc.tokens[6].kind == m::NEWTYPE && doc.tokens[7].a == 2);
    assert(w::reset(ws));
    assert(r::parse_typed("#![enable(implicit_some,unwrap_newtypes)] (x:1,y:42)", graph, 1, doc, ws));
    assert(doc.tokens[4].kind == m::SOME && doc.tokens[5].kind == m::NEWTYPE && doc.tokens[6].a == 42);
    assert(w::reset(ws));
    assert(!r::parse_typed("#![enable(explicit_struct_names)] (x:2)", graph, 1, doc, ws));
    assert(ws.error.category == e::Category.TypeMismatch);
    assert(w::reset(ws));
    assert(!r::parse_typed("Wrap(Point(y:None))", graph, 0, doc, ws));
    assert(ws.error.category == e::Category.MissingField);
    assert(w::reset(ws));
    var parser = r::Parser {};
    assert(r::begin(parser, graph, 0, doc, ws));
    let first = r::feed(parser, "#![enable(unwrap_variant_newtypes)] Wr", false, graph, doc, ws);
    assert(first.status == r::Status.NeedInput);
    let last = r::feed(parser, "ap(x:7,y:None)", true, graph, doc, ws);
    assert(last.status == r::Status.ValueComplete && doc.tokens[3].kind == m::I32 && doc.tokens[3].a == 7);
    assert(w::reset(ws));
    var stale = r::Parser {};
    var different = d::DescriptorGraph {};
    assert(r::begin(stale, graph, 0, doc, ws));
    let failed = r::feed(stale, "Go", true, different, doc, ws);
    assert(failed.status == r::Status.Error && ws.error.category == e::Category.APIState && !doc.published);
    assert(w::reset(ws));
    assert(r::parse_typed("[0,0xffu8,b'a',]", graph, 5, doc, ws));
    let bytes: u8[3] = [0, 255, 97];
    assert(doc.tokens.len == 1 && doc.tokens[0].kind == m::BYTES && doc.tokens[0].b == 3 && doc.bytes == bytes);
    assert(w::reset(ws));
    assert(!r::parse_typed("[0,256]", graph, 5, doc, ws));
    assert(ws.error.category == e::Category.Range && ws.error.offset == 3 && ws.accounting.result_bytes == 0);
    assert(w::reset(ws));
    assert(!r::parse_typed("b\"four\"", graph, 5, doc, ws));
    assert(ws.error.category == e::Category.InvalidLength);
    assert(w::reset(ws));
    assert(r::parse_typed("Pair(2,None)", graph, 0, doc, ws));
    assert(doc.tokens[0].kind == m::VARIANT_TUPLE && doc.tokens[0].a == 11 && doc.tokens[2].kind == m::NONE);
    assert(w::reset(ws));
    assert(r::parse_typed("Fields(y:None,x:34)", graph, 0, doc, ws));
    assert(doc.tokens[0].kind == m::VARIANT_STRUCT && doc.tokens[0].a == 15 && doc.tokens[4].a == 34);
    assert(w::reset(ws));
    out.resize(0, 0);
    assert(r::write_value(t::root(doc), out, ws, r::Options { number_suffixes: true, struct_names: false }));
    assert(out == "Fields(y:None,x:34i32)");
    assert(w::reset(ws));
    assert(!r::parse_typed("Pair(4)", graph, 0, doc, ws));
    assert(ws.error.category == e::Category.InvalidLength);
    assert(w::reset(ws));
    assert(!r::parse_typed("Other", graph, 0, doc, ws));
    assert(ws.error.category == e::Category.UnknownVariant);
    assert(w::reset(ws));
    graph.types[2].capabilities = d::SERIALIZE;
    assert(!r::parse_typed("Fields(x:3)", graph, 0, doc, ws));
    assert(ws.error.category == e::Category.UnsupportedCapability && !doc.published && ws.accounting.result_bytes == 0);
    assert(w::reset(ws));
    graph.types[2].capabilities = 3;
    graph.variants[1].decode_callable = 1;
    assert(!r::parse_typed("Wrap(Point(x:1))", graph, 0, doc, ws));
    assert(ws.error.category == e::Category.UnsupportedCapability);
    assert(w::reset(ws));
    graph.variants[1].policies |= d::EXPLICIT_WIRE;
    assert(r::parse_typed("Wrap(Point(x:1))", graph, 0, doc, ws));
}
fn implicit_payloads() {
    var graph = d::DescriptorGraph {};
    graph.strings.append("PointPtx");
    graph.types.push(d::TypeDescriptor { id: 0, kind: m::SOME, edge_count: 1 });
    graph.types.push(d::TypeDescriptor { id: 1, kind: m::SOME, edge_start: 1, edge_count: 1 });
    graph.types.push(d::TypeDescriptor { id: 2, kind: m::TUPLE, edge_start: 2, edge_count: 2, arity: 2 });
    graph.types.push(d::TypeDescriptor { 3, m::U8 });
    graph.types.push(d::TypeDescriptor { id: 4, kind: m::ENUM, variant_count: 1 });
    graph.types.push(d::TypeDescriptor { id: 5, kind: m::STRUCT, field_count: 1, name_offset: 5, name_length: 2 });
    graph.types.push(d::TypeDescriptor { 6, m::UNIT });
    graph.types.push(d::TypeDescriptor { id: 7, kind: m::SEQUENCE, edge_start: 2, edge_count: 1 });
    graph.edges.append([1,2,3,3]);
    graph.variants.push(d::VariantDescriptor { 0, 1, m::VARIANT_NEWTYPE, 0, 5 });
    graph.fields.push(d::FieldDescriptor { 0, 3, 3, 7, 1 });
    let opts = r::Options { extensions: r::UNWRAP_VARIANT_NEWTYPES | r::IMPLICIT_SOME };
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    var out: u8[>..<] = [];
    assert(r::parse_typed("Some(Some((1,2)))", graph, 0, doc, ws));
    assert(w::reset(ws) && r::write_value(t::root(doc), out, ws, opts));
    assert(out == "#![enable(implicit_some,unwrap_variant_newtypes)]\nSome(1,2)");
    assert(w::reset(ws) && r::parse_typed(out, graph, 0, doc, ws));
    assert(doc.tokens[0].kind == m::SOME && doc.tokens[1].kind == m::SOME && doc.tokens[2].kind == m::TUPLE);
    assert(doc.tokens[3].a == 1 && doc.tokens[4].a == 2);
    assert(w::reset(ws) && !r::parse_typed("Some((1,2))", graph, 0, doc, ws, opts));
    assert(!doc.published && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws) && r::parse_typed("Some(None)", graph, 0, doc, ws, opts));
    assert(doc.tokens[1].kind == m::NONE);
    assert(w::reset(ws) && r::parse_typed("(1,2)", graph, 0, doc, ws, opts));
    out.resize(0, 0);
    assert(w::reset(ws) && r::write_value(t::root(doc), out, ws));
    assert(out == "#![enable(implicit_some,unwrap_variant_newtypes)]\n(1,2)");
    graph.edges[1] = 5;
    var parser = r::Parser {};
    assert(w::reset(ws) && r::begin(parser, graph, 4, doc, ws, opts));
    assert(r::feed(parser, "Point(x", false, graph, doc, ws).status == r::Status.NeedInput);
    assert(r::feed(parser, ":3)", true, graph, doc, ws).status == r::Status.ValueComplete);
    assert(doc.tokens[1].kind == m::SOME && doc.tokens[2].kind == m::STRUCT && doc.tokens[4].a == 3);
    out.resize(0, 0);
    assert(w::reset(ws) && r::write_value(t::root(doc), out, ws));
    assert(out == "#![enable(implicit_some,unwrap_variant_newtypes)]\nPoint(x:3)");
    graph.edges[1] = 6;
    assert(w::reset(ws) && r::parse_typed("Some()", graph, 0, doc, ws, opts));
    assert(doc.tokens[1].kind == m::SOME && doc.tokens[2].kind == m::UNIT);
    graph.edges[1] = 7;
    assert(w::reset(ws) && r::parse_typed("Some([1,2])", graph, 0, doc, ws, opts));
    assert(doc.tokens[1].kind == m::SOME && doc.tokens[2].kind == m::SEQUENCE && doc.tokens[2].c == 2);
}
fn reordered_fields() {
    var graph = d::DescriptorGraph {};
    graph.types.push(d::TypeDescriptor { id: 0, kind: m::STRUCT, field_count: 512, capabilities: 3 | d::DENY_UNKNOWN });
    graph.types.push(d::TypeDescriptor { 1, m::I16 });
    graph.strings.append("alternate");
    graph.aliases.push(d::Name { 0, 9 });
    var input: u8[>..<] = [];
    input.push('(');
    for i in 512 {
        let offset = graph.strings.len as u64;
        graph.strings.push('f');
        graph.strings.push(('a' + i / 26) as u8);
        graph.strings.push(('a' + i % 26) as u8);
        graph.fields.push(d::FieldDescriptor { id: i as u32, type_id: 1, declared_type_id: 1,
            name_offset: offset, name_length: 3, policies: 3 | d::REQUIRED });
    }
    graph.fields[511].alias_count = 1;
    input.append("alternate:1,");
    for i in 511 {
        let start = graph.fields[510 - i].name_offset as i64;
        input.append(graph.strings[start..start + 3]); input.append(":2,");
    }
    input.push(')');
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    ws.limits.work = 120000;
    assert(r::parse_typed(input, graph, 0, doc, ws));
    assert(doc.tokens[2].kind == m::I16 && doc.tokens[2].a == 1 && doc.tokens[1024].a == 2);
    assert(ws.accounting.scratch_bytes == 0 && w::reset(ws));
    input.pop(); input.append(graph.strings[(graph.fields[511].name_offset as i64)..]); input.append(":3)");
    assert(!r::parse_typed(input, graph, 0, doc, ws));
    assert(ws.error.category == e::Category.DuplicateField && ws.accounting.scratch_bytes == 0 && !doc.published);
}
fn number_boundaries() {
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    assert(r::parse_document("[+128,-0,-0u8,+340282366920938463463374607431768211455,340282366920938463463374607431768211456]", doc, ws));
    assert(doc.tokens[1].kind == m::U8 && doc.tokens[1].a == 128);
    assert(doc.tokens[2].kind == m::I8 && doc.tokens[2].a == 0);
    assert(doc.tokens[3].kind == m::U8 && doc.tokens[3].a == 0);
    assert(doc.tokens[4].kind == m::U128 && doc.tokens[4].b == 0xFFFFFFFFFFFFFFFF);
    assert(doc.tokens[5].kind == m::F64 && doc.tokens[5].a == 0x47F0000000000000);
    render("[1e_-2,1e__+2]", "[0.01,100.0]");
    reject("1e-_-2");
    assert(w::reset(ws));
    assert(r::parse_document("[1.0000001192092896,1.2,-0.0,1e999,-1e-999,1.0f64,-NaN]", doc, ws));
    assert(doc.tokens[1].kind == m::F32 && doc.tokens[1].a == 0x3F800001 && doc.tokens[2].kind == m::F64);
    assert(doc.tokens[3].kind == m::F32 && doc.tokens[3].a == 0x80000000);
    assert(doc.tokens[4].kind == m::F32 && doc.tokens[4].a == 0x7F800000);
    assert(doc.tokens[5].kind == m::F32 && doc.tokens[5].a == 0x80000000 && doc.tokens[6].kind == m::F64);
    assert(doc.tokens[7].kind == m::F32 && doc.tokens[7].a == 0xFFC00000);
    render("1.0000001192092896", "1.0000001192092896");
}
fn ranges() {
    var graph = d::DescriptorGraph {};
    graph.strings.append("RangeInclusivestartlast");
    graph.types.push(d::TypeDescriptor { id: 0, kind: m::STRUCT, name_length: 14, field_count: 2, capabilities: 3 | d::DENY_UNKNOWN });
    graph.types.push(d::TypeDescriptor { 1, m::I16 });
    graph.fields.push(d::FieldDescriptor { 0, 1, 1, 14, 5 });
    graph.fields.push(d::FieldDescriptor { 1, 1, 1, 19, 4 });
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    assert(r::parse_typed("-1..=7", graph, 0, doc, ws));
    assert(doc.tokens[4].kind == m::I16 && doc.tokens[4].a == 7);
    assert(w::reset(ws));
    var out: u8[>..<] = [];
    assert(r::write_value(t::root(doc), out, ws));
    assert(out == "-1..=7");
    assert(w::reset(ws));
    graph.types.push(d::TypeDescriptor { id: 2, kind: m::SOME, edge_count: 1 });
    graph.edges.push(0);
    let wrapped = "#![enable(unwrap_variant_newtypes)]\nSome(-1..=7)";
    assert(r::parse_typed(wrapped, graph, 2, doc, ws));
    assert(doc.tokens[0].kind == m::SOME && doc.tokens[1].kind == m::STRUCT && doc.tokens[5].a == 7);
    assert(w::reset(ws));
    out.resize(0, 0);
    assert(r::write_value(t::root(doc), out, ws));
    assert(out == wrapped);
    assert(w::reset(ws));
    graph.strings.append("RangeFullAll");
    graph.types.push(d::TypeDescriptor { id: 3, kind: m::UNIT_STRUCT, name_offset: 23, name_length: 9 });
    graph.types.push(d::TypeDescriptor { id: 4, kind: m::ENUM, variant_count: 1 });
    graph.variants.push(d::VariantDescriptor { 0, 3, m::VARIANT_NEWTYPE, 32, 3 });
    assert(r::parse_typed("All(RangeFull)", graph, 4, doc, ws));
    assert(w::reset(ws));
    out.resize(0, 0);
    assert(r::write_value(t::root(doc), out, ws, r::Options { compact_ranges: true, extensions: r::UNWRAP_VARIANT_NEWTYPES }));
    assert(out == "#![enable(unwrap_variant_newtypes)]\nAll(..)");
    assert(w::reset(ws));
    assert(r::parse_typed(out, graph, 4, doc, ws));
    assert(doc.tokens[0].kind == m::VARIANT_NEWTYPE && doc.tokens[1].kind == m::UNIT_STRUCT && doc.tokens[1].a == 3);
    assert(w::reset(ws));
    graph.types[0].name_length = 5;
    graph.types[0].capabilities = 3;
    assert(!r::parse_typed("-1..7", graph, 0, doc, ws));
    assert(ws.error.category == e::Category.TypeMismatch && ws.accounting.result_bytes == 0);
    graph.fields[1].name_offset = graph.strings.len as u64;
    graph.fields[1].name_length = 3;
    graph.strings.append("end");
    assert(w::reset(ws) && r::parse_typed("b'a'..32767u64", graph, 0, doc, ws));
    assert(doc.tokens[2].kind == m::I16 && doc.tokens[2].a == 97 && doc.tokens[4].a == 32767);
    assert(w::reset(ws) && !r::parse_typed("0..32768u16", graph, 0, doc, ws));
    assert(ws.error.category == e::Category.Range && ws.error.offset == 3);
    assert(w::reset(ws) && !r::parse_typed("0u128..2", graph, 0, doc, ws));
    assert(ws.error.category == e::Category.TypeMismatch);
    assert(w::reset(ws) && !r::parse_typed("1u8", graph, 1, doc, ws));
    assert(ws.error.category == e::Category.TypeMismatch);
    graph.types[1].kind = m::F32;
    assert(w::reset(ws) && r::parse_typed("1.0000000596046448..1.0000000596046448f32", graph, 0, doc, ws));
    assert(doc.tokens[2].a == 0x3F800000 && doc.tokens[4].a == 0x3F800001);
    graph.types[1].kind = m::F64;
    assert(w::reset(ws) && r::parse_typed("-1i8..1.0000000596046448f32", graph, 0, doc, ws));
    assert(doc.tokens[2].a == 0xBFF0000000000000 && doc.tokens[2].b == 0 && doc.tokens[4].a == 0x3FF0000020000000);
    let opts = r::Options { compact_ranges: true };
    render("Range(start:5u16,end:7u16)", "5u16..7u16", opts);
    render("Range(start:1,last:2)", "Range(start:1,last:2)", opts);
}
fn chunk_sizes(input: const u8[:], expected: const u8[:]) {
    for chunk in 1..input.len + 1 {
        var p = r::Parser {};
        var doc = t::DocumentOwner {};
        var ws = w::DecodeWorkspace {};
        assert(r::begin(p, doc, ws));
        var offset = 0;
        while offset < input.len {
            let end = min(input.len, offset + chunk);
            let part = r::feed(p, input[offset..end], false, doc, ws);
            assert(part.status == r::Status.NeedInput && part.consumed == (end - offset) as u64);
            assert(!doc.published);
            offset = end;
        }
        let result = r::feed(p, "", true, doc, ws);
        assert(result.status == r::Status.ValueComplete && ws.accounting.scratch_bytes == 0);
        assert(ws.accounting.input_bytes == input.len as u64 && doc.source_length == input.len as u64);
        assert(w::reset(ws));
        var out: u8[>..<] = [];
        assert(r::write_value(t::root(doc), out, ws));
        assert(out == expected);
    }
}
struct Sink { bytes: u8[..64] = [] }
fn poll(sink: Sink&, bytes: const u8[:]) -> s::SinkPoll {
    let n = min(2, bytes.len);
    sink.bytes.append(bytes[..n]);
    return s::SinkPoll { n as u64, s::PollStatus.WouldBlock };
}
fn streaming() {
    chunk_sizes("/* outer /* inner */ end */[Δ(名:'λ'),\"\\xC3\\xA9\",br##\"a\"#b\"##,//line\ntrue,]",
          "[Δ(名:'λ'),\"é\",br##\"a\"#b\"##,true]");
    chunk_sizes("# ! [enable(implicit_some,)] /* skip */Some (0xFF_u16,)", "#![enable(implicit_some)]\nSome(255u16)");
    var parser = r::Parser {};
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    assert(r::begin(parser, doc, ws));
    let first = r::feed(parser, "[1,2,\"xyz", false, doc, ws);
    assert(first.status == r::Status.NeedInput && doc.tokens.len == 3 && parser.pending.len == 4);
    assert(!r::cancel(parser, doc, ws));
    assert(ws.state == m::State.Cancelled && !doc.published && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws));
    var changed = r::Parser {};
    assert(r::begin(changed, doc, ws));
    let pending = r::feed(changed, "[42,\"unfinished", false, doc, ws);
    assert(pending.status == r::Status.NeedInput);
    ws.limits.depth = 10;
    let invalid = r::feed(changed, "\"]", true, doc, ws);
    assert(invalid.status == r::Status.Error && ws.error.category == e::Category.APIState);
    assert(!doc.published && changed.pending.len == 0 && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws));
    assert(r::parse_document("Point(x:1,y:2)", doc, ws));
    assert(w::reset(ws));
    var writer = s::CapturedWriter {};
    var sink = Sink {};
    var lease = s::SinkLease<Sink> { state: sink };
    assert(r::prepare_output(t::root(doc), writer, ws));
    assert(ws.accounting.scratch_components.byte_spool == 14 && ws.accounting.result_bytes == 0);
    var status = s::DrainStatus.NeedOutput;
    while status == s::DrainStatus.NeedOutput { status = s::drain(writer, ws, 0, 0, lease, poll); }
    assert(status == s::DrainStatus.Complete && sink.bytes == "Point(x:1,y:2)");
    assert(s::reset(writer, ws) && ws.accounting.scratch_bytes == 0);
}
fn limits() {
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    ws.limits.depth = 2;
    assert(!r::parse_document("[[[]]]", doc, ws));
    assert(ws.error.offset == 2 && ws.error.category == e::Category.LimitExceeded && ws.accounting.result_bytes == 0);
    assert(w::reset(ws));
    ws.limits.numeric_bytes = 3;
    assert(!r::parse_document("[1234]", doc, ws));
    assert(ws.error.offset == 1 && ws.error.category == e::Category.LimitExceeded);
    assert(w::reset(ws));
    var range = r::Parser {};
    assert(r::begin(range, doc, ws));
    assert(r::feed(range, "123..=456", false, doc, ws).status == r::Status.NeedInput);
    assert(r::feed(range, "", true, doc, ws).status == r::Status.ValueComplete);
    assert(w::reset(ws));
    var digits = r::Parser {};
    assert(r::begin(digits, doc, ws));
    assert(r::feed(digits, "[12", false, doc, ws).status == r::Status.NeedInput);
    assert(r::feed(digits, "34567890", false, doc, ws).status == r::Status.Error);
    assert(ws.error.offset == 1 && ws.error.category == e::Category.LimitExceeded);
    assert(digits.pending.len == 0 && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    assert(w::reset(ws));
    ws.limits.string_bytes = 1;
    assert(!r::parse_document("\"\\u{e9}\"", doc, ws));
    assert(ws.error.category == e::Category.LimitExceeded && ws.accounting.result_bytes == 0);
    assert(w::reset(ws));
    ws.limits = m::Limits {};
    assert(w::configure_test_cancellation(ws, 3));
    assert(!r::parse_document("[1,2,3,4,5]", doc, ws));
    assert(ws.error.category == e::Category.Cancelled && !doc.published && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws));
    assert(r::parse_document("[\"hello\",42]", doc, ws));
    for i in 3 {
        assert(w::reset(ws)); ws.limits = m::Limits {};
        if i == 0 { ws.limits.result_bytes = 5; }
        if i == 1 { ws.limits.output_bytes = 5; }
        if i == 2 { assert(w::configure_test_cancellation(ws, 5)); }
        var out: u8[>..<] = []; out.append("prefix");
        assert(!r::write_value(t::root(doc), out, ws));
        assert(out == "prefix" && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    }
}
fn model_output() {
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    assert(goose_wire_encode::begin(doc, ws, ws.limits));
    assert(goose_wire_encode::begin_compound(doc, ws, m::VARIANT_STRUCT, true, 2, 3));
    assert(goose_wire_encode::identity(doc, ws, 0, "Event", "Message"));
    assert(goose_wire_encode::text(doc, ws, "text-value"));
    assert(goose_wire_encode::text(doc, ws, "a\"##b"));
    assert(goose_wire_encode::text(doc, ws, "data"));
    let bytes: u8[3] = [255, 0, 88];
    assert(goose_wire_encode::bytes(doc, ws, bytes));
    assert(goose_wire_encode::end_compound(doc, ws) && goose_wire_encode::finish(doc, ws));
    assert(w::reset(ws));
    var out: u8[>..<] = []; out.append("prefix");
    assert(r::write_value(t::root(doc), out, ws, r::Options { raw_strings: true, style: r::Style.Pretty, indent: 2 }));
    assert(out == "prefixMessage(\n  r#text-value: r###\"a\"##b\"###,\n  data: b\"\\xff\\0X\",\n)");
    assert(ws.accounting.result_bytes == (out.len - 6) as u64 && ws.accounting.output_bytes == ws.accounting.result_bytes);
}
fn main() {
    directed();
    implicit_payloads();
    reordered_fields();
    number_boundaries();
    ranges();
    streaming();
    model_output();
    limits();
    render("Point(x:1,y:2)", "Point(x:1,y:2)");
    render("[None,Some((1,2)),{(1,2):'a'},Unit,()]", "[None,Some((1,2)),{(1,2):'a'},Unit,()]");
    render("[1_2i16,0xffu8,0b101,0o77,-3.5f32,inf,NaN]", "[12i16,255u8,5,63,-3.5f32,inf,NaN]");
    render("[1..5,2..=3,..,4..,..7,..=8]", "[1..5,2..=3,..,4..,..7,..=8]");
    render("#![type=\"pkg::A\"]#![schema=r\"a.ron\"] (name:\"a\\\r\n \\t\\u{3bb}\")", "(name:\"a\\tλ\")");
    render("[b'\\xff','\\x7f',b\"\\u{e9}\",r#\"a\\b\"#]", "[b'\\xff','\\x7f',b\"\\xc3\\xa9\",r\"a\\b\"]");
    render("#![enable(unwrap_variant_newtypes)] [Some(x:1),Some(1,2),Some(),Some(None)]",
           "#![enable(unwrap_variant_newtypes)]\n[Some(x:1),Some(1,2),Some(),Some(None)]");
    render("[.5f32,01.0e+_2,-0.0f64,NaNf32,-inf]", "[0.5f32,100.0,-0.0f64,NaNf32,-inf]");
    render("[+128,-0,+0x2a,r#true,r#10-X(r#2.3:1)]", "[+128,-0,+42,r#true,r#10-X(r#2.3:1)]");
    render("[1e999,-3.40282356779733661637539395458142568448e38f32,1.7976931348623159e308f64,0.00e999]",
           "[inf,-inff32,inff64,0.0]");
    render("\"\\xf0\\x9d\\x84\\x9e\"", "\"𝄞\"");
    reject("\"\\xc3\\\n\\xa9\"", e::Category.InvalidText);
    render("[0xffffffffffffffffffffffffffffffffu128,-170141183460469231731687303715884105728i128]",
           "[340282366920938463463374607431768211455u128,-170141183460469231731687303715884105728i128]");
    reject("340282366920938463463374607431768211456u128", e::Category.Range);
    reject("-170141183460469231731687303715884105729i128", e::Category.Range);
    reject("256u8", e::Category.Range);
    reject("-129i8", e::Category.Range);
    reject("-1u32", e::Category.Range);
    reject("0x_0"); reject("0b2"); reject("1e_"); reject("12._0"); reject("1..="); reject("1..2..3");
    reject("Some()"); reject("Some(1,2)"); reject("(x:1,2)"); reject("{1,2}"); reject("[,]"); reject("1 2");
    reject("'ab'"); reject("'\\xff'"); reject("b'λ'"); reject("b'\\u{41}'"); reject("\"\\u{d800}\"");
    reject("\"\\xff\"", e::Category.InvalidText); reject("r##\"incomplete\"#", e::Category.UnexpectedEnd);
    reject("/* /* */", e::Category.UnexpectedEnd); reject("#![enable(unknown)] ()");
    reject("(x:1,x:2)", e::Category.DuplicateField);
}
