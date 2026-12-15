import std;
import ndjson;
import error;
import workspace;
import model;
import tape;
namespace n = goose_wire_ndjson;
namespace w = goose_wire_workspace;
namespace t = goose_wire_tape;
namespace m = goose_wire_model;
namespace e = goose_wire_error;

fn reject(input: const u8[:], options: n::Options = n::Options {}) {
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    assert(!n::parse_document(input, doc, ws, options));
    assert(ws.error.category != e::Category.None && !doc.published);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
}
fn splits(input: const u8[:], expected: const u8[:]) {
    for i in 0..(input.len + 1) {
        var doc = t::DocumentOwner {};
        var ws = w::DecodeWorkspace {};
        var p = n::Parser {};
        assert(n::begin(p, doc, ws, n::Options {}, true));
        assert(n::feed(p, input[..i], false, doc, ws).status == n::Status.NeedInput);
        assert(!doc.published);
        let result = n::feed(p, input[i..], true, doc, ws);
        assert(result.status == n::Status.End && result.count == 4 && result.consumed == (input.len - i) as u64);
        assert(doc.published && doc.format == m::Format.NDJSON && doc.tokens[0].c == 4);
        assert(doc.spans[1].start == 0 && doc.spans[1].end == 4 && doc.spans[2].start == 7);
        assert(ws.accounting.input_bytes == input.len && ws.accounting.scratch_bytes == 0);
        var writer = w::DecodeWorkspace {};
        var bytes: u8[>..<] = [];
        assert(n::write_value(t::root(doc), bytes, writer));
        assert(bytes == expected && writer.accounting.result_bytes == expected.len);
    }
}
fn rollback() {
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    var parser = n::Parser {};
    assert(n::begin(parser, doc, ws));
    assert(n::feed(parser, "{\"a\":[1,", false, doc, ws).status == n::Status.NeedInput);
    parser.options.crlf = true;
    assert(n::feed(parser, "2]}\n", true, doc, ws).status == n::Status.Error);
    assert(ws.error.category == e::Category.APIState && !doc.published && ws.frames.len == 0);
    assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    assert(w::reset(ws) && n::begin(parser, doc, ws));
    assert(n::feed(parser, "", true, doc, ws).status == n::Status.End);
    assert(n::feed(parser, "", true, doc, ws).status == n::Status.End);
    let extra = n::feed(parser, "1\n", true, doc, ws);
    assert(extra.status == n::Status.Error && extra.consumed == 0 && ws.error.category == e::Category.APIState);
    var last = t::DocumentOwner { epoch: 0xFFFFFFFFFFFFFFFD };
    assert(w::reset(ws) && n::begin(parser, last, ws));
    assert(n::feed(parser, "\"x\"\n", true, last, ws).status == n::Status.Record && last.published);
    assert(n::feed(parser, "", true, last, ws).status == n::Status.Error && last.retired && !last.published);
    assert(ws.error.category == e::Category.APIState && ws.accounting.retained_tokens == 0 && ws.accounting.result_bytes == 0);
    var exhausted = t::DocumentOwner { epoch: 0xFFFFFFFFFFFFFFFE };
    assert(w::reset(ws) && n::begin(parser, exhausted, ws));
    let failed = n::feed(parser, "[]\n", true, exhausted, ws);
    assert(failed.status == n::Status.Error && failed.count == 0 && !exhausted.published && exhausted.retired);
    let input = "{\"k\":[1,\"x\"]}\r\nfalse\n";
    assert(w::reset(ws) && w::configure_test_failure(ws, m::TestFailureMode.Observe));
    assert(n::parse_document(input, doc, ws));
    let reads = ws.test_failure_plan.admissions;
    assert(w::reset(ws) && w::configure_test_failure(ws, m::TestFailureMode.FailAt, 1));
    assert(!n::parse_document(input, doc, ws) && !doc.published && doc.tokens.len == 0);
    for i in reads as i64 {
        assert(w::reset(ws) && w::configure_test_failure(ws, m::TestFailureMode.FailAt, i as u64 + 1));
        assert(!n::parse_document(input, doc, ws) && ws.test_failure_plan.fired);
        assert(ws.error.category == e::Category.LimitExceeded && ws.accounting.retained_tokens == 0);
        assert(ws.accounting.scratch_bytes == 0 && ws.accounting.result_bytes == 0);
    }
}
fn final_boundary() {
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    var p = n::Parser {};
    let options = n::Options { allow_unterminated: true };
    for input in ["1\n", "1"] {
        assert(w::reset(ws) && n::begin(p, doc, ws, options));
        assert(n::feed(p, input, true, doc, ws).status == n::Status.Record);
        let extra = n::feed(p, "2\n", false, doc, ws);
        assert(extra.status == n::Status.Error && extra.consumed == 0 && extra.count == 1);
        assert(ws.error.category == e::Category.APIState && !doc.published && ws.accounting.result_bytes == 0);
    }
    assert(w::reset(ws) && n::begin(p, doc, ws, options));
    assert(n::feed(p, "1\n[2]", true, doc, ws).consumed == 2);
    assert(n::feed(p, "[", false, doc, ws).status == n::Status.NeedInput);
    assert(n::feed(p, "2]", false, doc, ws).status == n::Status.Record && doc.tokens[0].c == 1);
    assert(n::feed(p, "", true, doc, ws).status == n::Status.End);
    assert(w::reset(ws) && n::begin(p, doc, ws));
    assert(n::feed(p, "1\n2\n", true, doc, ws).status == n::Status.Record);
    assert(n::feed(p, "", true, doc, ws).status == n::Status.Error && ws.error.category == e::Category.APIState);
    assert(w::reset(ws) && w::configure_test_cancellation(ws, 3));
    assert(n::begin(p, doc, ws, n::Options { skip_empty: true }));
    let stopped = n::feed(p, "\r\n\n\n", true, doc, ws);
    assert(stopped.status == n::Status.Error && stopped.consumed == 3 && ws.error.category == e::Category.Cancelled);
    assert(w::reset(ws) && n::begin(p, doc, ws));
    assert(n::feed(p, "1\n", false, doc, ws).status == n::Status.Record);
    let old = t::root(doc);
    p.options.skip_empty = true;
    assert(n::feed(p, "", true, doc, ws).status == n::Status.Error && ws.error.category == e::Category.APIState);
    assert(!t::valid(old) && ws.accounting.result_bytes == 0 && ws.accounting.retained_tokens == 0);
    assert(w::reset(ws) && n::begin(p, doc, ws));
    var copy = p;
    assert(n::feed(p, "", true, doc, ws).status == n::Status.End);
    let stale = n::feed(copy, "0\n", true, doc, ws);
    assert(stale.status == n::Status.Error && stale.consumed == 0 && !doc.published && ws.error.category == e::Category.APIState);
}
fn record_limits() {
    var ws = w::DecodeWorkspace { limits: m::Limits { elements: 1 } };
    var doc = t::DocumentOwner {};
    var p = n::Parser {};
    let options = n::Options { skip_empty: true };
    assert(n::begin(p, doc, ws, options));
    assert(n::feed(p, "0\n", false, doc, ws).status == n::Status.Record);
    assert(n::feed(p, "\n\r", false, doc, ws).status == n::Status.NeedInput);
    let excess = n::feed(p, "\n\"extra", false, doc, ws);
    assert(excess.status == n::Status.Error && excess.count == 1 && excess.consumed == 1);
    assert(ws.error.category == e::Category.LimitExceeded && ws.error.offset == 5 && ws.accounting.result_bytes == 0);
    assert(w::reset(ws) && n::parse_document("[]\r\n\n", doc, ws, options));
    var out: u8[>..<] = "p";
    assert(w::reset(ws)); ws.limits.depth = 1;
    assert(!n::write_value(t::root(doc), out, ws));
    assert(ws.error.category == e::Category.LimitExceeded && out == "p" && ws.accounting.result_bytes == 0);
    assert(w::reset(ws) && n::write_record(t::ValueRef { doc, doc.epoch, 1 }, out, ws) && out == "p[]\n");
    assert(w::reset(ws)); ws.limits.depth = 2;
    assert(n::write_value(t::root(doc), out, ws) && out == "p[]\n[]\n" && ws.accounting.max_depth == 2);
    assert(w::reset(ws) && n::parse_document("", doc, ws));
    assert(w::reset(ws)); ws.limits.depth = 0;
    assert(!n::write_value(t::root(doc), out, ws) && ws.error.category == e::Category.LimitExceeded);
    assert(w::reset(ws)); ws.limits = m::Limits { input_bytes: 2 };
    assert(n::begin(p, doc, ws) && n::feed(p, "0\r", false, doc, ws).status == n::Status.NeedInput);
    assert(n::feed(p, "\n", true, doc, ws).status == n::Status.Error);
    assert(ws.error.category == e::Category.LimitExceeded && ws.error.offset == 2);
    assert(w::reset(ws) && !n::parse_document("0\r", doc, ws));
    assert(ws.error.category == e::Category.UnexpectedEnd && ws.error.offset == 2);
}
// Framing a longer chunk must not spend the work budget on later bytes
// before the JSON lexer can report a malformed number or duplicate key.
fn work_prefixes() {
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    var p = n::Parser {};
    let expected = [e::Category.Syntax, e::Category.DuplicateField, e::Category.None];
    for input, k in ["01 followed by extra input\n", "{\"a\":1,\"a\":2}          \n",
                     "{\"x\":\"}𝄞\\uD834\\uDD1E\",\"y\":1.234e-9} \t\r\n"] {
        assert(w::reset(ws)); ws.limits = m::Limits {};
        assert(n::begin(p, doc, ws));
        let full = n::feed(p, input, true, doc, ws);
        assert(ws.error.category == expected[k]);
        assert(full.status == (if expected[k] == e::Category.None { n::Status.Record } else { n::Status.Error }));
        let work = ws.accounting.work;
        for cap in work as i64 + 1 {
            assert(w::reset(ws)); ws.limits.work = cap as u64;
            assert(n::begin(p, doc, ws));
            let whole = n::feed(p, input, true, doc, ws);
            let category = ws.error.category;
            let offset = ws.error.offset;
            assert(w::reset(ws) && n::begin(p, doc, ws));
            var status = n::Status.NeedInput;
            for i in input.len {
                let step = n::feed(p, input[i..i + 1], i + 1 == input.len, doc, ws);
                status = step.status;
                if status != n::Status.NeedInput { break; }
            }
            assert(status == whole.status);
            assert(ws.accounting.input_bytes == whole.consumed);
            assert(ws.error.category == category && ws.error.offset == offset);
        }
    }
}
fn record_diagnostics() {
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    var p = n::Parser {};
    assert(n::begin(p, doc, ws) && n::feed(p, "1\r\n", false, doc, ws).status == n::Status.Record);
    assert(n::feed(p, "{\"x\":1,\"\\u0078\":2,\"y\":3}\n", true, doc, ws).status == n::Status.Error);
    assert(ws.error.category == e::Category.DuplicateField && ws.error.offset == 10);
    var pointer: u8[>..] = [];
    assert(e::json_pointer(pointer, ws.error) && pointer == "/x" && !doc.published);
}
fn variant_limits() {
    var ws = w::DecodeWorkspace {};
    var doc = t::DocumentOwner {};
    assert(w::begin(ws, m::Format.Model, ws.limits, 0) && t::begin(doc, ws, m::Domain.Model, 0));
    assert(t::append(doc, ws, m::Token { kind: m::VARIANT_TUPLE, next: 1 }));
    assert(t::append_bytes(doc, ws, "x", 0) && t::annotate(doc, ws, t::Annotation { token: 0, variant_length: 1 }));
    assert(t::finalize(doc, ws));
    var out: u8[>..<] = "p";
    assert(w::reset(ws)); ws.limits.members = 0;
    assert(!n::write_record(t::root(doc), out, ws));
    assert(ws.error.category == e::Category.LimitExceeded && out == "p" && ws.accounting.result_bytes == 0);
    assert(w::reset(ws)); ws.limits.members = 1;
    assert(n::write_record(t::root(doc), out, ws) && out == "p{\"x\":[]}\n");
}
fn main() {
    rollback();
    final_boundary();
    record_limits();
    work_prefixes();
    record_diagnostics();
    variant_limits();
    splits("true\r\n {\"a\": [\"é\\n\"]} \n-2e5\nnull\n", "true\n{\"a\":[\"é\\n\"]}\n-2e5\nnull\n");
    reject("0"); reject("0\r"); reject("1\r2\n"); reject("\n"); reject("{}\n \t\n");
    reject("1\n[\n]\n"); reject("[0\r1]\n"); reject("{\"a\":1,\"a\":2}\n");
    reject("true false\n"); reject("null\n\"\xFF\"\n"); reject("01\n");
    reject("1234\n", n::Options { record_bytes: 3 });
    var doc = t::DocumentOwner {};
    var ws = w::DecodeWorkspace {};
    var p = n::Parser {};
    assert(n::begin(p, doc, ws, n::Options { skip_empty: true, allow_unterminated: true }));
    let first = n::feed(p, "\n123\r", false, doc, ws);
    assert(first.status == n::Status.NeedInput && first.consumed == 5);
    let second = n::feed(p, "\n{}", true, doc, ws);
    assert(second.status == n::Status.Record && second.consumed == 1 && doc.bytes == "123");
    let old = t::root(doc);
    var writer = w::DecodeWorkspace {};
    var bytes: u8[>..<] = [];
    assert(n::write_record(old, bytes, writer, n::Options { crlf: true, record_bytes: 3 }));
    assert(bytes == "123\r\n" && w::reset(writer));
    assert(!n::write_record(old, bytes, writer, n::Options { record_bytes: 2 }));
    assert(bytes == "123\r\n" && writer.accounting.result_bytes == 0);
    let third = n::feed(p, "{}", true, doc, ws);
    assert(third.status == n::Status.Record && third.count == 2 && !t::valid(old));
    assert(doc.tokens[0].kind == m::MAP && doc.spans[0].start == 6);
    assert(n::feed(p, "", true, doc, ws).status == n::Status.End);
    assert(ws.accounting.result_bytes == 0 && ws.accounting.scratch_bytes == 0);
    assert(w::reset(ws) && n::parse_document("", doc, ws) && doc.tokens[0].c == 0);
    assert(w::reset(ws));
    var long: u8[>..<] = [];
    long.resize(600, ' ');
    long.append("[1]\n");
    assert(n::parse_document(long, doc, ws));
    assert(doc.spans[1].start == 600);
    print("NDJSON disjoint chunks, ownership, record limits and strict framing passed");
}
