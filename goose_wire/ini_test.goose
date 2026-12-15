import std;
import workspace;
import model;
import error;
import tape;
import ini;
import ini_edit;
import stream;
import json_format;
import encode;

fn roundtrip(input: const u8[:], expected: const u8[:], options: goose_wire_ini::Options = goose_wire_ini::Options {}) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_ini::parse_document(input, doc, ws, options));
    assert(doc.domain == goose_wire_model::Domain.Wire && doc.format == goose_wire_model::Format.INI);
    assert(doc.source_length == input.len as u64 && doc.spans[0].end == input.len as u64);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.input_bytes == input.len as u64);
    assert(goose_wire_workspace::reset(ws));
    var out: u8[>..<] = [];
    assert(goose_wire_ini::write_value(goose_wire_tape::root(doc), out, ws, options));
    assert(out == expected && ws.accounting.output_bytes == out.len as u64 && ws.accounting.result_bytes == out.len as u64);
    assert(ws.accounting.scratch_bytes == 0 && goose_wire_workspace::reset(ws));
    var again = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_ini::parse_document(out, again, ws, options));
    assert(doc.tokens == again.tokens && doc.bytes == again.bytes);
}
fn reject(input: const u8[:], category: goose_wire_error::Category, options: goose_wire_ini::Options = goose_wire_ini::Options {},
          limits: goose_wire_model::Limits = goose_wire_model::Limits {}) {
    var ws = goose_wire_workspace::DecodeWorkspace { limits: limits };
    var doc = goose_wire_tape::DocumentOwner {};
    assert(!goose_wire_ini::parse_document(input, doc, ws, options));
    assert(!doc.published && ws.error.category == category && ws.error.format == goose_wire_model::Format.INI);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
}
fn dialects() {
    roundtrip("", "");
    roundtrip("\xEF\xBB\xBF# title\r\n; ignored\n   [user.name] ;ok\n nick = Ada\t# note\r\n url=https://example.org/p#abc\ncolor=#ffeedd\n[empty]",
        "[user.name]\nnick=Ada\nurl=https://example.org/p#abc\ncolor=\"#ffeedd\"\n[empty]\n");
    roundtrip("\";x=y\"=\"a\\n\\t\\r\\u0000\\\"\\\\b\"\n[\"a]b\"]\nx=\"\\uD83D\\uDE00\"\nfoo= ; note", "\";x=y\"=\"a\\n\\t\\r\\u0000\\\"\\\\b\"\n[\"a]b\"]\nx=\xF0\x9F\x98\x80\nfoo=\n");
    roundtrip("A=1\na=false\nX=0\nY=true\nn=null\ns=\"true\"\nneg=-0\nexp=-0.123e+4\nlarge=184467440737095516160\nzeros=007\nversion=1.2.3\nplus=+7\n",
        "A=1\na=false\nX=0\nY=true\nn=null\ns=\"true\"\nneg=-0\nexp=-0.123e+4\nlarge=184467440737095516160\nzeros=007\nversion=1.2.3\nplus=+7\n");
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_ini::parse_document("n=-7.60e3\nx=\"-1\"\ny=false\nz=null\nid=001\nv=1.2.3\nq=\" # \"", doc, ws));
    assert(doc.tokens[2].kind == goose_wire_model::DECIMAL && doc.tokens[4].kind == goose_wire_model::TEXT);
    assert(doc.tokens[6].kind == goose_wire_model::BOOL && doc.tokens[6].a == 0 && doc.tokens[8].kind == goose_wire_model::NULL);
    assert(doc.tokens[10].kind == goose_wire_model::TEXT && doc.tokens[12].kind == goose_wire_model::TEXT);
    assert(doc.spans[2].start == 2 && doc.spans[2].end == 9);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_ini::parse_document("a=true", doc, ws, goose_wire_ini::Options { infer_types: false }));
    assert(doc.tokens[2].kind == goose_wire_model::TEXT);
    let ext = goose_wire_ini::Options { dialect: goose_wire_ini::Dialect.Extended, allow_no_value: true };
    roundtrip("[demo]\na: 'It''s C:\\new' ; comment\nb=\"abc\r\n  def\" # ok\nc='a\n#literal\nb'\nd=\"a\\\nb\"\nflag ; note\n",
        "[demo]\na=It's C:\\new\nb=\"abc\\n  def\"\nc=\"a\\n#literal\\nb\"\nd=ab\nflag\n", ext);
    roundtrip("a=1\n[a]\nx=2\nx=3\n[a]\nx=4", "a=1\n[a]\nx=2\nx=3\n[a]\nx=4\n",
        goose_wire_ini::Options { duplicates: goose_wire_ini::Duplicates.Preserve });
    roundtrip("x=\"1\"", "\xEF\xBB\xBFx=\"1\"\r\n", goose_wire_ini::Options { emit_bom: true, crlf: true });
    reject("[s", goose_wire_error::Category.Syntax);
    reject("[]", goose_wire_error::Category.Syntax);
    reject("[s]junk", goose_wire_error::Category.Syntax);
    reject("k", goose_wire_error::Category.Syntax);
    reject("x: 1", goose_wire_error::Category.Syntax);
    reject("=bad", goose_wire_error::Category.Syntax);
    reject("x=\"ok\"#bad", goose_wire_error::Category.Syntax);
    reject("x=\"\\x41\"", goose_wire_error::Category.Syntax);
    reject("x=\"\\ud800\"", goose_wire_error::Category.Syntax);
    reject("x=\"unterminated", goose_wire_error::Category.UnexpectedEnd);
    reject("x='unterminated\nnext", goose_wire_error::Category.UnexpectedEnd, ext);
    reject("k=\x00", goose_wire_error::Category.Syntax);
    reject("k=x\ry", goose_wire_error::Category.Syntax);
    reject(";\xFF", goose_wire_error::Category.InvalidText);
    reject("\xEF\xBB\xBFk=v", goose_wire_error::Category.Syntax, goose_wire_ini::Options { allow_bom: false });
    reject("x=1\n\"\\u0078\"=2", goose_wire_error::Category.DuplicateField);
    reject("[s]\nx=1\nx=2", goose_wire_error::Category.DuplicateField);
    reject("[s]\n[s]", goose_wire_error::Category.DuplicateField);
    reject("s=abc\n[s]", goose_wire_error::Category.DuplicateField);
}
// Independent fixture: configparser.ConfigParser(interpolation=None,
// empty_lines_in_values=False, allow_no_value=True), optionxform=str.
// read_string(input); dict(section.items()) yields the JSON below. Its
// write(space_around_delimiters=False) adds one blank line after each group.
// https://docs.python.org/3/library/configparser.html#configparser.ConfigParser
fn configparser_reference() {
    let input = "[Web Site]\r\nURL: https://example.org/p?q=1#anchor\r\nTitle = first ; keep\r\n    next line\r\n    third = part\r\n; ignored\r\nQuoted= \"true\"\r\nPath = C:\\user\\data\r\nflag\r\nempty=\r\n[Other]\r\n# comment\r\nEnabled=true";
    let options = goose_wire_ini::Options { dialect: goose_wire_ini::Dialect.RawConfig, allow_no_value: true };
    roundtrip(input, "[Web Site]\nURL=https://example.org/p?q=1#anchor\nTitle=first ; keep\n\tnext line\n\tthird = part\nQuoted=\"true\"\nPath=C:\\user\\data\nflag\nempty=\n[Other]\nEnabled=true\n", options);
    roundtrip("\n\xEF\xBB\xBFk=v\n\tmore\n[s]\n\xEF\xBB\xBFx=y",
        "\n\xEF\xBB\xBFk=v\n\tmore\n[s]\n\xEF\xBB\xBFx=y\n", options);
    roundtrip(" \xEF\xBB\xBFk=v", "\xEF\xBB\xBF\r\n\xEF\xBB\xBFk=v\r\n",
        goose_wire_ini::Options { dialect: goose_wire_ini::Dialect.RawConfig, emit_bom: true, crlf: true });
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_ini::parse_document(input, doc, ws, options));
    assert(goose_wire_workspace::reset(ws));
    var json: u8[>..] = [];
    assert(goose_wire_json::write_document(doc, json, ws));
    assert(json == "{\"Web Site\":{\"URL\":\"https://example.org/p?q=1#anchor\",\"Title\":\"first ; keep\\nnext line\\nthird = part\",\"Quoted\":\"\\\"true\\\"\",\"Path\":\"C:\\\\user\\\\data\",\"flag\":null,\"empty\":\"\"},\"Other\":{\"Enabled\":\"true\"}}");
    reject("[a]\nflag\n  continued", goose_wire_error::Category.Syntax, options);
    // A validated scope needs no new duplicate index when written.
    let distinct = "[S]\nX\nx=\nN=-0.00e+02\nT=True\n";
    assert(goose_wire_workspace::reset(ws) && goose_wire_ini::parse_document(distinct, doc, ws, options));
    assert(doc.tokens[4].kind == goose_wire_model::NULL && doc.tokens[6].kind == goose_wire_model::TEXT && doc.tokens[6].b == 0);
    assert(goose_wire_workspace::reset(ws));
    ws.limits.scratch_bytes = 0;
    var out: u8[>..<] = [];
    assert(goose_wire_ini::write_value(goose_wire_tape::root(doc), out, ws, options) && out == distinct);
    assert(goose_wire_workspace::reset(ws));
    ws.limits = goose_wire_model::Limits {};
    assert(goose_wire_ini::parse_document("x=1\nx=2", doc, ws, goose_wire_ini::Options { duplicates: goose_wire_ini::Duplicates.Preserve }));
    assert(goose_wire_workspace::reset(ws) && !goose_wire_ini::write_value(goose_wire_tape::root(doc), out, ws));
    assert(ws.error.category == goose_wire_error::Category.DuplicateField && out == distinct);
}
fn split(input: const u8[:], options: goose_wire_ini::Options) {
    var reference = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_ini::parse_document(input, reference, ws, options));
    var doc = goose_wire_tape::DocumentOwner {};
    var parser = goose_wire_ini::Parser {};
    for i in 0..(input.len + 1) {
        assert(goose_wire_workspace::reset(ws) && goose_wire_ini::begin(parser, doc, ws, options));
        let first = goose_wire_ini::feed(parser, input[..i], false, doc, ws);
        assert(first.status == goose_wire_ini::Status.NeedInput && first.consumed == i as u64 && !doc.published);
        let last = goose_wire_ini::feed(parser, input[i..], true, doc, ws);
        assert(last.status == goose_wire_ini::Status.ValueComplete && last.consumed == (input.len - i) as u64);
        assert(doc.tokens == reference.tokens && doc.spans == reference.spans && doc.bytes == reference.bytes);
        assert(ws.accounting.scratch_bytes == 0 && ws.accounting.input_bytes == input.len as u64);
    }
    assert(goose_wire_workspace::reset(ws) && goose_wire_ini::begin(parser, doc, ws, options));
    for i in input.len {
        let part = goose_wire_ini::feed(parser, input[i..i + 1], false, doc, ws);
        assert(part.status == goose_wire_ini::Status.NeedInput && part.consumed == 1);
    }
    let final = goose_wire_ini::feed(parser, "", true, doc, ws);
    assert(final.status == goose_wire_ini::Status.ValueComplete && doc.tokens == reference.tokens && doc.spans == reference.spans);
    assert(goose_wire_ini::feed(parser, "", true, doc, ws).status == goose_wire_ini::Status.ValueComplete);
    assert(goose_wire_ini::feed(parser, "x=2", true, doc, ws).status == goose_wire_ini::Status.Error);
    assert(ws.error.category == goose_wire_error::Category.APIState && doc.published);
}
struct Sink { data: u8[..128] = [], fail: bool = false }
fn poll(sink: Sink&, bytes: const u8[:]) -> goose_wire_stream::SinkPoll {
    let n = min(2, bytes.len);
    sink.data.append(bytes[..n]);
    return goose_wire_stream::SinkPoll { n as u64, if sink.fail { goose_wire_stream::PollStatus.Error } else { goose_wire_stream::PollStatus.WouldBlock } };
}
fn streaming() {
    split("\xEF\xBB\xBF; top\r\nk=é\r\n[\"x]y\"]\r\na=\"\\uD83D\\uDE00\r\n; hi\" ; x\r\na2: 'it''s'", goose_wire_ini::Options { dialect: goose_wire_ini::Dialect.Extended });
    split("[abc]\nkey=value\n   continued\r\nlast=7\r\n", goose_wire_ini::Options { dialect: goose_wire_ini::Dialect.RawConfig });
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    let input = "title=world\n[host]\naddr=127.0.0.1\nport=80\n";
    assert(goose_wire_ini::parse_document(input, doc, ws));
    assert(goose_wire_workspace::reset(ws));
    var writer = goose_wire_ini::Writer {};
    var sink = Sink {};
    var lease = goose_wire_stream::SinkLease<Sink> { state: sink };
    assert(goose_wire_ini::begin_write(writer, goose_wire_tape::root(doc), ws));
    var status = goose_wire_stream::DrainStatus.NeedOutput;
    while status == goose_wire_stream::DrainStatus.NeedOutput { status = goose_wire_ini::drain(writer, doc, ws, lease, poll); }
    assert(status == goose_wire_stream::DrainStatus.Complete && sink.data == input);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0 && ws.accounting.peak_components.byte_spool == 15);
    assert(goose_wire_workspace::reset(ws));
    sink = Sink { fail: true };
    assert(goose_wire_ini::begin_write(writer, goose_wire_tape::root(doc), ws));
    assert(goose_wire_ini::drain(writer, doc, ws, lease, poll) == goose_wire_stream::DrainStatus.Error);
    assert(sink.data == "ti" && ws.error.category == goose_wire_error::Category.IO && ws.accounting.scratch_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    sink = Sink {};
    assert(goose_wire_ini::begin_write(writer, goose_wire_tape::root(doc), ws));
    assert(goose_wire_ini::drain(writer, doc, ws, lease, poll) == goose_wire_stream::DrainStatus.NeedOutput);
    assert(!goose_wire_ini::cancel(writer, ws));
    assert(ws.error.category == goose_wire_error::Category.Cancelled && ws.accounting.scratch_bytes == 0 && sink.data == "ti");
    var parser = goose_wire_ini::Parser {};
    assert(goose_wire_workspace::reset(ws) && goose_wire_ini::begin(parser, doc, ws));
    let partial = goose_wire_ini::feed(parser, "[host]\naddr=part", false, doc, ws);
    assert(partial.status == goose_wire_ini::Status.NeedInput && ws.accounting.scratch_components.byte_spool == 9);
    assert(!goose_wire_ini::cancel(parser, doc, ws));
    assert(ws.error.category == goose_wire_error::Category.Cancelled && !doc.published && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    assert(goose_wire_workspace::reset(ws) && goose_wire_ini::begin(parser, doc, ws));
    let bad = goose_wire_ini::feed(parser, "[host]\naddr=\"\\z\"", true, doc, ws);
    assert(bad.status == goose_wire_ini::Status.Error && ws.error.offset == 13);
    assert(ws.error.path.len == 2 && ws.error.path[0].excerpt == "host" && ws.error.path[1].excerpt == "addr");
}
fn edit(input: const u8[:], change: goose_wire_ini_edit::Edit, expected: const u8[:], options: goose_wire_ini::Options = goose_wire_ini::Options {}) {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var out: u8[>..<] = [];
    assert(goose_wire_ini_edit::rewrite(input, change, out, ws, options));
    assert(out == expected && ws.accounting.result_bytes == out.len as u64 && ws.accounting.scratch_bytes == 0 && ws.accounting.retained_tokens == 0);
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_workspace::reset(ws) && goose_wire_ini::parse_document(out, doc, ws, options));
}
fn editing() {
    let input = "\xEF\xBB\xBF; file\r\n[ host ] ; note\r\n  port  =  8080 \t# abc\r\ntext=\"orig\"";
    edit(input, goose_wire_ini_edit::Edit { goose_wire_ini_edit::Action.Copy }, input);
    edit(input, goose_wire_ini_edit::Edit { goose_wire_ini_edit::Action.SetTyped, "host", "port", "443" },
        "\xEF\xBB\xBF; file\r\n[ host ] ; note\r\n  port  =  443 \t# abc\r\ntext=\"orig\"");
    edit(input, goose_wire_ini_edit::Edit { goose_wire_ini_edit::Action.SetText, "host", "text", "hello\n\"x\"" },
        "\xEF\xBB\xBF; file\r\n[ host ] ; note\r\n  port  =  8080 \t# abc\r\ntext=\"hello\\n\\\"x\\\"\"");
    edit("a=  ;c\r\n", goose_wire_ini_edit::Edit { goose_wire_ini_edit::Action.SetText, "", "a", "true" }, "a=\"true\"  ;c\r\n");
    edit("[a]\nx=1\n [b]\n", goose_wire_ini_edit::Edit { goose_wire_ini_edit::Action.SetText, "a", "b", "x" }, "[a]\nx=1\nb=x\n [b]\n");
    edit("[a]\nx=1", goose_wire_ini_edit::Edit { goose_wire_ini_edit::Action.SetText, "", "k", "v" }, "k=v\n[a]\nx=1");
    edit("a=1", goose_wire_ini_edit::Edit { goose_wire_ini_edit::Action.SetTyped, "s", "x", "-1.0" }, "a=1\n[s]\nx=-1.0");
    edit("k=1\nk=2\n", goose_wire_ini_edit::Edit { goose_wire_ini_edit::Action.SetTyped, "", "k", "3" }, "k=1\nk=3\n",
        goose_wire_ini::Options { duplicates: goose_wire_ini::Duplicates.Preserve });
    edit("[a]\nk=1\n", goose_wire_ini_edit::Edit { goose_wire_ini_edit::Action.RenameKey, "a", "k", "a=b" }, "[a]\n\"a=b\"=1\n");
    edit("[ a ]\nk=1\n", goose_wire_ini_edit::Edit { goose_wire_ini_edit::Action.RenameSection, "a", "", "a]b" }, "[ \"a]b\" ]\nk=1\n");
    edit("[a]\nk=1\n;b\n", goose_wire_ini_edit::Edit { goose_wire_ini_edit::Action.RemoveKey, "a", "k" }, "[a]\n;b\n");
    edit("[a]\nk=1\n;b\n[b]\ny=2", goose_wire_ini_edit::Edit { goose_wire_ini_edit::Action.RemoveSection, "a" }, ";b\n[b]\ny=2");
    edit("[a]\n  k: x\n    old\n  y: z", goose_wire_ini_edit::Edit { goose_wire_ini_edit::Action.SetText, "a", "k", "foo\nbar" },
        "[a]\n  k: foo\n  \tbar\n  y: z", goose_wire_ini::Options { dialect: goose_wire_ini::Dialect.RawConfig });
    edit("\xEF\xBB\xBFk=v\r\n\tmore", goose_wire_ini_edit::Edit {
        goose_wire_ini_edit::Action.RenameKey, "", "k", "\xEF\xBB\xBFname" },
        "\xEF\xBB\xBF\r\n\xEF\xBB\xBFname=v\r\n\tmore", goose_wire_ini::Options { dialect: goose_wire_ini::Dialect.RawConfig });
    let preserve = goose_wire_ini::Options { duplicates: goose_wire_ini::Duplicates.Preserve };
    edit("a=one\n[a]\na=two", goose_wire_ini_edit::Edit { goose_wire_ini_edit::Action.SetText, "", "a", "global" },
        "a=global\n[a]\na=two", preserve);
    edit("a=one\n[a]\na=two\n[a]\na=three", goose_wire_ini_edit::Edit {
        goose_wire_ini_edit::Action.SetText, "a", "a", "first", goose_wire_ini_edit::Occurrence.First },
        "a=one\n[a]\na=first\n[a]\na=three", preserve);
    edit("a=x\r\n\xEF\xBB\xBFkey=2", goose_wire_ini_edit::Edit { goose_wire_ini_edit::Action.RemoveKey, "", "a" },
        "\r\n\xEF\xBB\xBFkey=2");
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var out: u8[>..<] = [];
    out.append("prefix");
    assert(!goose_wire_ini_edit::rewrite(input, goose_wire_ini_edit::Edit { goose_wire_ini_edit::Action.SetTyped, "host", "port", "1\nx=2" }, out, ws));
    assert(out == "prefix" && ws.error.category == goose_wire_error::Category.Syntax && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_ini_edit::rewrite(input, goose_wire_ini_edit::Edit { goose_wire_ini_edit::Action.RenameKey, "host", "port", "text" }, out, ws));
    assert(out == "prefix" && ws.error.category == goose_wire_error::Category.DuplicateField);
    assert(goose_wire_workspace::reset(ws) && goose_wire_workspace::reserve_result(ws, 17, 0));
    ws.limits.output_bytes = 8;
    assert(!goose_wire_ini_edit::rewrite("k=value", goose_wire_ini_edit::Edit {
        goose_wire_ini_edit::Action.SetText, "", "k", "a longer value" }, out, ws));
    assert(out == "prefix" && ws.error.category == goose_wire_error::Category.LimitExceeded);
    assert(ws.accounting.result_bytes == 17 && ws.accounting.scratch_bytes == 0);
}
fn model_writer() {
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_encode::begin(doc, ws, ws.limits));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::STRUCT, true, 3, 1));
    assert(goose_wire_encode::text(doc, ws, "net"));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::STRUCT, true, 2, 2));
    assert(goose_wire_encode::text(doc, ws, "port") && goose_wire_encode::signed(doc, ws, goose_wire_model::I32, 80));
    assert(goose_wire_encode::text(doc, ws, "enabled") && goose_wire_encode::boolean(doc, ws, true));
    assert(goose_wire_encode::end_compound(doc, ws));
    assert(goose_wire_encode::text(doc, ws, "x") && goose_wire_encode::float64(doc, ws, 0.125));
    assert(goose_wire_encode::text(doc, ws, "id") && goose_wire_encode::text(doc, ws, "123"));
    assert(goose_wire_encode::end_compound(doc, ws) && goose_wire_encode::finish(doc, ws));
    var out: u8[>..<] = [];
    assert(goose_wire_workspace::reset(ws) && goose_wire_ini::write_value(goose_wire_tape::root(doc), out, ws));
    assert(out == "x=0.125\nid=\"123\"\n[net]\nport=80\nenabled=true\n");
    assert(goose_wire_workspace::reset(ws));
    ws.limits.output_bytes = 9;
    assert(!goose_wire_ini::write_value(goose_wire_tape::root(doc), out, ws));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.accounting.result_bytes == 0 && out == "x=0.125\nid=\"123\"\n[net]\nport=80\nenabled=true\n");
    assert(goose_wire_workspace::reset(ws) && goose_wire_workspace::reserve_result(ws, 17, 0));
    assert(!goose_wire_ini::write_value(goose_wire_tape::root(doc), out, ws));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.accounting.result_bytes == 17);
    assert(goose_wire_workspace::reset(ws) && goose_wire_encode::begin(doc, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::MAP, true, 1, 0));
    assert(goose_wire_encode::text(doc, ws, "section"));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::SOME, true, 1, 0));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::MAP, true, 1, 0));
    assert(goose_wire_encode::text(doc, ws, "key"));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::NEWTYPE, true, 1, 0));
    assert(goose_wire_encode::text(doc, ws, "value"));
    for i in 4 { assert(goose_wire_encode::end_compound(doc, ws)); }
    assert(goose_wire_encode::finish(doc, ws));
    out.resize(0, 0);
    for depth in 2..4 {
        assert(goose_wire_workspace::reset(ws));
        ws.limits.depth = depth as u32;
        assert(!goose_wire_ini::write_value(goose_wire_tape::root(doc), out, ws));
        assert(ws.error.category == goose_wire_error::Category.LimitExceeded && out.len == 0 && ws.accounting.result_bytes == 0);
    }
    assert(goose_wire_workspace::reset(ws));
    ws.limits.depth = 4;
    assert(goose_wire_ini::write_value(goose_wire_tape::root(doc), out, ws));
    assert(ws.accounting.max_depth == 4 && out == "[section]\nkey=value\n");
}
fn projected_text_limits() {
    for input in ["k=true", "k=1234"] {
        var doc = goose_wire_tape::DocumentOwner {};
        var ws = goose_wire_workspace::DecodeWorkspace {};
        var out: u8[>..<] = "prefix";
        assert(goose_wire_ini::parse_document(input, doc, ws));
        ws.limits.string_bytes = 3;
        for options in [goose_wire_ini::Options { infer_types: false },
                        goose_wire_ini::Options { dialect: goose_wire_ini::Dialect.RawConfig }] {
            assert(goose_wire_workspace::reset(ws));
            assert(!goose_wire_ini::write_value(goose_wire_tape::root(doc), out, ws, options));
            assert(ws.error.category == goose_wire_error::Category.LimitExceeded && out == "prefix" && ws.accounting.result_bytes == 0);
        }
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_ini::write_value(goose_wire_tape::root(doc), out, ws));
        assert(out[6..12] == input);
    }
}
fn limits() {
    let limit = goose_wire_error::Category.LimitExceeded;
    let options = goose_wire_ini::Options {};
    reject("[x]", limit, options, goose_wire_model::Limits { depth: 1 });
    reject("[s]\nx=1\ny=2", limit, options, goose_wire_model::Limits { members: 1 });
    reject("x=\"\\u00E9\"", limit, options, goose_wire_model::Limits { string_bytes: 1 });
    reject("x=123", limit, options, goose_wire_model::Limits { numeric_bytes: 2 });
    reject("x=123", limit, options, goose_wire_model::Limits { input_bytes: 3 });
    reject("x=123", limit, options, goose_wire_model::Limits { result_bytes: 100 });
    reject("x=1\ny=2", limit, options, goose_wire_model::Limits { key_work: 0 });
    reject("[x]", limit, options, goose_wire_model::Limits { scratch_bytes: 0 });
    reject("x=1", limit, options, goose_wire_model::Limits { work: 3 });
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    assert(goose_wire_workspace::configure_test_cancellation(ws, 1));
    assert(!goose_wire_ini::parse_document("[x]\nk=v\n", doc, ws));
    assert(ws.error.category == goose_wire_error::Category.Cancelled && !doc.published && ws.accounting.result_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_workspace::configure_name_profile(ws, goose_wire_model::DynamicNameProfile.BoundedSort));
    assert(!goose_wire_ini::parse_document("a=1\nb=1\nc=1\nd=1\ne=1\nf=1\ng=1\nh=1\ni=1\na=2", doc, ws));
    assert(ws.error.category == goose_wire_error::Category.DuplicateField && ws.error.offset == 36 && ws.accounting.scratch_bytes == 0);
    assert(ws.error.path.len == 1 && ws.error.path[0].excerpt == "a");
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_ini::parse_document("[x]\na=1\na=2\n[y]\nb=3", doc, ws));
    assert(ws.error.offset == 8 && ws.error.path.len == 2 && ws.error.path[0].excerpt == "x" && ws.error.path[1].excerpt == "a");
    assert(goose_wire_workspace::reset(ws) && goose_wire_ini::parse_document("k=old", doc, ws));
    assert(goose_wire_workspace::reset(ws) && goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.FailAt, 1));
    assert(!goose_wire_ini::parse_document("k=new", doc, ws) && !doc.published && doc.tokens.len == 0);
    assert(goose_wire_workspace::reset(ws));
    doc.epoch = 0xFFFFFFFFFFFFFFFE;
    assert(!goose_wire_ini::parse_document("k=value", doc, ws));
    assert(doc.retired && ws.error.category == goose_wire_error::Category.APIState);
    assert(ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0 && ws.accounting.scratch_bytes == 0);
}
fn main() {
    dialects();
    configparser_reference();
    streaming();
    editing();
    model_writer();
    projected_text_limits();
    limits();
    print("INI dialects, configparser reference, editing, streaming, model bridge and limits passed");
}
