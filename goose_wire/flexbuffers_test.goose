import std;
import binary;
import model;
import error;
import workspace;
import tape;
import flexbuffers;
namespace F = goose_wire_flexbuffers;
namespace W = goose_wire_workspace;
namespace M = goose_wire_model;
namespace T = goose_wire_tape;
namespace E = goose_wire_error;

// Python flatbuffers.flexbuffers 26.12.11: {'z':42,'a':[3.25,'abc',True]}
fn direct() {
    let buffer: u8[44] = [122,0,97,0,3,97,98,99,0,0,0,0,3,0,0,0,0,0,80,64,15,0,0,0,1,0,0,0,14,20,106,2,30,33,2,1,2,21,42,42,4,4,36,1];
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let root, opened = goose_wire_flexbuffers::checked_view(buffer, ws);
    assert(opened && root.node.kind == goose_wire_flexbuffers::MAP && root.node.count == 2);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    let vec, found = goose_wire_flexbuffers::lookup(root, "a", ws);
    assert(found && vec.node.kind == goose_wire_flexbuffers::VECTOR && vec.node.count == 3);
    let num, first = goose_wire_flexbuffers::at(vec, 0, ws);
    let value, floating = goose_wire_flexbuffers::as_float(num.node);
    assert(first && floating && value == 3.25);
    let text, second = goose_wire_flexbuffers::at(vec, 1, ws);
    let bytes, valid = goose_wire_flexbuffers::payload(text);
    assert(second && valid && bytes == "abc");
    let bit, third = goose_wire_flexbuffers::at(vec, 2, ws);
    let enabled, boolean = goose_wire_flexbuffers::as_bool(bit.node);
    assert(third && boolean && enabled);
    let number, success = goose_wire_flexbuffers::lookup(root, "z", ws);
    let answer, integer = goose_wire_flexbuffers::as_int(number.node);
    assert(success && integer && answer == 42);
    let missing, present = goose_wire_flexbuffers::lookup(root, "x", ws);
    assert(!present && ws.error.category == goose_wire_error::Category.None);
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_flexbuffers::parse_document(buffer, doc, ws));
    assert(doc.tokens.len == 8 && doc.tokens[2].next == 6 && doc.tokens[7].a == 42);
    assert(goose_wire_workspace::reset(ws));
    var output: u8[>..<] = [];
    assert(goose_wire_flexbuffers::write_value(goose_wire_tape::root(doc), output, ws));
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_flexbuffers::parse_document(output, doc, ws));
    assert(doc.tokens[7].a == 42 && doc.bytes == "aabcz");
}
fn fixture(input: const u8[:], kind: u8) {
    var ws = W::DecodeWorkspace {};
    var doc = T::DocumentOwner {};
    assert(F::parse_document(input, doc, ws));
    assert(doc.published && doc.format == M::Format.FlexBuffers && doc.domain == M::Domain.Wire);
    assert(doc.tokens[0].kind == kind && doc.spans[0].end == input.len as u64);
    assert(ws.accounting.input_bytes == input.len as u64 && ws.accounting.scratch_bytes == 0);
    assert(W::reset(ws));
    var output: u8[>..<] = [0xCD];
    ws.limits.result_bytes = input.len as u64;
    assert(F::write_value(T::root(doc), output, ws));
    assert(output[0] == 0xCD && output[1..] == input);
    assert(ws.state == M::State.Complete && ws.accounting.output_bytes == input.len as u64 && ws.accounting.scratch_bytes == 0);
    assert(ws.accounting.result_bytes == input.len as u64);
}
fn reference_roots() {
    fixture([0,0,1], M::NULL);
    fixture([1,104,1], M::BOOL);
    fixture([127,255,5,2], M::I64);
    fixture([0,0,0,0,0,0,0,128,7,8], M::I64);
    fixture([255,255,255,255,255,255,255,255,11,8], M::U64);
    fixture([0,0,0,128,14,4], M::F32);
    fixture([1,0,128,127,14,4], M::F32);
    fixture([1,0,0,0,0,0,248,127,15,8], M::F64);
    fixture([127,255,2,25,1], M::I64);
    fixture([255,255,255,255,255,255,255,255,8,31,1], M::U64);
    fixture([0,0,160,63,4,34,1], M::F32);
    fixture([97,0,2,16,1], M::TEXT);
    fixture([3,97,0,98,0,4,20,1], M::TEXT);
    fixture([0,0,100,1], M::BYTES);
    fixture([3,0,254,255,3,100,1], M::BYTES);
    fixture([0,0,40,1], M::SEQUENCE);
    fixture([0,0,1,0,0,36,1], M::MAP);
    fixture([0,0,0,1,0,2,5,2,40,36,4,40,1], M::SEQUENCE);
    fixture([2,1,2,4,4,4,40,1], M::SEQUENCE);
    fixture([2,1,0,2,144,1], M::SEQUENCE);
    fixture([97,0,98,0,2,5,4,2,56,1], M::SEQUENCE);
    fixture([1,97,0,1,98,0,2,6,4,2,60,1], M::SEQUENCE);
    fixture([97,0,98,0,2,5,4,2,1,2,3,9,4,4,4,36,1], M::MAP);
}
fn inline_widths() {
    // The packed widths suggest a one-byte float and an eight-byte int,
    // but the vector supplies four-byte slots for both.
    let input: u8[17] = [2,0,0,0,0,0,80,64,255,255,255,255,12,7,10,42,1];
    var ws = W::DecodeWorkspace {};
    var doc = T::DocumentOwner {};
    assert(F::parse_document(input, doc, ws));
    assert(doc.tokens[1].kind == M::F32 && doc.tokens[1].a == 0x40500000);
    assert(doc.tokens[2].kind == M::I64 && doc.tokens[2].a as! i64 == -1);
    var out: u8[>..<] = [];
    assert(W::reset(ws) && F::write_value(T::root(doc), out, ws));
    assert(out[..12] == input[..12] && out[12..] == "\x0e\x06\x0a\x2a\x01");
    assert(W::reset(ws));
    let root, valid = F::root_node([127,255,4,2], ws, true);
    let number, integer = F::as_int(root);
    assert(valid && integer && number == -129 && root.width == 2);
}
fn vectors() {
    var ws = W::DecodeWorkspace {};
    var out: u8[>..<] = [];
    var b = F::Builder { out, ws };
    for length in 2..5 {
        for elem in 1..4 {
            assert(W::reset(ws));
            out.resize(0, 0);
            assert(F::begin(b) && F::start_vector(b, F::AUTO));
            for i in length {
                if elem == 1 { assert(F::put_int(b, -129)); }
                else if elem == 2 { assert(F::put_uint(b, 0x10000)); }
                else { assert(F::put_float(b, 1.5)); }
            }
            assert(F::end_container(b) && F::finish(b));
            let width: i64 = if elem == 1 { 2 } else { 4 };
            let tag = (16 + (length - 2) * 3 + elem - 1) as u8;
            assert(out.len == width * length + 3 && out[out.len - 2] >> 2 == tag);
            assert(W::reset(ws));
            var doc = T::DocumentOwner {};
            assert(F::parse_document(out, doc, ws));
            assert(doc.tokens[0].c == length as u64);
            let last = doc.tokens[length];
            if elem == 1 { assert(last.a as! i64 == -129 && last.b == 0xFFFFFFFFFFFFFFFF); }
            else if elem == 2 { assert(last.a == 0x10000 && last.kind == M::U64); }
            else { assert(last.kind == M::F32 && binary::f32_of_bits(last.a as u32) == 1.5); }
        }
    }
    for length in 255..257 {
        assert(W::reset(ws));
        out.resize(0, 0);
        assert(F::begin(b) && F::start_vector(b, F::VECTOR_UINT));
        for i in length { assert(F::put_uint(b, i as u64)); }
        assert(F::end_container(b) && F::finish(b));
        assert(out[out.len - 1] == (if length == 255 { 1 } else { 2 }));
        assert(W::reset(ws));
        var doc = T::DocumentOwner {};
        assert(F::parse_document(out, doc, ws));
        assert(doc.tokens[length].a == (length - 1) as u64);
    }
}
fn checked_vectors() {
    var ws = W::DecodeWorkspace {};
    ws.limits.scratch_bytes = 0;
    let empty, ok = F::root_node([0,0,1,0,0,36,1], ws, true);
    assert(ok && empty.kind == F::MAP && empty.count == 0);
    // Python ReuseValue: two offsets to the same signed 16-bit vector.
    let shared: u8[14] = [2,0,0,128,255,127,2,5,6,45,45,4,40,1];
    ws.limits.scratch_bytes = 30;
    assert(W::reset(ws));
    let root, valid = F::checked_view(shared, ws);
    assert(valid && ws.accounting.max_depth == 2);
    let second, found = F::at(root, 1, ws);
    let first, read = F::at(second, 0, ws);
    let number, signed = F::as_int(first.node);
    assert(found && read && signed && number == -32768);
    assert(W::reset(ws));
    let invalid, accepted = F::root_node([2,1,2,2,144,1], ws, true);
    assert(!accepted && ws.error.category == E::Category.Syntax);
}
fn sharing(enabled: bool) {
    var ws = W::DecodeWorkspace {};
    var out: u8[>..<] = [1,2,3];
    var b = F::Builder { out, ws, F::Options { share_keys: enabled, share_strings: enabled } };
    assert(F::begin(b) && F::start_vector(b));
    for i in 2 {
        assert(F::start_map(b));
        assert(F::put_key(b, "x") && F::put_string(b, "same"));
        assert(F::put_key(b, "a") && F::put_int(b, -32769, true));
        assert(F::end_container(b));
    }
    assert(F::end_container(b) && F::finish(b));
    assert(W::reset(ws));
    var doc = T::DocumentOwner {};
    assert(F::parse_document(out[3..], doc, ws));
    assert(doc.bytes == "axsameaxsame");
    assert((doc.spans[4].start == doc.spans[9].start) == enabled);
    assert((doc.spans[5].start == doc.spans[10].start) == enabled);
    assert(doc.tokens[8].a as! i64 == -32769 && doc.tokens[8].flags == F::INDIRECT_INT);
}
fn model() {
    var ws = W::DecodeWorkspace {};
    var doc = T::DocumentOwner {};
    assert(W::begin(ws, M::Format.Model, ws.limits, 0));
    assert(T::begin(doc, ws, M::Domain.Model, 0));
    assert(T::append_bytes(doc, ws, "Pointx", 0));
    assert(T::append(doc, ws, M::Token { kind: M::VARIANT_STRUCT, next: 6, c: 1 }));
    assert(T::annotate(doc, ws, T::Annotation { token: 0, variant_length: 5 }));
    assert(T::append(doc, ws, M::Token { kind: M::TEXT, next: 2, a: 5, b: 1 }));
    assert(T::append(doc, ws, M::Token { kind: M::SOME, next: 6, c: 1 }));
    assert(T::append(doc, ws, M::Token { kind: M::TUPLE, next: 6, c: 2 }));
    assert(T::append(doc, ws, M::Token { kind: M::U8, next: 5, a: 10 }));
    assert(T::append(doc, ws, M::Token { kind: M::U32, next: 6, a: 300 }));
    assert(T::finalize(doc, ws) && W::reset(ws));
    var out: u8[>..<] = [];
    assert(F::write_value(T::root(doc), out, ws));
    assert(W::reset(ws) && F::parse_document(out, doc, ws));
    assert(doc.tokens[0].kind == M::MAP && doc.tokens[2].kind == M::MAP && doc.bytes == "Pointx");
    assert(doc.tokens[4].flags == F::VECTOR_UINT2 && doc.tokens[5].a == 10 && doc.tokens[6].a == 300);
}
fn malformed(input: const u8[:], expected: E::Category) {
    var ws = W::DecodeWorkspace {};
    var doc = T::DocumentOwner {};
    assert(!F::parse_document(input, doc, ws));
    assert(ws.error.category == expected && ws.error.format == M::Format.FlexBuffers);
    assert(!doc.published && doc.tokens.len == 0 && doc.bytes.len == 0);
    assert(ws.frames.len == 0 && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
}
fn failures() {
    malformed([], E::Category.UnexpectedEnd);
    malformed([0,0,8], E::Category.UnexpectedEnd);
    malformed([1,0,3], E::Category.Syntax);
    malformed([0,108,1], E::Category.Syntax);
    malformed([0,12,1], E::Category.Syntax);
    malformed([2,104,1], E::Category.Syntax);
    malformed([1,2,1,144,1], E::Category.Syntax);
    malformed([97,1,16,1], E::Category.InvalidLength);
    malformed([1,255,0,2,20,1], E::Category.InvalidText);
    malformed([1,97,98,2,20,1], E::Category.InvalidLength);
    malformed([0,24,1], E::Category.InvalidLength);
    malformed([1,0,40,2,40,1], E::Category.InvalidLength);
    malformed([255,255,255,255,255,255,255,255,0,43,1], E::Category.InvalidLength);
    malformed([255,255,255,255,255,255,255,255,100,8], E::Category.InvalidLength);
    malformed([0,0,3,0,0,36,1], E::Category.InvalidLength);
    malformed([97,0,0,3,1,1,1,1,4,2,36,1], E::Category.InvalidLength);
    malformed([98,0,97,0,2,5,4,2,1,2,3,9,4,4,4,36,1], E::Category.Syntax);
    malformed([97,0,97,0,2,5,4,2,1,2,3,9,4,4,4,36,1], E::Category.DuplicateField);
    var ws = W::DecodeWorkspace {};
    var out: u8[>..<] = [1];
    var b = F::Builder { out, ws };
    assert(F::begin(b) && F::start_map(b));
    for i in 2 { assert(F::put_key(b, "same") && F::put_int(b, i)); }
    assert(!F::end_container(b));
    assert(ws.error.category == E::Category.DuplicateField && out.len == 1 && out[0] == 1 && ws.accounting.scratch_bytes == 0);
    assert(W::reset(ws) && F::begin(b) && F::start_map(b));
    assert(!F::put_key(b, [120,0,121]) && ws.error.category == E::Category.InvalidText && out.len == 1 && out[0] == 1);
    assert(W::reset(ws) && F::begin(b) && F::start_vector(b, F::VECTOR_INT2) && F::put_int(b, 1));
    assert(!F::end_container(b) && ws.error.category == E::Category.InvalidLength);
    assert(W::reset(ws) && F::begin(b) && F::start_vector(b, F::VECTOR_FLOAT));
    assert(!F::put_bool(b, false) && ws.error.category == E::Category.TypeMismatch);
    assert(W::reset(ws));
    ws.limits.output_bytes = 5;
    assert(F::begin(b) && F::put_string(b, "abc"));
    assert(!F::finish(b) && ws.error.category == E::Category.LimitExceeded && out.len == 1 && out[0] == 1);
}
fn budgets() {
    let buffer: u8[17] = [97,0,98,0,2,5,4,2,1,2,3,9,4,4,4,36,1];
    var ws = W::DecodeWorkspace {};
    var doc = T::DocumentOwner {};
    for i in 7 {
        assert(W::reset(ws));
        ws.limits = M::Limits {};
        if i == 0 { ws.limits.input_bytes = 16; }
        if i == 1 { ws.limits.depth = 0; }
        if i == 2 { ws.limits.members = 1; }
        if i == 3 { ws.limits.result_bytes = 80; }
        if i == 4 { ws.limits.key_work = 0; }
        if i == 5 { ws.limits.scratch_bytes = 0; }
        if i == 6 { ws.limits.work = 9; }
        assert(!F::parse_document(buffer, doc, ws) && ws.error.category == E::Category.LimitExceeded);
        assert(!doc.published && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    }
    ws.limits = M::Limits {};
    assert(W::reset(ws) && W::configure_test_cancellation(ws, 2));
    assert(!F::parse_document(buffer, doc, ws) && ws.state == M::State.Cancelled && !doc.published);
    assert(W::reset(ws) && F::parse_document(buffer, doc, ws));
    var out: u8[>..<] = [11];
    assert(W::reset(ws) && W::configure_test_cancellation(ws, 3));
    assert(!F::write_value(T::root(doc), out, ws) && ws.state == M::State.Cancelled && out.len == 1 && out[0] == 11);
    assert(ws.accounting.result_bytes == 0);
    assert(W::reset(ws));
    ws.limits.result_bytes = 16;
    assert(!F::write_value(T::root(doc), out, ws) && ws.error.category == E::Category.LimitExceeded);
    assert(ws.accounting.result_bytes == 0 && ws.accounting.peak_result_bytes == 16 && out.len == 1 && out[0] == 11);
    ws.limits.result_bytes = 17;
    assert(W::reset(ws) && W::configure_test_failure(ws, M::TestFailureMode.Observe));
    assert(F::write_value(T::root(doc), out, ws));
    let probes = ws.test_failure_plan.admissions;
    out.resize(1, 0);
    for i in probes {
        assert(W::reset(ws) && W::configure_test_failure(ws, M::TestFailureMode.FailAt, i + 1));
        assert(!F::write_value(T::root(doc), out, ws));
        assert(ws.test_failure_plan.fired && ws.error.category == E::Category.LimitExceeded);
        assert(out.len == 1 && out[0] == 11 && ws.frames.len == 0 && ws.accounting.scratch_bytes == 0);
        assert(ws.accounting.result_bytes == 0);
    }
    // Partial copy: a reservation includes bytes not yet appended.
    assert(W::reset(ws));
    ws.limits = M::Limits {};
    var blob: u8[512] = [255; 512];
    var b = F::Builder { out, ws };
    assert(W::configure_test_cancellation(ws, 64) && F::begin(b));
    assert(!F::put_blob(b, blob) && ws.state == M::State.Cancelled);
    assert(out.len == 1 && out[0] == 11 && ws.accounting.result_bytes == 0 && ws.accounting.peak_result_bytes == 514);
    assert(W::reset(ws) && W::configure_test_failure(ws, M::TestFailureMode.Observe));
    assert(F::parse_document(buffer, doc, ws));
    let read_probes = ws.test_failure_plan.admissions;
    assert(T::reset(doc, ws));
    for i in read_probes {
        assert(W::reset(ws) && W::configure_test_failure(ws, M::TestFailureMode.FailAt, i + 1));
        assert(!F::parse_document(buffer, doc, ws));
        assert(ws.test_failure_plan.fired && ws.error.category == E::Category.LimitExceeded);
        assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0 && !doc.published);
    }
}
fn checked_edges() {
    let cycle: u8[6] = [1,0,40,2,40,1];
    var ws = W::DecodeWorkspace {};
    let lazy, ok = F::root_view(cycle, ws);
    assert(ok && ws.accounting.peak_scratch_bytes == 0 && lazy.node.count == 1);
    let child, traversable = F::at(lazy, 0, ws);
    assert(!traversable && ws.error.category == E::Category.InvalidLength);
    assert(W::reset(ws));
    let verified, valid = F::checked_view(cycle, ws);
    assert(!valid && ws.error.path.len == 1 && ws.error.path[0].id == 0);
    assert(W::reset(ws));
    var doc = T::DocumentOwner {};
    assert(F::parse_document([3,97,0,98,0,1,5,1,60,1], doc, ws));
    assert(doc.tokens[1].b == 3 && doc.bytes[2] == 98);
    assert(W::reset(ws));
    var out: u8[>..<] = [];
    assert(F::write_value(T::root(doc), out, ws));
    assert(W::reset(ws));
    let vector, parsed = F::root_node(out, ws, true);
    assert(parsed && vector.kind == F::VECTOR);
    let item, present = F::read_at(out, vector, 0, ws);
    assert(present && item.count == 3 && out[item.start as i64 + 2] == 98);

    // A four-byte offset vector needs two padding bytes. The first would
    // make the length of "b" ambiguous (1 or 256) for a tag-15 reader.
    assert(W::reset(ws));
    out.resize(1, 0);
    let retained = out[0];
    var b = F::Builder { out, ws };
    var long_text: u8[>..] = [];
    long_text.resize(65536, 97);
    assert(F::begin(b) && F::start_vector(b, F::VECTOR_STRING_DEPRECATED));
    assert(F::put_string(b, long_text) && F::put_string(b, "b") && F::put_string(b, long_text[..252]));
    assert(!F::end_container(b) && ws.error.category == E::Category.InvalidLength);
    assert(out.len == 1 && out[0] == retained && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
}
fn main() {
    direct();
    reference_roots();
    inline_widths();
    vectors();
    checked_vectors();
    sharing(true);
    sharing(false);
    model();
    failures();
    budgets();
    checked_edges();
}
