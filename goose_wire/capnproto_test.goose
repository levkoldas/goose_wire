import std;
import binary;
import model;
import error;
import workspace;
import tape;
import capnproto;
namespace cp = goose_wire_capnproto;
namespace w = goose_wire_workspace;
namespace m = goose_wire_model;
namespace e = goose_wire_error;

fn reject_root(input: const u8[:], category: e::Category, options: cp::Options = cp::Options {}) {
    var ws = w::DecodeWorkspace {};
    var r = cp::Reader { input: input };
    if cp::open(r, ws, options) {
        let value, ok = cp::root(r, ws);
        assert(!ok);
        assert(cp::close(r, ws));
    }
    assert(ws.error.category == category && ws.error.format == m::Format.CapnProto);
    assert(ws.accounting.scratch_bytes == 0);
}
fn malformed() {
    reject_root("\xff\xff\xff\xff\x01\0\0\0", e::Category.LimitExceeded);
    reject_root("\0\0\0\0\x02\0\0\0", e::Category.UnexpectedEnd);
    reject_root("\0\0\0\0\x01\0\0\0\x04\0\0\0\x01\0\0\0", e::Category.Syntax);
    let raw = cp::Options { raw: true };
    reject_root("\xf8\xff\xff\xff\x01\0\0\0", e::Category.Syntax, raw);
    reject_root("\x07\0\0\0\0\0\0\0", e::Category.Syntax, raw);
    reject_root("\x02\0\0\0\x01\0\0\0", e::Category.Syntax, raw);
    reject_root("\x06\0\0\0\0\0\0\0", e::Category.Syntax, raw);
    reject_root("\x01\0\0\0\x07\0\0\0\x04\0\0\0\x01\0\0\0", e::Category.Syntax, raw);
    reject_root("\x01\0\0\0\x07\0\0\0\x01\0\0\0\0\0\0\0", e::Category.Syntax, raw);
    reject_root("\x01\0\0\0\x28\0\0\0", e::Category.LimitExceeded, cp::Options { raw: true, traversal_words: 4 });
    reject_root("\x01\0\0\0\x07\0\0\0\x14\0\0\0\0\0\0\0", e::Category.LimitExceeded, cp::Options { raw: true, traversal_words: 5 });
    reject_root("\x03\0\0\0\x02\0\0\0", e::Category.Syntax, cp::Options { raw: true, capability_count: 2 });
}
fn fixture(out: u8[>..<]&, options: cp::Options) {
    var ws = w::DecodeWorkspace {};
    var b = cp::Builder {};
    assert(cp::begin(b, ws, options));
    let root, ok = cp::init_struct(b, cp::root_slot(b), cp::Layout { 2, 4 }, ws);
    assert(ok && cp::set_bits(b, root, 0, 16, 0x1234, ws, 0xABCD));
    let first, a = cp::pointer_slot(root, 0, ws);
    let second, d = cp::pointer_slot(root, 1, ws);
    let third, f = cp::pointer_slot(root, 2, ws);
    assert(a && d && f);
    let flags, valid = cp::init_list(b, third, cp::BIT, 9, ws);
    assert(valid && cp::set_list_bits(b, flags, 8, 1, ws));
    let children, made = cp::init_list(b, first, cp::COMPOSITE, 2, ws, cp::Layout { 2, 2 });
    assert(made);
    let left, l = cp::element(children, 0, ws);
    let right, r = cp::element(children, 1, ws);
    assert(l && r && cp::set_bits(b, left, 0, 64, 0xFEDCBA9876543210, ws));
    let name, has = cp::pointer_slot(right, 0, ws);
    assert(has && cp::set_blob(b, name, "a\0b", true, ws));
    assert(cp::set_blob(b, second, "12345678abcdefgh", false, ws));
    assert(cp::finish(b, out, ws));
    assert(ws.state == m::State.Complete && ws.accounting.scratch_bytes == 0);
}
fn check(r: cp::Reader&, ws: w::DecodeWorkspace&) {
    let root, ok = cp::root(r, ws);
    assert(ok && root.kind == cp::Kind.Struct);
    let scalar, decoded = cp::bits(r, root, 0, 16, ws, 0xABCD);
    assert(decoded && scalar == 0x1234);
    let children, read = cp::pointer(r, root, 0, ws);
    assert(read && children.count == 2 && children.code == cp::COMPOSITE);
    let number, got = cp::list_bits(r, children, 0, 64, ws);
    assert(got && number == 0xFEDCBA9876543210);
    let name, valid = cp::list_pointer(r, children, 1, ws);
    let text, utf8 = cp::blob(r, name, true, ws);
    assert(valid && utf8 && text == "a\0b");
    let bytes, present = cp::pointer(r, root, 1, ws);
    let data, matches = cp::blob(r, bytes, false, ws);
    assert(present && matches && data == "12345678abcdefgh");
    let flags, seen = cp::pointer(r, root, 2, ws);
    let last, bit = cp::list_bits(r, flags, 8, 1, ws);
    assert(seen && bit && last == 1);
    assert(cp::accepts_list(cp::T_BOOL, flags) && !cp::accepts_list(cp::T_VOID, flags));
}
fn framing(options: cp::Options, canonical: u8[>..<]&) {
    var out: u8[>..<] = [];
    fixture(out, options);
    for i in 0..out.len + 1 {
        var stream = cp::Stream {};
        var ws = w::DecodeWorkspace {};
        assert(cp::begin(stream, ws, options));
        let first = cp::feed(stream, out[..i], false, ws);
        assert(first.consumed == i as u64);
        if i < out.len {
            assert(first.status == cp::Status.NeedInput);
            let last = cp::feed(stream, out[i..], true, ws);
            assert(last.status == cp::Status.ValueComplete && last.consumed == (out.len - i) as u64);
        } else { assert(first.status == cp::Status.ValueComplete); }
        var r = cp::Reader { input: stream.bytes };
        assert(cp::open_stream(r, stream, ws));
        check(r, ws);
        assert(cp::close(r, ws) && cp::discard(stream, ws) && ws.accounting.scratch_bytes == 0);
    }
    var ws = w::DecodeWorkspace {};
    var raw: u8[>..<] = [];
    var stable: u8[>..] = [];
    stable.append(out);
    assert(cp::canonicalize(stable, raw, ws, options));
    if canonical.len == 0 { canonical.append(raw); }
    assert(canonical == raw && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws));
    var image: u8[>..] = [];
    image.append(raw);
    var r = cp::Reader { input: image };
    assert(cp::open(r, ws, cp::Options { raw: true }));
    check(r, ws);
    let root, read = cp::root(r, ws);
    let children, ok = cp::pointer(r, root, 0, ws);
    assert(read && ok && root.data_bits == 64 && root.pointers == 3 && children.data_bits == 64 && children.pointers == 1);
    assert(cp::close(r, ws));
}
fn schema_fields() {
    var b = cp::Builder {};
    var ws = w::DecodeWorkspace {};
    var out: u8[>..<] = [];
    assert(cp::begin(b, ws));
    let root, ok = cp::init_struct(b, cp::root_slot(b), cp::Layout { 1, 1 }, ws);
    let value = cp::Field { cp::Type { cp::T_INT32 }, 1, 42 };
    let minimum: i32 = -2147483648;
    assert(ok && cp::put(b, root, value, minimum, ws));
    let choice = cp::Field { spec: cp::Type { cp::T_TEXT }, discriminant: 1 };
    let slot, selected = cp::field_slot(b, root, choice, ws);
    assert(selected && cp::set_blob(b, slot, "secret", true, ws));
    assert(cp::set_blob(b, slot, "x", true, ws));
    assert(cp::finish(b, out, ws));
    assert(out.len == 40 && binary::u64le(out, 32) == 120);
    var stable: u8[>..] = [];
    stable.append(out);
    assert(w::reset(ws));
    var r = cp::Reader { input: stable };
    assert(cp::open(r, ws));
    let obj, opened = cp::root(r, ws);
    let number, got = cp::read_field(r, obj, value, ws);
    var signed: i32 = 0;
    assert(cp::get(r, obj, value, signed, ws) && signed == minimum);
    let name, found = cp::read_pointer(r, obj, choice, ws);
    let text, utf = cp::blob(r, name, true, ws);
    assert(opened && got && number == 0x80000000 && found && utf && text == "x");
    assert(cp::close(r, ws));
}
fn nested_defaults() {
    // Packed CodeGeneratorRequest retaining only the compiled struct node
    // for Example { names @0 :List(Text) = ["a"]; }.
    let request: u8[77] = [
        16,27,64,1,17,1,71,81,4,4,4,255,210,135,249,190,61,5,190,130,0,16,1,0,0,1,1,0,2,
        17,1,63,81,4,3,4,0,0,4,1,1,1,17,13,50,0,0,81,8,1,1,81,16,1,1,31,110,97,109,101,
        115,1,14,16,1,1,12,1,14,17,1,14,17,1,18,1,97
    ];
    let id: u64 = 0x82be053dbef987d2;
    let message: const u8[:] = "\xfc\xff\xff\xff\0\0\0\0";
    var schema = cp::Stream {};
    var metadata = w::DecodeWorkspace {};
    assert(cp::unpack(schema, request, metadata, cp::Options { packed: true }));
    // A null root has the struct type's default, including names = ["a"].
    for defaults in [false, true] {
        var ws = w::DecodeWorkspace {};
        var doc = goose_wire_tape::DocumentOwner {};
        assert(cp::parse_document("\0\0\0\0\0\0\0\0", schema.bytes, id, doc, ws, cp::Options { raw: true }, defaults));
        if defaults {
            assert(doc.tokens[0].kind == m::STRUCT && doc.tokens[3].kind == m::TEXT && doc.bytes == "namesa");
        } else { assert(doc.tokens[0].kind == m::NONE); }
    }
    for pass in 4 {
        var ws = w::DecodeWorkspace {};
        var doc = goose_wire_tape::DocumentOwner {};
        var options = cp::Options { raw: true, nesting_limit: 3, traversal_words: 3 };
        if pass == 0 { options.nesting_limit = 2; }
        if pass == 1 { options.traversal_words = 2; }
        if pass == 2 { options.nesting_limit = 1; options.traversal_words = 1; }
        let ok = cp::parse_document(message, schema.bytes, id, doc, ws, options, pass != 2);
        if pass < 2 {
            assert(!ok && ws.error.category == e::Category.LimitExceeded && !doc.published);
            assert(ws.accounting.result_bytes == 0);
        } else if pass == 2 {
            assert(ok && doc.tokens[2].kind == m::NONE);
        } else {
            assert(ok && doc.tokens[2].kind == m::SEQUENCE && doc.tokens[2].c == 1);
            assert(doc.tokens[3].kind == m::TEXT && doc.bytes == "namesa");
        }
        assert(ws.accounting.scratch_bytes == 0);
    }
    var ws = w::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    for pass in 3 {
        assert(w::reset(ws) && cp::parse_document(message, schema.bytes, id, doc, ws, cp::Options { raw: true }));
        let prior = goose_wire_tape::root(doc);
        assert(w::reset(ws));
        if pass == 0 { assert(!cp::parse_document(message, schema.bytes, id, doc, ws)); }
        if pass == 1 { assert(!cp::parse_document("\x10", schema.bytes, id, doc, ws, cp::Options { packed: true })); }
        if pass == 2 { assert(!cp::parse_document(message, schema.bytes, id + 1, doc, ws, cp::Options { raw: true })); }
        assert(!doc.published && !goose_wire_tape::valid(prior) && ws.accounting.scratch_bytes == 0);
    }
    assert(cp::discard(schema, metadata));
}
fn typed_floats() {
    var b = cp::Builder {};
    var ws = w::DecodeWorkspace {};
    assert(cp::begin(b, ws, cp::Options { raw: true }));
    let obj, ok = cp::init_struct(b, cp::root_slot(b), cp::Layout { 2, 0 }, ws);
    let flag = cp::Field { cp::Type { cp::T_BOOL }, 33, 1 };
    let small = cp::Field { cp::Type { cp::T_FLOAT32 }, 0, 0x80000000 };
    let big = cp::Field { cp::Type { cp::T_FLOAT64 }, 1 };
    let nan = binary::f32_of_bits(0x7FC0ABCD);
    let negative_zero = binary::f64_of_bits(0x8000000000000000);
    assert(ok && cp::put(b, obj, flag, false, ws));
    assert(cp::put(b, obj, small, nan, ws) && cp::put(b, obj, big, negative_zero, ws));
    var out: u8[>..<] = [];
    assert(cp::finish(b, out, ws, true));
    assert(binary::u32le(out, 8) == 0xFFC0ABCD && out[12] == 2);
    assert(w::reset(ws));
    var stable: u8[>..] = []; stable.append(out);
    var r = cp::Reader { input: stable };
    assert(cp::open(r, ws, cp::Options { raw: true }));
    let root, read = cp::root(r, ws);
    var small_result: f32 = 0; var big_result: f64 = 0; var on = true;
    assert(read && cp::get(r, root, small, small_result, ws) && binary::bits_of_f32(small_result) == 0x7FC0ABCD);
    assert(cp::get(r, root, big, big_result, ws) && binary::bits_of_f64(big_result) == 0x8000000000000000);
    assert(cp::get(r, root, flag, on, ws) && !on);
    assert(!cp::get(r, root, flag, big_result, ws) && ws.error.category == e::Category.TypeMismatch);
    assert(cp::close(r, ws));
}
fn pointer_rules() {
    var ws = w::DecodeWorkspace {};
    let raw = cp::Options { raw: true };
    var out: u8[>..<] = [];
    // capnp convert binary:canonical resolves a null message root to an
    // empty struct. Ordinary copies and nested nullable pointers stay null.
    let null_root: const u8[:] = "\0\0\0\0\0\0\0\0";
    assert(cp::reencode(null_root, out, ws, raw, raw) && out == null_root);
    assert(w::reset(ws)); out.resize(0, 0);
    assert(cp::canonicalize(null_root, out, ws, raw) && out == "\xfc\xff\xff\xff\0\0\0\0");
    assert(w::reset(ws)); out.resize(0, 0);
    let nested: const u8[:] = "\0\0\0\0\0\0\x02\0\0\0\0\0\0\0\0\0\xfc\xff\xff\xff\0\0\0\0";
    assert(cp::canonicalize(nested, out, ws, raw) && out == nested);
    assert(w::reset(ws)); out.resize(0, 0);
    // An object preceding its pointer; canonicalization reorders it.
    assert(cp::canonicalize("\x04\0\0\0\0\0\x01\0abcdefgh\xf8\xff\xff\xff\x01\0\0\0", out, ws, raw));
    assert(out == "\0\0\0\0\0\0\x01\0\0\0\0\0\x01\0\0\0abcdefgh");
    assert(w::reset(ws)); out.resize(0, 0);
    assert(cp::canonicalize("\x04\0\0\0\0\0\0\0abcdefgh", out, ws, raw));
    assert(out == "\xfc\xff\xff\xff\0\0\0\0");
    assert(w::reset(ws)); out.resize(0, 0);
    assert(cp::canonicalize("\x01\0\0\0\x19\0\0\0\xffabcdefg", out, ws, raw));
    assert(out == "\x01\0\0\0\x19\0\0\0\x07\0\0\0\0\0\0\0");
    assert(w::reset(ws)); out.resize(0, 0);
    var b = cp::Builder {};
    assert(cp::begin(b, ws, raw));
    assert(cp::set_capability(b, cp::root_slot(b), 0xFFFFFFFF, ws) && cp::finish(b, out, ws));
    assert(out == "\x03\0\0\0\xff\xff\xff\xff");
    assert(w::reset(ws));
    assert(!cp::canonicalize("\x03\0\0\0\xff\xff\xff\xff", out, ws, raw));
    assert(ws.error.category == e::Category.UnsupportedCapability && out.len == 8 && ws.accounting.result_bytes == 0);
    assert(w::reset(ws));
    assert(cp::reencode("\x03\0\0\0\xff\xff\xff\xff", out, ws, raw, raw));
    assert(out.len == 16 && ws.accounting.result_bytes == 8 && ws.accounting.output_bytes == 8);
    // Cyclic pointer: either independent bound must stop traversal.
    for pass in 2 {
        assert(w::reset(ws));
        var options = raw;
        if pass == 0 { options.traversal_words = 3; } else { ws.limits.depth = 4; }
        assert(!cp::canonicalize("\xfc\xff\xff\xff\0\0\x01\0", out, ws, options));
        assert(ws.error.category == e::Category.LimitExceeded && out.len == 16 && ws.accounting.scratch_bytes == 0);
    }
}
fn stream_errors() {
    let opts = cp::Options { packed: true };
    var stream = cp::Stream {};
    var ws = w::DecodeWorkspace {};
    let packed: const u8[:] = "\x10\x01\0\0";
    assert(cp::begin(stream, ws, opts));
    let result = cp::feed(stream, "\x10\x01\0\0\x10\x01\0\0", false, ws);
    assert(result.status == cp::Status.ValueComplete && result.consumed == 4);
    assert(cp::discard(stream, ws));
    assert(w::reset(ws) && cp::begin(stream, ws, opts));
    let partial = cp::feed(stream, packed[..3], false, ws);
    assert(partial.status == cp::Status.NeedInput && ws.accounting.scratch_bytes == 8);
    assert(!cp::cancel(stream, ws) && ws.state == m::State.Cancelled && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws) && cp::begin(stream, ws, opts));
    let suspended = cp::feed(stream, packed[..3], false, ws);
    assert(suspended.status == cp::Status.NeedInput && stream.bytes.len == 8);
    ws.limits.scratch_bytes = 7;
    let inconsistent = cp::feed(stream, packed[3..], true, ws);
    assert(inconsistent.status == cp::Status.Error && inconsistent.consumed == 0 && ws.error.category == e::Category.APIState);
    assert(stream.bytes.len == 0 && ws.accounting.scratch_bytes == 0 && ws.accounting.scratch_components.byte_spool == 0);
    // Switching from framed to raw must not complete a truncated message,
    // nor can a suspended literal be resumed as a packed run.
    ws.limits = m::Limits {};
    for pass in 2 {
        assert(w::reset(ws) && cp::begin(stream, ws));
        let head = cp::feed(stream, "\0\0\0\0\x02\0\0\0", false, ws);
        assert(head.status == cp::Status.NeedInput);
        if pass == 0 { stream.options.raw = true; } else { stream.options.packed = true; }
        let changed = cp::feed(stream, "\0\0\0\0\0\0\0\0", true, ws);
        assert(changed.status == cp::Status.Error && changed.consumed == 0 && ws.error.category == e::Category.APIState);
        assert(stream.bytes.len == 0 && ws.accounting.scratch_bytes == 0);
    }
    assert(w::reset(ws) && cp::unpack(stream, packed, ws, opts));
    stream.options.raw = true;
    var r = cp::Reader { input: stream.bytes };
    assert(!cp::open_stream(r, stream, ws) && ws.error.category == e::Category.APIState);
    assert(cp::discard(stream, ws) && ws.accounting.scratch_bytes == 0);
    for i in packed.len {
        assert(w::reset(ws));
        assert(!cp::unpack(stream, packed[..i], ws, opts));
        assert(ws.error.category == e::Category.UnexpectedEnd && stream.bytes.len == 0 && ws.accounting.scratch_bytes == 0);
    }
    let malformed: const u8[:][3] = ["\x10\x01\0\x01", "\x10\x01\xffabcdefgh\x01", "\x10\x01\0\0x"];
    for bytes in malformed {
        assert(w::reset(ws));
        assert(!cp::unpack(stream, bytes, ws, opts));
        assert(ws.error.category == e::Category.Syntax && stream.bytes.len == 0 && ws.accounting.scratch_bytes == 0);
    }
    assert(w::reset(ws));
    ws.limits.scratch_bytes = 15;
    assert(!cp::unpack(stream, packed, ws, opts));
    assert(ws.error.category == e::Category.LimitExceeded && ws.accounting.scratch_bytes == 0);
}
fn adversarial() {
    var ws = w::DecodeWorkspace {};
    let invalid_text: const u8[:][2] = ["\x01\0\0\0\x12\0\0\0ab\0\0\0\0\0\0", "\x01\0\0\0\x12\0\0\0\xff\0\0\0\0\0\0\0"];
    for input in invalid_text {
        assert(w::reset(ws));
        var r = cp::Reader { input: input };
        assert(cp::open(r, ws, cp::Options { raw: true }));
        let list, ok = cp::root(r, ws);
        let text, valid = cp::blob(r, list, true, ws);
        assert(ok && !valid && ws.error.category == e::Category.InvalidText);
        assert(cp::close(r, ws));
    }
    // Data access must not borrow bytes from the next segment even when
    // both segments occupy one contiguous frame.
    let frame: const u8[:] = "\x01\0\0\0\x02\0\0\0\x01\0\0\0\0\0\0\0\x01\0\0\0\x42\0\0\0abcdefghABCDEFGH";
    for pass in 2 {
        assert(w::reset(ws));
        var r = cp::Reader { input: frame };
        assert(cp::open(r, ws));
        let list, read = cp::root(r, ws);
        assert(read && cp::accepts_list(cp::T_VOID, list));
        var extended = list;
        extended.count++;
        if pass == 0 {
            let data, ok = cp::blob(r, extended, false, ws);
            assert(!ok && data.len == 0 && ws.error.category == e::Category.TypeMismatch);
        } else {
            let data, ok = cp::list_bits(r, extended, 8, 8, ws);
            assert(!ok && ws.error.category == e::Category.APIState);
        }
        assert(cp::close(r, ws));
    }
    // Two-word landing pad with a non-far first word, an illegal second
    // double-far hop, and a direct target beyond its segment respectively.
    let raw = cp::Options { raw: true };
    reject_root("\x0e\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0", e::Category.Syntax, raw);
    reject_root("\x0e\0\0\0\0\0\0\0\x06\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0", e::Category.Syntax, raw);
    reject_root("\x0e\0\0\0\0\0\0\0\x22\0\0\0\0\0\0\0\0\0\0\0\0\0\0\0", e::Category.Syntax, raw);
}
fn atomic_output() {
    let input: const u8[:] = "\x10\x02\x10\x01\xffabcdefgh\0";
    let options = cp::Options { packed: true };
    var out: u8[>..<] = [0xAB];
    var ws = w::DecodeWorkspace {};
    assert(w::configure_test_failure(ws, m::TestFailureMode.Observe));
    assert(cp::canonicalize(input, out, ws, options, true));
    assert(out.len == 25 && ws.accounting.result_bytes == 24 && ws.accounting.scratch_bytes == 0);
    let count = ws.test_failure_plan.admissions;
    out.resize(1, 0);
    for i in count {
        assert(w::reset(ws));
        assert(w::configure_test_failure(ws, m::TestFailureMode.FailAt, i + 1));
        assert(!cp::canonicalize(input, out, ws, options, true));
        assert(ws.test_failure_plan.fired && ws.error.category == e::Category.LimitExceeded);
        assert(out == "\xab" && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    }
    assert(w::reset(ws));
    assert(w::configure_test_cancellation(ws, 12));
    assert(!cp::canonicalize(input, out, ws, options));
    assert(ws.state == m::State.Cancelled && out == "\xab" && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws));
    ws.limits.result_bytes = 23;
    assert(!cp::canonicalize(input, out, ws, options, true));
    assert(ws.error.category == e::Category.LimitExceeded && ws.accounting.peak_result_bytes == 8);
    assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0 && out == "\xab");
}
fn main() {
    malformed();
    schema_fields();
    nested_defaults();
    typed_floats();
    pointer_rules();
    stream_errors();
    adversarial();
    atomic_output();
    var canonical: u8[>..<] = [];
    framing(cp::Options {}, canonical);
    framing(cp::Options { packed: true }, canonical);
    framing(cp::Options { segment_words: 1 }, canonical);
    framing(cp::Options { segment_words: 1, double_far: true, packed: true }, canonical);
    print("Cap'n Proto checks passed");
}
