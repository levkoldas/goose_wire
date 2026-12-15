import std;
import binary;
import flatbuffers;
import model;
import error;
import workspace;
import tape;
namespace T = goose_wire_tape;
namespace F = goose_wire_flatbuffers;
namespace W = goose_wire_workspace;
namespace M = goose_wire_model;
namespace E = goose_wire_error;

fn low_level() {
    var ws = W::DecodeWorkspace {};
    var out: u8[>..<] = [99];
    var b = F::Builder { out, ws };
    assert(F::begin_build(b));
    defer F::discard(b);
    let text, ok = F::create_string(b, "a\x00\xC3\xA9");
    assert(ok);
    var refs: u32[4] = [0; 4];
    for i in 4 {
        assert(F::start_table(b, 2));
        assert(F::add_scalar(b, 0, 4, i as u64));
        assert(F::add_offset(b, 1, text));
        let child, built = F::end_table(b);
        assert(built);
        refs[i] = child;
    }
    let vector, made = F::create_offsets(b, refs);
    assert(made);
    var pair: u8[>..] = [];
    binary::write_i64le(pair, -7);
    binary::write_u64le(pair, 0xFFFFFFFFFFFFFFFF);
    let structs, packed = F::create_vector(b, pair, 16, 8);
    assert(packed);
    assert(F::start_table(b, 6));
    assert(F::add_struct(b, 0, pair, 8));
    assert(F::add_scalar(b, 1, 1, 42, 42, false));
    assert(F::add_offset(b, 2, vector));
    assert(F::add_offset(b, 3, structs));
    assert(F::add_union(b, 5, 1, refs[3]));
    let root, done = F::end_table(b);
    let options = F::Options { size_prefixed: true, identifier: "TEST" };
    assert(done && F::finish(b, root, options));
    assert(ws.accounting.output_bytes == out.len as u64 - 1 && ws.accounting.scratch_bytes == 0 && out[0] == 99);
    assert(W::reset(ws));
    var input: u8[>..] = [];
    input.append(out[1..]);
    let table, valid = F::open(input, ws, options);
    assert(valid && ws.state == M::State.Complete && ws.format == M::Format.FlatBuffers);
    let start, fits = F::field(table, 0, 16, 8, ws);
    assert(fits && table.data[start..start + 16] == pair);
    let absent, omitted = F::field(table, 1, 1, 1, ws);
    let bits, defaulted = F::scalar(table, 1, 1, 42, ws);
    assert(omitted && absent == 0 && defaulted && bits == 42);
    let children, readable = F::vector(table, 2, 4, 4, ws);
    assert(readable && children.count == 4);
    let first, a = F::element_table(children, 0, ws);
    let second, c = F::element_table(children, 1, ws);
    assert(a && c && first.vtable == second.vtable && second.at < second.vtable);
    let items, valid_items = F::vector(table, 3, 16, 8, ws);
    assert(valid_items && items.count == 1 && items.data[items.start..items.start + 16] == pair);
    let child, child_ok = F::child(table, 5, ws);
    let number, number_ok = F::scalar(child, 0, 4, 0, ws);
    let s, s_ok = F::string_field(child, 1, ws);
    assert(child_ok && number_ok && number == 3 && s_ok && s == "a\x00\xC3\xA9");
    assert(W::reset(ws));
    let bad, accepted = F::open(input[..input.len - 1], ws, options);
    assert(!accepted && ws.error.category == E::Category.InvalidLength);
}
// flatc 26.12.11 -b --size-prefixed. The zero-valued optional scalar is
// present; the signed default is absent. The child table omits five slots.
let sample: u8[100] = [
    96,0,0,0,24,0,0,0,84,73,78,89,16,0,26,0,
    8,0,7,0,0,0,12,0,16,0,20,0,16,0,0,0,
    0,0,0,1,52,0,0,0,0,0,0,0,32,0,0,0,
    12,0,0,0,0,0,6,0,8,0,4,0,6,0,0,0,
    4,0,0,0,3,0,0,0,107,105,100,0,2,0,0,0,
    1,0,0,0,255,255,255,255,5,0,0,0,71,111,111,115,
    101,0,0,0
];
fn tiny(s: F::Schema&) {
    s.identifier.append("TINY");
    s.objects.push(F::Object { 0, 6 });
    s.fields.push(F::Field { name: "name", ty: F::Type { F::STRING }, required: true });
    s.fields.push(F::Field { "active", F::Type { F::BOOL } });
    s.fields.push(F::Field { name: "counter", ty: F::Type { F::I16 }, default_bits: 65514 });
    s.fields.push(F::Field { name: "option", ty: F::Type { F::I32 }, optional: true });
    s.fields.push(F::Field { "items", F::Type { kind: F::U32, vector: true } });
    s.fields.push(F::Field { "next", F::Type { F::OBJECT, 0 } });
}
fn schema_roundtrip() {
    var s = F::Schema {};
    tiny(s);
    let options = F::Options { size_prefixed: true, emit_defaults: true };
    var ws = W::DecodeWorkspace {};
    var doc = T::DocumentOwner {};
    assert(F::parse_document(sample, s, doc, ws, options));
    assert(doc.tokens[0].c == 6 && doc.tokens[6].kind == M::I16 && (doc.tokens[6].a as! i64) == -22);
    assert(doc.tokens[8].kind == M::I32 && doc.tokens[8].a == 0 && doc.tokens[12].a == 4294967295);
    var out: u8[>..<] = [77];
    assert(W::reset(ws));
    assert(F::write_value(T::root(doc), s, out, ws, options));
    assert(ws.accounting.scratch_bytes == 0 && ws.state == M::State.Complete);
    assert(ws.accounting.output_bytes == out.len as u64 - 1 && ws.accounting.result_bytes == ws.accounting.output_bytes);
    var frame: u8[>..] = []; frame.append(out[1..]);
    assert(W::reset(ws));
    assert(F::verify(frame, s, ws, options));
    let table, opened = F::root_table(frame, ws, options);
    let pos, valid = F::field(table, 2, 2, 2, ws);
    let zero, present = F::field(table, 3, 4, 4, ws);
    assert(opened && valid && pos == 0 && present && zero != 0);
    assert(W::reset(ws));
    assert(W::configure_test_failure(ws, M::TestFailureMode.Observe));
    out.resize(1, 0);
    assert(F::write_value(T::root(doc), s, out, ws, options));
    let admissions = ws.test_failure_plan.admissions;
    for ordinal in 1..admissions + 1 {
        out.resize(1, 0);
        assert(W::reset(ws));
        assert(W::configure_test_failure(ws, M::TestFailureMode.FailAt, ordinal));
        assert(!F::write_value(T::root(doc), s, out, ws, options));
        assert(ws.test_failure_plan.fired && ws.accounting.scratch_bytes == 0 && out.len == 1 && out[0] == 77);
        assert(ws.accounting.result_bytes == 0);
    }
    assert(W::reset(ws));
    ws.limits.result_bytes = frame.len as u64 - 1;
    assert(!F::write_value(T::root(doc), s, out, ws, options));
    assert(ws.error.category == E::Category.LimitExceeded && ws.accounting.result_bytes == 0 && out.len == 1 && out[0] == 77);
    assert(W::reset(ws));
    ws.limits = M::Limits {};
    ws.limits.depth = 1;
    assert(!F::verify(sample, s, ws, options) && ws.error.category == E::Category.LimitExceeded);
    assert(W::reset(ws));
    ws.limits.depth = 128;
    assert(W::configure_test_cancellation(ws, 40));
    assert(!F::parse_document(sample, s, doc, ws, options) && ws.state == M::State.Cancelled);
    assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
}
fn hostile() {
    var s = F::Schema {};
    tiny(s);
    var ws = W::DecodeWorkspace {};
    var doc = T::DocumentOwner {};
    let options = F::Options { size_prefixed: true };
    let positions: u32[14] = [0,4,8,12,14,16,18,28,35,36,58,76,92,97];
    let replacements: u8[14] = [95,248,0,15,2,0,1,255,2,0,0,250,255,1];
    for pos, i in positions {
        var bytes = sample;
        bytes[pos] = replacements[i];
        assert(W::reset(ws));
        assert(!F::parse_document(bytes, s, doc, ws, options));
        assert(ws.state == M::State.Failed && !doc.published && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    }
    assert(W::reset(ws) && F::parse_document(sample, s, doc, ws, options));
    let old = T::root(doc);
    assert(W::reset(ws) && !F::parse_document(sample[..99], s, doc, ws, options));
    assert(!doc.published && !T::valid(old) && ws.error.category == E::Category.InvalidLength);
    for split in sample.len {
        assert(W::reset(ws));
        var reader = F::Reader { s, doc, ws };
        let a = F::feed(reader, sample[..split], false);
        assert(a.status == F::Status.NeedInput && a.consumed == split as u64);
        let b = F::feed(reader, sample[split..], true);
        assert(b.status == F::Status.ValueComplete && a.consumed + b.consumed == 100);
        assert(ws.state == M::State.Complete && ws.accounting.scratch_bytes == 0 && ws.accounting.input_bytes == 100);
        assert(doc.published && doc.tokens[0].c == 5);
    }
    assert(W::reset(ws));
    var reader = F::Reader { s, doc, ws };
    let last = T::root(doc);
    let truncated = F::feed(reader, sample[..99], true);
    assert(truncated.status == F::Status.Error && ws.error.category == E::Category.UnexpectedEnd && ws.accounting.scratch_bytes == 0);
    assert(!doc.published && !T::valid(last));
    assert(W::reset(ws));
    var cancelled = F::Reader { s, doc, ws };
    let partial = F::feed(cancelled, sample[..50], false);
    assert(partial.status == F::Status.NeedInput && !F::cancel(cancelled));
    assert(!doc.published);
    assert(ws.state == M::State.Cancelled && ws.accounting.scratch_bytes == 0);
    assert(W::reset(ws));
    var concatenated: u8[>..] = [];
    concatenated.append(sample); concatenated.append(sample);
    var first = F::Reader { s, doc, ws };
    let complete = F::feed(first, concatenated, true);
    assert(complete.status == F::Status.ValueComplete && complete.consumed == 100 && ws.accounting.input_bytes == 100);
    assert(W::reset(ws));
    ws.limits.scratch_bytes = 99;
    var oversized = F::Reader { s, doc, ws };
    let rejected = F::feed(oversized, sample, false);
    assert(rejected.status == F::Status.Error && rejected.consumed == 4 && ws.error.category == E::Category.LimitExceeded);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.peak_scratch_bytes == 4);
}
fn out_of_line_offsets() {
    var ws = W::DecodeWorkspace {};
    var s = F::Schema {};
    s.objects.push(F::Object { 0, 2 });
    s.fields.push(F::Field { "text", F::Type { F::STRING } });
    s.fields.push(F::Field { "count", F::Type { F::U32 } });
    // The inline count and the following padding look like an empty string.
    let overlap: u8[25] = [12,0,0,0,8,0,12,0,4,0,8,0,8,0,0,0,4,0,0,0,0,0,0,0,0];
    let table, opened = F::open(overlap, ws);
    assert(opened);
    let text, read = F::string_field(table, 0, ws);
    assert(!read && ws.error.category == E::Category.Syntax);
    assert(W::reset(ws) && !F::verify(overlap, s, ws) && ws.error.category == E::Category.Syntax);

    // The first string points at the second offset, which doubles as an
    // eight-byte length. Both alleged strings have valid terminators.
    s.fields[0].ty.vector = true;
    var frame: u8[41] = [12,0,0,0,6,0,8,0,4,0,0,0,8,0,0,0,4,0,0,0,2,0,0,0,
                         4,0,0,0,8,0,0,0,0,0,0,0,0,0,0,0,0];
    assert(W::reset(ws));
    let root, ok = F::open(frame, ws);
    let items, found = F::vector(root, 0, 4, 4, ws);
    assert(ok && found && items.count == 2);
    let at, followed = F::element_target(items, 0, ws);
    assert(!followed && ws.error.category == E::Category.Syntax);
    assert(W::reset(ws) && !F::verify(frame, s, ws) && ws.error.category == E::Category.Syntax);
    // Pointing both slots to the same string immediately after them is legal.
    frame[24] = 8;
    frame[28] = 4;
    assert(W::reset(ws) && F::verify(frame, s, ws));
}
fn inline_vector_verification() {
    var s = F::Schema {};
    s.objects.push(F::Object { 0, 1 });
    s.objects.push(F::Object { 1, 1, 4, 2 });
    s.objects.push(F::Object { 2, 1, 2, 2 });
    s.fields.push(F::Field { "pairs", F::Type { F::OBJECT, 1, true } });
    s.fields.push(F::Field { "items", F::Type { F::OBJECT, 2, false, 2 } });
    s.fields.push(F::Field { "number", F::Type { F::I16 } });
    var data: u8[>..] = [];
    data.append([12,0,0,0,6,0,8,0,4,0,0,0,8,0,0,0,4,0,0,0,0,1,0,0]);
    data.resize(24 + 256 * 4, 0);
    data[data.len - 2] = 2;
    var ws = W::DecodeWorkspace {};
    ws.limits.work = 128;
    assert(F::verify(data, s, ws) && ws.accounting.max_depth == 5);
    ws.limits.depth = 4;
    assert(W::reset(ws) && !F::verify(data, s, ws) && ws.error.category == E::Category.LimitExceeded);
    ws.limits = M::Limits {};
    s.fields[2].ty.kind = F::BOOL;
    assert(W::reset(ws) && !F::verify(data, s, ws) && ws.error.category == E::Category.Syntax);
    data[data.len - 2] = 1;
    assert(W::reset(ws) && F::verify(data, s, ws));
}
fn model_and_union() {
    var s = F::Schema {};
    s.objects.push(F::Object { 0, 3 });
    s.fields.push(F::Field { "item_type", F::Type { F::TAG, 7 } });
    s.fields.push(F::Field { "item", F::Type { F::UNION, 7 } });
    s.fields.push(F::Field { "data", F::Type { kind: F::U8, vector: true } });
    s.cases.push(F::Case { 7, 3, F::Type { F::STRING } });
    var ws = W::DecodeWorkspace {};
    var doc = T::DocumentOwner {};
    assert(W::begin(ws, M::Format.Model, ws.limits, 0));
    assert(T::begin(doc, ws, M::Domain.Model, 0));
    assert(T::append_bytes(doc, ws, "itemokitem_typedata\xFF\x00", 0));
    assert(T::append(doc, ws, M::Token { kind: M::STRUCT, next: 7, c: 3 }));
    assert(T::append(doc, ws, M::Token { kind: M::TEXT, next: 2, b: 4 }));
    assert(T::append(doc, ws, M::Token { kind: M::TEXT, next: 3, a: 4, b: 2 }));
    assert(T::append(doc, ws, M::Token { kind: M::TEXT, next: 4, a: 6, b: 9 }));
    assert(T::append(doc, ws, M::Token { kind: M::I32, next: 5, a: 3 }));
    assert(T::append(doc, ws, M::Token { kind: M::TEXT, next: 6, a: 15, b: 4 }));
    assert(T::append(doc, ws, M::Token { kind: M::BYTES, next: 7, a: 19, b: 2 }));
    assert(T::finalize(doc, ws));
    assert(W::reset(ws));
    var out: u8[>..<] = [];
    assert(F::write_value(T::root(doc), s, out, ws));
    var input: u8[>..] = []; input.append(out);
    assert(W::reset(ws));
    assert(F::verify(input, s, ws));
    let t, ok = F::root_table(input, ws);
    let pos, found = F::field(t, 0, 1, 1, ws);
    let text, valid = F::string_field(t, 1, ws);
    let bytes, readable = F::vector(t, 2, 1, 1, ws);
    assert(ok && found && pos > 0 && valid && text == "ok" && readable && bytes.count == 2 && input[bytes.start] == 255);
    input[pos] = 4;
    assert(W::reset(ws));
    assert(!F::verify(input, s, ws) && ws.error.category == E::Category.UnknownVariant);
    input[pos] = 0;
    assert(W::reset(ws));
    assert(!F::verify(input, s, ws) && ws.error.category == E::Category.Syntax);
    s.objects.push(F::Object { 3, 1, 8, 8 });
    s.fields.push(F::Field { "loop", F::Type { F::OBJECT, 1 } });
    assert(W::reset(ws));
    assert(!F::write_value(T::root(doc), s, out, ws) && ws.error.category == E::Category.Syntax);
}
fn union_budget() {
    var s = F::Schema {};
    tiny(s);
    for group in 8 {
        for tag in 1..129 {
            s.cases.push(F::Case { group as u32, tag as u8, F::Type { F::STRING } });
        }
    }
    var ws = W::DecodeWorkspace {};
    ws.limits.work = 4096;
    assert(F::verify(sample, s, ws, F::Options { size_prefixed: true }));
    let selected, known = F::union_type(s, 7, 128, ws, 0);
    assert(known && selected.kind == F::STRING);
    s.cases.push(F::Case { 0, 2, F::Type { F::STRING } });
    assert(W::reset(ws));
    assert(!F::verify(sample, s, ws, F::Options { size_prefixed: true }) && ws.error.category == E::Category.Syntax);
}
fn wide_native_schema() {
    var names: u8[>..] = [];
    var s = F::Schema {};
    s.objects.push(F::Object { 0, 256 });
    for i in 256 {
        names.push(97 + ((255 - i) / 16) as u8);
        names.push(97 + ((255 - i) % 16) as u8);
        s.fields.push(F::Field { name: names[i * 2..i * 2 + 2], ty: F::Type { F::I8 }, default_bits: i as u64 });
    }
    // Reverse lexical order. A pairwise scan needs over 32K comparisons
    // even before looking up the 256 synthesized defaults for writing.
    let empty: const u8[:] = "\x08\0\0\0\x04\0\x04\0\x04\0\0\0";
    var ws = W::DecodeWorkspace {};
    ws.limits.key_work = 16000;
    var doc = T::DocumentOwner {};
    assert(F::parse_document(empty, s, doc, ws, F::Options { emit_defaults: true }));
    assert(doc.tokens[512].a as! i64 == -1 && ws.accounting.scratch_bytes == 0);
    var out: u8[>..<] = [];
    assert(W::reset(ws) && F::write_value(T::root(doc), s, out, ws, F::Options { force_defaults: true }));
    assert(ws.accounting.scratch_bytes == 0 && ws.indices.len == 0);
    var frame: u8[>..] = []; frame.append(out);
    assert(W::reset(ws) && F::parse_document(frame, s, doc, ws));
    for i in 256 { assert(doc.tokens[2 * i + 2].a as! i8 == i as! i8); }
    s.fields[255].name = s.fields[0].name;
    assert(W::reset(ws) && !F::verify(empty, s, ws) && ws.error.category == E::Category.DuplicateField);
    assert(ws.indices.len == 0 && ws.accounting.scratch_bytes == 0);
    assert(W::reset(ws) && !F::write_value(T::root(doc), s, out, ws) && ws.error.category == E::Category.DuplicateField);
    assert(ws.indices.len == 0 && ws.accounting.scratch_bytes == 0);
}
fn main() {
    wide_native_schema();
    low_level();
    schema_roundtrip();
    hostile();
    out_of_line_offsets();
    inline_vector_verification();
    model_and_union();
    union_budget();
    print("FlatBuffers checks passed");
}
