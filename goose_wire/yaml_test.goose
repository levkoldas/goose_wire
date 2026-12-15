import std;
import model;
import workspace;
import yaml;
import encode;
import tape;
import error;
import decode;

fn scalar_grammar() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var tree = goose_wire_yaml::Syntax {};
    var p = goose_wire_yaml::Parser { tree, ws };
    assert(goose_wire_yaml::quoted(p, "\"a\\n\\x62\\u20AC\"", 0, 0));
    assert(tree.bytes == "a\nb€");
}
fn semantic() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var buf: u8[>..<] = [];
    buf.append("a: &k [0x10, -0.5, !!binary 'YQ==', +01, -.Inf, .nan, true, NULL]\nb: *k\n");
    assert(goose_wire_yaml::parse_document(buf, doc, ws));
    assert(doc.tokens[0].c == 2 && doc.tokens[2].c == 8);
    assert(doc.tokens[5].kind == goose_wire_model::BYTES && doc.tokens[5].b == 1);
    assert(doc.tokens[7].a == 0xFFF0000000000000 && doc.tokens[8].a == 0x7FF8000000000000);
    assert(doc.tokens[9].a == 1 && doc.tokens[10].kind == goose_wire_model::NULL);
    assert(doc.tokens[12].c == 8 && doc.tokens[15].kind == goose_wire_model::BYTES);
    assert(ws.accounting.scratch_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    var out: u8[>..<] = [];
    assert(goose_wire_yaml::write_value(goose_wire_tape::root(doc), out, ws));
    assert(ws.accounting.result_bytes == out.len as u64 && ws.accounting.output_bytes == out.len as u64);
    assert(goose_wire_workspace::reset(ws));
    var again = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_yaml::parse_document(out, again, ws));
    assert(doc.bytes == again.bytes);
    ws.limits.result_bytes = 5;
    assert(goose_wire_workspace::reset(ws));
    let count = out.len;
    assert(!goose_wire_yaml::write_value(goose_wire_tape::root(doc), out, ws));
    assert(ws.accounting.result_bytes == 0 && out.len == count);
}
fn reject(s: const u8[:], category: goose_wire_error::Category, options: goose_wire_yaml::Options = goose_wire_yaml::Options {}) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(!goose_wire_yaml::parse_document(s, doc, ws, options));
    assert(ws.error.category == category);
    assert(!doc.published && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
}
fn schemas() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    let failsafe = goose_wire_yaml::Options { schema: goose_wire_yaml::Schema.Failsafe };
    assert(goose_wire_yaml::parse_document("[null, yes, true, 0x10, !!int '12']", doc, ws, failsafe));
    for i in 1..5 { assert(doc.tokens[i].kind == goose_wire_model::TEXT); }
    assert(doc.tokens[5].kind == goose_wire_model::DECIMAL);
    let json = goose_wire_yaml::Options { schema: goose_wire_yaml::Schema.JSON };
    reject("[1,foo]", goose_wire_error::Category.TypeMismatch, json);
    reject("!!int oops", goose_wire_error::Category.TypeMismatch);
    reject("!!binary 'AAA=garbage'", goose_wire_error::Category.TypeMismatch);
    reject("!!seq {}", goose_wire_error::Category.TypeMismatch);
    reject("!<!> true", goose_wire_error::Category.Syntax);
    reject("!<$:?> value", goose_wire_error::Category.Syntax);
    reject("%TAG !x! relative/\n--- !x!tag value", goose_wire_error::Category.Syntax);
    reject("{key:[1]}", goose_wire_error::Category.Syntax);
    reject("[key:{a: 1}]", goose_wire_error::Category.Syntax);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_yaml::parse_document("{\"key\":[! true, !<!local> true, !<a+1.b-c:type> 1], empty:}", doc, ws));
    assert(doc.tokens[3].kind == goose_wire_model::TEXT && doc.tokens[4].kind == goose_wire_model::TAG);
    assert(doc.tokens[6].kind == goose_wire_model::TAG && doc.tokens[9].kind == goose_wire_model::NULL);
    reject("a: 1\n'a': 2", goose_wire_error::Category.DuplicateField);
    reject("{0o17: x, 0xf: y}", goose_wire_error::Category.DuplicateField);
    reject("? [1.20, 20]\n: a\n? [12e-1, 0x14]\n: b", goose_wire_error::Category.DuplicateField);
    reject("? {x: 1, y: 2}\n: a\n? {y: 2, x: 1}\n: b", goose_wire_error::Category.DuplicateField);
    reject("&x [*x]", goose_wire_error::Category.UnsupportedCapability);
    reject("[&a [x, y], &b [*a, *a], *b]", goose_wire_error::Category.LimitExceeded, goose_wire_yaml::Options { max_alias_nodes: 8 });
    reject("*missing", goose_wire_error::Category.Syntax);
    reject("--- a\n--- b", goose_wire_error::Category.Syntax);
    reject("a: [x,\ny]", goose_wire_error::Category.Syntax);
    reject("[a, b, , c]", goose_wire_error::Category.Syntax);
    reject("a: |0\n x", goose_wire_error::Category.Syntax);
    reject("x: \"\\uD834\"", goose_wire_error::Category.Syntax);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_yaml::parse_document("{\"a\": [true, 0., -0, 1e5]}", doc, ws, json));
    assert(doc.tokens[3].kind == goose_wire_model::BOOL && doc.tokens[4].kind == goose_wire_model::DECIMAL);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_yaml::parse_document("0xffffffffffffffffffffffffffffffff", doc, ws));
    let cursor, made = goose_wire_decode::make(goose_wire_tape::root(doc), ws);
    assert(made);
    let number, valid = goose_wire_decode::unsigned128(cursor, ws);
    assert(valid && number.hi == 0xFFFFFFFFFFFFFFFF && number.lo == number.hi);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_yaml::parse_document("[\"a\x7F\", '\xC2\x80']", doc, ws));
    assert(doc.bytes == "a\x7F\xC2\x80");
    reject("a\x7F", goose_wire_error::Category.InvalidText);
    reject("a\xEF\xBB\xBF", goose_wire_error::Category.InvalidText);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_yaml::parse_document("['a\n\xEF\xBB\xBFb', \"x\\\n\xEF\xBB\xBFy\"]", doc, ws));
    assert(doc.bytes == "a \xEF\xBB\xBFbx\xEF\xBB\xBFy");
}
fn editing() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var tree = goose_wire_yaml::Syntax {};
    var edited = goose_wire_yaml::Syntax {};
    var doc = goose_wire_tape::DocumentOwner {};
    let text = "%YAML 1.2\r\n%TAG !e! tag:example.org,2026:\r\n---\r\n# greeting\r\nx: &a !e!foo%20bar 'old' # inline\r\ny: *a\r\n...\r\n";
    assert(goose_wire_yaml::parse_syntax(text, tree, ws));
    assert(tree.directives.len == 2 && !tree.directives[0].warning && tree.directives[1].kind == goose_wire_yaml::DirectiveKind.Tag);
    assert(tree.comments.len == 2 && tree.source[tree.comments[1].start..tree.comments[1].end] == "# inline");
    let n = tree.nodes[2];
    assert(tree.source[n.body..n.end] == "'old'");
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_yaml::splice(tree, goose_wire_yaml::Span { n.body, n.end }, "\"new\"", edited, ws));
    assert(tree.source == text);
    var out: u8[>..<] = [];
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_yaml::write_syntax(edited, out, ws));
    assert(out == "%YAML 1.2\r\n%TAG !e! tag:example.org,2026:\r\n---\r\n# greeting\r\nx: &a !e!foo%20bar \"new\" # inline\r\ny: *a\r\n...\r\n");
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_yaml::project(edited, 0, doc, ws));
    let tag = doc.tokens[2];
    assert(tag.kind == goose_wire_model::TAG && doc.bytes[(tag.a as i64)..((tag.a+tag.b) as i64)] == "tag:example.org,2026:foo bar");
    assert(doc.tokens[5].kind == goose_wire_model::TAG && doc.tokens[6].b == 3);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_yaml::parse_syntax("&x [*x]", tree, ws));
    assert(tree.nodes[1].target == 0);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_yaml::parse_syntax("%YAML 1.3\n%FUTURE foo # note\n--- abc", tree, ws));
    assert(tree.directives[0].warning && tree.directives[1].warning && tree.comments.len == 1);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_yaml::parse_syntax("a: &label |2-  # header\r\n  content\r\nb: *label # alias\r\n", tree, ws));
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_yaml::replace_scalar(tree, 2, "'changed'", edited, ws));
    assert(edited.source == "a: &label 'changed'  # header\r\nb: *label # alias\r\n");
    assert(goose_wire_workspace::reset(ws) && !goose_wire_yaml::replace_scalar(tree, -1, "bad", edited, ws));
    assert(!edited.published && edited.source.len == 0 && tree.published);
    assert(goose_wire_workspace::reset(ws) && goose_wire_yaml::parse_syntax("old", edited, ws));
    assert(goose_wire_workspace::reset(ws) && !goose_wire_yaml::splice(tree, goose_wire_yaml::Span { 1, 0 }, "", edited, ws));
    assert(!edited.published && edited.documents.len == 0 && tree.published);
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_yaml::replace_scalar(tree, 2, "[1, 2]", edited, ws));
    assert(!edited.published && tree.published && ws.accounting.result_bytes == 0);
    assert(goose_wire_workspace::reset(ws) && goose_wire_workspace::reserve_result(ws, 17, 0));
    assert(!goose_wire_yaml::replace_scalar(tree, 2, "!!int 2", edited, ws));
    assert(!edited.published && tree.published && ws.accounting.result_bytes == 17);
    assert(goose_wire_workspace::reset(ws) && goose_wire_workspace::reserve_result(ws, 17, 0));
    assert(!goose_wire_yaml::splice(tree, goose_wire_yaml::Span { 0, 0 }, "[", edited, ws));
    assert(!edited.published && ws.accounting.result_bytes == 17 && ws.accounting.scratch_bytes == 0);
    assert(goose_wire_workspace::reset(ws) && goose_wire_workspace::reserve_result(ws, 17, 0));
    assert(!goose_wire_yaml::parse_syntax("[a, b", edited, ws));
    assert(!edited.published && ws.accounting.result_bytes == 17 && ws.accounting.scratch_bytes == 0);
}
fn fill_empty(input: const u8[:], id: i64, replacement: const u8[:], expected: const u8[:]) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var source = goose_wire_yaml::Syntax {}; var edited = goose_wire_yaml::Syntax {};
    assert(goose_wire_yaml::parse_syntax(input, source, ws) && goose_wire_workspace::reset(ws));
    assert(goose_wire_yaml::replace_scalar(source, id, replacement, edited, ws));
    assert(source.source == input && edited.source == expected && ws.accounting.scratch_bytes == 0);
    let n = edited.nodes[id];
    assert(edited.source[n.body..n.end] == replacement);
}
fn empty_edits() {
    fill_empty("key: # note\r\nnext: 2", 2, "true", "key: true # note\r\nnext: 2");
    fill_empty("\xEF\xBB\xBF: item\nnext: 2", 1, "key", "\xEF\xBB\xBFkey: item\nnext: 2");
    fill_empty("-\n- two", 1, "'one'", "- 'one'\n- two");
    fill_empty("key: &a # note\nalias: *a", 2, "12", "key: &a 12 # note\nalias: *a");
    fill_empty("--- # first\r\n--- second", 0, "'one'", "--- 'one' # first\r\n--- second");
    fill_empty("---\n...\n", 0, "null", "--- null\n...\n");
    fill_empty("{key:, other}", 2, "1", "{key: 1, other}");
    fill_empty("{key:, other}", 4, "2", "{key:, other : 2}");
    fill_empty("? key", 2, "42", "? key\n: 42");
    fill_empty("- ? key # comment\r\n- two", 3, "1", "- ? key # comment\r\n  : 1\r\n- two");
    fill_empty("\xFF\xFEk\x00:\x00", 2, "1\x00", "\xFF\xFEk\x00:\x00 \x001\x00");
    fill_empty("\x00\x00\xFE\xFF\x00\x00\x00-", 1, "\x00\x00\x001", "\x00\x00\xFE\xFF\x00\x00\x00-\x00\x00\x00 \x00\x00\x001");
}
fn graph_limits() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var tree = goose_wire_yaml::Syntax {};
    let names = "[&a one, &b b, &c c, &d d, &e e, &f f, &g g, &h h, &i i, *a, &a two, *a, *b]";
    assert(goose_wire_yaml::parse_syntax(names, tree, ws));
    assert(tree.nodes[10].target == 1 && tree.nodes[12].target == 11 && tree.nodes[13].target == 2);
    assert(goose_wire_workspace::reset(ws) && goose_wire_yaml::project(tree, 0, doc, ws));
    assert(doc.bytes == "onebcdefghionetwotwob");
    reject("[&a a, &b b, &c c, &d d, &e e, &f f, &g g, &h h, &i i, *z, &z z]", goose_wire_error::Category.Syntax);
    assert(goose_wire_workspace::reset(ws) && goose_wire_yaml::parse_syntax("!longname x", tree, ws));
    assert(goose_wire_workspace::reset(ws) && goose_wire_yaml::project(tree, 0, doc, ws));
    var out: u8[>..<] = [];
    ws.limits.string_bytes = 2;
    assert(goose_wire_workspace::reset(ws) && !goose_wire_yaml::write_value(goose_wire_tape::root(doc), out, ws));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && out.len == 0);
    assert(goose_wire_workspace::reset(ws) && !goose_wire_yaml::project(tree, 0, doc, ws));
    assert(!doc.published && ws.error.category == goose_wire_error::Category.LimitExceeded);
    ws.limits = goose_wire_model::Limits {};
    assert(goose_wire_workspace::reset(ws) && goose_wire_yaml::parse_document("a: |+\n    \nb: ok", doc, ws));
    assert(doc.bytes == "a\nbok");
    reject("a: |\n    \n  b\n", goose_wire_error::Category.Syntax);
    assert(goose_wire_workspace::reset(ws) && goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.FailAt, 1));
    assert(!goose_wire_yaml::parse_document("null", doc, ws) && ws.test_failure_plan.fired && !doc.published);
}
fn stream_test(input: const u8[:], chunk: i64) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var stream = goose_wire_yaml::Stream {};
    var i = 0;
    var count = 0;
    loop {
        let stop = min(input.len, i + chunk);
        let r = goose_wire_yaml::feed(stream, input[i..stop], stop == input.len, doc, ws);
        i += r.consumed as i64;
        if r.status == goose_wire_yaml::Status.End { break; }
        if r.status == goose_wire_yaml::Status.Document {
            assert(doc.published && ws.accounting.scratch_bytes == 0);
            if count == 0 { assert(doc.bytes == "hi"); }
            if count == 1 { assert(doc.tokens[0].kind == goose_wire_model::NULL); }
            if count == 2 { assert(doc.bytes == "ok"); }
            count++;
            assert(goose_wire_workspace::reset(ws));
        } else { assert(r.status == goose_wire_yaml::Status.NeedInput && i == stop && stop < input.len && !doc.published); }
    }
    assert(count == 3 && i == input.len);
}
fn styles() {
    let text = "[\"foo\\nbar\\n\\n   baz\\n\", \"\\nabc\\n\\n\", \"\", \"'you'\", \"true\", \"a: b\", \"\\x00\\N\\L\\P\\uFEFF\"]";
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var parsed = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_yaml::parse_document(text, doc, ws));
    for style in [goose_wire_yaml::StringStyle.Literal, goose_wire_yaml::StringStyle.Folded, goose_wire_yaml::StringStyle.Plain, goose_wire_yaml::StringStyle.Single, goose_wire_yaml::StringStyle.Double] {
        var out: u8[>..<] = [];
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_yaml::write_value(goose_wire_tape::root(doc), out, ws, goose_wire_yaml::Options { strings: style, explicit_start: true, explicit_end: true }));
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_yaml::parse_document(out, parsed, ws));
        assert(doc.bytes == parsed.bytes && doc.tokens.len == parsed.tokens.len);
        for t, i in doc.tokens { assert(t.kind == parsed.tokens[i].kind && t.b == parsed.tokens[i].b); }
    }
}
fn whitespace_output() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var parsed = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_encode::begin(doc, ws, ws.limits));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::SEQUENCE, true, 3, 0));
    for s in [" ", "  α\n  ", "\n  \n\n"] { assert(goose_wire_encode::text(doc, ws, s)); }
    assert(goose_wire_encode::end_compound(doc, ws) && goose_wire_encode::finish(doc, ws));
    for style in [goose_wire_yaml::StringStyle.Literal, goose_wire_yaml::StringStyle.Folded] {
        var out: u8[>..<] = [];
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_yaml::write_value(goose_wire_tape::root(doc), out, ws, goose_wire_yaml::Options { strings: style }));
        assert(out == "- \" \"\n- \"  α\\n  \"\n- \"\\n  \\n\\n\"\n");
        assert(goose_wire_workspace::reset(ws) && goose_wire_yaml::parse_document(out, parsed, ws));
        assert(parsed.bytes == doc.bytes && parsed.tokens[0].c == 3);
    }
}
fn model_output() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_encode::begin(doc, ws, ws.limits));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::SEQUENCE, true, 4, 0));
    assert(goose_wire_encode::signed(doc, ws, goose_wire_model::I16, -42));
    assert(goose_wire_encode::float64(doc, ws, 1.25));
    assert(goose_wire_encode::character(doc, ws, 0x20AC));
    assert(goose_wire_encode::bytes(doc, ws, "\x00\x01\xff"));
    assert(goose_wire_encode::end_compound(doc, ws) && goose_wire_encode::finish(doc, ws));
    assert(goose_wire_workspace::reset(ws));
    var out: u8[>..<] = [];
    out.append("header");
    assert(goose_wire_yaml::write_value(goose_wire_tape::root(doc), out, ws, goose_wire_yaml::Options { layout: goose_wire_yaml::Layout.Flow }));
    assert(out == "header[-42, 1.25, \"€\", !!binary \"AAH/\"]\n");
    assert(ws.accounting.result_bytes == (out.len-6) as u64 && ws.accounting.output_bytes == ws.accounting.result_bytes);
}
fn limits() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    ws.limits.depth = 2;
    assert(!goose_wire_yaml::parse_document("[[[0]]]", doc, ws));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && !doc.published);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_workspace::configure_test_cancellation(ws, 3));
    assert(!goose_wire_yaml::parse_document("a: 'long text'\n", doc, ws));
    assert(ws.error.category == goose_wire_error::Category.Cancelled && ws.accounting.scratch_bytes == 0);
}
fn main() {
    scalar_grammar();
    semantic();
    schemas(); editing(); empty_edits(); graph_limits(); styles(); whitespace_output(); model_output(); limits();
    let input = "# intro\n%YAML 1.2\n--- hi\r\n---\n...\n--- ok";
    for n in 1..input.len+1 { stream_test(input, n); }
    stream_test("hi\n\xEF\xBB\xBF---\n\xEF\xBB\xBF--- ok", 1);
    stream_test("\xFF\xFEh\x00i\x00\n\x00-\x00-\x00-\x00\n\x00-\x00-\x00-\x00 \x00o\x00k\x00", 1);
    print("YAML syntax, schemas, graph editing, streams and native model projection passed");
}
