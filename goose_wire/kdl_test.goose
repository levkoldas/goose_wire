import std;
import kdl;
import model;
import error;
import workspace;
import tape;
import stream;
import api;
import decode;
import integer;
namespace k = goose_wire_kdl;
namespace m = goose_wire_model;
namespace t = goose_wire_tape;
namespace w = goose_wire_workspace;
namespace e = goose_wire_error;
namespace s = goose_wire_stream;

fn render(input: const u8[:], expected: const u8[:]) {
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    var out: u8[>..<] = [];
    assert(k::parse_document(input, doc, ws));
    assert(ws.state == m::State.Complete && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws));
    assert(k::write_value(t::root(doc), out, ws));
    if out != expected { print("output: ", out); }
    assert(out == expected && ws.accounting.output_bytes == out.len as u64 && ws.accounting.result_bytes == out.len as u64);
    assert(ws.state == m::State.Complete && ws.accounting.scratch_bytes == 0);
}
fn reject(input: const u8[:]) {
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    assert(!k::parse_document(input, doc, ws));
    assert(ws.error.category != e::Category.None && ws.error.offset <= input.len as u64);
    assert(!doc.published && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
}
struct Sink { bytes: u8[..256] = [] }
fn accept(sink: Sink&, data: const u8[:]) -> s::SinkPoll {
    sink.bytes.push(data[0]);
    return s::SinkPoll { 1, s::PollStatus.WouldBlock };
}
fn stream_case() {
    let source = "﻿/* a /* b */ c */ (t)α /- old #true key=##\"a\"#b\"## \\ // x\r\n  3 { child \"\"\"\r\n  café\r\n  x\\s\r\n  \"\"\" }\r\nnext \"\"";
    let expected = "(t)α #true key=\"a\\\"#b\" 3 {\n    child \"café\\nx \"\n}\nnext \"\"\n";
    for i in source.len + 1 {
        var p = k::Parser {};
        var ws = w::DecodeWorkspace {};
        var doc = t::DocumentOwner {};
        assert(k::begin(p, doc, ws, k::Options { preserve_source: i % 2 == 0 }));
        let part = k::feed(p, source[..i], false, doc, ws);
        assert(part.status == k::Status.NeedInput && part.consumed == i as u64 && !doc.published);
        let last = k::feed(p, source[i..], true, doc, ws);
        assert(last.status == k::Status.ValueComplete && doc.published && ws.accounting.scratch_bytes == 0);
        assert(ws.accounting.input_bytes == source.len as u64);
        if i % 2 == 0 {
            let raw, found = k::original(t::root(doc), ws);
            assert(found && raw == source);
        }
        var writer = k::Writer {};
        var sink = Sink {};
        var lease = s::SinkLease<Sink> { state: sink };
        assert(w::reset(ws) && k::begin_write(writer, t::root(doc), ws));
        var status = s::DrainStatus.NeedOutput;
        while status == s::DrainStatus.NeedOutput { status = k::drain(writer, doc, ws, lease, accept); }
        assert(status == s::DrainStatus.Complete && sink.bytes == expected);
        assert(ws.state == m::State.Complete && ws.accounting.scratch_bytes == 0);
    }
}
fn edit_case() {
    let source = "// heading\r\n(t)node x=1 /-gone arg x /* key */ = (v) 0x20 { b; b } // end";
    let options = k::Options { preserve_source: true };
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    assert(k::parse_document(source, doc, ws, options));
    let root = t::root(doc);
    var iter, ok = t::iterate(root, ws);
    let node, found = t::next(iter, ws);
    assert(ok && found);
    let name, named = k::name(node, ws);
    let tag, typed = k::type_name(node, ws);
    assert(named && name == "node" && typed && tag == "t");
    let value, present = k::property(node, "x", ws);
    let text, readable = t::bytes(value, ws);
    let value_tag, value_typed = k::type_name(value, ws);
    assert(present && readable && text == "32" && value_typed && value_tag == "v");
    let arg, exists = k::argument(node, 0, ws);
    let arg_text, decoded = t::bytes(arg, ws);
    assert(exists && decoded && arg_text == "arg");
    let list, has_children = k::children(node, ws);
    assert(has_children && doc.tokens[list.index].c == 2);
    var out: u8[>..<] = [];
    assert(w::reset(ws) && k::write_value(root, out, ws, options) && out == source);
    out.resize(0, 0);
    let edits = [k::Edit { value, arg }];
    assert(w::reset(ws) && k::write_edited(root, edits[..], out, ws));
    assert(out == "// heading\r\n(t)node x=1 /-gone arg x /* key */ = (v) arg { b; b } // end");
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == out.len as u64);
    out.resize(0, 0);
    let changes = [k::Change { 0, 10, "// new" }, k::Change { source.len as u64, source.len as u64, "\nlast" }];
    assert(w::reset(ws) && k::write_edited(root, changes[..], out, ws));
    assert(out == "// new\r\n(t)node x=1 /-gone arg x /* key */ = (v) 0x20 { b; b } // end\nlast");
    let bad = [k::Change { 0, 0, "}" }];
    out.resize(1, 0);
    assert(w::reset(ws) && !k::write_edited(root, bad[..], out, ws));
    assert(out == "/" && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    assert(w::reset(ws) && k::parse_model("- x=1 { y 2 }", doc, ws, options));
    let key = t::ValueRef { doc, doc.epoch, 3 };
    let duplicate = [k::Edit { key, t::ValueRef { doc, doc.epoch, 1 } }];
    assert(w::reset(ws) && w::reserve_result(ws, 17, 0));
    assert(!k::write_edited(t::root(doc), duplicate[..], out, ws));
    assert(ws.error.category == e::Category.DuplicateField && out == "/");
    assert(ws.accounting.result_bytes == 17 && ws.accounting.scratch_bytes == 0);
    let change = [k::Change { 3, 3, "z" }];
    assert(w::reset(ws) && k::write_edited(t::root(doc), change[..], out, ws));
    assert(out == "/- xz=1 { y 2 }" && ws.accounting.scratch_bytes == 0);
    out.resize(1, 0);
    assert(w::reset(ws) && k::parse_model("root { key (t)\"\\u{2d}\" }", doc, ws, options));
    let rename = [k::Edit { t::ValueRef { doc, doc.epoch, 1 }, t::ValueRef { doc, doc.epoch, 2 } }];
    assert(w::reset(ws) && !k::write_edited(t::root(doc), rename[..], out, ws));
    assert(ws.error.category == e::Category.TypeMismatch && out == "/");
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    let reshape = [k::Change { 7, 10, "-" }];
    assert(w::reset(ws) && k::write_edited(t::root(doc), reshape[..], out, ws));
    assert(out == "/root { - (t)\"\\u{2d}\" }");
    out.resize(0, 0);
    assert(w::reset(ws) && k::parse_model("(object)root { key (t)\"\\u{2d}\" }", doc, ws, options));
    let safe = [k::Edit { t::ValueRef { doc, doc.epoch, 1 }, t::ValueRef { doc, doc.epoch, 2 } }];
    assert(w::reset(ws) && k::write_edited(t::root(doc), safe[..], out, ws));
    assert(out == "(object)root { - (t)\"\\u{2d}\" }");
}
fn shadowed_properties() {
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    let input = "node 雪=first arg \"\\u{96ea}\"=\"true\" tail { child 雪=#false }";
    assert(k::parse_document(input, doc, ws));
    var out: u8[>..<] = [];
    assert(w::reset(ws) && k::write_value(t::root(doc), out, ws));
    assert(w::reset(ws) && k::parse_document(out, doc, ws));
    // Enough for the visible key, but not its shadowed spelling.
    ws.limits.key_work = 3;
    let node = t::ValueRef { doc, doc.epoch, 1 };
    let value, found = k::property(node, "雪", ws);
    assert(found && doc.tokens[value.index].kind == m::TEXT);
    let text, ok = t::bytes(value, ws);
    assert(ok && text == "true");
    assert(w::reset(ws));
    let missing, present = k::property(node, "missing", ws);
    assert(!present && ws.error.category == e::Category.None);
}
fn model_case() {
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    assert(w::begin(ws, m::Format.Model, ws.limits, 0) && t::begin(doc, ws, m::Domain.Model, 0));
    assert(t::append_bytes(doc, ws, "a", 0));
    assert(t::append(doc, ws, m::Token { kind: m::MAP, next: 5, c: 1 }));
    assert(t::append(doc, ws, m::Token { kind: m::TEXT, next: 2, b: 1 }));
    assert(t::append(doc, ws, m::Token { kind: m::SEQUENCE, next: 5, c: 2 }));
    assert(t::append(doc, ws, m::Token { kind: m::U128, next: 4, b: 1 }));
    assert(t::append(doc, ws, m::Token { kind: m::F32, next: 5, a: 0x80000000 }));
    assert(t::finalize(doc, ws));
    var out: u8[>..<] = [];
    assert(w::reset(ws) && k::write_value(t::root(doc), out, ws));
    assert(out == "(object)- {\n    (array)a {\n        - 18446744073709551616\n        - -0.0\n    }\n}\n");
    var model = t::DocumentOwner {};
    assert(w::reset(ws) && k::parse_model(out, model, ws));
    assert(model.tokens[0].kind == m::MAP && model.tokens[0].c == 1 && model.tokens[0].next == 5);
    assert(model.tokens[2].kind == m::SEQUENCE && model.tokens[2].c == 2 && model.tokens[2].next == 5);
    let number, readable = t::bytes(t::ValueRef { model, model.epoch, 3 }, ws);
    let zero, exact = t::bytes(t::ValueRef { model, model.epoch, 4 }, ws);
    assert(readable && exact && number == "18446744073709551616" && zero == "-0.0");
    let span = model.spans[3];
    assert(out[(span.start as i64)..(span.end as i64)] == number);
    var reencoded: u8[>..<] = [];
    assert(w::reset(ws) && k::write_value(t::root(model), reencoded, ws) && reencoded == out);
}
enum NumberOutcome { Value { value: goose_wire_integer::UInt128 }, Error { error: e::Error } }
fn decode_number(value: t::ValueRef, ws: w::DecodeWorkspace&) -> NumberOutcome.. {
    if !w::begin(ws, value.owner.format, ws.limits, value.owner.profile) {
        return NumberOutcome.Error { error: copy(ws.error) };
    }
    let cursor, made = goose_wire_decode::make(value, ws);
    if !made { return NumberOutcome.Error { error: copy(ws.error) }; }
    assert(cursor.readable);
    let number, read = goose_wire_decode::unsigned128(cursor, ws);
    if !read || !goose_wire_decode::complete(cursor, ws) { return NumberOutcome.Error { error: copy(ws.error) }; }
    return NumberOutcome.Value { value: number };
}
fn jik_case(input: const u8[:], expected: const u8[:]) {
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    let options = k::Options { preserve_source: true };
    assert(k::parse_model(input, doc, ws, options));
    assert(doc.published && doc.format == m::Format.KDL && doc.domain == m::Domain.Model);
    assert(ws.state == m::State.Complete && ws.accounting.input_bytes == input.len as u64 && doc.source_length == input.len as u64);
    assert(ws.accounting.retained_tokens == doc.tokens.len as u64 && ws.accounting.scratch_bytes == 0);
    assert(doc.validation_flags & t::VALID_DUPLICATE_KEYS != 0 && doc.spans.len == doc.tokens.len);
    var out: u8[>..<] = [];
    assert(w::reset(ws) && k::write_value(t::root(doc), out, ws, options) && out == input);
    out.resize(0, 0);
    assert(w::reset(ws) && k::write_value(t::root(doc), out, ws, k::Options { indent: 0 }));
    assert(out == expected);
}
fn jik_values() {
    jik_case("body foo=1 qux=#true { bar 2 { - baz=3 }; code #null }",
        "(object)- {\nfoo 1\nqux #true\n(array)bar {\n- 2\n(object)- {\nbaz 3\n}\n}\ncode #null\n}\n");
    jik_case("- { - 1 }", "(array)- {\n- 1\n}\n");
    jik_case("(object)- { - 1 }", "(object)- {\n- 1\n}\n");
    jik_case("- -=1", "(object)- {\n- 1\n}\n");
    jik_case("root \"null\"=\".5\" \"1e2\"=\"\\u{feff}\\u{2066}\\u{2028}𝄞\"",
        "(object)- {\n\"null\" \".5\"\n\"1e2\" \"\\u{feff}\\u{2066}\\u{2028}𝄞\"\n}\n");
    jik_case("root { - yes; \"\" no }", "(object)- {\n- yes\n\"\" no\n}\n");
    jik_case("root 1 2 { (array)- 3; (array)-; (object)- {} }",
        "(array)- {\n- 1\n- 2\n(array)- {\n- 3\n}\n(array)- {}\n(object)- {}\n}\n");
    jik_case("/- gone; n /-discard (i64)+00_012.3_0e-999 {} // end", "- 12.30e-999\n");
    jik_case("n #inf #-inf #nan", "(array)- {\n- #inf\n- #-inf\n- #nan\n}\n");
    var parse_ws = w::DecodeWorkspace {};
    var ws = w::DecodeWorkspace {};
    match goose_wire_api::from_document_bytes<NumberOutcome..>("n 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF",
            parse_ws, ws, k::Options {}, k::parse_model, decode_number) {
        Value result => assert(result.value.hi == 0xFFFFFFFFFFFFFFFF && result.value.lo == 0xFFFFFFFFFFFFFFFF),
        Error failure => abort(failure.error.detail),
    }
    assert(parse_ws.accounting.result_bytes == 0 && parse_ws.accounting.retained_tokens == 0);
}
fn rolled_back(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) {
    assert(!doc.published && doc.tokens.len == 0 && doc.bytes.len == 0 && doc.spans.len == 0 && doc.source_length == 0);
    assert(ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0 && ws.accounting.scratch_bytes == 0);
    assert(ws.accounting.result_components.decoded_text == 0 && ws.accounting.scratch_components.decoded_text == 0);
    assert(ws.accounting.scratch_components.duplicate_indexes == 0 && ws.frames.len == 0 && ws.indices.len == 0);
}
fn reject_jik(input: const u8[:], category: e::Category, limits: m::Limits = m::Limits {}) {
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    assert(k::parse_model("- old", doc, ws));
    let old = t::root(doc);
    assert(w::reset(ws));
    ws.limits = limits;
    assert(!k::parse_model(input, doc, ws) && !t::valid(old));
    assert(ws.error.category == category && ws.error.offset <= input.len as u64);
    if category == e::Category.DuplicateField { assert(ws.error.has_token && ws.error.offset > 0); }
    rolled_back(doc, ws);
}
fn jik_failures() {
    for input in ["", "- 1; - 2", "- {}", "n", "- 1 a=2", "- a=2 1", "(object)- 1", "(array)- p=1",
                  "- 1 { item 2 }", "(array)- { item 2 }", "- { a 1; b { c } }", "n x=0xg"] {
        reject_jik(input, e::Category.Syntax);
    }
    for input in ["- x=1 x=2", "- { x 1; x 2 }", "- x=1 { \"\\u{78}\" 2 }", "(object)- { - 1; - 2 }",
                  "- { a 1 { - p=1 { p 2 } } }", "- a=1 b=2 c=3 d=4 e=5 f=6 g=7 h=8 { a 9 }"] {
        reject_jik(input, e::Category.DuplicateField);
    }
    reject_jik("- 1 2 { - 3 }", e::Category.LimitExceeded, m::Limits { elements: 2 });
    reject_jik("- a=1 { b 2 }", e::Category.LimitExceeded, m::Limits { members: 1 });
    reject_jik("- { a 1; b 2 }", e::Category.LimitExceeded, m::Limits { key_work: 0 });
    reject_jik("- { a 1 }", e::Category.LimitExceeded, m::Limits { depth: 3 });
    reject_jik("- #-inf", e::Category.LimitExceeded, m::Limits { numeric_bytes: 4 });
    let input = "(object)- a=hi { (array)b 0xFF { - #true } }";
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    assert(k::parse_model(input, doc, ws));
    let a = ws.accounting;
    reject_jik(input, e::Category.LimitExceeded, m::Limits { work: a.work - 1 });
    reject_jik(input, e::Category.LimitExceeded, m::Limits { scratch_bytes: a.peak_scratch_bytes - 1 });
    reject_jik(input, e::Category.LimitExceeded, m::Limits { result_bytes: a.result_bytes - 1 });
    assert(w::reset(ws) && w::configure_test_cancellation_probe(ws, a.cancellation_probes));
    assert(!k::parse_model(input, doc, ws) && ws.state == m::State.Cancelled);
    rolled_back(doc, ws);
}
fn limits() {
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    let source = "x (t)1 key=(z)#true { child }";
    ws.limits.depth = 3;
    assert(!k::parse_document(source, doc, ws) && ws.error.category == e::Category.LimitExceeded);
    assert(!doc.published && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws));
    ws.limits = m::Limits {};
    assert(w::configure_test_cancellation(ws, 1));
    assert(!k::parse_document("// comment only", doc, ws) && ws.error.category == e::Category.Cancelled);
    assert(w::reset(ws));
    assert(w::configure_test_cancellation_probe(ws, 20));
    assert(!k::parse_document(source, doc, ws) && ws.error.category == e::Category.Cancelled);
    assert(!doc.published && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws) && k::parse_document(source, doc, ws));
    var out: u8[>..<] = []; out.append("prefix");
    ws.limits.depth = 3;
    assert(w::reset(ws) && !k::write_value(t::root(doc), out, ws));
    assert(ws.error.category == e::Category.LimitExceeded && out == "prefix" && ws.accounting.scratch_bytes == 0);
    ws.limits = m::Limits {};
    ws.limits.output_bytes = 12;
    assert(w::reset(ws) && !k::write_value(t::root(doc), out, ws));
    assert(ws.error.category == e::Category.LimitExceeded && out == "prefix" && ws.accounting.result_bytes == 0);
    ws.limits = m::Limits { result_bytes: 20 };
    assert(w::reset(ws) && w::reserve_result(ws, 17, 0));
    assert(!k::write_value(t::root(doc), out, ws));
    assert(ws.error.category == e::Category.LimitExceeded && out == "prefix" && ws.accounting.result_bytes == 17);
    ws.limits = m::Limits {};
    assert(w::reset(ws) && k::parse_model("- x=1 y=2", doc, ws));
    ws.limits.elements = 1;
    assert(w::reset(ws) && !k::write_value(t::root(doc), out, ws));
    assert(ws.error.category == e::Category.LimitExceeded && out == "prefix" && ws.accounting.scratch_bytes == 0);
    let widths: u64[3] = [6, 5, 1];
    for input, i in ["- x=1", "- 1 2", "- 1"] {
        ws.limits = m::Limits { string_bytes: widths[i] };
        assert(w::reset(ws) && k::parse_model(input, doc, ws));
        ws.limits.string_bytes--;
        assert(w::reset(ws) && !k::write_value(t::root(doc), out, ws));
        assert(ws.error.category == e::Category.LimitExceeded && out == "prefix" && ws.accounting.result_bytes == 0);
        ws.limits.string_bytes++;
        assert(w::reset(ws) && k::write_value(t::root(doc), out, ws));
        assert(w::reset(ws) && k::parse_model(out[6..], doc, ws));
        out.resize(6, 0);
    }
    ws.limits = m::Limits {};
    assert(w::reset(ws) && w::configure_test_failure(ws, m::TestFailureMode.FailAt, 1));
    assert(!k::parse_model("- 1", doc, ws) && ws.test_failure_plan.fired);
    rolled_back(doc, ws);
    assert(w::reset(ws) && k::parse_document(source, doc, ws));
    ws.limits = m::Limits {};
    var writer = k::Writer {};
    var sink = Sink {};
    var lease = s::SinkLease<Sink> { state: sink };
    assert(w::reset(ws) && k::begin_write(writer, t::root(doc), ws));
    assert(k::drain(writer, doc, ws, lease, accept) == s::DrainStatus.NeedOutput);
    assert(!k::cancel(writer, ws) && ws.state == m::State.Cancelled && ws.accounting.scratch_bytes == 0);
    var parser = k::Parser {};
    assert(w::reset(ws) && k::begin(parser, doc, ws));
    assert(k::feed(parser, "x { child \"unfinished", false, doc, ws).status == k::Status.NeedInput);
    assert(!k::cancel(parser, doc, ws) && ws.state == m::State.Cancelled && !doc.published);
    assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
}
fn main() {
    render("", "");
    render("/-gone { foo; bar }\n(a)n /-stuff x=1 y x=(z)2 /- {gone} { b; b #null }", "(a)n x=1 y x=(z)2 {\n    b\n    b #null\n}\n");
    render("node 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFF 0o11 -0b1__1_ +00_012.3_0e-999 #inf #-inf #nan", "node 5444517870735015415413993718908291383295 9 -3 12.30e-999 #inf #-inf #nan\n");
    render("n #\"\"\"\n  x \\t\n  \"\"\"# \"\\u{200e}\\u{0}\\n\"", "n \"x \\\\t\" \"\\u{200e}\\u{0}\\n\"\n");
    render("n \"\"\"\n  a \\\nb\n \t\n  c\n  \\    \"\"\"", "n \"a b\\n\\nc\"\n");
    // KDL 2 §4: a backslash pair is one string character. Only an
    // unpaired third backslash can consume the following physical newline.
    render("n \"\"\"\n  a\\\\\n  b\n  \"\"\"", "n \"a\\\\\\nb\"\n");
    render("n \"\"\"\n  a\\\\\\\n  b\n  \"\"\"", "n \"a\\\\b\"\n");
    reject("n \"\"\"\n\\\\\n \"\"\"");
    reject("n /-foo=0xg"); reject("n 1.0e_10"); reject("a /-{} arg"); reject("a {} {}");
    reject("n (t)key=1"); reject("n a=/--1"); reject("n \\ foo"); reject("n .5");
    reject("n \"\\u{dfff}\""); reject("n \"\"\"\n a\n  \"\"\""); reject("n #\"\"\"#");
    reject("n /- /- foo"); reject("node \"raw\"#false"); reject("/* unterminated");
    let invalid: u8[2] = [0xC0, 0x80]; reject(invalid);
    stream_case();
    edit_case(); shadowed_properties(); model_case(); limits();
    jik_values(); jik_failures();
    print("KDL 2 tests passed");
}
