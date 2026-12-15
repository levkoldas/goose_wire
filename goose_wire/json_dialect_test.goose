import std;
import model;
import error;
import workspace;
import tape;
import json_format;
import json_dialect;
namespace d = goose_wire_json_dialect;
namespace j = goose_wire_json;
namespace t = goose_wire_tape;
namespace w = goose_wire_workspace;
namespace m = goose_wire_model;
namespace e = goose_wire_error;

let JSONC = d::Options { format: m::Format.JSONC };
let TRAILING = d::Options { format: m::Format.JSONC, allow_trailing_comma: true };

fn clean(doc: t::DocumentOwner&, ws: w::DecodeWorkspace&) {
    assert(!doc.published && doc.tokens.len == 0 && doc.spans.len == 0 && doc.bytes.len == 0);
    assert(ws.frames.len == 0 && ws.indices.len == 0 && ws.accounting.scratch_bytes == 0);
    assert(ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
    assert(ws.accounting.result_components.decoded_text == 0);
}
fn render(input: const u8[:], expected: const u8[:], options: d::Options = d::Options {}) {
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    assert(d::parse_document(input, doc, ws, options));
    assert(doc.domain == m::Domain.Wire && doc.format == options.format && doc.published);
    assert(doc.source_length == input.len as u64 && ws.accounting.input_bytes == doc.source_length);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == doc.billed_bytes);
    assert(w::reset(ws));
    var out: u8[>..<] = "prefix";
    assert(d::write_value(t::root(doc), out, ws, options));
    assert(out[6..] == expected && ws.accounting.output_bytes == expected.len as u64);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == ws.accounting.output_bytes);
    assert(w::reset(ws) && d::parse_document(out[6..], doc, ws, options));
}
fn reject(input: const u8[:], options: d::Options, category: e::Category, offset: u64) {
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    assert(!d::parse_document(input, doc, ws, options));
    assert(ws.error.category == category && ws.error.offset == offset && ws.error.format == options.format);
    clean(doc, ws);
    assert(w::reset(ws));
    var p = d::Parser {};
    assert(d::begin(p, doc, ws, options));
    for i in input.len {
        let step = d::feed(p, input[i..i + 1], false, doc, ws);
        if step.status == j::Status.Error { break; }
        assert(step.status == j::Status.NeedInput && step.consumed == 1 && !doc.published);
    }
    assert(d::feed(p, "", true, doc, ws).status == j::Status.Error);
    assert(ws.error.category == category && ws.error.offset == offset);
    clean(doc, ws);
}
fn split(input: const u8[:], expected: const u8[:], options: d::Options) {
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    var p = d::Parser {};
    var out: u8[>..<] = [];
    for i in input.len + 1 {
        assert(d::begin(p, doc, ws, options));
        let a = d::feed(p, input[..i], false, doc, ws);
        assert(a.status == j::Status.NeedInput && a.consumed == i as u64 && !doc.published);
        let b = d::feed(p, input[i..], true, doc, ws);
        assert(b.status == j::Status.ValueComplete && b.consumed == (input.len - i) as u64);
        assert(d::feed(p, "", true, doc, ws).status == j::Status.ValueComplete);
        assert(ws.accounting.input_bytes == input.len as u64 && doc.published);
        assert(w::reset(ws)); out.resize(0, 0);
        assert(d::write_value(t::root(doc), out, ws, options) && out == expected);
        assert(w::reset(ws));
    }
}
fn ranges() {
    let input = "/*✓*/ { π/*k*/ :[ -.25, +0Xf, NaN, ], 'a\\u0062': 'x', } // tail";
    let starts = [8, 10, 19, 21, 27, 33, 41, 52];
    let ends = [58, 12, 39, 25, 31, 36, 50, 55];
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    var p = d::Parser {};
    assert(d::begin(p, doc, ws));
    for i in input.len {
        var byte: u8[1] = [input[i]];
        let result = d::feed(p, byte, false, doc, ws);
        byte[0] = 0;
        assert(result.status == j::Status.NeedInput && result.consumed == 1 && !doc.published);
    }
    assert(d::feed(p, "", true, doc, ws).status == j::Status.ValueComplete);
    assert(doc.spans.len == starts.len && doc.source_length == input.len as u64);
    for span, i in doc.spans { assert(span.start == starts[i] as u64 && span.end == ends[i] as u64); }
    assert(doc.tokens[5].kind == m::F64 && doc.tokens[5].a == 0x7FF8000000000000);
    assert(w::reset(ws));
    var out: u8[>..<] = [];
    assert(d::write_value(t::ValueRef { doc, doc.epoch, 2 }, out, ws) && out == "[-0.25,15,NaN]");
    assert(w::reset(ws) && d::begin(p, doc, ws));
    assert(d::feed(p, "'a\xE2\x80\xA8\xE2\x80\xA9'", true, doc, ws).status == j::Status.ValueComplete);
    assert(p.unescaped_separators == 2 && p.first_separator == 2);
    assert(w::reset(ws)); out.resize(0, 0);
    assert(d::write_value(t::root(doc), out, ws) && out == "\"a\\u2028\\u2029\"");
    assert(ws.accounting.result_bytes == out.len as u64 && ws.accounting.output_bytes == out.len as u64);
}

