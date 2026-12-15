import std;
import model;
import error;
import workspace;
import tape;
import encode;
import urlencoded;

fn fixture(input: const u8[:], canonical: const u8[:], options: goose_wire_urlencoded::Options = goose_wire_urlencoded::Options {}) {
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    assert(goose_wire_urlencoded::parse_document(input, doc, ws, options));
    assert(doc.published && doc.format == goose_wire_model::Format.URLEncoded && doc.domain == goose_wire_model::Domain.Wire);
    assert(doc.tokens[0].kind == goose_wire_model::MAP && doc.tokens.len as u64 == 1 + 2 * doc.tokens[0].c);
    assert(doc.source_length == input.len as u64 && doc.spans[0] == goose_wire_tape::SourceSpan { 0, input.len as u64 });
    assert(ws.accounting.input_bytes == input.len as u64 && doc.billed_bytes == ws.accounting.result_bytes);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.max_depth == 1);
    var out: u8[>..<] = [];
    out.append("prefix:");
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_urlencoded::write_value(goose_wire_tape::root(doc), out, ws, options));
    assert(out[..7] == "prefix:" && out[7..] == canonical);
    assert(ws.accounting.output_bytes == canonical.len as u64 && ws.accounting.result_bytes == canonical.len as u64);
    var parser = goose_wire_urlencoded::Parser {};
    var other = goose_wire_tape::DocumentOwner {};
    for split in 0..(input.len + 1) {
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_urlencoded::begin(parser, other, ws, options));
        let first = goose_wire_urlencoded::feed(parser, input[..split], false, other, ws);
        assert(first.consumed == split as u64 && first.status == goose_wire_urlencoded::Status.NeedInput);
        assert(!other.published && ws.state == goose_wire_model::State.Suspended);
        let last = goose_wire_urlencoded::feed(parser, input[split..], true, other, ws);
        assert(last.consumed == (input.len - split) as u64 && last.status == goose_wire_urlencoded::Status.ValueComplete);
        assert(doc.tokens == other.tokens && doc.spans == other.spans && doc.bytes == other.bytes);
        assert(ws.accounting.result_bytes == other.billed_bytes && ws.accounting.scratch_bytes == 0);
        let work = ws.accounting.work;
        assert(goose_wire_urlencoded::feed(parser, [], true, other, ws).status == goose_wire_urlencoded::Status.ValueComplete);
        assert(ws.accounting.work == work);
    }
}
fn rejected(input: const u8[:], category: goose_wire_error::Category, offset: u64,
            options: goose_wire_urlencoded::Options = goose_wire_urlencoded::Options { mode: goose_wire_urlencoded::Mode.Strict },
            field: const u8[:] = "") {
    var p = goose_wire_urlencoded::Parser {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    for split in 0..(input.len + 1) {
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_urlencoded::begin(p, doc, ws, options));
        let first = goose_wire_urlencoded::feed(p, input[..split], false, doc, ws);
        if first.status != goose_wire_urlencoded::Status.Error {
            assert(goose_wire_urlencoded::feed(p, input[split..], true, doc, ws).status == goose_wire_urlencoded::Status.Error);
        }
        assert(ws.error.category == category && ws.error.offset == offset && ws.error.format == goose_wire_model::Format.URLEncoded);
        if category == goose_wire_error::Category.InvalidText || category == goose_wire_error::Category.Syntax {
            assert(ws.error.path.len == 1);
            if field.len != 0 {
                assert(ws.error.path[0].kind == goose_wire_error::SegmentKind.Field && ws.error.path[0].excerpt == field);
            } else if options.mode == goose_wire_urlencoded::Mode.Bytes {
                assert(ws.error.path[0].kind == goose_wire_error::SegmentKind.Key);
            }
        }
        assert(!doc.published && doc.tokens.len == 0 && doc.bytes.len == 0);
        assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
        assert(ws.accounting.result_components.decoded_text == 0);
    }
}
fn forms() {
    // WHATWG Web Platform Tests: https://github.com/web-platform-tests/wpt/blob/master/url/urlencoded-parser.any.js
    fixture("", "");
    fixture("&&&", "");
    fixture("&&=1&&a=2&a=c==&b&&", "=1&a=2&a=c%3D%3D&b=");
    fixture("=&&x+y=%2b%20*-.~_&z=a%3Db%26c", "=&x+y=%2B+*-.%7E_&z=a%3Db%26c");
    fixture("?a[]=1&a[]=2;a=b&b=%2526", "%3Fa%5B%5D=1&a%5B%5D=2%3Ba%3Db&b=%2526");
    fixture("b=%2%2af%2a&id=0&value=%", "b=%252*f*&id=0&value=%25");
    fixture("%a%41=%+%%2a&%=1&%A=%4", "%25aA=%25+%25*&%25=1&%25A=%254");
    fixture("%EF%BB%BFtest=%EF%BB%BF&%00=%ff", "%EF%BB%BFtest=%EF%BB%BF&%00=%EF%BF%BD");
    fixture("%E2%82x=%ED%A0%80&%C0%AF=%F4%90%80%80", "%EF%BF%BDx=%EF%BF%BD%EF%BF%BD%EF%BF%BD&%EF%BF%BD%EF%BF%BD=%EF%BF%BD%EF%BF%BD%EF%BF%BD%EF%BF%BD");
    fixture("a=%C2&%E0%9F%80=%E2%82", "a=%EF%BF%BD&%EF%BF%BD%EF%BF%BD%EF%BF%BD=%EF%BF%BD");
    fixture("%1%fF%fZ%%=%%2b%2", "%251%EF%BF%BD%25fZ%25%25=%25%2B%252");
    fixture("\xC3%A9=%F0\x90%80\x80&%F4%8F%BF%BF=%E2%82%AC", "%C3%A9=%F0%90%80%80&%F4%8F%BF%BF=%E2%82%AC",
        goose_wire_urlencoded::Options { mode: goose_wire_urlencoded::Mode.Strict });
    fixture("a+b=~*%20%2B", "a%2Bb=~%2A%20%2B", goose_wire_urlencoded::Options { encoding: goose_wire_urlencoded::Encoding.RFC3986 });
    let bytes = goose_wire_urlencoded::Options { mode: goose_wire_urlencoded::Mode.Bytes };
    fixture("%FF=\xC0%80+%00&a=b&%ff=x", "%FF=%C0%80+%00&a=b&%FF=x", bytes);
    let strict = goose_wire_urlencoded::Options { mode: goose_wire_urlencoded::Mode.Strict };
    rejected("a=%", goose_wire_error::Category.Syntax, 2, strict, "a");
    rejected("a=%2&other=y", goose_wire_error::Category.Syntax, 2, strict, "a");
    rejected("x%G0=1", goose_wire_error::Category.Syntax, 1, bytes);
    rejected("%FF=%x", goose_wire_error::Category.Syntax, 4, bytes);
    rejected("a=ok&x=%FF", goose_wire_error::Category.InvalidText, 7, strict, "x");
    rejected("a+b%2B=%FF", goose_wire_error::Category.InvalidText, 7, strict, "a b+");
    rejected("%ED%A0%80", goose_wire_error::Category.InvalidText, 0);
    rejected("a=%E2%82", goose_wire_error::Category.InvalidText, 2);
    rejected("a=\xF0%90x", goose_wire_error::Category.InvalidText, 2);
    let record = goose_wire_urlencoded::Options { record: true };
    fixture("id=42&empty=&active=true", "id=42&empty=&active=true", record);
    rejected("a=1&%61=2", goose_wire_error::Category.DuplicateField, 4, record);
    rejected("x+y=1&x%20y=2", goose_wire_error::Category.DuplicateField, 6, record);
    rejected("bad=%x", goose_wire_error::Category.Syntax, 4, record);
    rejected("%FF=1", goose_wire_error::Category.InvalidText, 0, record);
    var long: u8[..160] = [];
    for i in 63 { long.push('a'); }
    long.append("%C3%A9=");
    for i in 61 { long.push('z'); }
    long.append("%F0%90%80%80&k=%25");
    fixture(long, long, record);
}
fn ordered_pairs() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var p = goose_wire_urlencoded::Parser {};
    assert(goose_wire_urlencoded::begin(p, doc, ws));
    var buffer: u8[1] = [0];
    for c in "&a=1&%61=2&alone&=x&&" {
        buffer[0] = c;
        let result = goose_wire_urlencoded::feed(p, buffer, false, doc, ws);
        assert(result.status == goose_wire_urlencoded::Status.NeedInput && result.consumed == 1);
        buffer[0] = 0xFF;
    }
    assert(goose_wire_urlencoded::feed(p, [], true, doc, ws).status == goose_wire_urlencoded::Status.ValueComplete);
    assert(doc.tokens[0].c == 4 && doc.bytes == "a1a2alonex");
    assert(doc.spans[3] == goose_wire_tape::SourceSpan { 5, 8 } && doc.spans[4] == goose_wire_tape::SourceSpan { 9, 10 });
    assert(doc.spans[5] == goose_wire_tape::SourceSpan { 11, 16 } && doc.spans[6] == goose_wire_tape::SourceSpan { 16, 16 });
    assert(doc.spans[7] == goose_wire_tape::SourceSpan { 17, 17 } && doc.spans[8] == goose_wire_tape::SourceSpan { 18, 19 });
    assert(doc.decoded_text_bytes == 10 && doc.validation_flags == 3);
    var out: u8[>..<] = [];
    out.append("!");
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_urlencoded::write_value(goose_wire_tape::root(doc), out, ws, goose_wire_urlencoded::Options { record: true }));
    assert(out == "!" && ws.error.category == goose_wire_error::Category.DuplicateField && ws.error.offset == 5);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_workspace::configure_name_profile(ws, goose_wire_model::DynamicNameProfile.BoundedSort));
    assert(!goose_wire_urlencoded::parse_document("a&b&c&d&e&f&g&h&i&%63", doc, ws, goose_wire_urlencoded::Options { record: true }));
    assert(ws.error.category == goose_wire_error::Category.DuplicateField && ws.error.offset == 18 && ws.error.token == 19);
    assert(ws.indices.len == 0 && ws.accounting.scratch_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_urlencoded::parse_document("a=one", doc, ws));
    assert(goose_wire_workspace::reset(ws));
    ws.limits.scratch_bytes = 0;
    out.resize(0, 0);
    assert(goose_wire_urlencoded::write_value(goose_wire_tape::root(doc), out, ws, goose_wire_urlencoded::Options { record: true }));
    assert(out == "a=one" && ws.accounting.peak_scratch_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    ws.limits = goose_wire_model::Limits {};
    let record = goose_wire_urlencoded::Options { record: true };
    assert(goose_wire_urlencoded::parse_document("A&%61=&%2B=%2B&N=-0.00e%2B02", doc, ws, record));
    assert(goose_wire_workspace::reset(ws));
    ws.limits.scratch_bytes = 0;
    out.resize(0, 0);
    assert(goose_wire_urlencoded::write_value(goose_wire_tape::root(doc), out, ws, record));
    assert(out == "A=&a=&%2B=%2B&N=-0.00e%2B02" && ws.accounting.peak_scratch_bytes == 0);
}
fn components() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var out: u8[>..<] = [];
    assert(goose_wire_urlencoded::encode_component("AZaz09-._~* +/?&=#%\x00\xFF", out, ws));
    assert(out == "AZaz09-._~%2A%20%2B%2F%3F%26%3D%23%25%00%FF");
    assert(goose_wire_workspace::reset(ws));
    var raw: u8[>..<] = [];
    assert(goose_wire_urlencoded::decode_component("%2b+%20%FF%00&x=1%2520", raw, ws));
    assert(raw == "++ \xFF\x00&x=1%20");
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_urlencoded::decode_component("hello%0", raw, ws));
    assert(raw == "++ \xFF\x00&x=1%20" && ws.error.offset == 5);
    assert(goose_wire_workspace::reset(ws));
    raw.resize(0, 0);
    assert(goose_wire_urlencoded::decode_component("%2B+%FF%", raw, ws, goose_wire_urlencoded::Encoding.Form, goose_wire_urlencoded::Mode.Whatwg));
    assert(raw == "+ \xEF\xBF\xBD%");
    var all: u8[256] = [0; 256];
    for i in 256 { all[i] = i as u8; }
    for encoding in [goose_wire_urlencoded::Encoding.Form, goose_wire_urlencoded::Encoding.RFC3986] {
        out.resize(0, 0);
        raw.resize(0, 0);
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_urlencoded::encode_component(all, out, ws, encoding));
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_urlencoded::decode_component(out, raw, ws, encoding));
        assert(raw == all && ws.accounting.input_bytes == out.len as u64 && ws.accounting.result_bytes == 256);
    }
    var dense: u8[128] = [0xFF; 128];
    assert(goose_wire_workspace::reset(ws));
    raw.resize(0, 0);
    assert(goose_wire_urlencoded::decode_component(dense, raw, ws, goose_wire_urlencoded::Encoding.Form, goose_wire_urlencoded::Mode.Whatwg));
    assert(raw.len == 384 && raw[..3] == "\xEF\xBF\xBD" && raw[381..] == "\xEF\xBF\xBD");
}
// Native test with an independent reference, no JS runtime needed. Regenerate
// the FNV-1a digest in Node (v24.22.3) using the WHATWG URLSearchParams API:
// let h=14695981039346656037n; for(let i=0;i<256;i++) {
//   const x='%'+i.toString(16).padStart(2,'0');
//   const s=new URLSearchParams(`${x}=${x}+%80&b=%E0${x}%80&b=%F4${x}%80%80&%=${x}%2%2a`);
//   for(const c of s.toString()+'\n') h=BigInt.asUintN(64,(h^BigInt(c.charCodeAt(0)))*1099511628211n);
// } console.log(h.toString(16));
fn differential() {
    var h: u64 = 14695981039346656037;
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var out: u8[>..<] = [];
    for i in 256 {
        let x: u8[3] = ['%', "0123456789abcdef"[i >> 4], "0123456789abcdef"[i & 15]];
        var input: u8[..80] = [];
        input.append(x); input.push('='); input.append(x); input.append("+%80&b=%E0");
        input.append(x); input.append("%80&b=%F4"); input.append(x); input.append("%80%80&%=");
        input.append(x); input.append("%2%2a");
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_urlencoded::parse_document(input, doc, ws));
        assert(goose_wire_workspace::reset(ws));
        out.resize(0, 0);
        assert(goose_wire_urlencoded::write_value(goose_wire_tape::root(doc), out, ws));
        out.push('\n');
        for c in out { h = (h ^ c) * 1099511628211; }
    }
    assert(h == 0xBD4440D46B14D96A);
}
fn model_values() {
    var ws = goose_wire_workspace::DecodeWorkspace {};
    var doc = goose_wire_tape::DocumentOwner {};
    var out: u8[>..<] = [];
    assert(goose_wire_encode::begin(doc, ws, ws.limits));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::STRUCT, true, 4, 0));
    assert(goose_wire_encode::text(doc, ws, "flag") && goose_wire_encode::boolean(doc, ws, true));
    assert(goose_wire_encode::text(doc, ws, "x") && goose_wire_encode::signed(doc, ws, goose_wire_model::I32, -23));
    assert(goose_wire_encode::text(doc, ws, "float") && goose_wire_encode::float64(doc, ws, 1.25));
    assert(goose_wire_encode::text(doc, ws, "char") && goose_wire_encode::character(doc, ws, 0x20AC));
    assert(goose_wire_encode::end_compound(doc, ws) && goose_wire_encode::finish(doc, ws));
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_urlencoded::write_value(goose_wire_tape::root(doc), out, ws, goose_wire_urlencoded::Options { record: true }));
    assert(out == "flag=true&x=-23&float=1.25&char=%E2%82%AC");
    assert(goose_wire_workspace::reset(ws));
    ws.limits.numeric_bytes = 2;
    assert(!goose_wire_urlencoded::write_value(goose_wire_tape::root(doc), out, ws));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && out == "flag=true&x=-23&float=1.25&char=%E2%82%AC");
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_encode::begin(doc, ws, goose_wire_model::Limits {}));
    assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::SEQUENCE, true, 2, 0));
    for i in 2 {
        assert(goose_wire_encode::begin_compound(doc, ws, goose_wire_model::TUPLE, true, 2, 0));
        assert(goose_wire_encode::text(doc, ws, "x") && goose_wire_encode::signed(doc, ws, goose_wire_model::I8, i));
        assert(goose_wire_encode::end_compound(doc, ws));
    }
    assert(goose_wire_encode::end_compound(doc, ws) && goose_wire_encode::finish(doc, ws));
    out.resize(0, 0);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_urlencoded::write_value(goose_wire_tape::root(doc), out, ws));
    assert(out == "x=0&x=1");
    assert(goose_wire_workspace::reset(ws));
    ws.limits.elements = 1;
    assert(!goose_wire_urlencoded::write_value(goose_wire_tape::root(doc), out, ws));
    assert(ws.error.category == goose_wire_error::Category.LimitExceeded && out == "x=0&x=1");
}
fn limits_and_rollback() {
    var doc = goose_wire_tape::DocumentOwner {};
    var ws = goose_wire_workspace::DecodeWorkspace {};
    let record = goose_wire_urlencoded::Options { record: true };
    let oversized = "x=%2B&k=%61&tail=abcdefghijklmnopqrstuvwxyz0123456789";
    ws.limits = goose_wire_model::Limits { input_bytes: 9, work: 32 };
    for split in 0..(oversized.len + 1) {
        var parser = goose_wire_urlencoded::Parser {};
        assert(goose_wire_workspace::reset(ws) && goose_wire_urlencoded::begin(parser, doc, ws, record));
        let first = goose_wire_urlencoded::feed(parser, oversized[..split], false, doc, ws);
        var consumed = first.consumed;
        if first.status != goose_wire_urlencoded::Status.Error {
            let last = goose_wire_urlencoded::feed(parser, oversized[split..], true, doc, ws);
            assert(last.status == goose_wire_urlencoded::Status.Error);
            consumed += last.consumed;
        }
        assert(consumed == 9 && ws.accounting.input_bytes == 9);
        assert(ws.error.category == goose_wire_error::Category.LimitExceeded && ws.error.offset == 9);
        assert(!doc.published && ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    }
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_urlencoded::parse_document("x=%GG&tail=abcdefghijklmnopqrstuvwxyz", doc, ws, record));
    assert(ws.error.category == goose_wire_error::Category.Syntax && ws.error.offset == 2);
    for limits in [goose_wire_model::Limits { depth: 0 }, goose_wire_model::Limits { input_bytes: 4 },
        goose_wire_model::Limits { members: 1 }, goose_wire_model::Limits { string_bytes: 1 },
        goose_wire_model::Limits { result_bytes: 50 }, goose_wire_model::Limits { work: 5 },
        goose_wire_model::Limits { key_work: 0 }, goose_wire_model::Limits { scratch_bytes: 2 }] {
        assert(goose_wire_workspace::reset(ws));
        ws.limits = limits;
        assert(!goose_wire_urlencoded::parse_document("a=12&b=3", doc, ws, record));
        assert(!doc.published && ws.error.category == goose_wire_error::Category.LimitExceeded);
        assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
    }
    ws.limits = goose_wire_model::Limits {};
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.Observe));
    assert(goose_wire_urlencoded::parse_document("x=1&y=%2B", doc, ws, record));
    let admissions = ws.test_failure_plan.admissions;
    for i in admissions as i64 {
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.FailAt, i as u64 + 1));
        assert(!goose_wire_urlencoded::parse_document("x=1&y=%2B", doc, ws, record));
        assert(ws.test_failure_plan.fired && ws.error.category == goose_wire_error::Category.LimitExceeded);
        assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
    }
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_urlencoded::parse_document("x=1&y=%2B", doc, ws, record));
    assert(doc.validation_flags == 7);
    let root = goose_wire_tape::root(doc);
    var out: u8[>..<] = [];
    out.append("ok");
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.Observe));
    assert(goose_wire_urlencoded::write_value(root, out, ws, record));
    let writes = ws.test_failure_plan.admissions;
    out.resize(2, 0);
    for i in writes as i64 {
        assert(goose_wire_workspace::reset(ws));
        assert(goose_wire_workspace::configure_test_failure(ws, goose_wire_model::TestFailureMode.FailAt, i as u64 + 1));
        assert(!goose_wire_urlencoded::write_value(root, out, ws, record));
        assert(ws.test_failure_plan.fired && ws.error.category == goose_wire_error::Category.LimitExceeded);
        assert(out == "ok" && ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    }
    for limits in [goose_wire_model::Limits { result_bytes: 5 }, goose_wire_model::Limits { output_bytes: 7 },
        goose_wire_model::Limits { members: 1 }, goose_wire_model::Limits { string_bytes: 0 }] {
        assert(goose_wire_workspace::reset(ws));
        ws.limits = limits;
        assert(!goose_wire_urlencoded::write_value(root, out, ws, record));
        assert(ws.error.category == goose_wire_error::Category.LimitExceeded && out == "ok");
        assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    }
    ws.limits = goose_wire_model::Limits {};
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_workspace::configure_test_cancellation(ws, 3));
    assert(!goose_wire_urlencoded::write_value(root, out, ws, record));
    assert(ws.error.category == goose_wire_error::Category.Cancelled && out == "ok" && ws.accounting.result_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_workspace::configure_test_cancellation(ws, 3));
    assert(!goose_wire_urlencoded::parse_document("abc=12345", doc, ws));
    assert(ws.error.category == goose_wire_error::Category.Cancelled && !doc.published && ws.accounting.result_bytes == 0);
    var p = goose_wire_urlencoded::Parser {};
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_urlencoded::begin(p, doc, ws));
    assert(goose_wire_urlencoded::feed(p, "abc=12%", false, doc, ws).status == goose_wire_urlencoded::Status.NeedInput);
    assert(!goose_wire_urlencoded::cancel(p, doc, ws));
    assert(ws.state == goose_wire_model::State.Cancelled && ws.accounting.result_bytes == 0 && !doc.published);
    assert(goose_wire_workspace::reset(ws));
    assert(goose_wire_urlencoded::begin(p, doc, ws));
    assert(goose_wire_urlencoded::feed(p, "a=", false, doc, ws).status == goose_wire_urlencoded::Status.NeedInput);
    ws.limits.depth = 0;
    assert(goose_wire_urlencoded::feed(p, "1", true, doc, ws).status == goose_wire_urlencoded::Status.Error);
    assert(ws.error.category == goose_wire_error::Category.APIState && !doc.published && ws.accounting.result_bytes == 0);
    assert(goose_wire_workspace::reset(ws));
    ws.limits = goose_wire_model::Limits {};
    assert(goose_wire_urlencoded::begin(p, doc, ws, record));
    assert(goose_wire_urlencoded::feed(p, "k=%", false, doc, ws).status == goose_wire_urlencoded::Status.NeedInput);
    var other = goose_wire_tape::DocumentOwner {};
    var second = goose_wire_workspace::DecodeWorkspace {};
    assert(!goose_wire_urlencoded::begin(p, other, second));
    assert(second.error.category == goose_wire_error::Category.APIState);
    assert(goose_wire_urlencoded::feed(p, "41", true, doc, ws).status == goose_wire_urlencoded::Status.ValueComplete);
    assert(doc.bytes == "kA");
    assert(goose_wire_workspace::reset(ws));
    assert(!goose_wire_urlencoded::parse_document("x=1", doc, ws, goose_wire_urlencoded::Options {
        mode: goose_wire_urlencoded::Mode.Bytes, record: true }));
    assert(ws.error.category == goose_wire_error::Category.UnsupportedCapability && !doc.published && doc.tokens.len == 0);
    assert(goose_wire_workspace::reset(ws));
    doc.epoch = 0xFFFFFFFFFFFFFFFE;
    assert(!goose_wire_urlencoded::parse_document("x=1", doc, ws));
    assert(doc.retired && ws.error.category == goose_wire_error::Category.APIState);
    assert(ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0 && ws.accounting.scratch_bytes == 0);
}
fn main() {
    forms(); ordered_pairs(); components(); differential(); model_values(); limits_and_rollback();
    print("URL form and query component tests passed");
}
