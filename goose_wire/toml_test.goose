import std;
import binary;
import model;
import error;
import workspace;
import tape;
import encode;
import adapters;
import toml;
import toml_scalar;
import toml_stream;
import value;
namespace m = goose_wire_model;
namespace e = goose_wire_error;
namespace w = goose_wire_workspace;
namespace t = goose_wire_tape;
namespace enc = goose_wire_encode;
namespace toml = goose_wire_toml;
namespace scalar = goose_wire_toml_scalar;
namespace stream = goose_wire_toml_stream;

fn at(doc: t::DocumentOwner&, i: u32) -> t::ValueRef { t::ValueRef { doc, doc.epoch, i } }
fn clean(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) {
    assert(!doc.published && doc.tokens.len == 0 && doc.bytes.len == 0 && doc.spans.len == 0);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
    assert(ws.accounting.result_components.decoded_text == 0 && ws.accounting.scratch_components.duplicate_indexes == 0);
    assert(ws.frames.len == 0 && ws.indices.len == 0 && ws.bytes.len == 0);
}
fn reject(input: const u8[:], category: e::Category, limits: m::Limits = m::Limits {}, options: toml::Options = toml::Options {}) {
    var ws = w::DecodeWorkspace { limits: limits };
    var doc = t::DocumentOwner {};
    assert(!toml::parse_document(input, doc, ws, options));
    assert(ws.error.category == category && ws.error.offset <= input.len as u64 && ws.error.format == m::Format.TOML);
    clean(doc, ws);
}
fn render(source: const u8[:], expected: const u8[:], inline_tables: bool = false) {
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    assert(toml::parse_document(source, doc, ws));
    assert(doc.format == m::Format.TOML && doc.domain == m::Domain.Wire && doc.source_length == source.len as u64);
    assert(doc.published && ws.accounting.result_bytes == doc.billed_bytes && ws.accounting.scratch_bytes == 0);
    assert(ws.accounting.input_bytes == source.len as u64);
    assert(w::reset(ws));
    var out: u8[>..<] = ">";
    assert(toml::write_value(t::root(doc), out, ws, toml::Options { inline_tables: inline_tables }));
    assert(out[1..] == expected && ws.accounting.output_bytes == expected.len as u64);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == expected.len as u64);
    assert(w::reset(ws) && toml::parse_document(out[1..], doc, ws));
}
fn structure() {
    render("# nothing\r\n", "");
    render("[a.b.c.d]\nx=1\n[a.b.c.empty]\n[[a.b.items]]\n[[a.b.items]]\n[a.b.items.sub.leaf]",
        "[a.b.c.d]\nx = 1\n[a.b.c.empty]\n[[a.b.items]]\n[[a.b.items]]\n[a.b.items.sub.leaf]\n");
    render("'x.y'.z = 1\n3.14159 = 'pi'\n\"x.y\".more = [true, {a.b=2, a.c=3,},]\n'' = 0",
        "\"\" = 0\n[\"x.y\"]\nz = 1\nmore = [true, {a = {b = 2, c = 3}}]\n[3]\n14159 = \"pi\"\n");
    render("[a.b.c]\n[a]\nx=2\nb.y = 3\n[a.b.d]", "a = {b = {c = {}, y = 3, d = {}}, x = 2}\n", true);
    render("[[item]]\n[item.colour]\nred=true\n[[item]]\n[[item.parts]]\nname='n'\n[[item.parts]]\n[item.parts.meta]\nv=1",
        "[[item]]\n[item.colour]\nred = true\n[[item]]\n[[item.parts]]\nname = \"n\"\n[[item.parts]]\n[item.parts.meta]\nv = 1\n");
    render("x={\r\n a = [1, # keep\r\n 2,], # test\r\n b = {\n c = 3,\n },\n}", "x = {a = [1, 2], b = {c = 3}}\n", true);
    for source in ["x=0\n'\\x78'=1\nx=2", "x=0\n\"\\u0078\"=1", "[x]\n['x']", "a.b=0\n[a]", "[a.b]\n[a]\nb.c=1",
                   "a={b={}}\na.b.x=1", "a={b.x=1,b={}}", "x=[]\n[[x]]", "x=[{}]\n[x.b]", "[a.b]\n[[a]]",
                   "[[a]]\n[a]", "[a]\n[[a]]", "[[a.b]]\n[a]\nb.c=2", "[a.b.c]\n[a]\nb.x=1\n[a.b]",
                   "[a]\nb.c=1\n[a.b.c.d]", "n=0\nn.m=1", "a={x=1,\"x\"=2}"] { reject(source, e::Category.DuplicateField); }
    for source in ["a . = 2", "x = 1 y = 2", "a\n=1", "[a] j=2", "a = [1,,]", "a={,}", "a={x=1 y=2}", "a=\ntrue",
                   "'''a''' = 2", "[ [a] ]", "[a..b]", "π=3", "x=true\r# no", "# bad\x7f", "\x00"] {
        reject(source, e::Category.Syntax);
    }
    reject("a=\"unfinished", e::Category.UnexpectedEnd);
    reject("\xEF\xBB\xBFx=1", e::Category.Syntax, m::Limits {}, toml::Options { allow_bom: false });
    reject("#\xC0\x80", e::Category.InvalidText);
}
fn strings_and_numbers() {
    render("x=\"\"\"\r\nA\\ \t\r\n\r\n B\r\nC\"\"\"\"\"\ny='''\n#\\x41'''", "x = \"AB\\nC\\\"\\\"\"\ny = \"#\\\\x41\"\n");
    render("\"\\x7f\"=\"\\e\\x00\\xE9\\u00e9\\U0001D11E\"", "\"\\x7F\" = \"\\e\\x00éé𝄞\"\n");
    render("n=[+0, -0, 0xDEAD_beef, 0o755, 0b11_10, -9223372036854775808, 0x7fff_ffff_ffff_ffff]",
           "n = [0, 0, 3735928559, 493, 14, -9223372036854775808, 9223372036854775807]\n");
    render("f=[+1_0.1_25e+0_0, 1.0e-2, -0e0, +inf,-inf,+nan,-nan]", "f = [10.125, 0.01, -0.0, inf, -inf, nan, -nan]\n");
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    assert(toml::parse_document("n=[5e-324, 1.7976931348623157e308, -1e-1000, 9007199254740993.0]", doc, ws));
    assert(doc.tokens[3].a == 1 && doc.tokens[4].a == 0x7FEFFFFFFFFFFFFF);
    assert(doc.tokens[5].a == 0x8000000000000000 && doc.tokens[6].a == binary::bits_of_f64(9007199254740992.0));
    // Only the normalized spelling occupies scratch, not the separators.
    var tight = w::DecodeWorkspace { limits: m::Limits { scratch_bytes: 9 } };
    let normalized, valid = scalar::numeric("+1_0.0_0e-0_1", tight, 0);
    assert(valid && normalized.kind == m::F64 && normalized.a == binary::bits_of_f64(1.0));
    assert(tight.accounting.scratch_bytes == 0 && tight.bytes.len == 0);
    for source in ["n=01", "n=0_1", "n=-0x1", "n=0x_1", "n=0o8", "n=0b2", "n=1.e2", "n=+e3", "n=1.2_", "n=1e_1",
                   "n=.1", "n=1e+-1", "n=1e--1", "n=+NaN", "n=TRUE", "x=\"\\/\"", "x=\"\\x7\"", "x=\"a\nb\""] {
        reject(source, e::Category.Syntax);
    }
    for source in ["n=9223372036854775808", "n=-9223372036854775809", "n=0x8000000000000000", "n=1.8e308"] {
        reject(source, e::Category.Range);
    }
    reject("x=\"\\uD800\"", e::Category.InvalidText);
    reject("x=\"\\U00110000\"", e::Category.InvalidText);
}
fn times() {
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    assert(toml::parse_document("x=[2000-02-29, 23:59, 0000-01-01t02:03:04.1234567890123400, 1979-05-27 07:32-00:00, 2017-01-01T00:59:60+01:00, '23:59']", doc, ws));
    let date, f1, a = toml::date_time(at(doc, 3), ws);
    assert(a && date.kind == scalar::DateKind.LocalDate && date.year == 2000 && date.month == 2 && date.day == 29 && f1.len == 0);
    let time, f2, b = toml::date_time(at(doc, 4), ws);
    assert(b && time.kind == scalar::DateKind.LocalTime && time.hour == 23 && time.minute == 59 && !time.has_seconds && time.second == 0);
    let local, fraction, c = toml::date_time(at(doc, 5), ws);
    assert(c && local.kind == scalar::DateKind.LocalDateTime && local.has_seconds && local.second == 4 && fraction == "1234567890123400");
    let utc, f3, d = toml::date_time(at(doc, 6), ws);
    assert(d && utc.kind == scalar::DateKind.OffsetDateTime && utc.offset_status == goose_wire_adapters::OffsetStatus.Unknown && !utc.has_seconds);
    let leap, f4, valid = toml::date_time(at(doc, 7), ws);
    assert(valid && leap.second == 60 && leap.offset_minutes == 60 && doc.tokens[8].kind == m::TEXT);
    assert(w::reset(ws));
    var out: u8[>..<] = [];
    assert(toml::write_literal(at(doc, 5), out, ws) && out == "0000-01-01t02:03:04.1234567890123400");
    for source in ["t=1900-02-29", "t=2000-02-30", "t=01:60", "t=24:00", "t=01:02.1", "t=01:02Z", "t=01:02:03.",
                   "t=2000-01-01t00:00+24:00", "t=2000-01-01 00:00+00:60", "t=2016-12-31T23:59:60-01:00", "t=2017-12-31T23:59:60Z"] {
        reject(source, e::Category.Syntax);
    }
}
fn editing() {
    let source = "\xEF\xBB\xBF# prefs\r\n[app] # group\r\n 'n'  = 0x0A  # old\r\n v = [ 1, # one\r\n  'x', ]";
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    assert(toml::parse_document(source, doc, ws, toml::Options { preserve_source: true }));
    let root = t::root(doc);
    let original, found = toml::original(root, ws);
    assert(found && original == source);
    let number = at(doc, 4);
    let word = at(doc, 8);
    let edits = [toml::Edit { number, word }, toml::Edit { word, number }];
    var out: u8[>..<] = "prefix";
    assert(w::reset(ws) && toml::write_edited(root, edits, out, ws));
    assert(out == "prefix\xEF\xBB\xBF# prefs\r\n[app] # group\r\n 'n'  = \"x\"  # old\r\n v = [ 1, # one\r\n  10, ]");
    assert(ws.accounting.result_bytes == (out.len - 6) as u64 && ws.accounting.scratch_bytes == 0);
    out.resize(6, 0);
    let changes = [toml::Change { source.len as u64, source.len as u64, "\r\nnew = true" }];
    assert(w::reset(ws) && toml::write_edited(root, changes, out, ws));
    assert(out[6..6 + source.len] == source && out[6 + source.len..] == "\r\nnew = true");
    out.resize(6, 0);
    let collision = [toml::Change { source.len as u64, source.len as u64, "\r\nn=1" }];
    assert(w::reset(ws) && !toml::write_edited(root, collision, out, ws));
    assert(ws.error.category == e::Category.DuplicateField && out == "prefix" && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    let overlap = [toml::Edit { number, word }, toml::Edit { number, word }];
    assert(w::reset(ws) && !toml::write_edited(root, overlap, out, ws));
    assert(ws.error.category == e::Category.InvalidLength && out == "prefix");
    let section = [toml::Edit { at(doc, 2), word }];
    assert(w::reset(ws) && !toml::write_edited(root, section, out, ws));
    assert(ws.error.category == e::Category.APIState && out == "prefix");
    assert(w::reset(ws) && w::reserve_result(ws, 17, 0));
    assert(!toml::write_edited(root, collision, out, ws));
    assert(ws.error.category == e::Category.DuplicateField && out == "prefix" && ws.accounting.result_bytes == 17);
    assert(w::reset(ws) && w::reserve_result(ws, 17, 0));
    ws.limits.output_bytes = 2;
    assert(!toml::write_literal(word, out, ws));
    assert(ws.error.category == e::Category.LimitExceeded && out == "prefix" && ws.accounting.result_bytes == 17);
}
fn source_replay() {
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    var out: u8[>..<] = "prefix";
    let options = toml::Options { preserve_source: true };
    let insert = [toml::Change { 0, 0, "added = 1\n" }];
    assert(toml::parse_document("answer = 'true' # keep\n", doc, ws, options));
    match goose_wire_value::materialize(t::root(doc), ws) {
        Error failed => abort(failed.error.detail),
        Value result => {
            var frozen = result.value;
            assert(w::reset(ws) && goose_wire_value::load(frozen, doc, ws, ws.limits));
            assert(w::reset(ws) && !toml::write_edited(t::root(doc), insert, out, ws));
            assert(ws.error.category == e::Category.APIState && out == "prefix" && ws.accounting.result_bytes == 0);
            assert(w::reset(ws) && toml::write_value(t::root(doc), out, ws));
            assert(out == "prefixanswer = \"true\"\n");
        },
    }
    out.resize(6, 0);
    assert(w::reset(ws) && toml::parse_document("", doc, ws, options));
    assert(w::reset(ws) && toml::write_edited(t::root(doc), insert, out, ws));
    assert(out == "prefixadded = 1\n");
}
fn model() {
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    assert(enc::begin(doc, ws, m::Limits {}));
    assert(enc::begin_compound(doc, ws, m::STRUCT, true, 3, 0));
    assert(enc::text(doc, ws, "bool") && enc::boolean(doc, ws, true));
    assert(enc::text(doc, ws, "nested") && enc::begin_compound(doc, ws, m::STRUCT, true, 1, 0));
    assert(enc::text(doc, ws, "x") && enc::signed(doc, ws, m::I32, -42) && enc::end_compound(doc, ws));
    assert(enc::text(doc, ws, "my.choice") && enc::begin_compound(doc, ws, m::SOME, true, 1, 0));
    let id = enc::position(doc);
    assert(enc::begin_compound(doc, ws, m::VARIANT_NEWTYPE, true, 1, 0));
    assert(enc::identity(doc, ws, id, "Choice", "Ratio") && enc::float64(doc, ws, 3.25));
    for i in 3 { assert(enc::end_compound(doc, ws)); }
    assert(enc::finish(doc, ws));
    var out: u8[>..<] = [];
    assert(w::reset(ws) && toml::write_value(t::root(doc), out, ws));
    assert(out == "bool = true\n\"my.choice\" = {Ratio = 3.25}\n[nested]\nx = -42\n");
    assert(w::reset(ws) && enc::begin(doc, ws, m::Limits {}));
    assert(enc::begin_compound(doc, ws, m::MAP, true, 2, 0));
    for i in 2 { assert(enc::text(doc, ws, "repeat") && enc::boolean(doc, ws, false)); }
    assert(enc::end_compound(doc, ws) && enc::finish(doc, ws));
    out.resize(0, 0);
    assert(w::reset(ws) && !toml::write_value(t::root(doc), out, ws));
    assert(ws.error.category == e::Category.DuplicateField && out.len == 0 && ws.accounting.scratch_bytes == 0);
}
fn wrapped_table() {
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    assert(enc::begin(doc, ws, ws.limits));
    for i in 96 { assert(enc::begin_compound(doc, ws, m::NEWTYPE, true, 1, 0)); }
    assert(enc::begin_compound(doc, ws, m::MAP, true, 1, 0) && enc::text(doc, ws, "x"));
    assert(enc::begin_compound(doc, ws, m::SEQUENCE, true, 64, 0));
    var expected: u8[>..] = [];
    for i in 64 {
        assert(enc::begin_compound(doc, ws, m::MAP, true, 0, 0) && enc::end_compound(doc, ws));
        expected.append("[[x]]\n");
    }
    for i in 98 { assert(enc::end_compound(doc, ws)); }
    assert(enc::finish(doc, ws) && w::reset(ws));
    ws.limits.work = 4096;
    var out: u8[>..<] = [];
    assert(toml::write_value(t::root(doc), out, ws));
    assert(out == expected && ws.accounting.max_depth == 99);
}
fn limits() {
    reject("x=1", e::Category.LimitExceeded, m::Limits { input_bytes: 2 });
    reject("x=1", e::Category.LimitExceeded, m::Limits { scratch_bytes: 1 });
    reject("x=1", e::Category.LimitExceeded, m::Limits { result_bytes: 48 });
    reject("x=1", e::Category.LimitExceeded, m::Limits { work: 1 });
    reject("x=1\ny=2", e::Category.LimitExceeded, m::Limits { key_work: 0 });
    reject("name=1", e::Category.LimitExceeded, m::Limits { key_work: 3 });
    reject("x=[1,2]", e::Category.LimitExceeded, m::Limits { elements: 1 });
    reject("[[x]]\n[[x]]", e::Category.LimitExceeded, m::Limits { elements: 1 });
    reject("x={y=1,z=2}", e::Category.LimitExceeded, m::Limits { members: 1 });
    reject("x.y.z=1", e::Category.LimitExceeded, m::Limits { depth: 2 });
    reject("[[x]]", e::Category.LimitExceeded, m::Limits { depth: 2 });
    reject("x=[[]]", e::Category.LimitExceeded, m::Limits { depth: 2 });
    reject("x=\"\\xFF\"", e::Category.LimitExceeded, m::Limits { string_bytes: 1 });
    reject("ab=0", e::Category.LimitExceeded, m::Limits { string_bytes: 1 });
    reject("n=1_0.0", e::Category.LimitExceeded, m::Limits { numeric_bytes: 4 });
    let source = "a.b = [{x=+1_0.2}, 'hello', 2000-01-01]\na.c=0";
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    assert(w::configure_test_failure(ws, m::TestFailureMode.Observe) && toml::parse_document(source, doc, ws));
    let admissions = ws.test_failure_plan.admissions;
    for i in admissions as i64 {
        assert(w::reset(ws) && w::configure_test_failure(ws, m::TestFailureMode.FailAt, i as u64 + 1));
        assert(!toml::parse_document(source, doc, ws));
        assert(ws.test_failure_plan.fired && ws.error.category == e::Category.LimitExceeded);
        clean(doc, ws);
    }
    assert(w::reset(ws) && w::configure_test_cancellation(ws, 5));
    assert(!toml::parse_document(source, doc, ws) && ws.error.category == e::Category.Cancelled);
    clean(doc, ws);
    assert(w::reset(ws) && toml::parse_document(source, doc, ws));
    var out: u8[>..<] = "prefix";
    assert(w::reset(ws) && w::configure_test_failure(ws, m::TestFailureMode.Observe));
    assert(toml::write_value(t::root(doc), out, ws));
    let writes = ws.test_failure_plan.admissions;
    out.resize(6, 0);
    for i in writes as i64 {
        assert(w::reset(ws) && w::configure_test_failure(ws, m::TestFailureMode.FailAt, i as u64 + 1));
        assert(!toml::write_value(t::root(doc), out, ws) && ws.test_failure_plan.fired);
        assert(ws.error.category == e::Category.LimitExceeded && out == "prefix");
        assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    }
    for limit in [m::Limits { output_bytes: 7 }, m::Limits { result_bytes: 7 }, m::Limits { string_bytes: 3 },
                  m::Limits { members: 1 }, m::Limits { depth: 2 }, m::Limits { elements: 2 }, m::Limits { numeric_bytes: 2 }] {
        assert(w::reset(ws)); ws.limits = limit;
        assert(!toml::write_value(t::root(doc), out, ws));
        assert(ws.error.category == e::Category.LimitExceeded && out == "prefix");
        assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    }
    assert(w::reset(ws)); ws.limits = m::Limits {};
    assert(w::configure_test_cancellation(ws, 5) && !toml::write_value(t::root(doc), out, ws));
    assert(ws.error.category == e::Category.Cancelled && out == "prefix" && ws.accounting.result_bytes == 0);
    assert(w::reset(ws) && w::reserve_result(ws, 17, 0));
    ws.limits.output_bytes = 5;
    assert(!toml::write_value(t::root(doc), out, ws));
    assert(ws.error.category == e::Category.LimitExceeded && out == "prefix" && ws.accounting.result_bytes == 17);
    assert(w::reset(ws));
    doc.epoch = 0xFFFFFFFFFFFFFFFE;
    assert(!toml::parse_document(source, doc, ws));
    assert(doc.retired && ws.error.category == e::Category.APIState);
    clean(doc, ws);
}
fn chunks() {
    let source = "\xEF\xBB\xBF# ok\r\n[[a]]\r\nk={\n x.y = [\"\"\"#\\\r\n  ''\"\"\"\"\", 'ß',],\n}\n[[a]]\nb=19:27";
    var parser = stream::Parser {};
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    for split in source.len + 1 {
        assert(stream::begin(parser, doc, ws, toml::Options { preserve_source: true }));
        let a = stream::feed(parser, source[..split], false, doc, ws);
        assert(a.status == stream::Status.NeedInput && a.consumed == split as u64 && !doc.published);
        let b = stream::feed(parser, source[split..], true, doc, ws);
        assert(b.status == stream::Status.ValueComplete && b.consumed == (source.len - split) as u64);
        assert(doc.published && ws.accounting.scratch_bytes == 0 && doc.tokens[2].c == 2);
        let kept, found = toml::original(t::root(doc), ws);
        assert(found && kept == source && w::reset(ws));
    }
    assert(stream::begin(parser, doc, ws));
    assert(stream::feed(parser, "a=1\n", false, doc, ws).status == stream::Status.NeedInput);
    assert(parser.buffer.len == 0 && ws.accounting.scratch_components.byte_spool == 0);
    assert(stream::feed(parser, "a=2\n", false, doc, ws).status == stream::Status.Error);
    assert(ws.error.category == e::Category.DuplicateField && ws.error.offset == 4);
    clean(doc, ws);
    assert(w::reset(ws) && stream::begin(parser, doc, ws));
    assert(stream::feed(parser, "q = [1,\n", false, doc, ws).status == stream::Status.NeedInput);
    ws.cancelled = true;
    assert(stream::feed(parser, "2]", true, doc, ws).status == stream::Status.Error);
    assert(ws.error.category == e::Category.Cancelled);
    clean(doc, ws);
    assert(w::reset(ws) && stream::begin(parser, doc, ws));
    assert(stream::feed(parser, "\xEF", false, doc, ws).status == stream::Status.NeedInput);
    parser.options.allow_bom = false;
    assert(stream::feed(parser, "\xBB\xBF", true, doc, ws).status == stream::Status.Error);
    assert(ws.error.category == e::Category.APIState);
    clean(doc, ws);
    assert(w::reset(ws));
    doc.epoch = 0xFFFFFFFFFFFFFFFE;
    assert(stream::begin(parser, doc, ws));
    assert(stream::feed(parser, "a='value'", true, doc, ws).status == stream::Status.Error);
    assert(doc.retired && ws.error.category == e::Category.APIState);
    clean(doc, ws);
}
fn indexed_keys() {
    var source: u8[>..] = [];
    for i in 1024 {
        source.append("servers.a_repeated_long_key_prefix_");
        format(source, i);
        source.append(" = ");
        format(source, i);
        source.push('\n');
    }
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    assert(toml::parse_document(source, doc, ws));
    assert(doc.tokens[2].c == 1024);
    for i in 1024 { assert(doc.tokens[4 + i * 2].a == i as u64); }
    source.append("servers.'a_repeated_long_key_prefix_512' = 0");
    reject(source, e::Category.DuplicateField);
}
fn main() {
    structure(); strings_and_numbers(); times(); editing(); source_replay(); model(); wrapped_table(); limits(); chunks(); indexed_keys();
}