// Grammar cases from https://spec.json5.org/ and the reference parser's test
// families at https://github.com/json5/json5/tree/main/test . Finite numbers
// are kept exact rather than rounded through the JavaScript Number domain.
fn conformance() {
    render("{unquoted:'value',true:null,NaN:false,default:true,__proto__:[],}",
           "{\"unquoted\":\"value\",\"true\":null,\"NaN\":false,\"default\":true,\"__proto__\":[]}");
    render("{$_:0,\\u005F$:1,π2:2,Ⅳ:3,a\\u0301:4,b\\u200C\\u200D:5,𐀀𝟎:6,\\uD801\\uDC00:7,\\uA7DD:8}",
           "{\"$_\":0,\"_$\":1,\"π2\":2,\"Ⅳ\":3,\"á\":4,\"b\xE2\x80\x8C\xE2\x80\x8D\":5,\"𐀀𝟎\":6,\"𐐀\":7,\"\xEA\x9F\x9D\":8}");
    render("[+0,-0,-.5,+.8,0.,1.e+2,2.3e-5,1e99999,+0x0,-0X0,0xfF,-0xCAFE,0xFFFFFFFFFFFFFFFF,]",
           "[0,-0,-0.5,0.8,0.0,1.0e+2,2.3e-5,1e99999,0,-0,255,-51966,18446744073709551615]");
    render("{x:-0x123456789abcdef0123456789abcdef0123456789,y:0x00000000000000000000000000000000}",
           "{\"x\":-1662864085140938409743844499106522448980869474185,\"y\":0}");
    render("[Infinity,+Infinity,-Infinity,NaN,+NaN,-NaN]", "[Infinity,Infinity,-Infinity,NaN,NaN,-NaN]");
    render("\xEF\xBB\xBF\x0B\x0C\xC2\xA0\xE3\x80\x80//ok\xE2\x80\xA8true\xE2\x80\xA9", "true");
    render("['\\x00\\xFF\\v\\0\\q\\α\\\'\\\"\\\\', '\t\0', 'abc\\\ndef\\\rghi\\\xE2\x80\xA9j']",
           "[\"\\u0000ÿ\\u000b\\u0000qα'\\\"\\\\\",\"\\t\\u0000\",\"abcdefghij\"]");
    render("{\"a\"/* colon */: 1,// next\r\n\"b\":\"// /*ok*/\"} //done", "{\"a\":1,\"b\":\"// /*ok*/\"}", JSONC);
    render("{\"a\":[1,/**/],}", "{\"a\":[1]}", TRAILING);
    render("1//not a line break\xE2\x80\xA8false", "1", JSONC);
    render("[1,2]", "[\n  1,\n  2\n]", d::Options { pretty: true });
    split("/*☃*/{a\\u0062:'123456789\\\r\n\\xE9\\uD834\\uDD1E',𐀀:[-Infinity,+0X101,.5,1.e2,],}//ok",
          "{\"ab\":\"123456789é𝄞\",\"𐀀\":[-Infinity,257,0.5,1.0e2]}", d::Options {});
    split("{\"k\":/* block **/ [true, // line\r\nnull,\"\\u03c0\"]}", "{\"k\":[true,null,\"π\"]}", JSONC);
    split("{\\u0061\\u200C/*π*/: +0x000000000000000001,//x\xE2\x80\xA8b:'x\\\r\n\\\xE2\x80\xA9y',}",
          "{\"a\xE2\x80\x8C\":1,\"b\":\"xy\"}", d::Options {});
    split("[123456789.001234e-000123,/*c*/-.12345,+123.e789,-0.000]",
          "[123456789.001234e-000123,-0.12345,123.0e789,-0.000]", d::Options {});
    split("[123456789.001234e-000123,//c\r-0.000]", "[123456789.001234e-000123,-0.000]", JSONC);
}
fn malformed() {
    let five = d::Options {};
    for input in ["", "//empty", "/", "/*", "[1,/**", "0x", "-0X", "+.", "1e-", "-Inf", "Na", "'a\\", "'\\xA", "{x", "[1,", "'\xF0\x90"] {
        reject(input, five, e::Category.UnexpectedEnd, input.len as u64);
    }
    for input in ["+1", ".1", "NaN", "Infinity", "'str'", "\xEF\xBB\xBFtrue", "\x0Bnull", "# mode"] {
        reject(input, JSONC, e::Category.Syntax, 0);
    }
    for input in ["{unquoted:1}", "{'a':1}", "0x1", "1.e0", "-Infinity", "\"\t\""] {
        reject(input, JSONC, e::Category.Syntax, if input == "1.e0" { 2 } else { 1 });
    }
    for input in ["{0:1}", "{☃:1}", "{\\u0030:1}", "{\\u0301:1}", "{\\u200D:1}", "{\\u0021:1}", "[,,]", "{,}", "++1", "01", "-.e1", "/a", "1/ /2"] {
        reject(input, five, e::Category.Syntax, if input == "-.e1" || input == "1/ /2" { 2 } else { 1 });
    }
    reject("{a\\u002D:0}", five, e::Category.Syntax, 2);
    reject("{a:1,\\u0061:2,z:0}", five, e::Category.DuplicateField, 5);
    reject("[1,]", JSONC, e::Category.Syntax, 3);
    reject("{\"a\":1,}", JSONC, e::Category.Syntax, 7);
    reject("[1,,]", TRAILING, e::Category.Syntax, 3);
    reject("\"\\x41\"", JSONC, e::Category.Syntax, 2);
    reject("\"\\v\"", JSONC, e::Category.Syntax, 2);
    reject("'\\01'", five, e::Category.Syntax, 3);
    reject("'\\9'", five, e::Category.Syntax, 2);
    reject("'a\nb'", five, e::Category.Syntax, 2);
    reject("'\\x0G'", five, e::Category.Syntax, 4);
    reject("'\\uDC00'", five, e::Category.InvalidText, 6);
    reject("'\\uD800x'", five, e::Category.InvalidText, 7);
    reject("[1/**/2]", five, e::Category.Syntax, 6);
    reject("tr/**/ue", five, e::Category.Syntax, 2);
    reject("0xg", five, e::Category.Syntax, 2);
    reject("1.2.3", five, e::Category.Syntax, 3);
    reject("0123456789", five, e::Category.Syntax, 1);
    reject("-0123456789", JSONC, e::Category.Syntax, 2);
    reject("12345.6789e1234.0", five, e::Category.Syntax, 15);
    reject("/*\xC0\x80*/1", JSONC, e::Category.InvalidText, 2);
    reject("true//\xED\xA0\x80", five, e::Category.InvalidText, 7);
    reject("{\xF4\x90\x80\x80:2}", five, e::Category.InvalidText, 2);
    reject("'\xE0\x80\x80'", five, e::Category.InvalidText, 2);
    reject("\"\xF0\x9F!\"", JSONC, e::Category.InvalidText, 3);
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    assert(!d::parse_document("{data:[1,'\\7']}", doc, ws));
    var pointer: u8[>..] = [];
    assert(e::json_pointer(pointer, ws.error) && pointer == "/data/1");
    for input in ["/*x*/0", "[1,]", "NaN", "{a:1}", "'str'", "+1"] {
        assert(w::reset(ws) && !j::parse_document(input, doc, ws));
        assert(ws.error.format == m::Format.JSON && ws.error.category == e::Category.Syntax);
    }
}
fn limited(input: const u8[:], limits: m::Limits) {
    var ws = w::DecodeWorkspace { limits: limits };
    var doc = t::DocumentOwner {};
    assert(!d::parse_document(input, doc, ws) && ws.error.category == e::Category.LimitExceeded);
    clean(doc, ws);
}
fn budgets() {
    limited("[[]]", m::Limits { depth: 1 });
    limited("[1,2]", m::Limits { elements: 1 });
    limited("{a:1,b:2}", m::Limits { members: 1 });
    limited("{a:1}", m::Limits { key_work: 0 });
    limited("'\\u00E9'", m::Limits { string_bytes: 1 });
    limited("{abcdefghijkl:0}", m::Limits { string_bytes: 3 });
    limited("+0x001", m::Limits { numeric_bytes: 5 });
    limited("Infinity", m::Limits { numeric_bytes: 7 });
    limited("0xffffffffffffffff", m::Limits { numeric_bytes: 18 });
    limited("[1]", m::Limits { result_bytes: 96 });
    limited("0x10000000000000000", m::Limits { scratch_bytes: 0 });
    limited("true//hi", m::Limits { input_bytes: 7 });
    limited("/*abcdef*/0", m::Limits { work: 5 });
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    var p = d::Parser {};
    ws.limits.numeric_bytes = 5;
    let prefixes: u64[5] = [5, 5, 5, 6, 6];
    for input, k in ["-.123", "1.e23", ".1234", "+1234567", "12345678"] {
        for i in input.len + 1 {
            assert(d::begin(p, doc, ws));
            var step = d::feed(p, input[..i], false, doc, ws);
            if step.status == j::Status.NeedInput { step = d::feed(p, input[i..], false, doc, ws); }
            assert(step.status == j::Status.Error && ws.error.category == e::Category.LimitExceeded);
            assert(ws.accounting.input_bytes == prefixes[k] && ws.error.offset == prefixes[k] - 1);
            clean(doc, ws);
            assert(w::reset(ws));
        }
    }
    assert(d::parse_document("[+.123,1.e2,12345]", doc, ws) && doc.bytes == "0.1231.0e212345");
    assert(w::reset(ws)); ws.limits = m::Limits {};
    assert(d::begin(p, doc, ws));
    assert(d::feed(p, "{a:1,", false, doc, ws).status == j::Status.NeedInput);
    ws.cancelled = true;
    assert(d::feed(p, "}", true, doc, ws).status == j::Status.Error && ws.error.category == e::Category.Cancelled);
    clean(doc, ws);
    assert(w::reset(ws) && d::begin(p, doc, ws, JSONC));
    assert(d::feed(p, "[1,", false, doc, ws).status == j::Status.NeedInput);
    p.options.allow_trailing_comma = true;
    assert(d::feed(p, "]", true, doc, ws).status == j::Status.Error && ws.error.category == e::Category.APIState);
    clean(doc, ws);
    assert(w::reset(ws) && d::begin(p, doc, ws, JSONC));
    assert(d::feed(p, "1", true, doc, ws).status == j::Status.ValueComplete);
    let published = t::root(doc);
    p.options.allow_trailing_comma = true;
    assert(d::feed(p, "", true, doc, ws).status == j::Status.Error && ws.error.category == e::Category.APIState);
    assert(t::valid(published));
    assert(w::reset(ws) && d::begin(p, doc, ws));
    var copy = p;
    assert(d::feed(p, "{k:'\xE2", false, doc, ws).status == j::Status.NeedInput);
    assert(d::feed(copy, "0", true, doc, ws).status == j::Status.Error && ws.error.category == e::Category.APIState);
    clean(doc, ws);
    assert(w::reset(ws) && d::parse_document("{n:1,s:'ok',f:NaN}", doc, ws));
    var out: u8[>..<] = "prefix";
    assert(w::reset(ws) && !d::write_value(t::root(doc), out, ws, JSONC));
    assert(ws.error.category == e::Category.Range && out == "prefix" && ws.accounting.result_bytes == 0);
    assert(w::reset(ws) && w::reserve_result(ws, 31, 0));
    assert(!d::write_value(t::root(doc), out, ws, JSONC));
    assert(ws.error.category == e::Category.Range && out == "prefix" && ws.accounting.result_bytes == 31);
    assert(ws.accounting.peak_result_bytes > 31 && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws)); ws.limits.numeric_bytes = 2;
    assert(!d::write_value(t::root(doc), out, ws) && out == "prefix" && ws.error.category == e::Category.LimitExceeded);
    ws.limits = m::Limits {};
    assert(w::reset(ws)); ws.limits.result_bytes = 6;
    assert(!d::write_value(t::root(doc), out, ws) && out == "prefix");
    assert(ws.error.category == e::Category.LimitExceeded && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    assert(w::reset(ws)); ws.limits = m::Limits { output_bytes: 6 };
    assert(!d::write_value(t::root(doc), out, ws) && out == "prefix" && ws.accounting.result_bytes == 0);
    assert(w::reset(ws)); ws.limits = m::Limits {};
    assert(w::configure_test_cancellation(ws, 3));
    assert(!d::write_value(t::root(doc), out, ws) && out == "prefix" && ws.error.category == e::Category.Cancelled);
    assert(w::reset(ws) && d::write_value(t::root(doc), out, ws));
    assert(out == "prefix{\"n\":1,\"s\":\"ok\",\"f\":NaN}");
    assert(w::reset(ws)); ws.limits = m::Limits { scratch_bytes: 0 };
    assert(d::parse_document("-0x00000000000000000FFFFFFFFFFFFFFFF", doc, ws));
    assert(doc.bytes == "-18446744073709551615");
}
fn model_output() {
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    assert(w::begin(ws, m::Format.Model, ws.limits, 0) && t::begin(doc, ws, m::Domain.Model, 0));
    assert(t::append(doc, ws, m::Token { kind: m::STRUCT, next: 5, c: 2 }));
    assert(t::append(doc, ws, m::Token { kind: m::TEXT, next: 2, b: 1 }));
    assert(t::append(doc, ws, m::Token { kind: m::F32, next: 3, a: 0xFF800000 }));
    assert(t::append(doc, ws, m::Token { kind: m::TEXT, next: 4, a: 1, b: 1 }));
    assert(t::append(doc, ws, m::Token { kind: m::F16, next: 5, a: 0x7E00 }));
    assert(t::append_bytes(doc, ws, "xy", 0) && t::finalize(doc, ws));
    var out: u8[>..<] = [];
    assert(w::reset(ws) && !j::write_document(doc, out, ws) && ws.error.category == e::Category.Range && out.len == 0);
    assert(w::reset(ws) && d::write_value(t::root(doc), out, ws));
    assert(out == "{\"x\":-Infinity,\"y\":NaN}");
    assert(w::reset(ws) && w::configure_test_failure(ws, m::TestFailureMode.FailAt, 1));
    assert(!d::parse_document("0", doc, ws) && ws.test_failure_plan.fired);
    clean(doc, ws);
    assert(w::reset(ws));
    doc.epoch = 0xFFFFFFFFFFFFFFFE;
    assert(!d::parse_document("'last'", doc, ws) && doc.retired && ws.error.category == e::Category.APIState);
    clean(doc, ws);
}
fn variant_limits() {
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    assert(w::begin(ws, m::Format.Model, ws.limits, 0) && t::begin(doc, ws, m::Domain.Model, 0));
    assert(t::append(doc, ws, m::Token { kind: m::VARIANT_NEWTYPE, next: 2, c: 1 }));
    assert(t::append(doc, ws, m::Token { kind: m::UNIT, next: 2 }));
    assert(t::append_bytes(doc, ws, "x", 0) && t::annotate(doc, ws, t::Annotation { token: 0, variant_length: 1 }));
    assert(t::finalize(doc, ws));
    for options in [d::Options {}, JSONC] {
        var out: u8[>..<] = "p";
        assert(w::reset(ws)); ws.limits.members = 0;
        assert(!d::write_value(t::root(doc), out, ws, options));
        assert(ws.error.category == e::Category.LimitExceeded && out == "p" && ws.accounting.result_bytes == 0);
        assert(w::reset(ws)); ws.limits.members = 1;
        assert(d::write_value(t::root(doc), out, ws, options) && out == "p{\"x\":null}");
    }
}
fn admission_failures() {
    let input = "{k:[-0x10000000000000000,NaN,'\\u2028']}";
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    assert(w::configure_test_failure(ws, m::TestFailureMode.Observe));
    assert(d::parse_document(input, doc, ws));
    let reads = ws.test_failure_plan.admissions;
    for i in reads as i64 {
        assert(w::reset(ws) && w::configure_test_failure(ws, m::TestFailureMode.FailAt, i as u64 + 1));
        assert(!d::parse_document(input, doc, ws) && ws.test_failure_plan.fired);
        assert(ws.error.category == e::Category.LimitExceeded && ws.accounting.retained_tokens == 0);
        assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    }
    assert(w::reset(ws) && d::parse_document(input, doc, ws));
    var out: u8[>..<] = "p";
    assert(w::reset(ws) && w::configure_test_failure(ws, m::TestFailureMode.Observe));
    assert(d::write_value(t::root(doc), out, ws));
    let writes = ws.test_failure_plan.admissions;
    out.resize(1, 0);
    for i in writes as i64 {
        assert(w::reset(ws) && w::configure_test_failure(ws, m::TestFailureMode.FailAt, i as u64 + 1));
        assert(!d::write_value(t::root(doc), out, ws) && ws.test_failure_plan.fired);
        assert(ws.error.category == e::Category.LimitExceeded && out == "p");
        assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    }
}
fn main() {
    conformance(); ranges(); malformed(); budgets(); model_output(); variant_limits(); admission_failures();
    print("JSON5 and JSONC streaming grammar, exact spans, limits and output passed");
}
